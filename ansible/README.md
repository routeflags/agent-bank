# Ansible 構成（本番 VPS の構成管理）

`script/vps_bootstrap.sh` で一度作った VPS（`153.126.189.79`）を、
**冪等に再適用できる形**で管理するための構成。Issue #121 の派生と、
本番で手作業した変更の収束（Issue #156 を含む）。

| playbook | 責務 | 触るもの |
|---|---|---|
| `playbooks/site.yml` | OS ベースライン + 秘密ファイルの収束 + マルウェア対策 | apt、Docker、UFW（22/80/443）、`~/.env` と `~/.sudo_pass`、ClamAV / rkhunter |
| `playbooks/app.yml` | アプリの反映 | rsync 転送、`.env`、Caddyfile の 1 行、`compose up`、ヘルス、スモーク |
| `playbooks/rotate_sudo.yml` | sudo パスワードのローテーション（**明示実行のみ**） | `ubuntu` の OS パスワード、`~/.sudo_pass` |

ロール（`roles_path = roles`、playbook からは `include_role` で呼ぶ）。

| role | 役割 | 呼び出し元 |
|---|---|---|
| `roles/secrets` | `~/.env` の権限、`~/.sudo_pass` の作成、`ROOT_PASSWORD` 行の削除、ローテーション | `site.yml`（タグ `secrets`）、`rotate_sudo.yml` |
| `roles/malware` | ClamAV（週次）と rkhunter（日次）、systemd timer、logrotate | `site.yml`（タグ `malware`） |

既存の `script/deploy_production.sh` / `compose.production.yaml` / `Caddyfile` の
**本体は変更しない**。手順をなぞるのではなく、同じ状態に収束させる。

---

## 1. 前提

- controller（手元の Mac）に `ansible-core` があること

  ```bash
  pipx install ansible-core      # 導入済みなら不要
  # playbooks/rotate_sudo.yml だけは passlib を使う（password_hash フィルタ）。
  # site.yml / app.yml には不要。
  pipx inject ansible-core passlib
  ansible --version            # 検証時の版: core 2.17.14
  ```

- VPS に SSH 鍵で入れること（`ssh ubuntu@153.126.189.79`）。
  `inventory/hosts.yml` に接続情報がある。
- コレクションは不要（`ansible-core` だけで動く。`synchronize` ではなく
  既存の `rsync` を `command` で呼んでいるため）。
- `ansible.cfg` が `vault_password_file = .vault_pass` を指しているため、
  `ansible/.vault_pass`（600・gitignore 済み）が無いと**どの playbook も
  起動できない**（`--syntax-check` でも同じ）。vault を使わない検証だけを
  したいときは環境変数で差し替える。

  ```bash
  ANSIBLE_VAULT_PASSWORD_FILE=/tmp/dummy-pass ansible-playbook playbooks/site.yml --syntax-check
  ```

---

## 2. 使い方

`ansible/` 直下で実行する。

```bash
cd ansible

# 1) OS ベースライン + 秘密ファイルの収束 + マルウェア対策
ansible-playbook playbooks/site.yml --check --diff
ansible-playbook playbooks/site.yml

# 2) アプリ反映（ドメイン未設定 = 現行の HTTP 運用のまま）
ansible-playbook playbooks/app.yml --check     # --diff は付けない（下の注意）
ansible-playbook playbooks/app.yml

# 3) ドメイン確定後（HTTPS 化）
ansible-playbook playbooks/app.yml \
  -e app_domain=example.com -e force_ssl=true

# 4) 一部だけ適用する（site.yml のタグ）
ansible-playbook playbooks/site.yml --tags secrets --check --diff
ansible-playbook playbooks/site.yml --tags malware  --check --diff

# 5) sudo パスワードのローテーション（明示。5 章を必ず読む）
ansible-playbook playbooks/rotate_sudo.yml -e rotate_sudo_confirm=true
```

リポジトリ直下から実行する場合は設定ファイルを明示する。

```bash
ANSIBLE_CONFIG=ansible/ansible.cfg ansible-playbook -i ansible/inventory \
  ansible/playbooks/app.yml
```

### よく使うスイッチ

