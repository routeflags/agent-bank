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
| 不正ログイン対策（登録・再設定・2FA のレート制限、新しい端末の通知、属性変更の再認証） | `config/initializers/rack_attack.rb`、`SignInAlert`、`PeopleController#update` | （コード側で固定。Issue #152。詳細は「9.」） |
| 管理者の二段階認証の必須化 | `Admin2::AdminBaseController` の `enforce_admin_two_factor`、`AdminTwoFactorPolicy` | `ADMIN_TWO_FACTOR_ENFORCEMENT`（未設定なら有効。Issue #190。詳細は「10.」） |
| 画像アップロードの許可形式と `/system/` の配信制限 | `ImageAttachmentValidation` / `PublicUploadGuard` | （コード側で固定: 画像のみ・上限は 5〜10MB。Issue #158） |

> 画像アップロードの保存先・公開範囲・許可形式は
> `documents/guides/upload_security.md`（Issue #158）にまとめている。

> 脆弱性診断・依存の既知脆弱性・セキュアコーディングレビューの実施記録は
> 「9. 脆弱性管理とセキュアコーディングの棚卸し」（Issue #157）にある。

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

**管理者への必須化とリカバリコードの再発行は Issue #190 で実装した**
（本ドキュメントの「10. 管理者の二段階認証必須化」）。通常ユーザーは任意設定の
まま。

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

> 2026-12-12 の実測では **本番は HTTPS で稼働済み**（HTTP → 308 で HTTPS へ、
> HSTS と `secure` Cookie あり）。切替は Issue #181 で Caddyfile を HTTPS に
> した時点で完了しており、下の「HTTP 固定」は切替前の記述。現在の応答ヘッダは
> 「9.1 本番で確認した事実」に記載している。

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

## 9. 脆弱性管理とセキュアコーディングの棚卸し（Issue #157）

附属文書20 別紙a「1. 脆弱性対策」No.8–11（診断の定期実施、更新、独自部分のレビュー）
に対し、公開後の実装が**実際に効いているか**を確認した記録。

- 実施日: 2026-12-12
- 対象: `main`（`456e2571b`）+ 本 Issue の変更
- 方法: 自社実施（無料ツールによる静的解析 + コードレビュー）。本番は**読み取り
  のみ**（GET とヘッダ確認）で、設定変更・デプロイはしていない

### 9.1 対策の実施状況（実測）

| 対策 | 実装 | 本番・CI で効いているか |
|---|---|---|
| セッション Cookie の `:json`（#163） | `config/initializers/cookies_serializer.rb` | 本番の `Set-Cookie` は `secure; HttpOnly; SameSite=Lax`。シリアライザは `spec/requests/cookies_serializer_spec.rb` で固定 |
| `/test_design/:page` の廃止（#162） | `config/routes.rb` | `GET /test_design/email` → **404**（実測） |
| 管理画面の Basic 認証（#120） | `Admin2::AdminBaseController` | `GET /ja/admin` → **401 + `WWW-Authenticate: Basic realm="Lamprey Admin"`**（実測） |
| 管理画面の IP 制限（#120） | 同上（`ADMIN_ALLOWED_IPS`） | **未確認**。未設定なら無効で、本番は Basic 認証が先に 401 を返すため、IP 制限が有効かは `.env` 次第（サーバー側の設定を見ないと判定できない） |
| ログインのロックアウト（#120） | `Person` の Devise `:lockable` | コード + `spec/requests/login_lockout_spec.rb`（10 回失敗 / 30 分） |
| レート制限（rack-attack） | `config/initializers/rack_attack.rb`（`req/ip` 300/5min、`admin/ip` 60/5min、`session/ip`、`api/run`） | コードのみ。本番で 429 を出す試験は負荷をかけるため**未実施** |
| アップロード制限と `/system` ガード（#158） | `ImageAttachmentValidation` / `RackMiddleware::PublicUploadGuard` | `GET /system/does-not-exist.txt` → **404**（実測） |
| 入力値の上限（#161 / #167 / #187） | `app/utils/param_utils.rb` | コード + spec（`per_page` 1–200、`page` 1–1000） |
| Markdown リンクのスキーム制限（#161） | `MarkdownHelper` / `CustomLandingPage::MarkdownHelper` | コード（`filter_html` + `safe_links_only`） |
| Ruby 3.4.13（#164） | `.ruby-version` / `.circleci/config.yml` | 両方 3.4.13 で一致 |
| fail2ban（#182）・ログ保持 6 か月（#184） | `ansible/roles/security` | IaC に存在（本番適用は #181 の収束）。本 Issue の検証対象外 |
| Brakeman / bundler-audit / Dependabot の CI ゲート（#160） | `.circleci/config.yml` の `security` ジョブ（`bundler-audit check` / `brakeman`）と `.bundler-audit.yml` / `config/brakeman.ignore` / `.github/dependabot.yml`（週次） | 本番イメージで `bundler-audit check` → **0 件**、`brakeman -q -z` → **0 warnings**（23 件は理由付き ignore。うち実リスク由来の 15 件は #192 でコード修正して削除）。CircleCI の `security` ジョブは未実行（次回 CI で確認） |
| CSP の配布（Report-Only、#191）と `X-Powered-By` の削除 | `config/initializers/content_security_policy.rb` / `config/routes.rb`（`/csp-report`）/ `Caddyfile` | 本番ヘッダに `content-security-policy-report-only` あり、`x-powered-by` なし（実測）。14 時間の違反レポートは **0 件**。強制は nonce 化待ち（9.8） |

#### 本番の応答ヘッダ（`curl -sD -` の実測）

| ヘッダ | 値 | 評価 |
|---|---|---|
| `strict-transport-security` | `max-age=31536000` | OK（`FORCE_SSL` 有効） |
| `set-cookie`（`_st_session`） | `secure; HttpOnly; SameSite=Lax` | OK |
| `x-frame-options` | `SAMEORIGIN` | OK |
| `x-content-type-options` | `nosniff` | OK |
| `referrer-policy` | `strict-origin-when-cross-origin` | OK |
| `x-permitted-cross-domain-policies` | `none` | OK |
| `content-security-policy-report-only` | `default-src 'self'; base-uri 'self'; object-src 'none'; frame-ancestors 'self'; form-action 'self'; script-src 'self' 'unsafe-inline' 'nonce-…'; style-src 'self' 'unsafe-inline'; img-src 'self' data: https:; font-src 'self' data:; connect-src 'self' wss:; report-uri /csp-report` | OK（Report-Only。#191 / #202、9.8）。`unsafe-eval` は #202 の最終段階で外した（**本番反映後に `curl -sI` で再確認する**） |
| `content-security-policy` | **無し** | Report-Only のため意図的に出さない（9.8） |
| `x-powered-by` | **無し** | OK（Caddyfile の `-X-Powered-By` で削除。#191） |
| `permissions-policy` / `cross-origin-opener-policy` / `cross-origin-resource-policy` | `camera=() microphone=() usb=() …`・`geolocation=(self)`・`payment=(self "https://js.stripe.com")` / `same-origin-allow-popups` / `same-origin` | Caddyfile に追加（#205）。値の選び方は Caddyfile のコメント参照。**本番は未反映**なので、デプロイ後に `curl -sI` で確認する |

### 9.2 静的解析の実施記録

CI に入れる前段階として、手元の一時 `GEM_HOME` で実行した（リポジトリの `Gemfile`
は変えていない。→ 9.6）。

#### Brakeman 8.1.1（Rails 静的解析）

```bash
GEM_HOME=/tmp/brakeman-gems gem install brakeman
GEM_HOME=/tmp/brakeman-gems GEM_PATH=/tmp/brakeman-gems \
  ruby -S /tmp/brakeman-gems/bin/brakeman --quiet .
```

結果: 121 controllers / 112 models / 695 templates、**38 warnings（Critical 0）**。
本 Issue の修正で 32 に減少（差分のうち 3 件は行番号移動で、実際に消えたのは 6 件）。残りは #166 で 1 件ずつ判定し、`config/brakeman.ignore` に理由と改修先（`FIX-*`）を付けて ignore したため、現在の `brakeman -q -z` は **0 warnings**（本番イメージで実測）。

残った警告の判定:

