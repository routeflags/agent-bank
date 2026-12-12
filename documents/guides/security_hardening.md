# セキュリティ強化の運用ガイド（Issue #120）

公開（80/443 の開放）前に必要なセキュリティ設定のうち、**コードで実装した部分**の
有効化手順と確認方法をまとめる。対象は次のとおり。

| 項目 | 実装 | 設定キー |
|---|---|---|
| 管理画面（`/ja/admin`）の IP 制限 | `Admin2::AdminBaseController` の `prepend_before_action` | `ADMIN_ALLOWED_IPS` |
| 管理画面の Basic 認証（IP 制限の代替） | 同上（`require_admin_basic_auth`） | `ADMIN_BASIC_AUTH_USER` / `ADMIN_BASIC_AUTH_PASSWORD` |
| ログインのロックアウト | `Person` の Devise `:lockable` + `config/initializers/devise.rb` | （コード側で固定: 10 回失敗 / 30 分） |
| 管理画面向けレート制限 | `config/initializers/rack_attack.rb` の `admin/ip` | （コード側で固定: 60req/5min per IP） |
| TLS 強制とセッション Cookie の `secure` | `config/environments/production.rb` + `config/initializers/session_store.rb` | `FORCE_SSL`（または `APP_DOMAIN` に `https://`） |
| セッション Cookie のシリアライザ | `config/initializers/cookies_serializer.rb` | （コード側で固定: `:json`。Issue #163） |
| デバッグ用の `/test_design/:page` の廃止 | `config/routes.rb` から経路を削除（コントローラ・ビューも削除） | （設定なし。Issue #162） |
| 画像アップロードの許可形式と `/system/` の配信制限 | `ImageAttachmentValidation` / `PublicUploadGuard` | （コード側で固定: 画像のみ・上限は 5〜10MB。Issue #158） |

> 画像アップロードの保存先・公開範囲・許可形式は
> `documents/guides/upload_security.md`（Issue #158）にまとめている。

> 管理者パスワードのローテーション（オーナー承認が必要な操作）は本ドキュメントの
> 「6. 管理者パスワードのローテーション」に手順のみを記載している。パスワードの値は
> リポジトリ・Issue・チャットのどこにも書かない。

---

## 1. 管理画面（`/ja/admin`）の IP 制限

### 仕組み

- `ADMIN_ALLOWED_IPS` が **空・未設定なら何もしない**（開発・テストの挙動は従来どおり）。
- 設定されているときは、`request.remote_ip` がリストのいずれかに一致しなければ
  **403 Forbidden** を返す（未ログインでもログイン画面へはリダイレクトしない）。
- 判定は `IPAddr` による CIDR マッチ。`/24` などの CIDR、単一 IP、IPv6 を受け付ける。
  複数指定はカンマ区切り。
- 設定値が **一つも解釈できない** 場合は全 IP 拒否（403）に倒す。設定ミスで保護が
  無効になるより安全側に振るためで、その場合はログに警告が出る。

### 有効化手順

1. VPS の `/opt/agent-bank/.env` に許可元を書く（**例**: 自宅 IP と社用 IP）。

   ```dotenv
   # 自宅回線 / 社用回線 / ローカルからの動作確認（IPv6 の ::1 も書ける）
   ADMIN_ALLOWED_IPS=203.0.113.10,198.51.100.0/24,::1
   ```

   全許可にしたい場合（一時的な切り分け用）は `0.0.0.0/0`（IPv4）や `::/0`（IPv6）。

2. web サービスを再起動して `.env` を読み直させる。

   ```bash
   cd /opt/agent-bank
   docker compose -f compose.production.yaml up -d web
   ```

3. 現在の接続元 IP を確認しておく（自宅・社用の回線が変わる場合は再設定が必要）。

   ```bash
   curl -s https://ifconfig.me ; echo   # 自分のグローバル IP（外向き）
   ```

### 確認方法