| 変数 | 既定 | 意味 |
|---|---|---|
| `app_domain` | `""` | 空なら HTTP 運用。FQDN を入れると Caddy が自動 HTTPS |
| `force_ssl` | `false` | Rails の `force_ssl` + Cookie `secure`。**`app_domain` 必須**（誤設定は playbook が拒否） |
| `admin_allowed_ips` | `""` | 管理画面の IP 許可リスト（#120） |
| `app_build` | `true` | `docker compose build web` をやるか |
| `smoke_enabled` | `true` | `script/smoke_check.rb` を回すか |
| `os_upgrade` | `true` | apt の安全な更新をやるか |
| `ufw_enable` | `true` | UFW を触るか |
| `sudo_secrets_manage` | `true` | `~/.env` / `~/.sudo_pass` の収束をやるか |
| `sudo_pass_overwrite` | `false` | vault と `~/.sudo_pass` が食い違うとき上書きするか（既定は「せずに止まる」。`roles/secrets/defaults`） |
| `malware_enabled` | `true` | ClamAV / rkhunter を適用するか |

既定値は `inventory/group_vars/all/vars.yml`。ロール固有の調整値
（スキャン対象・スケジュール等）は `roles/*/defaults/main.yml`。

---

## 3. 秘密情報の扱い

- `inventory/group_vars/all/vault.yml`（**git 管理外**）に `vault_env` と
  `vault_sudo_password` を置き、`ansible-vault edit` で管理する。
  テンプレートは `inventory/group_vars/all/vault.example.yml`。
- `vault_sudo_password` は 1 つの値から 2 か所へ配られる（片方だけ更新すると破錠する）。

  | 使う場所 | 何に使うか |
  |---|---|
  | `ansible_become_password`（`vars.yml`） | playbook 内の sudo 昇格 |
  | `~/.sudo_pass`（`roles/secrets`） | `script/deploy_production.sh` の sudo（`script/lib/sudo_stdin.sh`） |

  **片方だけ更新すると sudo が通らなくなる。** ローテーションの手順は 5 章。
- `vault_env` に書いたキー**だけ**が `.env` に反映される。書いていない
  キーは現行値が残る（`lineinfile` は指定行のみ更新）。
- `.env` は **playbook が新規作成しない**。無ければエラーで止まる
  （秘密の正本を誤って空にしないため）。
- 秘密を扱うタスクには `no_log: true` を付けてある（`slurp` / `lineinfile` /
  `copy` / `user` / `command`）。`no_log` は**差分表示も抑止する**ので、
  `-v` や `--diff` を付けても値は画面に出ない。タスク名にも値を入れない。

---

> **`app.yml` に `--diff` は付けないこと。** `.env` を `lineinfile` で書き換える
> ため、`--diff` を付けると差分の前後行（DB パスワード等）が画面に出る。
> 差分確認は `--check`（diff なし）+ 反映後に
> `grep -E '^(APP_DOMAIN|FORCE_SSL)=' .env` で行う。
>
> `site.yml` は `--check --diff` を付けてよい。秘密を扱うタスクが `no_log`
> なので、差分が出るのは権限・ユニット定義・ログローテーションなど
> 秘密でないものだけ。

---

## 4. 秘密ファイルの収束（`site.yml` / タグ `secrets`）

`documents/ops/secret_handling.md` §3 の**手作業をそのまま ansible に置き換えた**もの。
作業者（オーナー）が ssh して `chmod` / `cp` / `grep -v` していた 3 つを、
何度流しても同じ結果になるタスクにした。

### やること

| タスク | 内容 | 対応する手作業 |
|---|---|---|
| `~/.env` の権限 | `0600`・所有者 `ubuntu` | §3.2 `chmod 600 ~/.env` |
| `~/.sudo_pass` | vault の値で `0600`・1 行（末尾改行 1 つ） | §3.3 awk + chmod |
| `~/.env` の `ROOT_PASSWORD` 行 | `^ROOT_PASSWORD=` の行だけ削除 | §3.5 |
| sudo の疎通確認 | `sudo -k -S -p '' true` を新しい値で実行 | §3.4 |

### 設計の意図

- **値は vault からのみ取る。`~/.env` からコピーしない。** 事故の原因は
  「同じ秘密が 2 か所にあったこと」だったので、収束の向きを一方通行にする。
- **`~/.env` は行の削除しかしない。** `lineinfile` なのでファイル全体を
  書き換えず、他のキーはそのまま残る。