| 警告 | 位置 | 判定 |
|---|---|---|
| SQL Injection (High) | `app/models/person.rb:185` | 誤検知。`Person.search_by_pattern_sql` は `:pattern` プレースホルダを含む静的文字列で、値はバインド。ただし文字列組み立てである点は残る（#166） |
| SQL Injection (Medium) ×3 | `app/models/transaction.rb:137/145/152` | 誤検知。内部サブクエリの `to_sql` と `search_by_pattern_sql` のみ |
| SQL Injection (Medium) | `app/models/listing.rb:164` | 誤検知。定数 `HOMEPAGE_INDEX` のみ。引数は任意文字列を受け取れる（#166） |
| SQL Injection (Weak) | `app/controllers/admin2/listings/categories_controller.rb:92` | 誤検知。`params[:order].map(&:to_i)` の整数を `CASE` 文に埋めるだけ |
| Remote Code Execution (High) ×3 | `listing_fields_controller.rb:17/109`、`admin/person_custom_fields_service.rb:86` | 誤検知。`CustomField::VALID_TYPES` の allowlist 通過後のみ `constantize`（controller は `before_action :field_type_is_valid`） |
| Cross-Site Scripting (Weak) ×18 | 管理画面ビュー・メール・`raw(react_component)` 等 | 出力が管理者入力・`page_entries_info` 等の内部生成・ReactOnRails が属性エスケープする props のいずれか。個別に確認 |
| Command Injection (Medium) | `app/models/listing_image.rb:247` | `Dir.mktmpdir` と `Rails.root` のみで利用者入力なし |
| Redirect (Weak) | `app/controllers/communities_controller.rb:64` | `Community.first.full_url`（`DOMAIN_REGEX` 検証済みのドメイン）。リクエスト由来でない |
| Format Validation (High) | `app/models/domain_setup.rb:41` | ドメイン検証の正規表現。入力は管理者のみ・長さ 253 まで。見直し候補として #166 に含める |
| Dangerous Eval (Weak) ×2 | `features/step_definitions/admin_transaction_steps.rb` | Cucumber のステップ定義。本番コードではない |

#### bundler-audit 0.9.3（Ruby の既知脆弱性）

```bash
GEM_HOME=/tmp/brakeman-gems gem install bundler-audit
bundle-audit check --database /tmp/advisory-db --update
```

`Gemfile.lock` の突合結果（ruby-advisory-db、2026-12-12 時点）: **179 件 / 32 gem**
（Critical 5、High 26、Medium 47、Low 21、Unknown 80）。この表は #166 着手前の実測値。#166 で puma / oj / jwt / omniauth / css_parser を更新して 27 件が解消し、残りは `.bundler-audit.yml` に見送り理由を付けて記録したため、現在の `bundler-audit check` は **0 件**。

| gem | 版 | Critical | High | Medium | Low | Unknown | 合計 |
|---|---|---:|---:|---:|---:|---:|---:|
| image_processing | 1.14.0 | 2 | 0 | 0 | 0 | 0 | 2 |
| websocket-driver | 0.8.0 | 1 | 5 | 0 | 0 | 3 | 9 |
| activestorage | 8.1.2 | 1 | 1 | 5 | 1 | 5 | 13 |
| passenger | 6.0.27 | 1 | 1 | 0 | 0 | 0 | 2 |
| nokogiri | 1.19.2 | 0 | 3 | 3 | 6 | 30 | 42 |
| actionpack | 8.1.2 | 0 | 2 | 4 | 1 | 1 | 8 |
| puma | 5.6.9 | 0 | 2 | 0 | 0 | 8 | 10 |
| rack | 2.2.23 | 0 | 1 | 4 | 2 | 0 | 7 |
| その他 24 gem | — | 0 | 11 | 31 | 11 | 33 | 78 |

主な更新先: Rails `8.1.4.1` 以上、`rack` `2.2.26` 以上、`nokogiri` `1.19.5` 以上、
`websocket-driver` `0.9.2` 以上、`passenger` `6.2.2` 以上、`image_processing` `2.0.3`
以上。`puma`（test グループ）・`sinatra`（fake_stripe）・`rubyzip`（selenium）は
本番で使わないが、判定は #166 で行う。

#### npm audit（フロントエンド）

```bash
npm audit --package-lock-only          # ルート
cd client && npm audit --package-lock-only
```

| 対象 | Critical | High | Moderate | Low | 合計 |
|---|---:|---:|---:|---:|---:|
| `client/` | 12 | 47 | 63 | 15 | 137 |
| ルート `package.json` | 0 | 0 | 1 | 0 | 1 |

`client/` は React 16 / webpack 系が古いため（#165）。

### 9.3 危険パターンの棚卸しと判定

`git grep` で洗い出した結果（`app/` とリポジトリ直下の設定）。

| パターン | 検出 | 判定 |
|---|---|---|
| `html_safe` | 381（ビュー 331） | 大半は `t(...)` / `link_to(...)` の合成で安全。**利用者入力が素で入っていた 3 箇所を修正**（9.4） |
| `raw(` | 32 | `react_component` の出力と `escape_javascript`。props は ReactOnRails が属性エスケープする |
| `Arel.sql` | 6 | 並び順と `field(...)`。呼び出し側 whitelist に加え、今回 scope 内でも確定させた（9.4） |
| `where("... #{...}")` など | 15（コメント込み） | 外部入力の埋め込みは 0。内部サブクエリの `to_sql` と整数 id のみ。文字列連結だった 2 箇所はバインドに変更（9.4） |
| `constantize` | 5 | `params[:field_type]` の 3 箇所は `CustomField::VALID_TYPES` の allowlist 通過後のみ。残りは DB のクラス名 |
| `skip_before_action :verify_authenticity_token` | 13 | 決済 Webhook（Stripe は署名検証あり）・IPN・API（Bearer）・jQuery 由来の POST。個別に確認 |
| `permit!` | 4 | いずれも `slice` で固定キーに絞った後の `permit!`。mass assignment の穴ではない |
| `YAML.load` | 10 | `YAML.load_file` はリポジトリ内の設定ファイル。`process_token` の 2 箇所は自分で `YAML.dump` した値の往復 |
| `URI.open` / `Kernel#open` | 1 → 0 | `Person#picture_from_url` を検証付きの `RemoteImageFetcher` に変更（9.4） |
| `send(params[...])` / `eval` / `Marshal.load` | 0 | — |
| コマンド実行（バッククォート） | 1 | `listing_image.rb` の画像合成。`Dir.mktmpdir` と `Rails.root` のみ |

### 9.4 本 Issue で修正したもの

| ファイル | 変更 | 検証 |
|---|---|---|
| `app/services/remote_image_fetcher.rb`（新規）、`app/models/person.rb` | OmniAuth が返す画像 URL を `URI.open` に直渡ししていたのを、http(s) のみ・解決先が公開アドレスのみ・資格情報付き URL は拒否・10MB 上限・タイムアウト付きに変更（SSRF と `file://` の遮断） | `spec/services/remote_image_fetcher_spec.rb` |
| `app/models/transaction.rb`（`with_payment_conversation_latest`） | `Arel.sql` に入る並び順を scope 内で `DESC` / `ASC` に確定（未知の値は `ASC`） | `spec/models/transaction_spec.rb` |
| `app/models/transaction.rb`、`app/services/transaction_service/store/transaction.rb` | `where("person_id = '#{...}'")` をバインド（`where(person_id:)` / `where.not(person_id:)`）に変更 | brakeman の警告が消えることを確認（挙動は同じ） |
| `app/views/community_memberships/_confirmation_form.haml` | 確認待ちメールアドレスを翻訳に埋め込む前にエスケープ（`content_tag` / `h`） | `spec/views/community_memberships/confirmation_form_spec.rb`（修正前のコードでは失敗することを確認済み） |
| `app/views/community_mailer/_community_update_listing-v2.html.haml` | 出品者名（利用者入力）を `h()` でエスケープ | brakeman の警告が消えることを確認（メール本文の spec は無い） |
| `app/helpers/application_helper.rb`（`facebook_like`） | `request.original_url` を属性に埋める前にエスケープ（未使用のヘルパーだが sink を残さない） | — |

### 9.5 残るリスクと追跡先

| リスク | 影響 | 追跡先 |
|---|---|---|
| Rails / Rack / nokogiri 等の既知脆弱性 | 中〜高（`image_processing`・`websocket-driver`・`activestorage`・`passenger` に Critical） | #166 で 5 gem を更新し、残りは `.bundler-audit.yml` に見送り理由付きで記録（`bundler-audit` は 0 件）。Rails 8.1.4.1 以上への追随と Critical 4 gem は `FIX-*` として起票する |
| `client/` の依存 | 中 | #165 で React 18 / webpack 5.113 へ更新し、`npm audit` の high / critical は 0 件 |
| CSP は Report-Only（強制していない） | 中（XSS の影響範囲を広げる） | #191 で Report-Only を導入、#202 で nonce 化と `unsafe-eval` の削除まで完了（9.8）。強制化はランディングページのインライン script の外部ファイル化が前提 |
| `X-Powered-By: Phusion Passenger` | 低（構成の開示） | #191 で Caddy が削除（本番ヘッダで確認済み、9.8） |
| `person.rb:185` などの文字列 SQL 組み立て | 低（現状は安全だが壊れやすい） | #166 |
| 管理画面 CMS コンテンツの `html_safe`（`custom_head_script` 等） | 低（管理者が HTML を書ける仕様） | 現状維持。管理者アカウントの運用で抑える |
| 外部委託のペネトレーションテストは未実施 | — | 要件は「脆弱性診断**または**ペネトレーションテスト」。自社の静的解析 + ZAP baseline で当面運用（9.7） |