```bash
# 許可 IP から: 未ログインなら 302（ログイン画面へ）、302 の中身は /ja/login
curl -s -o /dev/null -w "%{http_code}\n" http://<サーバー>/ja/admin

# 許可外 IP から（別回線・モバイル回線など）: 403
curl -s -o /dev/null -w "%{http_code}\n" http://<サーバー>/ja/admin

# ログに拒否理由が出る（IP は記録されるがリクエスト内容は記録しない）
docker compose -f compose.production.yaml logs --tail=50 web | grep AdminAccessControl
```

期待結果: 許可 IP は `302`、許可外 IP は `403`、一般画面（`/ja`）は影響を受けない。

### 注意点

- **`remote_ip` の解決**は `APP_CONFIG.trusted_proxies`（未設定なら Rails 既定の
  private/loopback）に依存する。Caddy が同じ Docker ネットワーク上で
  `X-Forwarded-For` を付ける構成なら、クライアント IP がそのまま入る。
  設定後に思った IP で判定されているかは、拒否ログの `remote_ip=` で確認する。
- このリポジトリの Caddy は外部からの到達を前提にした設定（`Caddyfile`）だが、
  IP 制限は Rails 側で行うため **Caddyfile の変更は不要**。
- 管理画面の**ログイン自体**は従来どおり「管理者（admin）でログイン」が必須。
  IP 制限はその手前の追加防御であり、IP を固定できない場合は次の「2.」の
  Basic 認証を使う。

---

## 2. 管理画面（`/ja/admin`）の Basic 認証

固定 IP を用意できない（回線が変わる、出張が多い等）場合の代替。IP 制限と
**併用できる**（IP 判定が先に走り、許可 IP からのアクセスにだけ Basic 認証を問う）。

### 仕組み

- `ADMIN_BASIC_AUTH_USER` と `ADMIN_BASIC_AUTH_PASSWORD` の **両方**が設定されて
  いるときだけ有効。片方だけ・空文字は「未設定」と同じで、認証は要求しない
  （空のパスワードで管理画面を開けてしまう事故を避けるため）。
- 認証が無い / 間違っている場合は **401 + `WWW-Authenticate`**（ブラウザが
  認証ダイアログを出す）。ログイン画面へはリダイレクトしない。
- 比較は定数時間（`ActiveSupport::SecurityUtils.secure_compare`）。ログには
  パスワードを出さず、失敗した `path` だけを記録する。
- 対象は `/ja/admin` 配下のみ。一般画面と `/ja/login`（ログイン画面）は対象外
  → ログイン試行の防御は「3. ログインのロックアウト」と rack-attack が担う。

### 有効化手順

1. VPS の `/opt/agent-bank/.env` に資格情報を書く。**推測されにくい値を生成**し、
   値は Issue・チャット・リポジトリに書かない。

   ```bash
   # パスワードは openssl で生成し、ファイルへ直接追記する。
   # シェル変数・標準出力・履歴に値を残さない（documents/ops/secret_handling.md）。
   sudo bash -c '{
     printf "ADMIN_BASIC_AUTH_USER=%s\n" "lamprey-admin"
     printf "ADMIN_BASIC_AUTH_PASSWORD=%s\n" "$(openssl rand -base64 48 | tr -dc "A-Za-z0-9" | cut -c1-32)"
   } >> /opt/agent-bank/.env'
   ```

   値を確かめる必要がある場合は、サーバー上でだけ（画面共有・ログ貼り付けはしない）。

   ```bash
   ssh ubuntu@<サーバー> 'grep -c "^ADMIN_BASIC_AUTH_" /opt/agent-bank/.env'  # 2 と出れば OK
   ```

2. web サービスを再起動して `.env` を読み直させる。

   ```bash
   cd /opt/agent-bank
   docker compose -f compose.production.yaml up -d web
   ```

### 確認方法

```bash
# 認証なし: 401 + WWW-Authenticate
curl -s -D - -o /dev/null http://<サーバー>/ja/admin | grep -E "HTTP/|WWW-Authenticate"

# 正しい資格情報: 302（未ログインならログイン画面へ）
curl -s -o /dev/null -w "%{http_code}\n" -u "<ユーザー名>:<パスワード>" http://<サーバー>/ja/admin

# 間違った資格情報: 401
curl -s -o /dev/null -w "%{http_code}\n" -u "<ユーザー名>:wrong" http://<サーバー>/ja/admin
```

