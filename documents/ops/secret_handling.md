# 秘密情報の扱い（置き場所・禁止事項・漏洩時の初動）

本番サーバー（さくらのVPS `153.126.189.79` / `/opt/agent-bank`）で、**sudo パスワードが
ログに漏れた事故**の再発防止（対策 D・E・F）をまとめる。

**事故の形（値を除いた記録）**: `script/deploy_production.sh` がパスワードを
シェル変数へ代入し、`echo` で sudo へ流していた。この状態で `bash -x` を付けて
デバッグしたため、xtrace が `+ PW=<値>` と `+ echo <値>` を stderr に出力し、
その出力がログに残った。

> **このドキュメントに秘密の値を書かない。** 値を伏せたまま「どのキーが漏れたか」
> だけを記録する。同じ理由で Issue・チャット・コミットにも値を書かない。

---

## 0. 結論（これを守れば事故らない）

| # | ルール | 実装 |
|---|---|---|
| D | 秘密をシェル変数に載せない。標準入力・ファイルディスクリプタで渡す | `script/lib/sudo_stdin.sh` の `sudo_run` |
| D | 秘密を扱う区間は `set +x` … `set -x` で閉じる（`PS4` の変更で代替しない） | `sudo_run` 内で実施済み |
| E | sudo パスワードは `~/.sudo_pass`（600・1 行）に分離。`~/.env` に置かない | deploy が `~/.sudo_pass` 優先、無ければ `~/.env` へフォールバック |
| E | 秘密ファイルは 600 | 移行手順は [3 章](#3-サーバー移行手順e) |
| F | 運用ルールを `AGENTS.md`「7. 秘密情報の扱い」に明文化 | — |

点検は次の 1 コマンド（実サーバー・実 sudo には触れない）:

```bash
bash script/check_secret_handling.sh
```

---

## 1. 秘密の置き場所一覧

| 置き場所 | 中身 | 権限 | 読むもの | 備考 |
|---|---|---|---|---|
| `/home/ubuntu/.sudo_pass` | sudo パスワード（1 行） | **600** | `script/deploy_production.sh`、手元の `sudo_run` | 2026-11 追加。推奨の置き場 |
| `/home/ubuntu/.env` | 旧 sudo パスワード置き場（`ROOT_PASSWORD` 行） | **600**（旧 664） | 互換フォールバックのみ | **移行後は行ごと削除する** |
| `/opt/agent-bank/.env` | アプリの秘密（`MYSQL_*` / `DATABASE_URL` / `secret_key_base` / `app_encryption_key` / `ADMIN_PASSWORD` / `STRIPE_*` / SMTP / AWS / Freemius） | **600** | compose / Rails | rsync では上書きしない |
| `ansible/inventory/group_vars/all/vault.yml` | Ansible vault（`vault_sudo_password` / `vault_env`） | — | `ansible-playbook --ask-vault-pass` | リポジトリには置かない（`.gitignore` 済み） |
| 管理画面のログインパスワード | `Person` のハッシュ（DB） | — | Rails | 書換は `script/rotate_admin_password.sh` |
| Stripe の本番キー | `payment_settings` テーブル（暗号化） | — | 管理画面 `/admin/payment-system/stripe` | `.env` の `STRIPE_*` は補助 |

`~/.env` と `/opt/agent-bank/.env` は **別ファイル**。前者はサーバーの運用秘密（sudo）、
後者はアプリの秘密。取り違えると「sudo パスワードがアプリの `.env` に入る」事故になる。

---

## 2. スクリプト側の規則（D）

### 使う形

```bash
# 1) 共通処理を source する
. ./script/lib/sudo_stdin.sh

# 2) sudo は sudo_run 経由でだけ呼ぶ（パスワードは標準入力へ直接流れる）
sudo_run docker compose -f compose.production.yaml ps
```

`script/lib/sudo_stdin.sh` の探索順は次のとおり。

1. 環境変数 `SUDO_PASS_FILE`（明示指定。読み取り可能なファイルのみ）
2. `~/.sudo_pass`（1 行だけのパスワード。推奨）
3. `~/.env` の `ROOT_PASSWORD` 行（移行途中のフォールバック）

どれも無い・`ROOT_PASSWORD` が空の場合は、ssh で作業を始める前に明示的に失敗する。

### 禁止する形

```bash
# 禁止: 変数に代入する（`bash -x` の `+ PW=<値>` で漏れる）
PW=$(sed -n 's/^ROOT_PASSWORD=//p' ~/.env | head -1)
# 禁止: echo の引数に載せる（`+ echo <値>` で漏れる。プロセス引数にも載る）
echo "$PW" | sudo -S -p "" "$@"

# 禁止: 秘密をコマンドライン引数に載せる（`ps` で見える）
awk -v pw="$(cat ~/.some_secret)" '{ ... }' file
```

`script/rotate_admin_password.sh` は、生成したパスワードを **600 の一時ファイル**に
置き、`awk` にはファイルパスだけを渡す（変数・引数に値を載せない）。

### `bash -x` を使う場合

```bash
# 秘密を扱う区間は必ず閉じる（PS4 の変更では代替しない）
set +x
# （ファイルから標準入力へ流すなど、値がトレースに出ない処理だけを置く）
set -x
```

`sudo_run` は呼び出し側の xtrace 状態を退避し、内部で `set +x` → 元に戻す。
したがって `bash -x script/deploy_production.sh` としても値は出力されない。

### 点検

```bash
bash -n script/*.sh script/lib/*.sh          # 構文
shellcheck -x script/*.sh script/lib/*.sh    # 静的解析（ある場合）
bash script/check_secret_handling.sh         # 禁止パターン + `bash -x` で値が出ないこと
```

`script/check_secret_handling.sh` は `/tmp` に疑似パスワード（`DUMMY-...`）と sudo の
スタブを作り、`bash -x` の出力に疑似パスワードが現れないことを `grep` で確かめる。
スタブは「実際に何バイトのパスワードを受け取ったか」だけを記録する（0 バイトなら
空振りとして失敗させる）。

---

## 3. サーバー移行手順（E）

**作業者はオーナー。** 实际の変更（`chmod`・ファイル作成・行削除）はこの手順で行う。
所要 5 分程度。以下の手順はすべて `/home/ubuntu` で実行する。

### 3.0 順序の注意

`sudo_run` はデプロイで配布される `script/lib/sudo_stdin.sh` を読む。
**このファイルを含む版を一度デプロイした後に 3.4 の動作確認を行う**こと
（先に移行しても、フォールバックで `~/.env` を読み続けるのでデプロイは止まらない）。

### 3.1 現状の控え（値を表示しない）

```bash
umask 077
cp -p ~/.env ~/.env.bak-$(date +%Y%m%d%H%M%S)
ls -l ~/.env ~/.env.bak-*      # バックアップの権限も 600 であることを確認
```

### 3.2 `~/.env` を 600 にする

```bash
chmod 600 ~/.env
stat -c '%a %n' ~/.env         # => 600 /home/ubuntu/.env
```

664 だった期間がある場合、他ユーザーが読めた可能性がある。
[5 章](#5-漏洩時の初動d)のローテーションを検討する（値を伏せて記録する）。

### 3.3 `~/.sudo_pass` を作る

```bash
umask 077
awk 'sub(/^ROOT_PASSWORD=/, "") { print; exit }' ~/.env > ~/.sudo_pass
chmod 600 ~/.sudo_pass
stat -c '%a %n' ~/.sudo_pass   # => 600 /home/ubuntu/.sudo_pass
wc -l < ~/.sudo_pass           # => 1
```

`wc -l` が `0` の場合は `~/.env` に `ROOT_PASSWORD` 行が無い。値を手入力せず、
値を発行した経路（過去の記録・パスワード管理）から 1 行だけ書く。

### 3.4 動作確認（値は出さない）

```bash
cd /opt/agent-bank
. ./script/lib/sudo_stdin.sh   # 何も表示されなければ探索に成功
sudo_run true && echo "sudo OK: .sudo_pass で通った"
```

### 3.5 `~/.env` から `ROOT_PASSWORD` 行を削除

```bash
umask 077
grep -v '^ROOT_PASSWORD=' ~/.env > ~/.env.new
chmod 600 ~/.env.new
mv ~/.env.new ~/.env
grep -c '^ROOT_PASSWORD=' ~/.env || true   # => 0（grep は 1 を返すので || true）
```

### 3.6 仕上げの確認

```bash
stat -c '%a %n' ~/.env ~/.sudo_pass               # 600 600
awk -F= '/^[A-Z_]+=/ {print $1}' ~/.env | head   # ROOT_PASSWORD が無いこと
cd /opt/agent-bank && bash script/check_secret_handling.sh
```

### 3.7 ロールバック

```bash
cp -p ~/.env.bak-<日時> ~/.env && chmod 600 ~/.env
```

`~/.sudo_pass` は残したままで問題ない（deploy は `~/.sudo_pass` を優先するため、
戻すのは `~/.env` の他キーを取り戻すため）。

---

## 4. デプロイ手順への影響

`script/deploy_production.sh` の 3 つの ssh ブロック（build+up / healthcheck /
スモーク）は、いずれも冒頭で `script/lib/sudo_stdin.sh` を source して `sudo_run` を使う。
旧版との互換性は次のとおり。

| 状態 | deploy の挙動 |
|---|---|
| `~/.sudo_pass` がある（移行後） | これを使う |
| `~/.sudo_pass` が無く `~/.env` に `ROOT_PASSWORD` がある | `~/.env` を使う（移行途中） |
| どちらも無い / `ROOT_PASSWORD` が空 | ブロック冒頭で `error: sudo 用パスワードが見つかりません…` で止まる（build は始まらない） |

---

## 5. 漏洩時の初動（D）

**値をローテーションする。値を報告文に転記しない。** 漏洩先（ログ・Issue・チャット・
スクリーンショット）の特定と、新しい値の発行を並行して行う。

### 5.1 対象ごとのローテーション

| 漏れたもの | ローテーション方法 | 副作用・注意 |
|---|---|---|
| sudo パスワード（`ubuntu`） | さくらのコントロールパネルまたは root で `passwd ubuntu` → `~/.sudo_pass` を新しい値に差し替え → `sudo_run true` で確認 | 旧値の `~/.env` 行も削除。Ansible の `vault_sudo_password` も更新 |
| 管理画面ユーザー（`admin2` 等） | `sudo bash script/rotate_admin_password.sh`（`/opt/agent-bank` で実行）→ 新しい値でログインして 302 を確認 | `/opt/agent-bank/.env` の `ADMIN_PASSWORD` も同時に更新される |
| `MYSQL_ROOT_PASSWORD` / `MYSQL_PASSWORD` | mysql コンテナ内で `ALTER USER ... IDENTIFIED BY '<新値>'` → `/opt/agent-bank/.env` を更新 → `sudo_run docker compose -f compose.production.yaml up -d` | `DATABASE_URL` も同じ値で組み立て直す |
| `secret_key_base` | `bin/rails secret` で再生成 → `.env` 更新 → `up -d` | 既存セッション・署名付き Cookie が無効になる（再ログイン） |
| `app_encryption_key` | 再生成は**最終手段** | 既存の暗号化済み Stripe キーが復号できなくなる（管理画面で再登録が必要） |
| `STRIPE_SECRET_KEY` / `STRIPE_WEBHOOK_SECRET` | Stripe Dashboard でキーをロールバック（ロール）し、Webhook の signing secret を再発行 → 管理画面で登録、`.env` も更新 | ロール後は旧キーが失効するため、反映まで決済が失敗する |
| SMTP パスワード / AWS キー / Freemius キー | 各プロバイダで再発行し `.env` を更新 → `up -d` | AWS は旧キーを無効化してから新キーを配る |

### 5.2 記録と再発防止

1. 「いつ・どのファイル・どのログ・どのキー」を、**値を墨消しして**記録する。
2. 漏洩先の削除・権限見直し（ログのローテーション、Issue/チャットの編集、
   スクリーンショットの削除）。
3. 原因のスクリプトを `bash script/check_secret_handling.sh` で点検し、
   再発する形（変数代入・`echo`・argv 渡し）を撲滅する。

---

## 6. 残リスク・今回のスコープ外

| 項目 | 状態 |
|---|---|
| sudoers の `NOPASSWD` 化（パスワード自体を無くす） | **スコープ外**（sudo の使い方 `sudo -S -p ""` は変えない） |
| `~/.env` が 664 だった期間の他ユーザー読み取り | 未検証。過去ログの確認と、必要なら sudo パスワードのローテーションを推奨 |
| すでにログ・Issue に残った値 | 値はこのリポジトリに記録しない。ログの保持期間と削除はオーナー判断 |
| `db_backup.sh` / `db_restore.sh` の `-p"$MYSQL_ROOT_PASSWORD"` | コンテナ内のシェル変数。ホスト側のシェル履歴・argv には出ないが、コンテナ内のプロセス一覧には出る（別 Issue の候補） |
| Ansible の `stdin:` 渡し | 設計上は argv に出ないが、`ansible-playbook -vvv` は詳細ログを出すため共有しない |
| ログの権限・ローテーション設定 | 未監査（`journalctl` / Caddy ログの保持と権限） |