### 9.6 CI ゲート（#160）と依存の更新（#166）

本 Issue の着手時点では、CI ゲートはリポジトリに**存在しなかった**。

| 確認したもの（着手時点） | 結果 |
|---|---|
| `.circleci/config.yml` のジョブ | `test` / `lint` のみ（security ジョブ無し） |
| `Gemfile` / `Gemfile.lock` | `brakeman`・`bundler-audit` は入っていない |
| `.github/dependabot.yml` | 無い（`.github/` はワークフローと skills のみ） |
| `.bundler-audit.yml` / `config/brakeman.ignore` | 無い |

そのため本 Issue では手元の一時 `GEM_HOME` で解析だけを実行し（9.2）、CI ゲートの実装は #160 に分離した。**#160 は実装・本番反映済み**で、以降の状態は次のとおり。

| 仕組み | 置き場所 | 現在の状態（本番イメージで実測） |
|---|---|---|
| brakeman 8.1 | `Gemfile`（`development`・`test` グループ） | `brakeman -q -z --no-pager` → **0 warnings**（38 件は `config/brakeman.ignore` に理由付き） |
| bundler-audit 0.9 | 同上 | `bundler-audit check` → **No vulnerabilities found**（見送りは `.bundler-audit.yml` に 26 gem / 125 件を理由付きで記録） |
| CI ジョブ | `.circleci/config.yml` の `security`（`test` / `lint` と並列） | 未実行（次回 push 時の CI で確認） |
| 依存の自動更新 | `.github/dependabot.yml`（bundler / npm × 2 / GitHub Actions、週次・月曜 09:00 JST） | 設定のみ |

棚卸しの全 125 件・38 warnings の仕分け・運用は `documents/guides/dependency_security_audit.md` が正本。コード修正で消せる 14 件は `FIX-*` として個別に起票する。

### 9.7 診断の実施方針と次回予定

- **頻度**: 四半期に 1 回（次回 2027-03 末日まで）。大きな依存更新の後にも 1 回。
- **対象**: このリポジトリの Rails アプリ（`app/`・`lib/`・`config/`）と
  `Gemfile.lock` / `client/package-lock.json`、および公開中の本番 URL。
- **実施者**: 自社（エージェントによる実行 + 人間の確認）。結果はこの節に追記する。
- **手順**:
  1. Brakeman（Rails）：前回との差分を確認し、新しい High / Medium は必ず判定する。
  2. bundler-audit（Ruby）／npm audit（`client/` とルート）。
  3. OWASP ZAP baseline scan（受動検査のみ）。本番に対し、アクセスの少ない時間帯に実行する。

     ```bash
     docker run --rm -t ghcr.io/zaproxy/zaproxy:stable zap-baseline.py \
       -t https://rakuichi-rakumon.jp/ -r zap-report.html
     ```

     baseline は攻撃的な検査（能動スキャン）をしない。ログイン後画面は対象外
     （必要なら ZAP の認証設定を別途用意する）。
  4. 指摘事項は GitHub Issue に起票し、この節の表に「起票先」「対応状況」を追記する。
- **未実施**: 外部委託のペネトレーションテスト、ログイン後の認可テスト（IDOR の
  全面確認）。必要になった時点で対象と期間を決めて発注する。

### 9.8 CSP を Report-Only で回した実測（Issue #191）

- 実施日: 2026-12-13
- 対象: 本番 `rakuichi-rakumon.jp`（`153.126.189.79` の `/opt/agent-bank`）と
  その配信バンドル
- 方法: 本番は**読み取りのみ**（Caddy と Rails のログ、`curl` の GET とヘッダ確認、
  配信 JS の取得）。本番の設定変更・デプロイはしていない

#### 違反の実測（ディレクティブ別）

| ディレクティブ | 違反件数 | 何がブロックされたか |
|---|---|---|
| `script-src` | 0 | — |
| `style-src` | 0 | — |
| `img-src` | 0 | — |
| `connect-src` / その他 | 0 | — |

観測ウィンドウは Caddy のアクセスログ 14 時間（2026-12-12T18:09Z–2026-12-13T07:52Z、
約 550 リクエスト、うちブラウザ UA 264 件）、Rails 側は同じ期間の `[csp]` 行で、
**合計 0 件**。`/csp-report` 宛の POST も、下の疎通確認を除いて 0 件だった。

0 件は「違反が無い」ではなく、**必要なものをすべて許可している**ため。実際に
例外として `unsafe-inline` / `unsafe-eval` が効いているので、この数字だけでは
緩和を外せるかは決まらない。そこで受け口が生きているかを確かめ（下）、締め直しは
**ログではなくコードとバンドルの棚卸し**を根拠に決めた。

受け口の疎通（本番、読み取りの範囲で 1 件だけダミー送信）:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://rakuichi-rakumon.jp/csp-report \
  -H 'Content-Type: application/csp-report' \
  --data '{"csp-report":{"violated-directive":"pipeline-check","blocked-uri":"delta-csp-pipeline-check"}}'