期待結果: 未認証 `401`（`WWW-Authenticate: Basic realm="Lamprey Admin"`）、
正しい資格情報で `302`（ログイン画面へ）、誤った資格情報で `401`。
一般画面（`/ja`）とログイン画面（`/ja/login`）は 401 にならない。

### 注意点

- ブラウザは一度認証すると、閉じるまで資格情報を送り続ける。資格情報を変えたら
  `.env` を更新して web を再作成し、ブラウザを再起動して確認する。
- `ADMIN_BASIC_AUTH_USER` / `ADMIN_BASIC_AUTH_PASSWORD` は `.env` で管理する。
  **`ansible/` の変数（`admin_allowed_ips` など）には未対応**なので、VPS の
  `.env` に直接書く（現時点の運用）。
- Basic 認証は **HTTP の Authorization ヘッダ**を使うため、TLS（#121）を有効に
  するまでは、資格情報が平文で流れる区間が残る。導入は #121 と同時期を推奨。

---

## 3. ログインのロックアウト

### 仕組み

- Devise の `:lockable` を有効にした。`people` テーブルの `failed_attempts` /
  `locked_at` / `unlock_token` を使う。
- **同じ `Person` モデルを使うため、管理画面のログインだけでなく通常の
  ログインも対象（全ユーザー）**。管理画面専用のロックではない。
- 連続失敗 **10 回**でロック。ロック中はパスワードが正しくてもログインできない。
- 解除は **30 分の経過で自動**（`unlock_strategy = :time`）。ロック中に試行しても
  期限は延びない（`locked_at` は書き換わらない）。
- ロック解除メールは送らない（攻撃者がロックを誘発してメールを送らせるのを避ける）。
  パスワード再設定でもロックは解除されない。
- 画面には従来と同じ「ログインに失敗しました」を返し、ロック状態は表示しない
  （アカウントの存在を漏らさないため）。

### 確認方法（本番）

> このマイグレーションは `web` の起動時に自動で適用される
> （`compose.production.yaml` の `RUN_DB_MIGRATE=true` → `script/startup.sh`）。
> `docker compose -f compose.production.yaml up -d web` の後で確認すればよい。

```bash
# ロックされている人を確認（サーバー上でのみ実行）
docker compose -f compose.production.yaml exec -T web bundle exec rails runner \
  'Person.where.not(locked_at: nil).pluck(:username, :failed_attempts, :locked_at).each { |u, f, t| puts [u, f, t].join(",") }'
```

### 即時解除（30 分を待たずに解除する）

```bash
docker compose -f compose.production.yaml exec -T web bundle exec rails runner \
  'p = Person.find_by(username: ENV.fetch("UNLOCK_USERNAME")); p&.unlock_access!; puts(p&.access_locked? ? "still locked" : "unlocked")'
```

> 管理者自身をロックアウトした場合も、上の `unlock_access!` で解除してから
> ログインし直す。ロックは IP 単位ではなくアカウント単位なので、攻撃者が
> 意図的にロックさせる（＝ 30 分のログイン不能）ことは防げない。Basic 認証と
> rack-attack のログイン試行制限で試行回数そのものを減らす。

### 二要素認証（TOTP）の現状

二要素認証（TOTP）は **実装済み**で、今回の作業で追加したものはない。

| 項目 | 場所 |
|---|---|
| gem | `rotp ~> 6.3`（Gemfile） |
| ロジック | `app/models/person/concerns/two_factor_authentication.rb` |
| ログイン導線（パスワード → コード） | `app/controllers/concerns/two_factor_login.rb`、`SessionsController` |
| 設定画面（QR 登録・リカバリコード・無効化） | `/:person_id/settings/two_factor`（`two_factor_settings_controller`） |

任意のユーザーが自分の設定画面から有効化でき、有効にした人はログイン時に
TOTP またはリカバリコードを要求される（未検証のままではセッションを確立しない）。

未実施は **「管理者に TOTP を必須化する」方針決定と、その強制**。実装する場合は
`Person#active_for_authentication?` で `is_admin?` かつ未設定なら拒否し、設定画面へ
誘導する形になる（影響範囲: 管理画面ログイン、API トークン発行、リカバリコードの
再発行手順）。