- **食い違ったら止まる。** 既存の `~/.sudo_pass` が vault と一致しない場合、
  書き換えずに `assert` で停止する（vault が古いまま書き換えると sudo が
  通らなくなり、deploy も ansible も動かなくなる）。意図して上書きするときだけ
  `-e sudo_pass_overwrite=true`。
- **消すのは最後。** `ROOT_PASSWORD` 行の削除は、新しい `~/.sudo_pass` で
  sudo が通ることを確認した**後**。確認に失敗したら書いた `~/.sudo_pass` を
  削除して（= `~/.env` のフォールバックに戻して）止まる。
  新しい値が正しいかは、この疎通確認でしか分からない。
- **副作用**: 疎通確認の `sudo -k` で sudo のタイムスタンプが無効化されるので、
  直後の `become` タスクは vault の値で認証し直す（その値が正しいことは
  直前の疎通確認で確かめている）。

### 実行と確認

```bash
cd ansible
ansible-playbook playbooks/site.yml --tags secrets --check --diff   # ドライラン
ansible-playbook playbooks/site.yml --tags secrets                  # 適用
```

サーバー側で確認する（値は表示しない）。

```bash
ssh ubuntu@153.126.189.79 '
  stat -c "%a %n" ~/.env ~/.sudo_pass
  printf "ROOT_PASSWORD 行: "; grep -c "^ROOT_PASSWORD=" ~/.env || true
'
# => 600 /home/ubuntu/.env
#    600 /home/ubuntu/.sudo_pass
#    ROOT_PASSWORD 行: 0
```

```bash
ssh ubuntu@153.126.189.79 'cd /opt/agent-bank && . ./script/lib/sudo_stdin.sh && sudo_run true && echo "sudo OK（.sudo_pass で通った）"'
```

### 冪等性の根拠（2 回目は changed にならない）

| タスク | なぜ 2 回目が changed にならないか |
|---|---|
| `file`（`~/.env` の 0600） | 既に 0600 なら何もしない |
| `copy`（`~/.sudo_pass`） | 内容のチェックサム比較。同じなら書かない |
| `lineinfile` `state=absent` | 該当行が無ければ `changed=false` |
| `sudo -k ... true` | `changed_when: false` |
| 既存値の比較 | 一致すれば `copy` のブロックごとスキップ |

---

## 5. sudo パスワードのローテーション（`playbooks/rotate_sudo.yml`）

**site.yml には含めていない。** パスワード変更は「状態の収束」ではなく
不可逆な操作なので、明示実行の専用 playbook に分けてある。

### 実行しない条件

- `-e rotate_sudo_confirm=true` が無い（playbook が拒否する）
- `--check` を付けている（playbook が拒否する）
- controller に `passlib` が無い（`password_hash` に必要。playbook が変更前に止まる）
- デプロイの最中、`site.yml` / `app.yml` の実行中
- vault を開けない（`ansible/.vault_pass` が無い、パスワードを忘れた）

### 手順

```bash
cd ansible

# 1) ローテーション（新しい値を生成 → OS パスワード変更 → ~/.sudo_pass 更新 → 疎通確認）
ansible-playbook playbooks/rotate_sudo.yml -e rotate_sudo_confirm=true

# 2) vault を新しい値へ（表示される手順どおりに）
ansible-vault edit inventory/group_vars/all/vault.yml   # vault_sudo_password を差し替える
ansible-vault view inventory/group_vars/all/vault.yml   # 差し替わったことを確認（画面に残さない）

# 3) 収束が通ること・差分が無いことを確認
ansible-playbook playbooks/site.yml --tags secrets --check --diff

# 4) 生成した平文を消す（次回のローテーションで新しい値を作るため）
rm -f .secrets/sudo-pass-ubuntu.txt
```

### 内部の順序（失敗しても sudo を失わないため）

| # | 処理 | 失敗したらどうなるか |
|---|---|---|
| 1 | `lookup('password', ...)` で新しい値を用意（controller の `.secrets/`、0700/0600） | 何も変わらない |
| 2 | `user` モジュールで `ubuntu` のパスワードを crypt ハッシュで設定 | `~/.sudo_pass` は**旧値のまま**なので deploy は動き続ける |
| 3 | `~/.sudo_pass` を新値で上書き（ubuntu 所有なので sudo 不要） | `.secrets/` のファイルが復旧用の唯一の値 |
| 4 | `sudo -k -S -p '' true` で疎通確認 | 同上（手順 5 の復旧へ） |
| 5 | `~/.env` の `ROOT_PASSWORD` 行を削除（あれば） | 旧フォールバックが残るだけ（無害） |