# => 204
# web のログ: [csp] {"csp-report":{"violated-directive":"pipeline-check",...}}
```

レポート経路（ブラウザ → Caddy → Rails の proc → ログ）は生きている。

#### 緩和ごとの棚卸し（外すと壊れるか）

`curl` で取得した 4 ページ（`/ja/`、`/ja/browse`、`/ja/listings/27`、`/ja/login`）の
HTML と、そこで読み込まれる配信バンドル 9 本を対象にした。

| 緩和 | 実測した事実 | 判定 |
|---|---|---|
| `script-src 'unsafe-eval'` | 配信 JS の `Function("return this")()` が計 10 箇所以上（lodash / core-js / html5shiv / closure の `eval`、webpack の jsonp 用 `Function`）。いずれも読み込み時に走る | **外せない**。外すと EvalError で初期化が止まる |
| `script-src 'unsafe-inline'` | 実行される inline `<script>` は 1 ページ 11–14 個。全部 Haml の `:javascript` フィルタ（生の `<script>`）由来で、`javascript_tag` は 0 箇所。加えて `onclick=` / `onchange=` 等の属性ハンドラが `app/views` に 14 箇所（計測 4 ページで 7 個が描画される） | **外せない**（nonce 化の前提が未整備、下記） |
| `style-src 'unsafe-inline'` | テンプレートの `style="..."` が `app/views` に 73 箇所（ランディングページの背景画像・アバター等）。計測 4 ページの HTML には `style=` は 0 個だったが、他の画面で使う | **外せない**（nonce では属性を許可できない） |
| `img-src https:` | 計測 4 ページの `<img>` はすべて自ホスト（`/assets/`・`/system/images/`）。外部画像は見つからない | **絞れるが今回は絞らない**。ランディングページの画像 URL は管理画面の入力（外部 URL 可）由来 |
| `connect-src wss:` | Action Cable の接続先は自ホストだが、`'self'` が WebSocket のスキームまで一致する保証がブラウザ依存 | **残す** |

#### ポリシーの変更（この Issue の残り）

| ディレクティブ | 変更前 | 変更後 | 理由 |
|---|---|---|---|
| `form-action` | （無し） | `'self'` | 外部フォームへの POST を止める。テンプレートに外部 `action` は 0 箇所。Report-Only なので見落としても壊れない |
| `script-src` / `style-src` / `img-src` / `connect-src` | 緩和 3 種 | 同じ | 上表のとおり外すと壊れる |
| Report-Only | `true` | `true` | 強制へは**切り替えない**（下） |

違反ログの形も、集計できるように `[csp] violated_directive=… blocked_uri=…
document_uri=…` の 1 行に変えた。値の改行・制御文字は空白に潰すので、改行を
混ぜたログ行の偽造はできない。本文は 16 KiB で読み切る（それを超える分は
捨てる）。

#### 強制に切り替えない理由

1. `unsafe-inline` が残る限り、強制しても**注入されたインライン script は実行でき**、
   `img-src https:` 経由の持ち出しも止まらない。強制で増える保護は「外部オリジン
   の script を読み込ませない」程度。
2. 実測できたのは未ログインの 4 ページだけ。管理画面（`/ja/admin` は Basic 認証
   で 401）、デザイン編集、決済の途中、チャットは**未計測**で、壊れるかどうか
   分からない。
3. 0 件という数字は「このポリシーで違反が無い」ことしか示さない。緩和を外した
   状態の違反は測っていない（本番のポリシーを変えずに測る方法が無い）。

#### nonce 化の設計案（未実装）

強制へ進む前提として、次の 3 つを 1 つの Issue にまとめる。

1. `config.content_security_policy_nonce_generator` と
   `content_security_policy_nonce_directives = %w[script-src]` を入れ、
   `script-src` から `unsafe-inline` を外す。
2. 実行される inline script を nonce 付きに置き換える。対象は Haml の
   `:javascript`（`app/views/**/*.haml`）で、`javascript_tag` ではないため
   `content_security_policy_nonce_auto` では拾えない。
3. `onclick=` などの属性ハンドラ 14 箇所を data 属性 + イベント委譲へ置き換える
   （`script-src-attr` を絞るため）。

そのうえで、切り替えは 2 段階にする（まず `unsafe-inline` を外した Report-Only で
1 週間観測し、違反 0 を確認してから `config.content_security_policy_report_only =
false`）。

#### nonce の土台（Issue #202、第 1 段階）

- 実施日: 2026-12-13
- 範囲: `config/initializers/content_security_policy.rb` に nonce の発行だけを入れ、
  計測済みの 4 ページ（`/ja/`、`/ja/browse`、`/ja/listings/:id`、`/ja/login`）で
  描画されるインライン script を `javascript_tag(nonce: true)` に置き換えた。
  **ポリシーは Report-Only のまま**で、`unsafe-inline` / `unsafe-eval` は外して
  いない。強制への切り替え（`content_security_policy_report_only = false`）は
  次段階。
- 棚卸しの道具: `ruby script/csp_inventory.rb`（`app/views` を走査して
  `:javascript` / 属性ハンドラ / style 属性 / 生の `<script>` を Markdown で出す。
  Rails を起動しない）。描画結果は
  `ruby script/csp_inventory.rb --html saved/*.html` で「nonce あり / なし」を
  ページごとに数えられる。

棚卸しの実測（`app/views` 907 ファイル）:

| 対象 | 着手時 | 変換後 | この Issue での扱い |
|---|---:|---:|---|
| Haml の `:javascript` | 99 箇所 / 79 ファイル | 83 箇所 / 70 ファイル | 16 箇所 / 9 ファイルを変換。残りは次段階 |
| ビュー直書きの `<script>` | 13 箇所 / 9 ファイル | 11 箇所 / 7 ファイル | 計測 4 ページで出る解析タグ 2 ファイルを変換 |
| 属性ハンドラ（`onclick=` 等） | 15 箇所 / 9 ファイル | 15 箇所 / 9 ファイル | 未着手（次段階でイベント委譲へ） |
| style 属性 | 96 箇所（`style="` 73 / Haml の `style:` 23） | 同左 | 未着手（次段階でクラス化） |

#191 の「属性ハンドラ 14 箇所」は、`app/views/landing_page/landing_page.erb:87` の
`onload=` を数え漏れていた。機械的に数え直すと 15 箇所。

nonce の実測（`spec/requests/csp_nonce_spec.rb`）:

| ページ | 実行される inline `<script>` | nonce あり | nonce なし |
|---|---:|---:|---:|
| `/ja/` | 15 | 15 | 0 |
| `/ja/browse` | 15 | 15 | 0 |
| `/ja/listings/:id` | 16 | 16 | 0 |
| `/ja/login` | 13 | 13 | 0 |

レスポンスヘッダは
`script-src 'self' 'unsafe-inline' 'unsafe-eval' 'nonce-…'`（Report-Only）。nonce は
リクエストごとに変わり、同じレスポンス内のタグはすべて同じ値を使う。

#### nonce を入れると `unsafe-inline` は効かなくなる（次の観測で注意すること）

CSP3 の仕様では、ディレクティブに nonce（またはハッシュ）が 1 つでも入ると、その
ディレクティブの `'unsafe-inline'` は**ブラウザに無視される**。したがってこの
デプロイ後は、ポリシーを変えていなくても

- nonce の付いていないインライン script（未変換の `:javascript` が残る画面）
- `onclick=` などの属性ハンドラ（nonce では許可できない）

が `[csp]` の違反行として記録されるようになる。画面は壊れない（Report-Only）が、
違反件数は「残りの作業量」として増える。0 件という数字を「安全」と読まないこと。

切り戻し（この nonce の追加だけを戻す 1 行）: `config/initializers/content_security_policy.rb`
の `config.content_security_policy_nonce_directives = %w[script-src]` を
コメントアウトする。ヘッダから `'nonce-…'` が消え、ブラウザは再び
`'unsafe-inline'` を尊重するが、`javascript_tag(nonce: true)` 側は nonce が
返らなくなるだけで壊れない。

#### nonce 化の第 2 段階（Issue #202、実装済み）

- 実施日: 2026-12-13
- 範囲: `app/views` の残りの Haml `:javascript`・ビュー直書きの `<script>`・
  属性ハンドラを、ページ群ごとに `javascript_tag(nonce: true)` + `:plain` /
  data 属性 + 委譲リスナへ置換した。**ポリシーは Report-Only のまま**で、
  `unsafe-inline` / `unsafe-eval` / `style-src 'unsafe-inline'` は外していない。

棚卸し（`ruby script/csp_inventory.rb`、着手時 `b1e1bec3` と完了時の両方に
同じ版のスクリプトを当てて測り直した）:

| 対象 | 着手時 | 完了時 | 差 |
|---|---:|---:|---:|
| Haml の `:javascript` | 83 箇所 / 70 ファイル | 7 箇所 / 7 ファイル | −76 |
| 属性ハンドラ（`onclick=` 等） | 15 箇所 / 9 ファイル | 3 箇所 / 3 ファイル | −12 |
| ビュー直書きの `<script>` | 11 箇所 / 7 ファイル | 8 箇所 / 5 ファイル | −3 |
| style 属性 | 96 箇所（`style="` 73 / `style:` 23） | 96 箇所 | 0（次段階） |

ページ群ごとのコミット:

| 範囲 | 内容 |
|---|---|
| 共通レイアウト・解析タグ | `layouts/admin`・`layouts/design`・`layouts/react_page`（3）・`layouts/_intercom`（2）・`layouts/_markdown_help`・`analytics/_kissmetrics`・`analytics/_intercom.erb`・`layouts/_facebook_sdk`・`analytics/_customer_analytics_ga` |
| 管理画面（admin2） | 33 箇所 / 37 ファイル。`onclick="Intercom('startTour', …)"` 3 箇所は `data-intercom-tour` + 管理画面レイアウトの委譲リスナ 1 箇所へ |
| 旧デザイン編集（`/design`） | `design/design.haml` 6 箇所（`%pre` 内のサンプルコードも新しい書き方に揃えた） |
| トップ・一覧と出品 | `homepage/_map`・`listings/*`（8）・`ApplicationHelper#js_t`。スライダー矢印・タブ・チャットボタン・住所入力の属性ハンドラ 12 箇所を data 属性 + 委譲リスナへ |
| 取引・決済 | `accept_preauthorized_conversations/accept`（2）・`listing_conversations/*`（5）・`payment_settings/*`（2）・`paypal_service/success` |
| アカウント | `people/show`・`settings/mcp`・`invitations/new`・`testimonials/new` |

描画の確認は `spec/requests/csp_nonce_pages_spec.rb`（39 例）で行う。ページを
実際に開き、実行されるインライン `<script>` がすべてヘッダの nonce と一致する
ことと、`onclick=` / `onkeyup=` が消えたことを見る。属性ハンドラの置換は
jsdom で「ツアーのリンクを押すと `Intercom('startTour', 215432)` が 1 回だけ
呼ばれ、`preventDefault` される。関係ない要素のクリックでは呼ばれない」ことまで
確認した（スクリプトはリポジトリに置いていない）。

##### ランディングページは nonce を焼き込まない

ランディングページ（`LandingPageController`）の HTML は `CLP::Caching` で
キャッシュされ、次のリクエストに使い回される。リクエストごとに変わる nonce を
焼き込むと、キャッシュから返した HTML の nonce とそのレスポンスのヘッダの
nonce が食い違い、強制化後はそのページのインライン script がブロックされる。
そこでこのコントローラのレスポンスだけ nonce を出さない
（`request.content_security_policy_nonce_directives = []`）。nonce が無ければ
ブラウザは `script-src` の `unsafe-inline` を尊重するので、Report-Only でも
強制化後でも、この画面の既存の script はそのまま動く。

この画面のインライン script（`landing_page.erb` 4 箇所・`_hero.erb`・
`_topbar.erb`）と `onload=` はそのまま残している。**強制化の前に、この画面の
script をバンドルへ出す（または別ファイル化する）必要がある**。

第 1 段階で `analytics/_google_analytics_script.haml` を
`javascript_tag(nonce: true)` にした結果、この画面は
`ActionController::Metal` 配下で `content_security_policy_nonce` を解決できず
**500 になっていた**（`spec/requests/landing_pages_spec.rb` が 23 例中 13 例
失敗）。この段階で、部分テンプレートに `nonce` ローカルを足し、ランディング
ページからは `nonce: false` を渡す形にして直した。

##### 変換しなかったもの（理由付き）

| 対象 | 箇所 | 理由 |
|---|---:|---|
| `admin/community_listings/_table`・`admin/community_transactions/_table` | 2 | 旧管理画面のテンプレート。ルーティングもコントローラも無く描画経路が存在しない（削除候補） |
| `homepage/_custom_filters`・`homepage/_price_filter`・`homepage/_location_bar` | 3 | `homepage/_filters.haml` はどこからも render されておらず、描画経路が無い（削除候補） |
| `listings/form/_location`・`listings/form/_destination` | 2（属性ハンドラ） | 参照が無く描画経路が無い（削除候補） |
| `confirm_conversations/confirm` | 1 | この環境の community では `paid` 状態の取引を作れず、`in_valid_pre_state?` が常に false で 302 になる。描画を再現できない |
| `transactions/new` | 1 | Issue #206 で画面の 500（`TransactionsController` の before_action が `process.process` を Array に対して呼ぶ不具合）を直したので、描画はできる。このファイルのインライン script の nonce 化がまだ（未検証） |
| `layouts/mercury.html.erb` | 1 | 廃止した WYSIWYG（Mercury）のレイアウト。管理者でログインしても `/editor/*` が 404 で描画を再現できない（Issue #197） |
| `analytics/_customer_analytics_ga` の gtag.js 読み込み | 1 | `src` 付きの外部 script。nonce は不要（外部オリジンの許可は `script-src` 側の話で、未対応） |
| `admin2/advanced/custom_scripts` のエディタ初期化 | 1 | `custom_script_enabled? && !Rails.env.test?` のためテスト中は描画されない。ページ（200）は確認したが、このブロックの描画は未確認 |

##### この段階で見つかった既存の不具合（Issue #206 で修正済み）

5 画面とも Issue #206 で直した。回帰は `spec/requests/admin2_settings_pages_spec.rb`
と `spec/requests/transactions_new_spec.rb` が見る。

- `/ja/admin/general/privacy`・`/ja/admin/users/user-rights`:
  `build_customization_with_defaults` が未定義で 500。→ 呼び出し側と同じ
  `Admin2::AdminBaseController` に移した。
- `/ja/admin/users/signup-and-login`: view が参照する `@community_customization`
  をコントローラが設定しておらず 500。→ 基底クラスの before_action で用意する。
- `/ja/transactions/new`: 上記の 500。→ 取引プロセスを持たない出品は
  取引を開始できない旨を返すようにした。
- `/ja/admin/payment-system/paypal`: Stripe だけが provisioned の状態で開くと
  `order_permission_action` が locals に無く 500（PayPal も provisioned なら
  描画できる）。→ 常に渡すようにした（PayPal だけのときの Stripe のページも
  同じ理由で 500 だったので合わせて直した）。

##### 次にやること（第 2 段階の終わり時点。→ 第 3 段階で全部済み）

1. `style="…"` 96 箇所を CSS クラスへ移す（`style-src` の `unsafe-inline` を
   外すため。nonce は要素の style 属性を許可できない）。
2. `unsafe-eval` の発生源（lodash / core-js / html5shiv）をバンドルから外せるか
   確認する。
3. 上の「変換しなかったもの」のうち、描画経路のある画面
   （`confirm_conversations/confirm`・`transactions/new`）を扱う。前者は状態の
   作り方、後者はコントローラの不具合の修正が先。
4. ランディングページのインライン script をバンドルへ出す。
5. 残りが 0 になったら 1 週間 Report-Only で `[csp]` が 0 件であることを確認し、
   `config.content_security_policy_report_only = false` にする。

#### nonce 化の第 3 段階（最終。Issue #202、実装済み）

- 実施日: 2026-12-13
- 範囲: 残りの `:javascript`・属性ハンドラ・`style` 属性の整理と、`unsafe-eval`
  の可否判定。**ポリシーは Report-Only のまま**（強制化はしない。下の「強制化に
  進むか」）。

棚卸し（`ruby script/csp_inventory.rb`。同じ版を着手時 `e34a26eb`（クリーンな
ツリー）と完了時に当てて測り直した）:

| 対象 | 着手時（第 2 段階の完了時） | 完了時 | 差 |
|---|---:|---:|---:|
| Haml の `:javascript` | 7 箇所 / 7 ファイル | 4 箇所 / 4 ファイル | −3 |
| 属性ハンドラ（`onclick=` 等） | 3 箇所 / 3 ファイル | 3 箇所 / 3 ファイル | 0 |
| style 属性 | 96 箇所（`style="` 73 / `style:` 23） | 15 箇所（`style="` 6 / `style:` 9） | −81 |
| ビュー直書きの `<script>` | 8 箇所 / 5 ファイル | 8 箇所 / 5 ファイル | 0 |

##### 変換したもの

| ファイル | 変更 | 検証 |
|---|---|---|
| `transactions/new.haml` | `:javascript` → `javascript_tag(nonce: true)` + `:plain`。Issue #206 で画面の 500 が直ったので描画できるようになった | `csp_nonce_pages_spec.rb`「取引の開始（transactions/new）」 |
| `confirm_conversations/confirm.haml` | 同上。**描画は未検証**（この環境の community では `paid` 状態の取引を作れず `in_valid_pre_state?` が常に false で 302 になる）。変換は 1 行の置換で、出力の差は `nonce` 属性の有無だけ | 未検証（下の「検証」） |
| `admin/community_listings/_table.haml` | 同上。`settings/listings` から render されるので**描画経路がある**（第 2 段階の表で「無い」と書いていたのは誤り。修正） | `csp_nonce_pages_spec.rb`「自分の出品（settings/listings）」 |
| `landing_page/_icon.erb` | `style="fill:#XXX;"` 等 **67 箇所**を SVG の提示属性へ（`fill="#XXX"`・`opacity="0.1"`・`enable-background="new 0 0 W H"`） | 全 667 アイコンのブランチを、変換前後で「`style` を属性に落とした文字列」として比較して**完全一致**（下記） |
| `admin2/payment_system/country_currencies/index.haml` | `style: "display: none"` 4 箇所 → 条件付き `d-none` クラス（`admin2/mytheme.scss` の Bootstrap ユーティリティ） | `admin2` の決済画面の spec（`csp_nonce_pages_spec.rb`）と、コンパイル済み CSS で `.d-none` が `.btn{display:inline-block}` より後に出ることを確認 |
| `admin2/payment_system/stripe/_form_stripe.haml`・`paypal/_form_paypal.haml` | `style: "border-radius: 4px 0 0 4px"` 6 箇所 → `.admin2-field-attached-left`（`admin2/custom.scss` に追加。値は同じ） | 同 spec + コンパイル済み `admin2/admin.css` に規則が出ることを確認 |
| `listings/show.haml` | 画像プレースホルダの 7 宣言 → `.raku-listing-hero__image-placeholder`（`components/_listing_detail.scss` に新規。値は同じ）。出品者カードの 4 宣言 → `.raku-seller-card--stacked` | 同 spec の `/ja/listings/:id` + コンパイル済み `application.css` で、`.raku-seller-card--stacked` が `.raku-seller-card` の**直後**に出ること（特異性が同じで後勝ち）を確認 |
| `listing_conversations/initiate.haml`・`_stripe_payment.haml` | `style: "display: none"` → `partials/_paypal.scss` の `.paypal-button-loading-img { display: none }`。jQuery の `.show()` はインライン style を書くのでこの規則に勝ち、今までどおり切り替わる | `payment_settings_flow_spec.rb`・`transactions_free_flows_spec.rb` と、コンパイル済み CSS の規則の存在 |

`_icon.erb` の見た目が変わらない根拠:

- 変換は値の**移動**で、`style="fill:#A75436;"` → `fill="#A75436"` のように
  プロパティ名をそのまま SVG の提示属性名にした（`fill`・`opacity`・
  `enable-background` はいずれも SVG 1.1 の提示属性）。値の文字列は変えていない。
- 全 667 アイコンのブランチで、変換前の `style="..."` を `名前="値"` に
  置き換えた文字列と変換後の文字列が**完全に一致**することを確認した（同位置・
  同順）。
- `style` 属性と `class` 属性を同時に持つタグはこのファイルに **0 個**。
  変換したタグに CSS 規則は当たっていない（インライン style と提示属性の差は
  特異性だけだが、競合する規則が無いので差が出ない）。
- `enable-background` はブラウザが実装しておらず描画に影響しないが、値の意味を
  変えないため提示属性として残した。

##### 残したものと理由

| 対象 | 箇所 | 理由 |
|---|---:|---|
| `landing_page/_categories.erb`・`_info.erb`・`_listings.erb`・`_locations.haml` のセクション背景 | 7（`style` 属性） | 値が**管理画面の入力**（セクションの背景画像 URL・背景色）から組み立てられる動的なもの（`bg_styles[:background_image_style]` 等）。静的クラスでは表せず、代替は JS で `el.style` を書く（CSSOM）しかない。この画面は nonce を焼き込めないキャッシュ対象なので、JS 側の経路を作るまではインラインに残す |
| `homepage/_persona_card.haml` の `--tone` | 1（`style` 属性） | ペルソナごとの色を CSS 変数で渡している。値が動的なのでクラスにできない |
| `transaction_mailer/*`・`person_mailer/*` の `style` | 6（Haml の `style:`） | メール本文の HTML。このオリジンが返す文書ではなく CSP の対象外（メールクライアントが処理する） |
| `admin/community_transactions/_table.haml` | 1（`:javascript`） | どこからも render されておらず描画経路が無い（削除候補） |
| `homepage/_custom_filters.haml`・`_price_filter.haml` | 2（`:javascript`） | `homepage/_filters.haml` からのみ render されるが、`_filters.haml` 自体がどこからも render されていない（Issue #108 のトップページ改修で外れた。削除候補） |
| `homepage/_location_bar.haml` | 1（`:javascript`） | 参照が無く描画経路が無い（同上） |
| `listings/form/_destination.haml`・`_location.haml` | 2（属性ハンドラ） | 参照が無く描画経路が無い（削除候補） |
| `landing_page/landing_page.erb` の `onload` | 1（属性ハンドラ） | ランディングページは nonce を出さない（キャッシュ）ので、ここを変換しても強制化後の安全性は変わらない。同じ画面のインライン script 5 つを外部ファイル化するときに一緒に扱う |
| `layouts/mercury.html.erb` | 1（生 `<script>`） | 廃止した WYSIWYG（Mercury）のレイアウト。`/editor/*` が 404 で描画を再現できない（Issue #197） |
| `analytics/_customer_analytics_ga.haml` | 1（生 `<script>`） | `src` 付きの外部 script。nonce は不要（外部オリジンの許可は `script-src` 側の話） |

`style` 属性の残り 15 箇所の内訳は、上の表の 7 + 1 + 6 + `persona_card` の 1。

##### `unsafe-eval` を外した根拠

本番 `rakuichi-rakumon.jp` の `/ja/` が読み込む 4 本のバンドル（`application`
1,342,798 B・`webpack_bundles` 2,205,439 B・`modernizr.min`・`i18n/ja`）を実際に
取得して数えた（2026-12-13、`curl` の GET のみ）:

| バンドル | `Function("return this")()` | `eval(` | `new Function(` |
|---|---:|---:|---:|
| `application-*.js`（Sprockets） | 1 | 0 | 0 |
| `webpack_bundles-*.js` | 8 | 3 | 1 |
| `modernizr.min-*.js` / `i18n/ja-*.js` | 0 | 0 | 0 |

内訳と、**読み込み時に評価されるか**の判定:

| 発生源 | 配信バンドル内の位置 | 読み込み時の評価 |
|---|---|---|
| core-js v2 の `__g`（`typeof window` の三項） | `webpack_bundles` L3（先頭から約 21.9 kB） | **されない**。ブラウザでは `window` で短絡 |
| lodash の `root` ×4（`freeGlobal \|\| freeSelf \|\| Function(...)`） | 同 L3（約 148/157/163/650 kB） | **されない**。`typeof self === 'object'` で短絡 |
| regenerator-runtime（`vendor/assets/javascripts/regenerator-runtime/runtime.js:729`） | `application`（約 22.7 kB）と `webpack_bundles` L3（約 512/518 kB） | **されない**。`(function(){ return this })()` が sloppy のグローバルを返す |
| webpack の `__webpack_require__.g` | `webpack_bundles` L8（約 754 kB） | `globalThis` があれば即 return。無いブラウザでは `new Function(...)` が CSP にブロックされるが **`try/catch` が受けて `window` を返す** |
| Google Closure Library の `eval` ×3（`goog.loadModuleFromSource_`・`goog.globalEval`） | `webpack_bundles` L3（約 532–538 kB） | **されない**。Closure の debug loader 専用で、このアプリの経路では呼ばれない |

判定: **外せる**。`webpack` / `babel` の設定を変えても `Function("return this")()`
は消えない（`lodash` と `regenerator-runtime` は依存として残る）が、どれも
読み込み時には評価されないので、`unsafe-eval` を外しても初期化は止まらない。
**Report-Only なので外しても画面は壊れない**（ブロックしない）。そこで先に外し、
1 週間の `[csp]` で `unsafe-eval` 由来の違反が出ないことを確かめてから強制化する。
違反が出たら `policy.script_src` に `:unsafe_eval` を戻す 1 行で切り戻せる。

##### ポリシーの差分

| ディレクティブ | 変更前 | 変更後 | 理由 |
|---|---|---|---|
| `script-src` | `'self' 'unsafe-inline' 'unsafe-eval'` + `'nonce-…'` | `'self' 'unsafe-inline'` + `'nonce-…'` | `unsafe-eval` を外した（上の実測） |
| `style-src` | `'self' 'unsafe-inline'` | 同じ | 外せない（残した 15 箇所のうち 8 箇所が nonce を焼き込めない画面の動的な値。加えて `_icon.erb` の SVG 8 つが `<style>` 要素を持ち、`custom_css_script` も `<style>` を出す） |
| `script-src` の `'unsafe-inline'` | 残す | 残す | ランディングページ（キャッシュで nonce なし。生の `<script>` 5 つ + `onload`）と、管理画面のカスタムスクリプト（`custom_head_script`・`custom_body_script`。管理者が任意の JS を書ける仕様） |
| Report-Only | `true` | `true` | 強制化はしない（下） |

`script-src` に nonce が入っているので、CSP3 では nonce の無いインライン script は
**すでに**違反として報告される。ランディングページだけは nonce を出さないので、
`'unsafe-inline'` が効いて報告もされない。

##### 検証

実行したもの:

| コマンド | 結果 |
|---|---|
| `ruby script/csp_inventory.rb`（着手時 / 完了時） | 上の棚卸し表 |
| `rspec spec/requests/csp_nonce_spec.rb`・`csp_nonce_landing_page_spec.rb` | 7 例 0 失敗（ヘッダから `unsafe-eval` が消えたことを含む） |
| `rspec spec/requests/csp_nonce_pages_spec.rb` | **51 例 0 失敗**（追加した「取引の開始（transactions/new）」「自分の出品（settings/listings）」を含む） |
| `rspec spec/requests/content_security_policy_spec.rb` | 6 例 0 失敗 |
| `rspec spec/requests/transactions_new_spec.rb`・`transactions_free_flows_spec.rb` | 18 例 0 失敗 |
| `rspec spec/requests/landing_pages_spec.rb`・`mypage_listing_tabs_spec.rb`・`listing_stats_spec.rb`・`listing_testimonials_spec.rb` | 40 例 0 失敗 |
| `rspec spec/requests/payment_settings_flow_spec.rb`・`admin2_settings_pages_spec.rb`・`admin2_payment_monthly_plans_spec.rb` | 41 例 0 失敗 |
| `rspec spec/requests/listing_comments_spec.rb`・`card_likes_spec.rb`・`legacy_surfaces_spec.rb`・`feedback_form_spec.rb` | 16 例 0 失敗 |
| 変換後の CSS のコンパイル（`Rails.application.assets` 経由で `application.css`・`admin2/admin.css`） | `.raku-seller-card--stacked`・`.raku-listing-hero__image-placeholder`・`.paypal-button-loading-img{display:none}`・`.admin2-field-attached-left` が出る。`.d-none` は `.btn` より後 |
| `_icon.erb` の 667 アイコンのブランチ比較 | 変換前後で一致 |

実行していないもの（この環境ではできない）:

- 実ブラウザでの描画比較（`client/node_modules` が無く、webpack の成果物を作れない。
  仕様どおり `app/assets/webpack` と `node_modules/codemirror`・
  `app/assets/javascripts/i18n` には gitignore 済みの stub を置いて spec を通した。
  **stub はコミットしていない**）。
- `confirm_conversations/confirm` の描画。
- 本番への反映後のヘッダ確認（`curl -sI`）。デプロイはしていない。

##### 強制化に進むか

**この Issue では進めない**（`content_security_policy_report_only = false` に
しない）。根拠:

1. **`unsafe-inline` が 2 つとも残るので、強制しても利得が限定的。**
   `script-src 'unsafe-inline'` がランディングページ（キャッシュで nonce なし）と
   管理画面のカスタムスクリプトのために必要で、これは「nonce が無くてもインライン
   script が動く画面が存在する」ことを意味する。`style-src 'unsafe-inline'` も
   同じ。強制で増える保護は「外部オリジンの script を読み込ませない」程度で、
   注入されたインライン script の実行は止まらない。
2. **利得のある部分（nonce 付きのページの `script-src`）は、nonce の追加だけで
   すでに効いている。** CSP3 では nonce が 1 つでも入ると `'unsafe-inline'` は
   無視されるので、nonce を出すページでは nonce 無しのインライン script は
   **Report-Only でも実行がブロックされるわけではないが、違反として記録される**。
   実際に `csp_nonce_pages_spec.rb` は 51 例で「実行されるインライン script は
   すべてヘッダの nonce と一致する」ことを固定している。強制化で上乗せされるのは
   この 51 例が扱うページの遮断だけで、`unsafe-eval` を外した今も `eval` 系の
   インジェクションは防げない。
3. **観測がまだ 1 度もできていない。** 緩和を減らしたポリシー（`unsafe-eval` 抜き）
   はまだ本番に配っていない。0 件という過去の数字は「すべて許可していた」時の
   ものなので根拠にならない。

強制化に進む条件（次にやること）:

1. この変更をデプロイし、1 週間 `[csp]` を観測する。`violated_directive` が
   `script-src`（`unsafe-eval` 由来）で 0 件、`style-src` がランディングページ以外で
   0 件であることを確認する。
2. ランディングページのインライン script 5 つと `onload` を外部ファイル化する
   （または client バンドルへ出す）。これが `'unsafe-inline'` を外す最後の壁。
3. 管理画面のカスタムスクリプト（`custom_head_script`）の扱いを決める。任意の
   インライン JS を許す仕様を続けるなら、`script-src 'unsafe-inline'` は
   ページごとには外せない（`custom_script_enabled?` を切る運用にするか、
   許可するオリジンを絞る）。
4. 1〜3 が済んだら `config.content_security_policy_report_only = false` にする。

---

## 10. 不正ログイン対策のチェック（Issue #152）

申告フォーム（別紙a）の対策候補を、このマーケットプレイスの現状に照らして
判定した結果と、不足していたものの実装内容。**ゲスト購入は存在しない**（取引の
入口はすべてログイン必須）ため、別紙a の注記に従い「決済前の不正ログイン対策」
として会員ログインの対策をそのまま適用する。

### 判定表

| 対策（別紙a） | 会員登録 | 会員ログイン | 属性情報変更 | ゲスト購入 | 実装 |
|---|---|---|---|---|---|
| 不審な IP からのアクセス制限 | 対象外 | 実施 | 対象外 | 対象外（購入導線なし） | `Rack::Attack` の `blocklist`（`Rails.cache` の `blocked` セット）と `req/ip`。管理画面は IP 許可リスト（`ADMIN_ALLOWED_IPS`） |
| 2 要素認証等による本人確認 | 対象外（メール確認） | 実施（任意・管理者は必須） | 実施（現在のパスワード） | 対象外 | #170 の TOTP（`/settings/two_factor`）。管理者は #190 で必須化 |
| 会員登録時の個人情報確認 | 実施 | — | — | — | メールアドレス確認（`Email.send_confirmation`、`confirmation_pending`）と `PeopleController#create` の入力検証 |
| ログイン試行回数の制限強化 | 実施 | 実施 | 実施 | — | Devise `:lockable`（10 回 / 30 分）と rack-attack（`session/ip`、`sessions/login` は 10 回 / 20 秒。**新規**: `signup/ip`、`password_reset/ip`、`two_factor/ip`） |
| ログイン時の通知またはスロットリング | — | 実施 | 実施（再認証） | — | **新規**: 新しい IP または端末からのログインをメール通知（`SignInAlert`）。スロットリングは rack-attack |
| 属性・行動分析 | 未実施 | 未実施 | 未実施 | — | 未実施（後述） |
| デバイスフィンガープリント | 未実施 | 一部（送信元 IP と User-Agent の記録） | 未実施 | — | 完全なフィンガープリントは未実施。ログイン端末の IP / User-Agent のみ記録し、変化の検知に使う |

各場面で「有効な対策を 1 つ以上」は満たしている。

| 場面 | 採用する対策（証跡） |
|---|---|
| 会員登録 | メールアドレス確認、`signup/ip` のレート制限（10 回 / 10 分）、ハニーポット（`input_again`） |
| 会員ログイン | ロックアウト（10 回 / 30 分）、`session/ip`・`sessions/login`（10 回 / 20 秒）、2FA（任意）、新しい端末のメール通知 |
| 属性情報変更 | 現在のパスワードによる再認証（メールアドレス・パスワード） |
| ゲスト購入 | 対象外（未ログインでは取引を開始できないことを `spec/requests/guest_purchase_spec.rb` で固定） |

### 実装したもの

#### (1) ログイン以外の入口のレート制限（`config/initializers/rack_attack.rb`）

| キー | 制限 | 対象 |
|---|---|---|
| `signup/ip` | 10 回 / 10 分 | `POST .../people`（会員登録） |
| `password_reset/ip` | 5 回 / 10 分 | `POST .../sessions/request_new_password` と `POST .../people/password` |
| `two_factor/ip` | 10 回 / 5 分 | `POST .../login/two_factor` |

`two_factor/ip` が必要な理由: `TwoFactorLogin` の試行制限（5 回）は **セッション
単位**なので、ログインをやり直せば数え直せてしまう。パスワードを知っている攻撃者
がコードを総当たりする経路を、IP 単位で塞ぐ。

#### (2) 新しい IP / 端末からのログイン通知

- 判定: `LoginDevice#sign_in_from_new_device?`。直前のログインの IP
  （Devise `:trackable` の `last_sign_in_ip`）または User-Agent
  （`people.last_sign_in_user_agent`）と違えば「新しい端末」。
- 記録と送信: `SignInAlert.record_and_notify`。ログイン成立の直後に 1 回だけ
  呼ぶ（`SessionsController#complete_login`、`OmniauthController`）。2FA の人は
  コード検証の後。
- 通知しない場合: 初回ログイン（`sign_in_count` が 1 以下）、前回の User-Agent が
  未記録（デプロイ前のログイン）、同じ IP・同じ端末。
- 通知の失敗はログインを壊さない（`SignInAlert#deliver` が `rescue` して
  `Rails.logger.error` に残す）。
- メールの描画は `app/views/person_mailer/new_sign_in_notification-v2.html.haml`。
- 対象外: `?auth=<token>` のログイン（本人のメールから開くリンクなので、
  同じメールボックスに「新しい端末」を送ることになる）。

#### (3) 属性情報（メールアドレス・パスワード）変更時の再認証

`PeopleController#update` で、**本人が**メールアドレスを追加するかパスワードを
変えるときに `person[current_password]` を要求する。無い・違う場合は何も変更せず、
`layouts.notifications.current_password_required` を返す。

- 画面: `app/views/settings/account.haml` のメールフォームとパスワードフォーム。
- 管理者が他人の属性を直す場合は対象外（管理者は本人のパスワードを知らない。
  操作は `update` の冒頭で `ADMIN ACTION:` として記録している）。なお
  `person_update_permit` の関係で、管理者が他人のメールアドレスは変更できない。
- パスワードを必要としない項目（名前・自己紹介など）は従来どおり。

### 実装しなかったもの（理由と対応方針）

| 項目 | 判定 | 理由・方針 |
|---|---|---|
| パスワード強度の引き上げ | 未実施 | `config.password_length = 4..128` で 4 文字から許容している。8 文字以上に上げるのは望ましいが、factory と既存 spec が 4〜7 文字のパスワードを前提にしており（`spec/factories.rb` の `password { "testi" }` など）、変更範囲が広い。別タスクで「最小 8 文字 + factory/spec の更新 + 既存利用者への案内」として扱う |
| 属性・行動分析 | 未実施 | 不正ログインの判定に使える行動ログが無い（ログイン履歴を残していない）。まずは本項の通知で「いつもと違う」を利用者に知らせるところまで。必要になったらログイン履歴テーブルを設計する |
| デバイスフィンガープリント | 未実施（IP + User-Agent のみ） | JS によるフィンガープリントはクライアント側の実装（`client/`）が必要で、別作業と競合する。現状はサーバー側で取れる IP と User-Agent で変化を検知する |
| SMS 通知 | 対象外 | SMS 送信基盤が無い（`Sms` 関連は国別のダミー実装）。メールで代替する |
| CAPTCHA | 実装済み（設定時のみ） | `ConfigRecaptcha`。`recaptcha_site_key` / `recaptcha_secret_key` を設定したコミュニティだけ有効 |

### 確認方法

```bash
bundle exec rspec spec/requests/sign_in_alert_spec.rb \
  spec/requests/account_reauth_spec.rb \
  spec/requests/auth_rate_limit_spec.rb \
  spec/requests/guest_purchase_spec.rb \
  spec/models/person_login_device_spec.rb
```

---

## 11. 管理者の二段階認証必須化（Issue #190）

### 方式と理由

**管理画面（`/admin`）の入口でリダイレクトして強制する**（`Admin2::AdminBaseController`
の `before_action :enforce_admin_two_factor`）。未設定の管理者はログインはできるが、
管理画面を開くと `/settings/two_factor/setup` へ送られ、設定を終えるまで管理画面を
使えない。判定は `AdminTwoFactorPolicy`。

検討した 3 案と、採らなかった理由:

| 案 | 内容 | 判定 |
|---|---|---|
| `active_for_authentication?` を false | 未設定の管理者はログイン自体を拒否 | **却下**。設定画面はログインが必要なため、未設定の管理者は自分で設定できず、全員を外部（`rails runner`）から復旧させることになる。Devise の「アカウントが有効ではありません」も原因を伝えない |
| 全画面でログイン後にリダイレクト | ログイン直後から、設定を終えるまでサイト全体をブロック | **却下**。管理画面以外（購入・チャットなど）まで止まる必要はなく、メール確認待ちなどの既存ガードと組み合わさると行き止まりを作りやすい（例: `confirmation_pending` との往復）。副作用が大きい |
| **管理画面の入口でリダイレクト**（採用） | 管理画面を開いたときだけ強制 | 守るべき資産は管理画面（およびその操作）。一般画面は影響を受けず、行き止まりも作らない。「副作用の小さい方」を選ぶという Issue の指示に合う |

対象は「管理画面を使える人」= `Person#is_admin?`（マーケットプレイス全体の管理者）
または現在のコミュニティの管理者（`Person#has_admin_rights?`、
`community_memberships.admin`）。通常ユーザーは任意設定のまま。

### 環境変数

| キー | 既定 | 意味 |
|---|---|---|
| `ADMIN_TWO_FACTOR_ENFORCEMENT` | 有効 | `off` / `0` / `false` / `no` で強制を丸ごと無効化する（復旧用） |

`.env.example` に記載済み。本番で強制を止めたいときは `.env` に
`ADMIN_TWO_FACTOR_ENFORCEMENT=off` を書いて web を再作成する
（`docker compose -f compose.production.yaml up -d web`）。

### 既存管理者の移行手順（デプロイ時に締め出されないために）

強制は「管理画面を開いたとき」に効くだけで、ログインも一般画面も止まらない。
そのため **デプロイ後に各管理者が管理画面を開いた時点で設定を求められる**。設定を
終えるまで管理画面は使えないが、ログインし直す・一般画面を使うことはできる。

推奨する順序:

1. デプロイ前に、各管理者が `/settings/account` の「二段階認証を有効にする」から
   TOTP を設定しておく（この時点では強制が無いので、いつでも中断できる）。
2. デプロイする（強制が有効になる）。
3. 管理画面を開いて、QR の画面が出ることを確認する（設定済みならそのまま開ける）。

`admin2` などの既定アカウントは、**デプロイ直後に管理画面が開けなくなる**ので、
上の 1 を済ませてからデプロイする。済ませていない場合は、次のいずれかで復旧する。

- `ADMIN_TWO_FACTOR_ENFORCEMENT=off` を設定して web を再作成 → 管理画面から設定 →
  環境変数を戻す。
- サーバー上で `rails runner` を使って設定を有効化する（後述の「復旧手順」の
  2 番目）。

### リカバリーコードの発行・再発行

- 発行: 二段階認証を有効にしたとき（`confirm_two_factor!`）に 10 個。画面には
  一度だけ表示し、DB には SHA-256 のダイジェストだけを保存する。
- 再発行: `/:person_id/settings/two_factor/recovery_codes`（アカウント設定の
  「リカバリーコードを再発行する」）。認証アプリのコード **または未使用の
  リカバリーコード** を 1 つ確認したうえで、新しい 10 個を発行し、古いコードは
  すべて無効にする。
- 認証アプリを失った場合: リカバリーコードでログイン → 二段階認証を無効化
  （現在のパスワードが必要）→ 有効化し直す（新しいシークレットと新しいコード）。

### 復旧手順（2FA を失った管理者）

1. **強制を一時的に外す**（最も簡単。UI から直せる）

   ```bash
   cd /opt/agent-bank
   # .env に追記して web を再作成
   sudo bash -c 'printf "ADMIN_TWO_FACTOR_ENFORCEMENT=off\n" >> /opt/agent-bank/.env'
   docker compose -f compose.production.yaml up -d web
   ```

   管理画面に入り、対象アカウントの二段階認証を設定し直す。終わったら `.env` から
   その行を消して web を再作成する。

2. **DB のフラグを下ろす**（管理画面に入れない場合の最終手段）

   ```bash
   # 二段階認証を無効化する（シークレットとリカバリーコードも消える）
   docker compose -f compose.production.yaml exec -T \
     -e ADMIN_USERNAME=<username> web bundle exec rails runner \
     'p = Person.find_by(username: ENV.fetch("ADMIN_USERNAME")); \
      abort("not found") if p.nil?; \
      p.disable_two_factor!; \
      puts("two_factor_enabled=#{p.reload.two_factor_enabled?}")'
   ```

   `otp_required_for_login` だけを下ろす（シークレットは残す）場合は次のとおり。
   ただし強制は「未設定」に対して効くため、**この行だけでは管理画面は開かない**。
   バイパス（1.）と組み合わせて使う。

   ```bash
   docker compose -f compose.production.yaml exec -T \
     -e ADMIN_USERNAME=<username> web bundle exec rails runner \
     'p = Person.find_by(username: ENV.fetch("ADMIN_USERNAME")); \
      p.update_column(:otp_required_for_login, false); \
      puts("otp_required_for_login=#{p.reload.otp_required_for_login}")'
   ```

3. 一時的に設定を有効化する（認証アプリを用意できない場合の例）

   ```bash
   docker compose -f compose.production.yaml exec -T \
     -e ADMIN_USERNAME=<username> web bundle exec rails runner \
     'p = Person.find_by(username: ENV.fetch("ADMIN_USERNAME")); \
      secret = ROTP::Base32.random; \
      p.update_columns(otp_secret: EncryptionService.encrypt(secret), \
                       otp_required_for_login: true, otp_setup_in_progress: false); \
      puts(ROTP::TOTP.new(secret, issuer: "Lamprey").provisioning_uri(p.username))'
   ```

   出力された `otpauth://` の URI を認証アプリに読み込ませる。**URI は秘密情報**
   なので、Issue・チャット・ログに貼らない（`documents/ops/secret_handling.md`）。

### 確認方法

```bash
bundle exec rspec spec/requests/admin_two_factor_enforcement_spec.rb \
  spec/services/admin_two_factor_policy_spec.rb \
  spec/controllers/two_factor_settings_controller_spec.rb \
  spec/models/person_two_factor_authentication_spec.rb
```

本番での確認（未設定の管理者でログインした状態）:

```bash
# 管理画面 → 設定画面へ 302（Location が /settings/two_factor/setup）
curl -s -D - -o /dev/null -b <cookie> http://<サーバー>/ja/admin | grep -E "HTTP/|Location"
```

> 既存の管理画面 request spec は「2FA 設定済みの管理者」を用意していないため、
> テストでは `spec/support/admin_two_factor_enforcement.rb` が既定で強制を無効に
> している。必須化の振る舞いは、明示的に有効化している上記 2 つの spec が見る。

---

## 12. 関連ドキュメント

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
  （`/test_design/:page` が 404 になること、`page` パラメータで任意テンプレート
  描画できないこと）
  描画できないこと）
- Issue #152: 会員・ゲスト購入の不正ログイン対策（本ガイドの「9.」）
  - 検証 spec: `spec/requests/sign_in_alert_spec.rb`（新しい端末の通知）、
    `spec/models/person_login_device_spec.rb`（判定と記録）、
    `spec/requests/account_reauth_spec.rb`（属性変更の再認証）、
    `spec/requests/auth_rate_limit_spec.rb`（登録・再設定・2FA のレート制限）、
    `spec/requests/guest_purchase_spec.rb`（ゲスト購入が無いこと）
- Issue #190: 管理者の二段階認証必須化（本ガイドの「10.」）
  - 検証 spec: `spec/requests/admin_two_factor_enforcement_spec.rb`（管理画面の
    入口での強制）、`spec/services/admin_two_factor_policy_spec.rb`（判定）、
    `spec/controllers/two_factor_settings_controller_spec.rb`（設定の開始・
    リカバリーコードの再発行）、`spec/models/person_two_factor_authentication_spec.rb`
  - `spec/support/admin_two_factor_enforcement.rb`: 既存の管理画面 request spec は
    2FA 設定済みの管理者を用意していないため、テストの既定では強制を無効にする
  を描画できないこと）
- 検証 spec（Issue #157）: `spec/services/remote_image_fetcher_spec.rb`
  （画像 URL のスキーム・解決先の検証）、`spec/models/transaction_spec.rb`
  （並び順の whitelist）、`spec/views/community_memberships/confirmation_form_spec.rb`
  （確認待ちメールアドレスのエスケープ）
- Issue #157: 本節（脆弱性管理・セキュアコーディングの棚卸し）の元 Issue
- Issue #160: Brakeman / bundler-audit / Dependabot の CI ゲート（#160 で実装し本番適用済み。
  現在は `brakeman` 0 warnings / `bundler-audit` 0 件）
- Issue #192: `t_html` への集約と SQL バインドで、brakeman の警告 15 件を解消（本節の 9.）
- Issue #165 / #166: client の依存更新、見送った gem と brakeman の Weak の棚卸し