---

## 4. レート制限（rack-attack）の実効確認

### 現在の設定（`config/initializers/rack_attack.rb`）

| キー | 制限 | 対象 |
|---|---|---|
| `req/ip` | 300req / 5min | 全リクエスト（IP 単位） |
| `admin/ip` | **60req / 5min** | `/ja/admin` 配下（IP 単位・ロケール接頭辞を許容） |
| `session/ip` | 10req / 20s | `POST .../sessions`（ログイン試行、IP 単位） |
| `sessions/login` | 10req / 20s | `POST .../sessions`（ログイン ID 単位） |

`admin/ip` はログイン試行制限とは **独立したキー** で数えるため、管理画面への大量
アクセスがログイン制限を消費することはない（その逆も同じ）。

### 実効確認（本番）

```bash
# 同一 IP から /ja/admin へ連続アクセスして 429 を確認する
for i in $(seq 1 70); do
  code=$(curl -s -o /dev/null -w "%{http_code}" http://<サーバー>/ja/admin)
  echo "$i:$code"
done | sort | uniq -c -f1 | tail

# 61 回目以降が 429（Retry-After 付き）になることを確認
curl -s -D - -o /dev/null http://<サーバー>/ja/admin | grep -E "HTTP/|Retry-After"

# rack-attack の判定は Rails ログに JSON で出る（rack_attack 通知）
docker compose -f compose.production.yaml logs --tail=100 web | grep -E "rack.attack|admin/ip"
```

期待結果: 60 回目までは `302`（未ログインのためログインへ）、61 回目以降は `429`。
IP を変えれば別カウントになる。

### 実効確認（開発環境）の重要な注意

**開発環境では `Rails.cache` が `ActiveSupport::Cache::NullStore` のため、rack-attack の
カウンタが増えず 429 は出ない。** これは rack-attack がスロットル用ストアに
`Rails.cache` を使い、`NullStore#increment` が常に `nil` を返す（コード上は 1 と
みなされる）ため。管理画面のレート制限を開発で試すには、キャッシュを有効化する。

```bash
# 開発環境でキャッシュを有効にする（memory_store に切り替わる）
touch tmp/caching-dev.txt
docker compose -f docker-compose.dev.yml restart web   # ローカル実行なら Rails を再起動

# 320 回叩いて 429 が出るか確認（caching 無効だと 302 が 320 回並ぶ）
for i in $(seq 1 320); do
  curl -s -o /dev/null -w "%{http_code}\n" http://localhost:3000/ja/admin
done | sort | uniq -c
```

なお **テスト環境（`RAILS_ENV=test`）では `Rack::Attack.enabled = false`** が既定
（`config/initializers/rack_attack.rb` の末尾）。テストで有効化する場合は
`spec/requests/admin_rate_limit_spec.rb` のように明示的に切り替える。

---

## 5. TLS 化（#121）と `FORCE_SSL`

### 現在の状態

- Caddy は `http://{$APP_DOMAIN:localhost}` で **HTTP 固定**（`Caddyfile`）。
- Rails 側も `always_use_ssl=false`・セッション Cookie の `secure=false`。

### `FORCE_SSL` の動作

`config/environments/production.rb` が次の判定で有効化する（未設定なら現状維持）。

- `FORCE_SSL` が `1` / `true` / `yes` / `on`（大文字小文字無視）
- または `APP_DOMAIN` が `https://` で始まる

有効時は次の 3 つが同時に切り替わる。

1. `config.force_ssl = true`（HTTP → HTTPS リダイレクト + HSTS + Cookie の `secure`）
2. セッション Cookie の `secure: true`（`config/initializers/session_store.rb`）
3. `/_health` はリダイレクト除外（Caddy・compose の healthcheck を壊さない）

### 入れるタイミング

**Caddyfile を HTTPS に切り替える（#121）のと同じタイミング**で入れる。

```caddyfile
# Caddyfile（#121）
#   http://{$APP_DOMAIN:localhost} {   ->   {$APP_DOMAIN:localhost} {
```