2→3 の間だけが「OS パスワードは新値・ファイルは旧値」になる。3 は昇格を
必要としない（`become: false`）ので、ここで sudo のパスワードを聞き直されない。

### 生成した平文の置き場

| 場所 | 中身 | 扱い |
|---|---|---|
| `ansible/.secrets/sudo-pass-ubuntu.txt` | 生成した平文（1 行） | **gitignore 済み**・0700 のディレクトリ・0600。vault 更新後に削除する |
| `inventory/group_vars/all/vault.yml` | `vault_sudo_password`（暗号化） | 恒久的な正本。gitignore 済み |

`lookup('password')` は「ファイルが無ければ生成・あれば同じ値を返す」ので、
**同じファイルがある間は何度流してもパスワードは変わらない**（＝冪等）。
値を変えたいときは 4) でファイルを消してから実行する。

### vault の運用手順（`ansible-vault encrypt`）

```bash
cd ansible

# 初回だけ: テンプレートから作って中身を埋める
cp inventory/group_vars/all/vault.example.yml inventory/group_vars/all/vault.yml
chmod 600 inventory/group_vars/all/vault.yml
$EDITOR inventory/group_vars/all/vault.yml

# 平文で置いたファイルを暗号化する（以後は ansible-vault edit で編集する）
ansible-vault encrypt inventory/group_vars/all/vault.yml

# 確認（値を画面に出さないなら head でヘッダだけ見る）
head -1 inventory/group_vars/all/vault.yml     # => $ANSIBLE_VAULT;1.1;AES256
```

- 復号パスワードは `ansible/.vault_pass`（600・gitignore 済み）か
  `--ask-vault-pass`。`ansible.cfg` は前者を既定にしている。
- **vault のパスワードを忘れると `~/.sudo_pass` を再生成できない**（正本が
  読めなくなる）。パスワード管理側に必ず控える。

### ロールバック

| 症状 | 対処 |
|---|---|
| 手順 2 で失敗（パスワードは旧値のまま） | 何もしなくてよい。原因を直して再実行 |
| 手順 3 で失敗（OS は新値・ファイルは旧値） | 同じコマンドを再実行する。`.secrets/` の値が同じなので 3 からやり直せる |
| vault を更新し忘れて `site.yml` が止まった | `ansible-vault edit` で vault を新値に更新 → `site.yml --tags secrets` |
| 新値が分からなくなった | さくらの VPS のコンソールから `passwd ubuntu` で新しい値を設定 → vault をその値に更新 → `ansible-playbook playbooks/site.yml --tags secrets -e sudo_pass_overwrite=true`（`~/.sudo_pass` を作り直し、sudo の疎通まで確認する） |
| 旧値に戻したい | コンソールで `passwd ubuntu` を旧値に → vault も旧値に戻す → 上と同じ `-e sudo_pass_overwrite=true` で再収束 |

`~/.env` の `ROOT_PASSWORD` 行は収束で消えるが、`git` 履歴や他のどこにも
値を戻す手段として残していない。**値の控えは vault とパスワード管理だけ。**

---

## 6. マルウェア対策（Issue #156 / タグ `malware`）

`jimlux/ansible` の `roles/malware`（RHEL 9 + EPEL + cron + 通知スクリプト）を
Ubuntu 26.04 向けに移植したもの。差分は次のとおり。

| 元（RHEL 9） | 移植後（Ubuntu） |
|---|---|
| `dnf` + EPEL | `apt` |
| `cron` | `systemd` timer（`systemctl list-timers` で状態が見える） |
| `/etc/freshclam.conf` を編集 | Ubuntu の既定（`/etc/clamav/`）のまま。ミラーは触らない |
| メール通知スクリプト | ユニットの失敗（`systemctl --failed`）+ ログ |
| `/dev/shm` を `noexec` | **適用しない**（下記） |

### 入れるもの・入れないもの

| パッケージ | 入れる | 理由 |
|---|---|---|
| `clamav` | ✅ | `clamscan`（オンデマンドスキャン）を使う |
| `clamav-freshclam` | ✅ | シグネチャの自動更新。常駐するが消費は小さい |
| `clamav-daemon` | ❌ | シグネチャ DB を常時メモリに展開して数百 MB を保持する。本番は **メモリ 1.9GB（うち約 1.0GB 使用中）** で、web / db / redis と同居しているため常駐させない。`clamscan` を週次で起動すれば、DB を読むのはスキャン中だけになる |

`apt` には `install_recommends: false` を付けている（1.9GB の箱で不要な常駐・
大型の依存を増やさないため）。なお `clamav-daemon` は現行の Ubuntu の apt では
`clamav` / `clamav-freshclam` の依存にも推奨にも入らない（実際に確認した）。
それでも入ってしまった場合は停止して自動起動を外す（常駐させない方針）。

### 定期実行（systemd timer）

| timer | スケジュール | 中身 | ログ |
|---|---|---|---|
| `agent-bank-clamav-scan.timer` | 週次 **日曜 4:30**（+0〜30 分のゆらぎ） | `agent-bank-clamav-scan.service` → `/usr/local/sbin/agent-bank-clamav-scan.sh` | `/var/log/agent-bank/clamav-scan.log` |
| `agent-bank-rkhunter-check.timer` | 日次 **5:10**（+0〜10 分のゆらぎ） | `agent-bank-rkhunter-check.service` → `/usr/local/sbin/agent-bank-rkhunter-check.sh` | `/var/log/agent-bank/rkhunter-check.log` |

どちらも `Persistent=true`（停止していた分は起動後に 1 回だけ取り戻す）。
ログは `/etc/logrotate.d/agent-bank-malware` で週次・8 世代・圧縮。

> **適用直後に 1 回走る。** `Persistent=true` のタイマーは、まだ一度も
> 実行していない状態で有効化すると即時発火する（取りこぼしの取り戻し）。
> つまり `site.yml` を流した直後に週次スキャンが 1 回走うる。メモリは
> `MemoryMax` で 900M に制限され、アプリは追い出されないが、避けたい
> 時間帯なら `site.yml --tags secrets` を先に流し、`--tags malware` を夜間に流す。
> 走ってしまった場合の停止: `sudo systemctl stop agent-bank-clamav-scan.service`。

### スキャン対象と除外

| 変数 | 既定 |
|---|---|
| `malware_scan_paths` | `/opt/agent-bank/public`、`/opt/agent-bank/storage`、`/opt/agent-bank/production/public`、`/opt/agent-bank/production/storage` |
| `malware_exclude_dirs` | `node_modules` `.git` `vendor` `tmp` `log` `cache`（`--exclude-dir`） |
| `malware_scan_action` | `--move`（検知したファイルを検疫へ移動） |
| `malware_quarantine_dir` | `/var/lib/clamav-quarantine`（0700・root） |

**存在しないパスは `stat` で判定してスキップする**（`failed_when: false` で
握りつぶさない）。現在の VPS は `/opt/agent-bank` 直下に `public` がある
レイアウトなので、`production/` 配下の 2 つはスキップされる。実レイアウトが
違う場合は変数で上書きする。

```bash
ansible-playbook playbooks/site.yml --tags malware \
  -e '{"malware_scan_paths": ["/opt/agent-bank/public", "/opt/agent-bank/storage"]}'
```

### 検知したときの動き

1. 該当ファイルを `/var/lib/clamav-quarantine` へ移動（`--move`）。
2. スクリプトが終了コード 1 を返し、**ユニットが failed になる**。
3. `systemctl --failed` とログで気づく（メールは送らない）。
4. rkhunter は警告があると `agent-bank-rkhunter-check.service` を failed にする。
   初回は環境由来の警告（syslog 不在、`PermitRootLogin` の不一致など）が出うる。
   ログを見て `malware_ssh_permit_root_login` などの変数で潰す。

```bash
systemctl list-timers 'agent-bank-*'
systemctl --failed
sudo tail -50 /var/log/agent-bank/clamav-scan.log
sudo ls -l /var/lib/clamav-quarantine
```

`clamscan` の終了コードは 0=検知なし / 1=検知あり / 2 以上=異常終了。
2 以上も failed にする（黙って「検知 0」にならないようにするため）。

### 手動で 1 回だけ走らせる