```dotenv
# .env（#121 と同じタイミング）
APP_DOMAIN=example.com
FORCE_SSL=1
# 既存の HSTS・メールリンク等の URL 生成も合わせる
   always_use_ssl=true
```

順序を間違えると、Rails が https へリダイレクトするのに Caddy が https を提供して
いない状態になり、管理画面を含む全画面が到達不能になる。

---

## 6. 管理者パスワードのローテーション（オーナー承認が必要）

実行は **オーナーが承認した上で VPS 上で** 行う。パスワードの値は表示・記録しない。

### 手順（推奨: 同梱スクリプト）

```bash
cd /opt/agent-bank
sudo bash script/rotate_admin_password.sh
# 対象ユーザーを変える場合: ADMIN_USERNAME=<username> sudo -E bash script/rotate_admin_password.sh
```

このスクリプトはランダムな 32 文字のパスワードを生成し、**一時ファイル経由**で
コンテナへ渡して `rails runner` で DB を更新する（コマンドライン引数・標準出力・
シェル履歴・シェル変数にパスワードを残さない）。`.env` の `ADMIN_PASSWORD` も同時に更新される。

### 手順（手動で `rails runner` を使う場合）

```bash
# 1) パスワードをファイルに作る（表示しない。umask で他ユーザーから見えないように）
(umask 077; openssl rand -base64 32 > /tmp/new_admin_pw.txt)

# 2) 更新用スクリプトを用意（値をコマンドラインに書かない）
cat > /tmp/rotate_admin_password.rb <<'RUBY'
pw = File.read("/tmp/new_admin_pw.txt").chomp
person = Person.find_by(username: ENV.fetch("ADMIN_USERNAME"))
abort("person not found") if person.nil?
person.password = pw
person.password_confirmation = pw
abort(person.errors.full_messages.join(", ")) unless person.save
puts "updated=#{person.username}"
RUBY

# 3) コンテナへ渡して実行（例: compose 構成）
docker compose -f compose.production.yaml cp /tmp/new_admin_pw.txt web:/tmp/new_admin_pw.txt
docker compose -f compose.production.yaml cp /tmp/rotate_admin_password.rb web:/tmp/rotate_admin_password.rb
docker compose -f compose.production.yaml exec -T -e ADMIN_USERNAME=<username> \
  web bundle exec rails runner /tmp/rotate_admin_password.rb

# 4) 後始末（一時ファイルを必ず消す）
docker compose -f compose.production.yaml exec -T -u root web \
  rm -f /tmp/new_admin_pw.txt /tmp/rotate_admin_password.rb
rm -f /tmp/new_admin_pw.txt /tmp/rotate_admin_password.rb
```

### 確認方法

```bash
# 新しいパスワードでログインできることを確認（302 = 成功、200 = 失敗画面）
curl -s -o /dev/null -w "%{http_code}\n" -X POST http://<サーバー>/ja/sessions \
  --data-urlencode "person[login]=<username>" \
  --data-urlencode "person[password]=<新しいパスワード>"

# 設定中の値の確認はサーバー上でのみ（Issue・チャットには書かない）
ssh ubuntu@<サーバー> 'grep "^ADMIN_PASSWORD=" /opt/agent-bank/.env'
```

> ログイン試行は `session/ip` で 10req/20s に制限されている。確認は 1〜2 回に留める。

---

## 7. セッション Cookie のシリアライザ（`:marshal` → `:json`、Issue #163）

### 変更内容

| 項目 | 値 |
|---|---|
| 変更日 | 2026-12-12 |
| 変更ファイル | `config/initializers/cookies_serializer.rb` |
| 変更 | `:marshal` → `:json`（Rails 8.1 の既定に合わせる） |
| 理由 | `Marshal` は任意クラスを復元するため、`secret_key_base` が漏れた場合の攻撃面が大きい（Issue の指摘どおり brakeman の `MarshalLoad` 警告の対象）。セッションに入れている値は文字列・整数・`nil` だけで JSON で表現できる。 |
| 適用方法 | イニシャライザなので web の再起動で反映（`docker compose -f compose.production.yaml up -d web`） |
| 検証 spec | `spec/requests/cookies_serializer_spec.rb` |

### 影響（切替時に起きること）

- 切替前に発行された `:marshal` 形式のセッション Cookie はデシリアライズに失敗して
  **無視される = セッションが捨てられる**。ログイン中の利用者は全員ログアウトし、
  再ログインが必要になる（利用者が少数のうちに切り替える判断をしている）。
- **500 にはならない。** `ActionDispatch` が復号・デシリアライズの失敗を握り潰して
  `nil` を返し、新しい（空の）セッションで処理を続けるため
  （Rails 8.1 の `SerializedCookieJars#parse` /
  `EncryptedKeyRotatingCookieJar#parse`）。重ねて `rescue_from` やミドルウェアを足しても
  同じ結果になるだけなので入れていない。この挙動は spec で固定している。
- セッションに載っていた一時データ（flash メッセージ、`return_to`、`invitation_code`）も消える。
- Remember Me（`:rememberable`）は有効だが、現在のログイン導線（`sessions#create`）は
  `remember_me` を渡していないため remember Cookie は発行されていない。切替による影響はない。
  将来 `remember_me` を使うときに型が崩れないことは spec で確認している。

### 確認方法

```bash
# 設定値（サーバー上）
ssh ubuntu@<サーバー> 'cd /opt/agent-bank && \
  docker compose -f compose.production.yaml exec -T web \
  bundle exec rails runner "puts Rails.application.config.action_dispatch.cookies_serializer"'
# => json

# 旧 Cookie を持ったブラウザで開いても 500 にならない（未ログインとして扱われ、
# ログイン画面またはトップへ 200/302 で返る）
curl -s -o /dev/null -w "%{http_code}\n" https://<サーバー>/ja

# ログインし直せること（302 = 成功、200 = 失敗画面）
curl -s -o /dev/null -w "%{http_code}\n" -X POST https://<サーバー>/ja/sessions \
  --data-urlencode "person[login]=<username>" \
  --data-urlencode "person[password]=<パスワード>"

# テスト（旧 Cookie の扱い・ログイン/ログアウトの回帰）
bundle exec rspec spec/requests/cookies_serializer_spec.rb
```

### ロールバック（`:marshal` に戻す）

1. `config/initializers/cookies_serializer.rb` を `:marshal` に戻して web を再起動する。
   - 切替後に発行された `:json` 形式のセッション Cookie は、Rails 8.1 の
     `ActiveSupport::Messages::SerializerWithFallback` により `:marshal` 設定でも読める
     （`MarshalWithFallback` は非 marshal 形式へフォールバックする）。つまり戻しても、
     その時点でログイン中の利用者はログアウトしない。この性質は
     `spec/requests/cookies_serializer_spec.rb`（ロールバック先の Cookie ジャー）で
     確認している。
   - ただし切替**前**の旧 Cookie はすでに捨てられているので戻らない。
2. **`secret_key_base` を変えた場合の影響は別問題。**
   `secret_key_base` をローテーションすると、シリアライザに関係なく既存の**すべての**
   暗号化・署名 Cookie（セッション、remember など）が復号できなくなり、全員ログアウトする。
   さらに、`secret_key_base` を元に戻しても、ローテーション中に発行された Cookie は無効のまま。
   シリアライザのロールバックだけであれば `secret_key_base` は触らない。漏洩対応で
   ローテーションする場合は「全員ログアウト」を同時に受け入れて別枠で計画する
   （`documents/ops/secret_handling.md`）。

### 残リスク

- `:json` は `Symbol` を文字列にし、`Time` などを文字列化する。今後セッション・Cookie に
  入れる値は JSON で表現できる型に限る（カスタムクラスや `HashWithIndifferentAccess` は不可）。
- 旧 DB セッション（`MigrateToCookieStore` の移行経路）から読むデータも JSON 化される。
  移行期間中に JSON 非対応の型が混ざっていた場合、そのユーザーのセッション保存時に
  500 になりうる（該当は移行前から残っているセッションのみ）。
- 復号できない Cookie で 500 にならないことは Rails の `rescue` に依存している。
  Rails 更新時は `spec/requests/cookies_serializer_spec.rb` を必ず実行する。