```bash
# ClamAV（週次分を前倒しで実行）
sudo systemctl start agent-bank-clamav-scan.service
sudo journalctl -u agent-bank-clamav-scan.service -n 30
sudo tail -30 /var/log/agent-bank/clamav-scan.log

# rkhunter（日次分を前倒しで実行。設定ミスはここで分かる）
sudo systemctl start agent-bank-rkhunter-check.service
sudo tail -60 /var/log/agent-bank/rkhunter-check.log
```

### Ubuntu 固有の注意（実機のパッケージで確認したこと）

| 事実 | 対応 |
|---|---|
| `clamav-daemon` は `clamav` / `clamav-freshclam` の依存にも推奨にも入らない | ロールは念のため停止もする（入っていた場合のみ） |
| `/etc/rkhunter.conf` の既定 `WEB_CMD="/bin/false"` は**引用符付き**で、rkhunter が `Relative pathname` として拒否し `--update` が必ず失敗する | `WEB_CMD=`（空＝wget/curl の自動検出）に直す |
| 同ファイルは同じキーの例示行を複数含む（`WEB_CMD` は 4 行） | `lineinfile` の正規表現は `^KEY=`（有効行のみ）にし、無いキーだけ EOF に追記する |
| `rkhunter --update` はネットワークとミラー次第で失敗しうる | 失敗しても **warn をログに残して `--check` は続行**する（検査を止めない） |
| `ALLOW_SSH_ROOT_USER` が sshd と不一致だと毎日警告が出る | `malware_ssh_permit_root_login`（既定 `prohibit-password`）を `sshd -T \| grep permitrootlogin` の値に合わせる |
| `/etc/default/rkhunter` の `CRON_DAILY_RUN` は既定で空（cron は元から走らない） | timer に一本化するため空のまま固定（変わらなければ `changed 0`） |

### メモリの上限

`clamscan` はシグネチャ DB を丸ごとメモリに載せる。アプリを巻き込まないよう、
スキャンのユニットに `MemoryMax=900M` を付けている（超えたらスキャンだけが
OOM で落ちる）。`Nice=10` / `IOSchedulingClass=idle` で他の処理を優先する。

### `/dev/shm` の `noexec` は適用しない

jimlux（RHEL 9）は `/dev/shm` を `noexec,nosuid,nodev` で再マウントしているが、
この構成では**やらない**。Docker がコンテナへ `/dev/shm` を tmpfs で渡し、
ホスト側の `noexec` がコンテナ側にも伝播する。Rails や JIT・ヘッドレス
ブラウザ系の処理が `/dev/shm` から実行ファイルを起動できなくなり、実機検証
なしに切り替えるとアプリ停止に直結するため。代わりに「`noexec` になって
**いない**こと」を毎回検査し、手作業で入れた変更を検知する。

### ロールバック

```bash
# 1) 定期実行を止める
sudo systemctl disable --now agent-bank-clamav-scan.timer agent-bank-rkhunter-check.timer
sudo systemctl disable --now clamav-freshclam

# 2) 配置物を消す
sudo rm -f /etc/systemd/system/agent-bank-{clamav-scan,rkhunter-check}.{service,timer} \
           /usr/local/sbin/agent-bank-clamav-scan.sh \
           /usr/local/sbin/agent-bank-rkhunter-check.sh \
           /etc/logrotate.d/agent-bank-malware
sudo systemctl daemon-reload

# 3) パッケージを消す（検疫ファイルとログは残す）
sudo apt-get purge -y clamav clamav-freshclam rkhunter
```

検疫ディレクトリ（`/var/lib/clamav-quarantine`）とログは**消さずに残す**
（何を検知したかの証跡になる）。

---

## 7. 実行順序と、実行してはいけないタイミング

### 順序

```bash
cd ansible
ansible-playbook playbooks/site.yml --check --diff   # 1. 差分確認
ansible-playbook playbooks/site.yml                  # 2. 適用
ansible-playbook playbooks/app.yml --check           # 3. アプリの差分確認
ansible-playbook playbooks/app.yml                   # 4. 適用
```

`site.yml` を先に流すのは、`~/.sudo_pass` が正しい状態になってから
`app.yml`（および `script/deploy_production.sh`）を動かすため。

### 実行してはいけないタイミング