---

## 8. デバッグ用経路 `/test_design/:page` の廃止（Issue #162）

### 変更内容

| 項目 | 値 |
|---|---|
| 変更日 | 2026-12-12 |
| 変更ファイル | `config/routes.rb`（経路削除）、`app/controllers/email_design_controller.rb`（削除）、`app/views/email_design/email.html.haml`（削除） |
| 変更 | `get "/test_design/:page" => "email_design#show"` を削除した。経路ごと廃止し、管理画面配下への移設（許可リスト検証）は採らない |
| 理由 | `params[:page]` をテンプレート名に埋めて描画しており、brakeman の `Dynamic Render Path` の対象。認証なしで `app/views/email_design/` 配下のテンプレートを描画でき、本番を含む全環境で有効だった。参照元は自身の spec だけで、UI・ドキュメント・テスト送信導線からの利用が無く、残すと 404 を返す死んだ経路になる |
| 適用方法 | 経路の削除なので web の再起動で反映（`docker compose -f compose.production.yaml up -d web`） |
| 検証 spec | `spec/requests/legacy_surfaces_spec.rb`（`/test_design/...` が 404 になること） |

### 影響

- `/test_design/:page` は **404** になる（`ErrorsController#not_found`）。
- 削除した `app/views/email_design/email.html.haml` は `layouts/email-v2` の見た目を
  確認するための静的なモックで、実際のメールはここからは描画していなかった。
  メールの見た目確認は開発環境の `/mail_view`（`MailPreview`。
  `config/routes.rb` で `Rails.env.development?` のときだけ mount される）で
  実メーラーを描画して行う。

### 確認方法

```bash
# 経路が無いこと（404）
curl -s -o /dev/null -w "%{http_code}\n" https://<サーバー>/test_design/email
# => 404

# テスト（経路の不在：HTTP 404 とルーティング表の両方）
bundle exec rspec spec/requests/legacy_surfaces_spec.rb
```

### 残リスク

- メールの見た目を本番相当のデータで確認する手段は `/mail_view`（開発環境のみ）に
  限られる。本番環境でスタッフが確認したい要件が出た場合は、管理画面配下に
  許可リスト付きの経路を改めて設計する（今回の廃止で "とりあえず見られる" 状態は
  失う）。
- 404 ページの描画はアセットパイプラインに依存する。アセット未ビルドの環境では
  存在しない経路が 404 ではなく 500 になる（本変更とは無関係の既存挙動。
  `node_modules` と `app/assets/webpack` が揃っていれば 404）。

---

## 9. 関連ドキュメント

- Issue #120: 公開前のセキュリティ強化（本ガイドの元 Issue）
- Issue #121: ドメイン確定・TLS 化（`FORCE_SSL` と Caddyfile の切替）
- `documents/plans/20261028-vps-phase4.md`: Caddy を含む VPS 構成と起動手順
- `Caddyfile`: リバースプロキシ設定（HTTP 固定の理由と切替方法）
- `documents/ops/secret_handling.md`: 秘密の置き場所、`bash -x` 禁止規則、漏洩時のローテーション
- `documents/plans/dev/20261103_issue120_security_hardening.md`: 本実装の計画（BDD）と追補
- 検証 spec: `spec/requests/admin_access_control_spec.rb`（IP 制限）、
  `spec/requests/admin_basic_auth_spec.rb`（Basic 認証）、
  `spec/models/person_lockable_spec.rb` / `spec/requests/login_lockout_spec.rb`（ロックアウト）、
  `spec/requests/admin_rate_limit_spec.rb`（レート制限）
- 検証 spec（Issue #163）: `spec/requests/cookies_serializer_spec.rb`
  （`:json` のラウンドトリップ、ログイン・ログアウト導線、旧 `:marshal` Cookie で 500 にならないこと、
  ロールバック先の互換性、Remember Me の Cookie 値の `:json` 往復）
- 検証 spec（Issue #162）: `spec/requests/legacy_surfaces_spec.rb`
  （`/test_design/:page` が 404 になること、`page` パラメータで任意テンプレートを
  描画できないこと）