| やってはいけないこと | 理由 |
|---|---|
| `app.yml` に `--diff` | `.env` の前後行（秘密）が画面に出る |
| `site.yml` と `app.yml` の同時実行 | `rsync --delete` と `.env` / Caddyfile の書き換えが競合する |
| デプロイ中の `rotate_sudo.yml` | 途中で sudo が通らなくなり、デプロイが中途半端に止まる |
| `rotate_sudo.yml` を `--check` で | 変更を検証できない（playbook が拒否する） |
| vault を更新せずに `site.yml` を再実行（ローテーション直後） | `~/.sudo_pass` と vault が食い違う。ただし `assert` が止めるので sudo は壊れない |
| `--tags malware` だけを、apt の更新前の状態で | 古いキャッシュで失敗しうる（ロール側で `cache_valid_time` を付けているが、失敗したら `site.yml` を通しで流す） |

### 初回の `site.yml` は時間がかかる

ClamAV のシグネチャ（数百 MB）の初回ダウンロードを待つため、**5〜15 分**
かかることがある（最長 15 分待って止まる）。2 回目以降は待たない。

さらに、適用直後に週次スキャンが 1 回走る（6 章の注意）。実行時間を避けたい
時間帯なら、`--tags secrets` → `--tags malware` の 2 回に分けて流す。

---

## 8. Caddyfile の付け外し（重要）

リポジトリの `Caddyfile` は `http://{$APP_DOMAIN:localhost} {` で HTTP 固定の方針を
維持している。そして `app.yml` の最初のタスクが `rsync --delete` でコードを
転送するので、**転送のたびに VPS の Caddyfile は HTTP 形に戻る**。

そこで `app.yml` は転送の直後に 1 行だけ差し替える。

| `app_domain` | Caddyfile のサイトアドレス行 | 結果 |
|---|---|---|
| `""` | `http://{$APP_DOMAIN:localhost} {` | 現行どおり HTTP |
| `example.com` | `{$APP_DOMAIN:localhost} {` | Caddy が TLS 証明書を自動取得し HTTP→HTTPS に 308 |

`-e app_domain=...` を外して再実行すれば HTTP 形に戻る（冪等）。

---

## 9. 本番で実行する前に（`--check --diff`）

**本番 VPS には、このブランチの内容をまだ適用していない。** 適用は次の順で行う。

```bash
cd ansible

# 0) 疎通と、当てる内容の確認
ansible -m ping app
ansible-playbook playbooks/site.yml --list-tasks

# 1) 秘密ファイルの収束だけを先に確認（差分が「0600」と「1 行削除」だけか）
ansible-playbook playbooks/site.yml --tags secrets --check --diff

# 2) マルウェア対策の差分（パッケージ・ユニット・ログローテーション）
ansible-playbook playbooks/site.yml --tags malware --check --diff

# 3) 全体（UFW の差分が想定どおり＝既存ルールを消さないこと）
ansible-playbook playbooks/site.yml --check --diff

# 4) 本適用
ansible-playbook playbooks/site.yml

# 5) 2 回目が「changed 0」になることを確認（冪等性の実機確認）
ansible-playbook playbooks/site.yml
```

`--check` で見るべき点:

- `~/.env` の差分が **mode の `0600`** だけで、内容の差分が出ないこと
- `~/.sudo_pass` が「作成」または「無変化」で、**中身が表示されない**こと
  （`no_log` により `censored` になる）
- `ROOT_PASSWORD` 行の削除が「1 行削除」だけであること
- `ufw` が既存ルールを消さず、`22/80/443` の許可だけであること
- ClamAV / rkhunter のパッケージが「新規導入」、timer が「作成」であること

---

## 10. 検証の記録（本番未適用）

手元（macOS / ansible-core 2.17.14）で実施したもの。

```bash
cd ansible
ansible-playbook playbooks/site.yml        --syntax-check   # OK
ansible-playbook playbooks/app.yml         --syntax-check   # OK
ansible-playbook playbooks/rotate_sudo.yml --syntax-check   # OK
ansible-inventory --list                                     # OK
```

`include_role`（動的）は `--syntax-check` では読まれないため、`roles/*/tasks`
は静的な `import_role` を使った検証用 playbook でも解析済み。

追加で、テンプレートの描画と生成物の検証をした（ローカルのみ）。

```bash
# 描画（描画先は /tmp。リモートには触らない）
ansible-playbook -i localhost, render.yml   # templates/*.j2
bash -n <描画した clamav-scan.sh>            # OK
bash -n <描画した rkhunter-check.sh>         # OK

# clamscan をスタブにして終了コードの扱いを確認
#   rc=0 -> スクリプト exit 0
#   rc=1（検知）    -> exit 1
#   rc=2（異常終了） -> exit 1
#   存在しないパスは skip され、ログに理由が出る
#   rc=2 のときログに `ERROR: ... （target=...）` が残る
```

`roles/secrets` は **localhost で実際に実行**して確かめた（`sudo` はスタブ）。

| シナリオ | 結果 |
|---|---|
| 初回（`~/.env` 664・`ROOT_PASSWORD` あり・`~/.sudo_pass` なし） | `0600`/`0600`/1 行、他のキー（`FOO` `MYSQL_PASSWORD`）は残存、`ROOT_PASSWORD` 行は 0 |
| 2 回目 | `changed=0`（冪等） |
| vault と `~/.sudo_pass` が不一致 | 書き換えずに停止し、ファイルは旧値のまま |
| sudo が通らない値 | `~/.sudo_pass` を削除して停止（`ROOT_PASSWORD` 行は残る） |
| `-v` 出力 | 秘密の値の出現 0 件 |

Ubuntu の実パッケージに対する確認（Docker 上の `ubuntu:24.04`。本番には触れていない）:

- `clamav` / `clamav-freshclam` / `rkhunter` の導入と `/usr/bin/clamscan` の存在
- `clamav-daemon` は依存にも推奨にも入らない（`install_recommends` の有無で同じ）
- `/etc/rkhunter.conf` の `WEB_CMD` は 4 行マッチし、既定の引用符付き値では
  `rkhunter --update` が `Relative pathname` で失敗する
- `WEB_CMD=`（空）+ `curl` なら設定検証を通り、実際にダウンロードを試みる
- `logrotate --debug <単一ファイル>` が通る（ロールの検証タスクと同じ形）
- 追記した `MAIL-ON-WARNING=` `APPEND_LOG=1` `ALLOW_SSH_ROOT_USER=prohibit-password`
  を rkhunter が設定エラーにしない


`ansible-lint` は**導入していない**（このリポジトリの依存を増やさない方針）。

### 実機でしか確認できないこと（未実施）

- `systemd-analyze verify` によるユニット定義の検証（サーバー上で実施）
- freshclam の初回ダウンロード時間と、`MemoryMax` が実際に効くか
- rkhunter の初回 `--propupd` と日次チェックの所要時間（3 vCPU）
- SSH 越しの `sudo -k -S -p '' true` が想定どおり通るか（`~/.sudo_pass` の収束時）
- 2 回目の `site.yml` が `changed=0` になること（冪等性）

---

## 11. ドメイン確定後の手順

オーナー向けの手順書は [`documents/guides/domain_setup.md`](../documents/guides/domain_setup.md)。
ドメイン取得 → DNS → パケットフィルタ → `app_domain` 指定で反映 → `force_ssl=true`、の順。

---

## 12. 既知の制限

- Docker の導入は Ubuntu の `docker.io` + `docker-compose-v2`。Docker 公式リポジトリ
  （最新版）は使わない。既に Docker が入っていれば何もしない。
- UFW は「許可を足す」だけで、削除・`reset` はしない（SSH 締め出し防止）。
- `docker compose` は `command` で呼んでいるので `--check` では実行されない
  （表示だけ）。実際の差分確認は `--diff` と `docker compose config` を併用する。
- `roles/secrets` は `~/.env` と `~/.sudo_pass` だけを見る。`/opt/agent-bank/.env`
  （アプリの秘密）は `app.yml` の担当で、こちらは権限を触らない。
- マルウェア対策のスキャン対象は**アプリのアップロード領域だけ**。`/home` や
  `/tmp` は対象外（jimlux 版は含めていたが、1.9GB / 3 vCPU では週次で
  終わらないため外した）。必要なら `malware_scan_paths` に足す。
- `ansible-lint` は未導入。lint ルールではなく README とレビューで担保している。
- `vault_sudo_password` の更新は人手（playbook は vault を書き換えない）。
  書き忘れは `site.yml` の `assert` が止める。
- メール通知は無い。検知は `systemctl --failed` とログで見る。

