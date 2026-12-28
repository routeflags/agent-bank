# Ansible 構成（本番 VPS の構成管理）

`script/vps_bootstrap.sh` で一度作った VPS（`153.126.189.79`）を、
**冪等に再適用できる形**で管理するための構成。Issue #121 の派生と、
本番で手作業した変更の収束（Issue #156 / #181 を含む）。

## この構成の立場（Issue #181）

**「IaC と実態のどちらに寄せるか」を選ばない。実態（いま動いているサーバー）を
ansible で再現できる状態にする。**

- 実態に合わせて ansible を書く（縮小・理想化をしない）。
- 実態が望ましくない箇所は、**隠さず ansible に明示したうえで**
  「望ましくない理由」と「将来こう直す」をコードのコメントに残す。
- 実態と違うまま残した点・未対応事項は 17 章に一覧にする（勝手に導入しない）。

| playbook | 責務 | 触るもの |
|---|---|---|
| `playbooks/site.yml` | OS 実態の再現 + 秘密ファイルの収束 + マルウェア対策 + ログの保持上限 | apt、chrony、タイムゾーン、swap、unattended-upgrades、docker-ce、UFW、SSH、fail2ban、バックアップ cron、journald と rsyslog の保持上限、`~/.env` と `~/.sudo_pass`、ClamAV / rkhunter |
| `playbooks/app.yml` | アプリの反映 | rsync 転送、`.env`、Caddyfile、`compose build/up`、`REVISION`、ヘルス、スモーク |
| `playbooks/rotate_sudo.yml` | sudo パスワードのローテーション（**明示実行のみ**） | `ubuntu` の OS パスワード、`~/.sudo_pass` |

ロール（`roles_path = roles`、`site.yml` から `roles:` / `import_role` で呼ぶ）。

| role | 役割 | 呼び出し元 |
|---|---|---|
| `roles/common` | apt、タイムゾーン（Asia/Tokyo）、chrony、2GiB swap、unattended-upgrades | `site.yml`（タグ `common`） |
| `roles/docker` | docker-ce 系を公式リポジトリ（keyring + deb822）から導入 | `site.yml`（タグ `docker`） |
| `roles/security` | UFW（22/80/443）と SSH の明示化（drop-in + `SSHD_OPTS`）と fail2ban（#182） | `site.yml`（タグ `security` / `fail2ban`） |
| `roles/backup` | `/etc/cron.d/agent-bank-backup` と logrotate | `site.yml`（タグ `backup`） |
| `roles/logging` | journald の保持上限（180 日 / 2G）と rsyslog の logrotate（26 週）（#184） | `site.yml`（タグ `logging`） |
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
- **sudo は NOPASSWD**（`roles/security` が `/etc/sudoers.d/90-agent-bank-nopasswd` を置く）。
  参照実装（jimlux）と同じ方式。ansible の become は sudo のプロンプト検出に
  頼るが、このサーバーの sudo 出力とは喋合わず
  `Timeout (12s) waiting for privilege escalation prompt` で失敗するため
  （Issue #181）。`~/.sudo_pass` は `script/deploy_production.sh` 用に残している
  （NOPASSWD なら空でも通るが、sudoers を戻したときの保險として維持）。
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

# 1) OS 実態の再現 + 秘密ファイルの収束 + マルウェア対策
ansible-playbook playbooks/site.yml --check --diff
ansible-playbook playbooks/site.yml

# 2) アプリ反映
ansible-playbook playbooks/app.yml --check     # --diff は付けない（下の注意）
ansible-playbook playbooks/app.yml

# 3) 一部だけ適用する（site.yml のタグ）
ansible-playbook playbooks/site.yml --tags common   --check --diff
ansible-playbook playbooks/site.yml --tags docker   --check --diff
ansible-playbook playbooks/site.yml --tags security --check --diff
ansible-playbook playbooks/site.yml --tags fail2ban --check --diff
ansible-playbook playbooks/site.yml --tags backup   --check --diff
ansible-playbook playbooks/site.yml --tags logging  --check --diff
ansible-playbook playbooks/site.yml --tags secrets  --check --diff
ansible-playbook playbooks/site.yml --tags malware  --check --diff

# 4) sudo パスワードのローテーション（明示。5 章を必ず読む）
ansible-playbook playbooks/rotate_sudo.yml -e rotate_sudo_confirm=true
```

リポジトリ直下から実行する場合は設定ファイルを明示する。

```bash
ANSIBLE_CONFIG=ansible/ansible.cfg ansible-playbook -i ansible/inventory \
  ansible/playbooks/app.yml
```

> **タグについて（2026-12 修正）。** 以前は `roles/secrets` / `roles/malware` を
> `include_role`（動的）で呼んでいたため、`--tags secrets` を付けても
> **中のタスクが 1 つも実行されなかった**（タグは動的 include の先まで継承
> されない。2.17 / 2.22 の両方で再現）。現在は `import_role`（静的）にしてある。
> `--tags malware --list-tasks` で 29 タスクが見えることで確かめられる。

### よく使うスイッチ

| 変数 | 既定 | 意味 |
|---|---|---|
| `app_domain` | `rakuichi-rakumon.jp` | Caddy のサイトアドレス。空にすると HTTP 運用に戻る |
| `force_ssl` | `true` | Rails の `force_ssl` + Cookie `secure`。**`app_domain` 必須**（誤設定は playbook が拒否） |
| `admin_allowed_ips` | `""` | 管理画面の IP 許可リスト（#120）。**未対応事項**（17 章） |
| `app_build` | `true` | `docker compose build web worker` をやるか |
| `smoke_enabled` | `true` | `script/smoke_check.rb` を回すか |
| `os_upgrade` | `true` | apt の安全な更新をやるか（実態は未適用 24 件・reboot-required） |
| `os_swap_enable` | `true` | `/swapfile`（2GiB）を用意するか |
| `os_unattended_upgrades_enable` | `true` | unattended-upgrades を有効にするか |
| `ufw_enable` | `true` | UFW を触るか |
| `fail2ban_ignoreip` | `[]` | BAN しない IP（リスト）。既定は空（10 章） |
| `log_retention_days` | `180` | ログを残す最低日数（#184）。週次の logrotate は自動で切り上げ（11 章） |
| `sudo_secrets_manage` | `true` | `~/.env` / `~/.sudo_pass` の収束をやるか |
| `sudo_pass_overwrite` | `false` | vault と `~/.sudo_pass` が食い違うとき上書きするか（既定は「せずに止まる」。`roles/secrets/defaults`） |
| `malware_enabled` | `true` | ClamAV / rkhunter を適用するか |

スイッチは `inventory/group_vars/all/vars.yml`。ロール固有の調整値
（タイムゾーン、swap サイズ、SSH の値、バックアップの時刻など）は
`roles/*/defaults/main.yml`。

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

### `--check` での挙動

`--check` では `apt` が実導入しないため、導入後にしか存在しないものを触るタスク
（`freshclam` の起動、`/var/lib/clamav` の確認、`/etc/rkhunter.conf` の編集、
logrotate の検証、timer の起動）は `when: not ansible_check_mode` で外してある。
理由はそれぞれのタスクのコメントに書いた。外さないと、未導入のホストに
`--check` を流したときに「対象ファイルが無い」で止まる（実際に踏んだ）。

ClamAV の DB 待ち（`until` + 45 回×20 秒）も同じ理由で外している。
外さないとドライランが 15 分待ってしまう。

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

## 7. OS 実態の再現（Issue #181 / タグ `common` `docker` `security` `backup`）

本番サーバーで実測した状態（Issue #181 の棚卸し）を、そのまま ansible で作れる
ようにしたもの。**理想化していない**ので、`--check --diff` の差分は
「実態とのずれ」ではなく「まだ ansible で管理していなかった分」になる。

```mermaid
flowchart TD
    A["site.yml"] --> B["common: apt / Asia-Tokyo / chrony / swap 2GiB / unattended-upgrades"]
    A --> C["docker: keyring → deb822 → docker-ce 系"]
    A --> D["security: UFW 22/80/443 + SSH の明示化 + fail2ban"]
    A --> E["backup: cron.d + logrotate"]
    A --> F["secrets: ~/.env / ~/.sudo_pass"]
    A --> G["malware: ClamAV / rkhunter"]
    A --> H["logging: journald 180 日 / 2G + rsyslog の logrotate 26 週"]
```

### 実測 → どこで再現しているか

| 実測（2026-12） | 再現する場所 | 備考 |
|---|---|---|
| Ubuntu 26.04（resolute） | `site.yml` の assert + `docker_suite` | 他 OS は対象外 |
| Docker は docker-ce 系（`5:29.x-1~ubuntu.26.04~resolute`）、公式リポジトリ `/etc/apt/sources.list.d/docker.sources` + `/etc/apt/keyrings/docker.asc` | `roles/docker` | `docker.io` 分岐は削除。deb822 を実態同等の形で持つ |
| Compose プラグイン v5.x（`docker compose`） | `roles/docker` | `docker-compose-plugin` |
| chrony 有効 / systemd-timesyncd 未導入 | `roles/common` | timesyncd は「入っていたら止める」だけ（実態は未導入なので何もしない） |
| タイムゾーン Asia/Tokyo（`/etc/localtime`） | `roles/common` | 26.04 に `/etc/timezone` は無い |
| `/swapfile` 2GiB + `/etc/fstab` 1 行 | `roles/common`（`tasks/swap.yml`） | 作成・有効化・fstab を別々に冪等化 |
| unattended-upgrades 有効・自動再起動なし・旧カーネル自動削除なし | `roles/common`（`tasks/unattended.yml`） | `20auto-upgrades` + `99lamprey-unattended-upgrades` |
| UFW 22/80/443 のみ許可・incoming deny | `roles/security`（`firewall.yml`） | **既存ルールは消さない**（既存挙動を維持） |
| SSH は Ubuntu 既定 + `/etc/default/ssh` の `SSHD_OPTS` 1 行でパスワード認証を無効化 | `roles/security`（`ssh.yml`） | 9 章 |
| `/etc/cron.d/agent-bank-backup`（毎日 18:00 / KEEP=14） | `roles/backup` | 8 章 |
| `/etc/logrotate.d/agent-bank-backup`（weekly / 26 / compress / copytruncate） | `roles/backup` | 8 章。#184 で 8 → 26 週（11 章） |
| journald は期間上限なし・`SystemMaxUse` は既定（≒9.9GB） | `roles/logging` | 実態をそのまま再現せず、#184 で 180 日 / 2G に絞る（11 章） |
| web は `127.0.0.1:3000`、mysql / redis 非公開、公開は Caddy の 80/443 | `compose.production.yaml`（変更しない） | 既存のまま |
| `/etc/docker/daemon.json` は無い（既定） | 何もしない | `roles/docker` は stat して「実態は無い」と表示するだけ |

### 冪等性の根拠（2 回目は changed 0）

「状態を見てから変える」（`stat` / `command` + `changed_when`）と
「同じ内容なら書かない」（`template` / `copy` / `lineinfile`）だけを使い、
`ufw reset` や無条件の `--force` は使っていない。

| タスク | 2 回目が changed にならない理由 |
|---|---|
| `apt update_cache` + `cache_valid_time: 3600` | キャッシュが新しいうちは何もしない |
| `apt upgrade: safe` | 適用済みなら 0 件（`--check` では「適用予定」を表示する） |
| タイムゾーン | `timedatectl show -p Timezone` の現在値と比較し、違うときだけ `set-timezone` |
| chrony 導入・有効化 | `apt state: present` / `systemd enabled+started` |
| swapfile 作成 | `command` + `creates`（存在すれば実行しない） |
| swapfile の権限 | `file mode: 0600`（既に 0600 なら無変化） |
| swap の有効化 | `swapon --show=NAME` の出力に `/swapfile` があるかで判定 |
| mkswap | 「作ったときだけ」の条件（既存 swapfile を壊さない） |
| `/etc/fstab` の swap 行 | `lineinfile`（`^/swapfile\s` の 1 行に収束） |
| `20auto-upgrades` / `99lamprey-unattended-upgrades` | `template`（内容一致なら書かない） |
| apt の実効値の確認 | `command` + `changed_when: false`（`apt-config dump`） |
| Docker の GPG 鍵 | `get_url`（既定 `force: no`。`dest` があれば取りに行かない） |
| `docker.sources` | `template` |
| docker-ce 系 | `apt state: present` |
| apt インデックスの更新 | 鍵 / sources が changed のときだけ |
| UFW の既定ポリシー | `ufw status verbose` が `deny (incoming)` / `allow (outgoing)` でなければ実行 |
| UFW の allow | ufw が既存ルールに返す `Skipping adding existing rule` を changed と見なさない |
| UFW の有効化 | `Status: active` を含むときは実行しない |
| `sshd_config` の Include | `lineinfile state: present` |
| `99-lamprey.conf` | `template` + `validate: sshd -t -f %s` |
| `/etc/default/ssh` の `SSHD_OPTS` | `lineinfile`（実態と同じ行なら無変化） |
| `SSHD_OPTS` の重複検査 | `grep -c` + `changed_when: false` |
| バックアップの cron / logrotate | `template` |
| journald の drop-in | `template`（内容一致なら書かない → handler も通知されない） |
| rsyslog の rotate 行 | `replace`（置換結果が元と同じなら changed にしない） |
| logrotate の構文検証 | `when: ... is changed` + `changed_when: false` |

`command` を使うタスクは `--check` では実行されない（Ansible の仕様）。
`--check` で「変わる」と表示されるのは `template` / `lineinfile` / `apt` などの
宣言的タスクだけになる。

### 実機でしか確かめられないこと

- chrony が実際に NTP 同期すること（コンテナでは `ConditionVirtualization`
  で起動しない）
- `swapon /swapfile` が通ること（overlayfs では `Invalid argument`）
- `SSHD_OPTS` の restart で SSH が切れないこと（実機の 22 番で一度だけ確認する）
- 2 回目の `site.yml` が `changed=0` になること（サーバー上での最終確認）

---

## 8. バックアップの cron と logrotate（タグ `backup`）

| ファイル | 内容 |
|---|---|
| `/etc/cron.d/agent-bank-backup` | `0 18 * * * root cd /opt/agent-bank && KEEP=14 bash script/db_backup.sh >> /var/log/agent-bank/db-backup.log 2>&1` |
| `/etc/logrotate.d/agent-bank-backup` | `/var/log/agent-bank/db-backup.log { weekly / rotate 26 / compress / copytruncate }` |

- 時刻は**サーバーのローカル時刻**（`common` が Asia/Tokyo を入れる）。
- ダンプ本体（`/var/backups/agent-bank/db`、世代は `KEEP`）は
  `script/db_backup.sh` の担当で、このロールは触らない。
- `copytruncate` にしているのは、cron が毎回同じパスへ `>>` で追記するため
  （`create` 方式だと古い inode を掴んだままになる）。
- `rotate` は実態の `8`（≒8 週間）から **`26`（≒182 日）** に変えた。
  「ログは最低 6 か月」に揃えるため（Issue #184 / 11 章）。値の正本は
  `inventory/group_vars/all/vars.yml` の `log_logrotate_rotate`。
- ダンプ本体（`/var/backups/agent-bank/db`）の世代は `KEEP=14` のままで、
  このロールも Issue #184 も変えない（11 章）。
- `missingok` / `notifempty` は実測の内容には無いが、初回実行前
  （ファイルが無い日）に logrotate がエラーを出さないよう足してある。

```bash
# 手動で 1 回だけ回す（次回の時刻を待たない）
sudo bash /opt/agent-bank/script/db_backup.sh
sudo tail -5 /var/log/agent-bank/db-backup.log
sudo logrotate --debug /etc/logrotate.d/agent-bank-backup
```

---

## 9. SSH の明示化（タグ `security`）

### 実態（望ましくない）

| 事実 | 意味 |
|---|---|
| `/etc/ssh/sshd_config` は Ubuntu 既定 | `PasswordAuthentication` は「既定 yes」 |
| `/etc/default/ssh` の `SSHD_OPTS="-oPasswordAuthentication=no"` | **これ 1 行だけ**が実効 no の根拠 |
| `/etc/ssh/sshd_config.d/` は空 | drop-in は置かれていない |
| `ubuntu` にパスワードが設定されている（`P`） | 上の 1 行が外れるとパスワードで入れる |
| fail2ban なし・7 日で `Invalid user` 9909 件 | 総当たりは常時来ている（→ 10 章で fail2ban を入れる） |

**望ましくない理由:**

1. セキュリティ上いちばん重要な設定が `sshd_config` ではなく systemd の
   `EnvironmentFile` 側にあり、`sshd_config` を読んだだけでは分からない。
2. `ssh.service` を **restart** しないと `SSHD_OPTS` は反映されない
   （`reload` は環境変数を読み直さない）。「reload したから大丈夫」が嘘になる。
3. 同じ意図を 2 か所（`sshd_config` と `SSHD_OPTS`）で持つことになり、
   片方だけ直すと実態と設定がずれる。

### いま ansible がやること

| 対象 | 内容 |
|---|---|
| `/etc/ssh/sshd_config.d/99-lamprey.conf` | `PasswordAuthentication no` / `PermitRootLogin prohibit-password` を template で配置（`validate: sshd -t -f %s`） |
| `/etc/default/ssh` の `SSHD_OPTS` | **削除せず**実態どおりに固定（`lineinfile`）。消すと今の本番はパスワード認証が既定（=許可）に戻るため |
| 検証 | `sh -c '. /etc/default/ssh; sshd -t $SSHD_OPTS'` → `sshd -T` で実効値が `passwordauthentication no` / `permitrootlogin prohibit-password` であることを assert |
| handler | drop-in 変更 → **reload**、`/etc/default/ssh` 変更 → **restart**（順序は handlers の定義順） |

26.04 は 22 番の待ち受けを `ssh.socket`（systemd 側・`Accept=no`）が持つため、
`ssh.service` の restart で 22 番そのものは閉じない（新規接続はキューされる）。

### 将来こう直す（順序を守る）

```bash
# 1) drop-in が効いていることを実機で確認する（ansible 適用後）
ssh ubuntu@153.126.189.79 'sudo sshd -T | grep -E "^(passwordauthentication|permitrootlogin)"'
# => passwordauthentication no / permitrootlogin prohibit-password

# 2) 鍵だけで入れることを確認する（別ターミナル。パスワードを聞かれないこと）
ssh -o PreferredAuthentications=publickey ubuntu@153.126.189.79 true

# 3) SSHD_OPTS を空に戻す（roles/security/defaults の ssh_sshd_opts を "" に）
#    4) site.yml --tags security を流す（drop-in だけで no が維持される）

# 5) 最後に ubuntu のパスワードを無効化する（締め出しリスクがあるので最後）
ssh ubuntu@153.126.189.79 'sudo passwd -l ubuntu'
```

`passwd -l` は **handlers で sshd を restart した後**、鍵ログインを確認してから。
この 1〜5 を済ませるまで `SSHD_OPTS` の行は残す（消すのは 3 以降）。

---

## 10. fail2ban（Issue #182 / タグ `fail2ban`）

SSH の反復試行を遮断する。`jimlux/ansible` の `roles/security`（fail2ban 込み）を
Ubuntu 26.04 向けに移植したもの。実態（Issue #181）は **fail2ban 無しで
7 日間に `Invalid user` 9909 件**。パスワード認証は無効なので今は「ユーザー名の
探索」で止まっているだけだが、1 行外れた日に総当たりが成立する。

| 元（RHEL 9） | 移植後（Ubuntu 26.04） |
|---|---|
| `dnf` + EPEL | `apt`（`fail2ban` + `python3-systemd`） |
| `banaction = firewallcmd-ipset` | `banaction = ufw`（UFW は既に運用中） |
| `/etc/fail2ban/jail.local` | `/etc/fail2ban/jail.d/lamprey.local` |
| タスク内で無条件に再起動 | handler（設定が変わったときだけ） |
| `bantime.increment`（1h → 2h → 4h … 最大 1 週間） | **入れない**（誤検知した IP が 1 週間戻らない） |

置き場を `jail.local` ではなく `jail.d/lamprey.local` にしているのは、
`jail.conf` がパッケージ更新で上書きされうるため。`jail.d/` のファイルは
`jail.conf` の後に読まれるので、更新しても値が消えない（同梱の
`jail.d/defaults-debian.conf` より後になるようファイル名を選んでいる）。

### 設定値と根拠

`roles/security/templates/jail.local.j2` → `/etc/fail2ban/jail.d/lamprey.local`。

| 項目 | 値 | 根拠 |
|---|---|---|
| `[DEFAULT] backend` | `systemd` | 下記（journald と rsyslog の二重記録） |
| `[DEFAULT] banaction` | `ufw` | 下記（iptables 直叩きとの違い） |
| `[DEFAULT] maxretry` | `5` | 誤検知で締め出されないよう、まず 5 回から |
| `[DEFAULT] findtime` | `10m` | 10 分で 5 回。実測の攻撃量なら数分で当たる |
| `[DEFAULT] bantime` | `1h` | まず短く。誤検知しても 1 時間で戻る |
| `[DEFAULT] ignoreip` | `fail2ban_ignoreip`（既定は空） | 運用元の固定 IP を入れる口（下記） |
| `[sshd] enabled` | `true` | |
| `[sshd] port` | `ufw_ssh_port`（= 22） | UFW の許可と同じ値を正本にする（`port = ssh` でも 22 に解決されるが、値を 2 か所に持つとずれる） |
| `[sshd] mode` | `normal` | 既定。`Invalid user <name> from <IP>` は normal で当たる（後述の実測） |
| `[sshd] journalmatch` | `_SYSTEMD_UNIT=ssh.service` | パッケージ既定から**変えている**（後述） |

### `backend = systemd` を選ぶ理由（journald と rsyslog の二重記録）

このホストは `ForwardToSyslog=yes` で、sshd のログは journald と
`/var/log/auth.log` の両方に書かれている。

- `backend = auto` は「存在するファイル」を選ぶため、二重記録のあるホストでは
  rsyslog 側の `/var/log/auth.log` を読む。すると rsyslog が止まった・
  ローテートで取りこぼした分が**そのまま検知漏れ**になる。しかも
  「どちらを読んでいるか」が設定から読めない。
- 同じ行が二重に数えられる心配は無い（fail2ban は 1 つの sink しか読まない）。
  問題は「正本がどちらか」が曖昧になること。
- journald は sshd が必ず書く一次記録（`ForwardToSyslog` の設定に依存しない）。
  よって journald を正本にする。

補足: Ubuntu 26.04 のパッケージは `jail.d/defaults-debian.conf` で
`[sshd] backend = systemd` を既に設定している。このロールは `[DEFAULT]` に
書いて、将来 sshd 以外の jail を足したときも同じ扱いになるようにしている。

### `journalmatch` を `_SYSTEMD_UNIT=ssh.service` にしている理由（重要）

パッケージ既定は `_SYSTEMD_UNIT=ssh.service + _COMM=sshd`（**両方一致**）。
ところが Ubuntu 26.04 の OpenSSH 10.2 は、接続ごとの処理を `sshd-session` に
分けている。認証失敗のログを書くのはその `sshd-session` なので、journald の
`_COMM` は `sshd-session` になり、既定のままだと **1 行も一致しない**。
サービスは `active`、jail も `status` に出るので、**BAN が一度も起きないことに
気づかない**のが怖いところ。

実測（`ubuntu:26.04` のコンテナ / OpenSSH 10.2p1）:

| 調べたこと | 結果 |
|---|---|
| `ps -eo comm,args`（接続を保持した状態） | listener は `sshd`、接続処理は `sshd-session`（`sshd-session: [accepted]`） |
| `/proc/<pid>/comm` | `sshd-session`（systemd の `_COMM` はこの値） |
| 子プロセスの cgroup | `ssh.service` のまま（listener も接続処理も unit 一致で拾える） |

そこで unit だけの一致にした。`_COMM` を足すと OpenSSH の内部構成に依存し続ける
（また改名されたら静かに壊れる）ので、unit に寄せる。

これは `--check` では確かめられないため、本適用では
`fail2ban-client get sshd journalmatch` の結果を assert している（違えば止まる）。

### `banaction = ufw` を選ぶ理由（iptables 直叩きとの違い）

`iptables` を直接叩くと、UFW が管理していないチェーンにルールが入る。
`ufw reload` で消えるのか残るのかが読めず、「何が通信を止めているか」を
UFW の一覧だけでは説明できなくなる。

`banaction = ufw` にすると、fail2ban 1.1.0 の ufw action は
`ufw prepend reject from <IP> to any comment "by Fail2Ban after N attempts ..."`
を実行する。結果は `ufw status` に出る（実測・ufw 0.36.2）:

```
To                         Action      From
--                         ------      ----
Anywhere                   REJECT IN   203.0.113.7   # by Fail2Ban after 5 attempts against sshd
22/tcp                     ALLOW IN    Anywhere
```

- `prepend`（先頭に挿入）なので `22/tcp ALLOW` より先に評価される。
  末尾に足す `deny` だと ALLOW に負けて BAN が効かない。
- 解除も `ufw delete reject from <IP> to any` で、UFW の一覧から消える。
- IPv6 も同じ action で入る（実測: `Anywhere (v6)  REJECT IN  2001:db8::1`）。
- `blocktype` は action の既定（`reject`）のまま。無言で捨てたいときは
  `banaction = ufw[blocktype=deny]` にする。

### 導入と確認（サーバー上）

```bash
# jail が動いているか（backend = systemd なら File list ではなく Journal matches）
sudo fail2ban-client status sshd
# => Status for the jail: sshd
#    |- Filter
#    |  |- Currently failed: 0
#    |  |- Total failed: 12       <- 検知した行数。増えていなければ journalmatch を疑う
#    |  `- Journal matches: _SYSTEMD_UNIT=ssh.service
#    `- Actions
#       |- Currently banned: 1
#       `- Banned IP list: 203.0.113.7

# BAN 中の IP
sudo fail2ban-client get sshd banned
# 稼働中の照合条件（パッケージ既定に戻っていないか）
sudo fail2ban-client get sshd journalmatch
# UFW 側の見え方
sudo ufw status | grep -i reject
# fail2ban 自身のログ（検知・BAN・解除）
sudo journalctl -u fail2ban -n 30
sudo tail -20 /var/log/fail2ban.log
```

`Total failed` が 0 のまま増えないときは、`journalmatch` が当たっていない
（10 章の「重要」）。次で実際の行が見えるかを確かめる。

```bash
sudo journalctl --no-pager -o verbose -n 20 _SYSTEMD_UNIT=ssh.service | grep -E '_COMM|MESSAGE' | tail -20
sudo journalctl --no-pager -n 5 _SYSTEMD_UNIT=ssh.service | grep 'Invalid user'
```

### 誤検知で締め出されたとき（自分が BAN された）

```bash
# 1) その場で解除（UFW の REJECT も消える）
sudo fail2ban-client set sshd unbanip 203.0.113.5

# 2) 再発防止: BAN しない IP に足す（inventory/group_vars/all/vars.yml）
#    fail2ban_ignoreip: ["203.0.113.5"]
cd ansible
ansible-playbook playbooks/site.yml --tags fail2ban --check --diff
ansible-playbook playbooks/site.yml --tags fail2ban
```

`ignoreip` は `[DEFAULT]` に出すので、sshd 以外の jail を足しても効く。
CIDR（`203.0.113.0/24`）と IPv6（`2001:db8::/32`）も書ける。
値はスペース区切り 1 行（`join(' ')`）で `jail.d/lamprey.local` に描画される。

> **サーバーに入れなくなったときの最後の手段**: 別経路（VPS のコンソール）から
> `sudo fail2ban-client unban --all` または
> `sudo ufw delete reject from <自分の IP> to any`。
> fail2ban を stop しても UFW の REJECT は残る（消すのは unban の役目）。

### 強め方（実機で 1 週間見てから）

初期値は「誤検知で締め出されない」ことを優先している。実績を見てから次へ。

| 段階 | 変える場所 | 内容 |
|---|---|---|
| 1 | `roles/security/defaults/main.yml` の `fail2ban_bantime` | `1h` → `1d`（再犯を 1 日止める） |
| 2 | 同 `fail2ban_maxretry` | `5` → `3`（当たりやすくする。誤検知も増える） |
| 3 | `templates/jail.local.j2` | `bantime.increment = true` / `factor = 2` / `maxtime = 1w`（再犯ごとに 1h → 2h → 4h …） |

`bantime.increment` を最初から入れない理由: 誤検知した IP が最大 1 週間
戻らなくなる。jimlux はこれを入れているが、運用元の固定 IP が確定していない
現時点では入れない（`ignoreip` を埋めてから）。

### `--check` での挙動

`--check` では `apt` が実導入しないため、導入後にしか存在しないものを触る
タスク（`fail2ban-client -t`、`systemctl`、`fail2ban-client status`）は
`when: not ansible_check_mode` で外してある。外さないと未導入ホストのドライランが
「unit が無い」「設定が無い」で落ちる（`malware` ロールで踏んだのと同じ形）。

`--check` で「変わる」と出るのは `apt`（新規導入）と `template`（jail の新規作成）
だけ。`file`（`jail.d`）はパッケージが既に同じ権限で作っているので無変化。

### 冪等性の根拠（2 回目は changed 0）

| タスク | 2 回目が changed にならない理由 |
|---|---|
| `apt`（`state: present` + `cache_valid_time: 3600`） | 導入済みなら何もしない |
| `file`（`jail.d` を 0755 root:root） | パッケージが同じ状態で作るので無変化 |
| `template`（`jail.d/lamprey.local`） | 内容が同じなら書かない → handler も通知されない |
| `fail2ban-client -t` | `changed_when: false`（読むだけ） |
| `systemd`（`enabled: true` + `state: started`） | 既に enabled / active なら無変化 |
| `status` / `get journalmatch` / `journalctl` / `debug` | `changed_when: false`（読むだけ） |

再起動は `template` が changed のときだけ（handler）。`apt` が新しい版を入れた
だけでは再起動しない（次回の `--tags fail2ban` か手動 restart まで旧設定で動く）。

### ロールバック

```bash
sudo fail2ban-client unban --all          # 先に BAN を消す（stop すると消せない）
sudo systemctl disable --now fail2ban
sudo rm /etc/fail2ban/jail.d/lamprey.local
sudo apt-get remove --purge fail2ban python3-systemd
sudo ufw status | grep -i reject          # 残っていないこと
```

---

## 11. ログの保持上限（Issue #184 / タグ `logging`）

journald と rsyslog のログを **最低 6 か月（180 日）** 残す。適用前の実態は
「journald に期間の上限が無く、rsyslog は 4 週間で消える」だった。

### 実測（2026-12-12）

| 対象 | 適用前の実態 | 実測値 |
|---|---|---|
| journald | `MaxRetentionSec` 未設定（期間の上限なし）、`SystemMaxUse` は既定（/var の 10% ≒ 9.9GB）、設定ファイルに記述なし | 最古 2026-10-27（46 日）/ 310.8MB / 約 6.7MB/日 |
| rsyslog（`/etc/logrotate.d/rsyslog`） | `weekly` / `rotate 4`（≒4 週間）。1 スタンザに syslog / mail / kern / auth / user / cron の 6 つ | syslog 10MB/日 |
| `/etc/logrotate.d/agent-bank-backup` | `weekly` / `rotate 8`（≒8 週間） | — |
| `/var/log` 全体 | — | 462MB（うち journal 310MB） |
| ディスク | — | 99GB 中 30GB 使用（余力 65GB） |

`ForwardToSyslog=yes`（journald と rsyslog への二重記録）は**現状維持**する。
fail2ban が journald を正本に読んでいるため（10 章）。

### 設定値と根拠

`roles/logging/templates/99-lamprey.conf.j2` →
`/etc/systemd/journald.conf.d/99-lamprey.conf`（パッケージ同梱の
`/etc/systemd/journald.conf` は触らない）。

| 設定 | 値 | 根拠 |
|---|---|---|
| `MaxRetentionSec` | `180d` | 6 か月。未設定だと期間では消えず、容量上限に当たるまで残る |
| `SystemMaxUse` | `2G` | 6.7MB/日 × 180 日 ≒ **1.2GB**。2G はその 1.7 倍。増加が速くなっても 180 日に届く前にディスクを埋めない（余力 65GB） |
| `SystemMaxFileSize` | `100M` | 1 ファイルを巨大にしない（書き込みが続いても 1 本 100M で切り替わる） |
| `SystemMaxFiles` | `100` | 同上（100M × 100 本 = 10G を使う意味はない。`SystemMaxUse` が先に効く） |
| `ForwardToSyslog` | 触らない | 二重記録の維持。`yes` は systemd パッケージの drop-in（`/usr/lib/systemd/journald.conf.d/syslog.conf`）が設定している |

`/etc/logrotate.d/rsyslog` は **`rotate` 行だけ**を 26 に置換する
（`weekly` / `compress` / `postrotate` などは現行のまま）。

| ファイル | 変更 | 根拠 |
|---|---|---|
| `/etc/logrotate.d/rsyslog` | `rotate 4` → `26` | 週次 × 26 週 ≒ 182 日 |
| `/etc/logrotate.d/agent-bank-backup` | `rotate 8` → `26` | 同上（`roles/backup` の template が正本。8 章） |

`lineinfile` ではなく `replace` を使っている理由: `lineinfile` が置換するのは
「最後にマッチした 1 行」だけ。このファイルは今 1 スタンザ（6 ログ）だが、
ディストリビューションがスタンザを分けた日に 2 つ目以降を取りこぼす
（`rotate` の記述が無いスタンザは logrotate が 0 世代として扱う = 静かに壊れる）。
`replace` は全件を置換し、結果が元と同じなら `changed` にしない。

日数の正本は `inventory/group_vars/all/vars.yml` の `log_retention_days: 180`。
週数（`log_logrotate_rotate`）は 180 / 7 の切り上げで作り、`roles/logging` の
`assert` が「180 日を下回らないこと」を毎回確かめる。

### バックアップ本体の世代は変えない

`script/db_backup.sh` の `KEEP=14`（`/var/backups/agent-bank/db` のダンプ）は
**触らない**。ログの保持期間とは別物で、ディスクを食うのはダンプ本体のほうが
大きい。

### 適用後の確認（サーバー上）

```bash
# 1) journald の実効値（drop-in が読まれているか）
sudo systemd-analyze cat-config systemd/journald.conf | grep -vE '^#|^$'
# => MaxRetentionSec=180d / SystemMaxUse=2G / SystemMaxFileSize=100M
#    SystemMaxFiles=100 / ForwardToSyslog=yes（パッケージの drop-in）

# 2) 使用量（適用直後は減らない。上限に当たるまで効かない）
journalctl --disk-usage
du -sh /var/log

# 3) logrotate の解釈（rotate が 26 になっているか）
sudo logrotate --debug /etc/logrotate.d/rsyslog 2>&1 | grep -i rotations
sudo logrotate --debug /etc/logrotate.d/agent-bank-backup

# 4) fail2ban の jail が動いているか
sudo fail2ban-client status sshd
```

**「journald を読み続けているか」は jail が動いているだけでは分からない**
（follow が切れても `status` は成功する）。確かめるなら、外から 1 回だけ
失敗ログインを起こして `Total failed` が増えるのを見る。

```bash
# 外のマシンから（BAN されないよう 1〜2 回だけ。maxretry=5 / findtime=10m）
ssh -o PreferredAuthentications=password -o PubkeyAuthentication=no \
  baduser@rakuichi-rakumon.jp true

# サーバー上で
sudo fail2ban-client status sshd | grep 'Total failed'
```

> 5 回失敗すると本物の BAN になる（`ufw` の REJECT が入る）。試すなら
> `fail2ban_ignoreip` に自分の IP を入れてから。

ansible は同じ確認を `roles/logging` の中で自動でやる（journald の再起動前後で
jail の状態を比べ、`Journal matches` が出ていることを `assert` する）。

### ログが消えることの影響（受け入れる）

| 変わること | 影響 |
|---|---|
| 180 日より古い journal は見られなくなる | 半年より前の障害調査は journal では追えない。必要なら外部に退避する（未対応。17 章） |
| journal が 2G を超えると、180 日以内でも古いものから消える | 容量優先。6.7MB/日 なら 2G で約 300 日分なので、通常は 180 日が先に効く |
| rsyslog のファイルは 26 週、バックアップのログも 26 週で消える | 同上。`/var/log` は最大でも数 GB に収まる |
| 適用直後は何も消えない | 最古が 46 日なので 180 日の上限にはまだ当たらない。**容量が減るのはこれから** |

`journalctl --vacuum-*` を手で叩く必要は無い（journald が定期処理で自分で消す）。
今すぐ効かせたいときだけ使う。

### 冪等性の根拠（2 回目は changed 0）

| タスク | 2 回目が changed にならない理由 |
|---|---|
| `file`（`journald.conf.d`） | 既に 0755 root:root なら無変化 |
| `template`（drop-in） | 内容が同じなら書かない → handler（restart）も通知されない |
| `replace`（rsyslog の `rotate` 行） | 置換結果が元と同じなら `changed` にしない（実測: 1 回目 changed / 2 回目 ok） |
| `logrotate --debug` | 書き換わったときだけ + `changed_when: false` |
| `grep` / `systemctl is-active` / `fail2ban-client status` / `journalctl --disk-usage` | `changed_when: false`（読むだけ） |
| `assert` / `debug` | 状態を持たない |

journald の再起動は `template` が changed のときだけ（handler）。よって 2 回目の
`--tags logging` は `changed=0` で、再起動も起きない。

### `--check` での挙動

`--check` ではファイルを書かないので、書いた後の検証（`rotate` 行の `grep` +
`assert`、`logrotate --debug`、journald / fail2ban の稼働確認）は
`when: not ansible_check_mode` で外してある。外さないと「まだ 4 のまま」の
ファイルを見て落ちる。`--check` で「変わる」と出るのは drop-in の新規作成と
`replace` の 1 行だけ。

### ロールバック

```bash
sudo rm /etc/systemd/journald.conf.d/99-lamprey.conf
sudo systemctl restart systemd-journald
# rsyslog の logrotate を元に戻す（ansible 管理から外す場合）
sudo sed -i -E 's/^([[:space:]]*)rotate[[:space:]]+26[[:space:]]*$/\1rotate 4/' \
  /etc/logrotate.d/rsyslog
```

---

## 12. Docker のディスク管理（Issue #183 / タグ `docker`）

`/var/lib/docker` の肥大を週次で抑える。**既定では何もしない**（`docker_prune_enabled: false`）。

| 実測（2026-12-12） | 値 |
|---|---|
| build cache | 17.97GB（うち約 12GB 回収可） |
| 未使用イメージ | `mysql:8.4` 1.12GB |
| `/var/lib/docker` | 5.9GB → 適用後 6.0GB（prune で 4GB 回収、disk 使用 30G → 26G） |

### 消すもの／消さないもの

| 対象 | 扱い |
|---|---|
| build cache（`until=168h` より古い） | 消す |
| dangling イメージ（タグ無し） | 消す |
| タグ付きイメージ | 残す（使用中でなくても、明示的に保持しているものは消さない） |
| ボリューム | 残す（`mysql_data` / `redis_data` / `public_system` / `caddy_data`） |

`docker system prune -a --volumes` は使わない（使用中を含めて消える）。

### 実行

```bash
# 1) 差分を見る（daemon.json の新規作成と /etc/docker だけ）
ansible-playbook playbooks/site.yml --tags docker --check --diff

# 2) 適用（timer を置く）
ansible-playbook playbooks/site.yml --tags docker -e docker_prune_enabled=true

# 3) 初回を手で 1 回（12GB 前後の削除。事前に docker system df を取る）
sudo docker system df
sudo systemctl start docker-prune.service
sudo docker system df
```

既定のスケジュールは日曜 4:10（ClamAV の週次スキャン 4:30 と重ならない）。`RandomizedDelaySec=10m`、`Persistent=true`。

### daemon.json

`/etc/docker/daemon.json` に `log-opts`（`max-size: 10m` / `max-file: 3`）を置き、compose 側の設定と同じ値に揃える。書き換え時は `systemctl reload docker`（コンテナは止まらない）。

---

## 13. アプリ反映（`app.yml`）

`script/deploy_production.sh` と同じ流れを ansible にしたもの。今回そろえた点:

| 変更 | 理由 |
|---|---|
| rsync の除外に `config/database.yml` | 本番は `DATABASE_URL` 方式で `database.yml` を持たない。ローカルの（開発 DB 向きの）`database.yml` を送ると Rails は `DATABASE_URL` よりそちらを優先する。`deploy_production.sh` と一致させた |
| rsync の除外に `REVISION` | `--delete` で毎回消えないようにする（下記） |
| `build web worker` | worker は web と同じ Dockerfile だが別イメージ。web だけ build すると worker が旧コードのまま動き続ける（Issue #181。`deploy_production.sh` 側は先に修正済み） |
| `pull gateway`（GHCR） | ChatGPT プラグイン用 MCP ゲートウェイは別リポジトリのイメージを使う。タグは `.env` の `GATEWAY_IMAGE_TAG`（vars の `gateway_image_tag`、現在 `0.1.0`）で固定する。VPS に同タグのローカルイメージがあれば `docker image inspect` で確認して pull をスキップする（private GHCR で認証が無いときの事前ロード用）。 |
| `gateway migrate`（`run --rm --no-deps gateway migrate`） | ゲートウェイのスキーマ作成・更新は `serve` が自動実行しない。`gateway migrate` は冪等なのでデプロイのたびに流す。 |
| ゲートウェイの必須 `.env` キー 3 つ | `GATEWAY_POSTGRES_PASSWORD` / `GATEWAY_TOKEN_ENCRYPTION_KEY` / `OPENAI_APPS_CHALLENGE_TOKEN`。無ければ `assert` で止める（値は検査しない）。 |
| `Caddyfile` の `CHANGED:` を検出して caddy 再作成 | rsync の出力（`--out-format=CHANGED:%i:%n`）で `Caddyfile` が変わったかを判定する。`chatgpt.` ブロックの追加でも再作成が走る。 |
| ゲートウェイの `/healthz` 200 待ち | Caddy 経由で `https://chatgpt.{{ app_domain }}/healthz`。DNS と TLS が先に必要。 |
| Caddyfile 変更時は `up -d --force-recreate caddy` | Caddyfile は単一ファイルの bind mount。`restart` では古い inode を掴んだままで、ディスクと runtime がずれる（HTTPS を失った事故の原因） |
| 稼働 commit を `/opt/agent-bank/REVISION` に書く（health が通ってから） | `.git` を送らないので、サーバー上でどの commit が動いているか分からない。rsync 元の `git rev-parse --short HEAD` を 1 行書く。build や health が失敗したときに「新しい commit が動いている」と嘘をつかないよう、**デプロイが通ってから**書く |

```bash
# 反映後の確認（サーバー上）
cat /opt/agent-bank/REVISION
sudo docker compose -f compose.production.yaml ps
curl -s -o /dev/null -w '%{http_code}\n' https://rakuichi-rakumon.jp/_health
```

### Caddyfile の扱い

リポジトリの `Caddyfile` は HTTPS 形（`{$APP_DOMAIN:localhost} {`）で、
rsync は同じ内容を送る。`app.yml` は `app_domain` の有無に応じて
サイトアドレス行を 1 行だけ付け外しする（`backrefs` の `lineinfile` なので
何度流しても同じ結果）。

| `app_domain` | サイトアドレス行 | 結果 |
|---|---|---|
| `rakuichi-rakumon.jp`（既定） | `{$APP_DOMAIN:localhost} {` | Caddy が TLS を自動取得し HTTP→HTTPS へ 308 |
| `""` | `http://{$APP_DOMAIN:localhost} {` | HTTP 運用（証明書なし） |

`app_domain` を空にすると `force_ssl` と矛盾するため、`app.yml` が
`assert` で止める（`force_ssl=true` は `app_domain` 必須）。

`Caddyfile` には apex ブロック・`www` リダイレクトのほかに、ChatGPT プラグイン用の
`chatgpt.{$APP_DOMAIN:localhost}` ブロックがある（独立して `gateway:8080` へ転送）。
`www.chatgpt.…` はサイトアドレスに含まれないので証明書も取得しない。

---

## 14. 実行順序と、実行してはいけないタイミング

### 順序

```bash
cd ansible
ansible-playbook playbooks/site.yml --check --diff   # 1. OS 側の差分確認
ansible-playbook playbooks/site.yml                  # 2. OS 側の適用
ansible-playbook playbooks/app.yml --check           # 3. アプリの差分確認（diff なし）
ansible-playbook playbooks/app.yml                   # 4. アプリの適用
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

- ClamAV のシグネチャ（数百 MB）の初回ダウンロードを待つため **5〜15 分**。
- 適用直後に週次スキャンが 1 回走りうる（6 章）。避けたい時間帯なら
  `--tags secrets` → `--tags malware` に分ける。
- `os_upgrade: true` なので、実態の**未適用 24 件**がここで適用される
  （再起動はしない。`reboot-required` は残る）。

---

## 15. 本番で実行する前に（`--check --diff`）

**本番 VPS には、このブランチの内容をまだ適用していない。** 適用は次の順で行う。

```bash
cd ansible

# 0) 疎通と、当てる内容の確認
ansible -m ping app
ansible-playbook playbooks/site.yml --list-tasks     # タグごとのタスク数も見える

# 1) 秘密ファイルの収束だけを先に確認（差分が「0600」と「1 行削除」だけか）
ansible-playbook playbooks/site.yml --tags secrets --check --diff

# 2) OS 実態の差分（apt / chrony / swap / unattended / docker / UFW / SSH /
#    fail2ban / cron）
ansible-playbook playbooks/site.yml --check --diff

# 3) 本適用
ansible-playbook playbooks/site.yml

# 4) 2 回目が「changed 0」になることを確認（冪等性の実機確認）
ansible-playbook playbooks/site.yml
```

`--check` で見るべき点:

- デフォルト差分が出るのは **`template` / `lineinfile` / `apt` だけ**であること
- `~/.env` の差分が **mode の `0600`** だけで、内容の差分が出ないこと
  （`no_log` により値は `censored` になる）
- `/etc/default/ssh` の差分が **`SSHD_OPTS` 行の追加/置換 1 行**だけであること
- `99-lamprey.conf` が「新規作成」、`sshd_config` の `Include` が「無変化」であること
- UFW が既存ルールを消さず、`22/80/443` の許可だけであること
- `/etc/fstab` の差分が `swap` の **1 行追加**だけであること
- Docker は `docker.io` を入れない（`docker-ce` 系の 5 パッケージ）こと
- ClamAV / rkhunter のパッケージが「新規導入」、timer が「作成」であること
- fail2ban のパッケージ 2 つ（`fail2ban` / `python3-systemd`）が「新規導入」、
  `/etc/fail2ban/jail.d/lamprey.local` が「作成」であること
  （`--check` では `fail2ban-client -t` とサービスの起動を行わないので落ちない）
- `99-lamprey.conf`（journald）が「新規作成」、`/etc/logrotate.d/rsyslog` の
  差分が **`rotate` 行の `4` → `26` だけ**であること（他の行は無変化）。
  `agent-bank-backup` の差分が `rotate 8` → `26` とコメントだけであること
  （書き換わった後の検証は `--check` では行わないので落ちない）

> `--check` が失敗しうる箇所（どちらも「まだ管理していないホスト」でのみ）:
> - `roles/docker` の `apt name=docker-ce`: apt のキャッシュに
>   Docker 公式リポジトリが入っていないと `--check` では解決できない
>   （実態のホストは導入済みなので通る）。
> - `/dev/shm` の assert: コンテナ内で `--check` すると Docker 既定の
>   `noexec` に引っかかる（実機の VM では `rw,nosuid,nodev`）。

---

## 16. 検証の記録（本番未適用）

手元（macOS / ansible-core 2.17.14）と、使い捨ての Ubuntu 26.04
コンテナ（systemd 起動・`--privileged`）で実施した。**本番 VPS には
`ansible-playbook` を流していない**（`--syntax-check` まで）。

### 静的検証

```bash
cd ansible
ANSIBLE_VAULT_PASSWORD_FILE=/tmp/dummy-pass ansible-playbook playbooks/site.yml        --syntax-check   # OK
ANSIBLE_VAULT_PASSWORD_FILE=/tmp/dummy-pass ansible-playbook playbooks/app.yml         --syntax-check   # OK
ANSIBLE_VAULT_PASSWORD_FILE=/tmp/dummy-pass ansible-playbook playbooks/rotate_sudo.yml --syntax-check   # OK
ansible-inventory --list   # OK
```

タグごとのタスク数（`--list-tasks` の行数。play の見出しと `always` の 1 タスクを
含む。2026-12 に再測）:

| タグ | タスク数 |
|---|---|
| `common` | 28 |
| `docker` | 15 |
| `security` | 38 |
| `fail2ban` | 15（`security` の内数） |
| `backup` | 9 |
| `logging` | 19 |
| `secrets` | 12 |
| `malware` | 31 |

### テンプレートの描画と、本物のツールでの検証

描画先は `/tmp`（リモートには触らない）。`ubuntu:26.04` のコンテナで検証。

| テンプレート | 検証 | 結果 |
|---|---|---|
| `99-lamprey.conf.j2` | `sshd -t` → `sshd -T` | OK / `passwordauthentication no` `permitrootlogin prohibit-password` |
| `20auto-upgrades.j2` + `99lamprey-unattended-upgrades.j2` | `apt-config dump`（マージ後の実効値） | `Periodic::Unattended-Upgrade "1"` / `Automatic-Reboot "false"` / `Remove-Unused-Kernel-Packages "false"` |
| `docker.sources.j2` | `apt-get update` + `apt-cache policy` | `docker-ce 5:29.10.2-1~ubuntu.26.04~resolute` / `docker-compose-plugin 5.8.1-…` を解決 |
| `agent-bank-backup.cron.j2` | 7 フィールド + `bash -n` | OK（`0 18 * * * root …`） |
| `agent-bank-backup.logrotate.j2` | `logrotate --debug` | OK（weekly / 8 rotations） |
| `jail.local.j2`（#182） | `fail2ban-client -t` + `fail2ban-client -d`（解釈後の実効値） | OK / `addaction ufw` / `addjournalmatch _SYSTEMD_UNIT=ssh.service` / `maxretry 5` / `findtime 10m` / `bantime 1h` |
| `99-lamprey.conf.j2`（journald / #184） | 配置して `systemctl restart systemd-journald` → `systemd-analyze cat-config systemd/journald.conf` | OK / `MaxRetentionSec=180d` / `SystemMaxUse=2G` / `SystemMaxFileSize=100M` / `SystemMaxFiles=100`（`ForwardToSyslog=yes` は維持） |

### fail2ban の検証（#182）

本番には適用していない。以下はすべて**本番に触らずに行った検証**。

| 検証 | 方法 | 結果 |
|---|---|---|
| 構文 | `site.yml --syntax-check` | OK |
| タグの継承 | `--tags fail2ban --list-tasks` / `--tags security --list-tasks` | 前者は fail2ban の 13 タスク、後者は security の 36 タスク + fail2ban 13 タスク（両方に出る） |
| 設定の妥当性 | `ubuntu:26.04` に `fail2ban`（1.1.0-9）を入れ、描画した `lamprey.local` を `jail.d/` に置いて `fail2ban-client -t` | `OK: configuration test is successful` |
| 実効値 | `fail2ban-client -d`（設定を解釈した結果） | `addaction ufw` / `maxretry 5` / `findtime 10m` / `bantime 1h` / `addjournalmatch _SYSTEMD_UNIT=ssh.service`。空の `ignoreip` もエラーにならない（`addignoreip` のみ） |
| フィルタが当たるか | `fail2ban-regex`（sshd / normal）に実ログ形式を食わせた | `Invalid user admin from 203.0.113.7 port …` が matched（6 行中 5 行、残り 1 行は `Connection closed by authenticating user` = normal では対象外） |
| BAN の形 | `ufw 0.36.2` に `ufw prepend reject from 203.0.113.7 to any comment …`（action と同じ形） | `ufw status` に `Anywhere  REJECT IN  203.0.113.7  # by Fail2Ban …` が **ALLOW より上**に出る。IPv6（`2001:db8::1`）も `Anywhere (v6)  REJECT IN` で入り、`ufw delete …` で消える |
| `_COMM` の実態 | コンテナで sshd を起動し、接続を保持したまま `ps -eo comm,args` / `/proc/<pid>/comm` | listener = `sshd`、接続処理 = `sshd-session`（OpenSSH 10.2p1）→ 10 章の `journalmatch` の根拠 |

### ログの保持上限の検証（#184）

本番には適用していない。`ubuntu:26.04` の使い捨てコンテナ（systemd 起動・`--privileged`）で確認した。

| 検証 | 方法 | 結果 |
|---|---|---|
| drop-in が読まれるか | 置いて `systemctl restart systemd-journald` → `systemd-analyze cat-config systemd/journald.conf` | `MaxRetentionSec=180d` / `SystemMaxUse=2G` / `SystemMaxFileSize=100M` / `SystemMaxFiles=100`。`ForwardToSyslog=yes`（systemd パッケージの drop-in）はそのまま |
| journald が設定を受け付けるか | 同上（文法エラーなら起動しない） | `active` / `journalctl --disk-usage` も動く |
| rsyslog の置換 | 実物の `/etc/logrotate.d/rsyslog`（1 スタンザ / 6 ログ / `rotate 4`）に同じ `replace` を当てた | 変わったのは 8 行目だけ（`rotate 4` → `rotate 26`、行頭のタブは保持）。2 回目は `changed=False` |
| logrotate の解釈 | `logrotate --debug /etc/logrotate.d/rsyslog` | `weekly empty log files are not rotated, (26 rotations)` |
| バックアップの logrotate | 描画した template（26 週）で `logrotate --debug` | `(26 rotations)` で解釈される |
| 役割を何度も適用 | `roles/logging` だけの play を（ubuntu:26.04 / systemd / ansible-core 2.20.1）で 3 回 | 1 回目 `changed=2`（drop-in + journald の再起動）、2・3 回目は `changed=0`（`skipped=4` は fail2ban 未導入と、未変更時の logrotate 検証）。drop-in を消して再実行すると `changed=2` で handler が走る |
| fail2ban が止まらないか | `backend = systemd` の jail を起動 → journald を再起動 → 外から失敗ログイン | `Total failed` が 2 → 4 に増えた（再起動後も journal を読み続けている）。`Journal matches: _SYSTEMD_UNIT=ssh.service` のままで、fail2ban は `active` |
| ロールの `--check` | `roles/logging` を `--check`（手元 macOS） | `failed=0`（`skipped=11`。書いた後の検証は外してある） |
| 新しい置き場が無いホストの `--check` | 親ディレクトリ未作成のまま `template --check` | 落ちない（差分だけ表示。`file` の作成は `--check` では行われないが、`template` は失敗しない） |

`logrotate --debug` の検証タスクは **終了コードが 0 でなければ play を止める**
（`roles/backup` / `roles/malware` と同じ厳しさ）。コンテナの `/var/log` は 0777 で
logrotate が `insecure permissions` を出して 1 を返すため、検証では 0755 に直して
から実行した（実機の `/var/log` は 0755）。

> 検証中に見つけた、本 Issue の範囲外の問題: `roles/malware` の
> `/var/log/agent-bank/*.log` は `db-backup.log` も含むため、
> `/etc/logrotate.d/agent-bank-backup` と重複する。実物の logrotate（3.22.0）で
> 確かめると `duplicate log entry for /var/log/agent-bank/db-backup.log` を出して
> `agent-bank-malware` を**丸ごとスキップ**した（= ClamAV / rkhunter のログが
> 回らず、`logrotate` の終了コードも 1 になる）。その後、malware 側の対象を
> `clamav-scan.log` と `rkhunter-check.log` の明示 2 ファイルに絞り、検証も
> `logrotate --debug /etc/logrotate.conf` で重複を拾う形にして解消した。

### 使い捨て Ubuntu 26.04 での実行（本番ではない）

`--tags common,security,backup` を 2 回流した結果。

| 回 | 結果 |
|---|---|
| 1 回目 | `ok=44 changed=8 failed=0`（SSH の reload / restart まで完走） |
| 2 回目 | `ok=41 changed=0 failed=0`（`skipped=14`） |

`--tags docker` も同じサンドボックスで本適用した。

| 回 | 結果 |
|---|---|
| 1 回目 | `ok=14 changed=5 failed=0`。`/etc/apt/sources.list.d/docker.sources`（deb822）と `/etc/apt/keyrings/docker.asc` が入り、**Docker 29.10.2 / Compose v5.8.1** が入って `docker.service` が `enabled` + `active` |
| 2 回目 | `ok=13 changed=0 failed=0` |
| `--check --diff` | `changed=0`（適用済みなので差分なし） |

4 ロールをまとめて適用した状態での `--check --diff` / 本適用も `changed=0`
（`ok=44` / `ok=53`）。

- 2 回目は 1 点だけ、`chrony` が**コンテナでは起動できない**
  （unit の `ConditionVirtualization=!container`）ため `changed` が残った。
  unit の条件を外したサンドボックスでの再実行では `changed=0`。
  実機（VM）では初回から起動するので同じ状態になる。
- swap は overlayfs では `swapon` できないため、`swapon` をスタブにして
  `roles/common/tasks/swap.yml` だけを 2 回実行 → **`changed=5` → `changed=0`**。
  `/swapfile`（0600）、`/etc/fstab` の 1 行、`swapon` の 1 回だけ、を確認。
- rsync の除外（`config/database.yml` / `REVISION`）は `rsync --delete` の
  実挙動で確認: `database.yml` は送られず、`REVISION` は残り、余分なファイルは
  消える（2 回目は `CHANGED:` 0 件）。

### 途中で見つけて直したもの

| 見つけた問題 | 対応 |
|---|---|
| `include_role` に付けたタグが中のタスクに継承されず、`--tags secrets` / `--tags malware` が**何も実行していなかった**（2.17 / 2.22 で再現） | `import_role`（静的）に変更。`--tags malware --list-tasks` で 29 タスクが見えることを確認 |
| `--check` で「apt がまだ導入していないファイル」を触って失敗（rkhunter.conf / logrotate の検証 / freshclam / timer） | `when: not ansible_check_mode` を付け、理由をコメントに残した |
| `--check` で ClamAV の DB 待ちが 45 回リトライ（15 分）していた | 同上 |
| fail2ban のパッケージ既定 `journalmatch`（`+ _COMM=sshd`）は OpenSSH 10 の `sshd-session` を 1 行も拾わず、BAN が一度も起きない（#182） | `journalmatch = _SYSTEMD_UNIT=ssh.service` に変更し、稼働中の値も `fail2ban-client get sshd journalmatch` で assert |

### 実機でしか確認できないこと（未実施）

- `systemd-analyze verify` によるユニット定義の検証
- freshclam の初回ダウンロード時間、`MemoryMax` が実際に効くか
- SSH 越しの `sudo -k -S -p '' true`（`~/.sudo_pass` の収束時）
- `sshd` の restart でセッションが切れないこと
- 本番での 2 回目 `changed=0`
- fail2ban が journald を実際に読んで BAN するまでの E2E（手元の環境では
  systemd 入りコンテナが起動できず、journald を読む経路は未実行。初回の実機適用で
  `Total failed` が増えることと `Banned IP list` を確認する。10 章）
- `ufw` の REJECT ルールが実機の `ufw status` で見えること（形はコンテナの
  ufw 0.36.2 で確認済み。実機の UFW は既に active）
- journald が実際に 180 日 / 2G で古いログを消すこと（検証した時点で最古が 46
  日なので、上限に当たるのは数か月後。手で確かめるなら
  `journalctl --vacuum-time=...` を使う）
- rsyslog の logrotate が週次で 26 世代まで回ること（初回の週次実行で
  `/var/log/syslog.1` 〜が増えることを 1 週間後に確認する）

---

## 17. ドメイン確定後の手順

オーナー向けの手順書は [`documents/guides/domain_setup.md`](../documents/guides/domain_setup.md)。
ドメイン取得 → DNS → パケットフィルタ → `app_domain` 指定で反映 → `force_ssl=true`、の順。
現行は `app_domain: rakuichi-rakumon.jp` / `force_ssl: true` で運用中。

---

## 18. 実態と違うまま残した点・未対応事項

### ansible が実態に足す差分（適用すると変わる点）

| 変わること | なぜ許容するか |
|---|---|
| `/etc/ssh/sshd_config.d/99-lamprey.conf` を新設 | 意図を disk に書くため（実効値は変わらない）。9 章 |
| `/etc/default/ssh` の行を `SSHD_OPTS="-oPasswordAuthentication=no"` に正規化 | 実態が同じ形なら無変化。違う形なら 1 回だけ変わる |
| `/etc/apt/apt.conf.d/20auto-upgrades` をコメント付きで書き直す | 設定値は同じ（`"1"` / `"1"`） |
| `99lamprey-unattended-upgrades` を新設 | 実態の「自動再起動なし・旧カーネル削除なし」を明示するため |
| `/etc/logrotate.d/agent-bank-backup` に `missingok` / `notifempty` | 初回実行前に logrotate がエラーを出さないため。結果は同じ |
| `/opt/agent-bank/REVISION` を新設 | `.git` を送らないので、稼働 commit の手がかりが要る |
| `docker.sources` をコメント付きの deb822 で書き直す | フィールドは実態と同じ（Types / URIs / Suites / Components / Architectures / Signed-By）。`--diff` で確認してから適用する |
| **fail2ban を新規導入**（パッケージ 2 / `jail.d/lamprey.local` / サービス有効化）（#182） | 実態に無いものを足す唯一の箇所。SSH の反復試行（7 日で `Invalid user` 9909 件）に対する防御が今は無いため。`--check --diff` で jail の中身を先に見る |
| `/etc/systemd/journald.conf.d/99-lamprey.conf` を新設（180 日 / 2G / 100M × 100）（#184） | 期間の上限が無いまま放置しないため。`journald.conf` 本体は触らない（11 章） |
| `/etc/logrotate.d/rsyslog` の `rotate 4` → `26`（#184） | 保持期間を 6 か月に揃えるため。`--diff` で「変わったのは `rotate` 行だけ」を確認してから適用する |
| `/etc/logrotate.d/agent-bank-backup` の `rotate 8` → `26`（#184） | 同上（11 章） |
| `/etc/logrotate.d/agent-bank-malware` の対象を明示 2 ファイルに絞る | グロブが `/var/log/agent-bank/db-backup.log` と重複して `logrotate.service` が毎晩失敗していた（2026-12-13 以降の journal で確認）。`clamav-scan.log` と `rkhunter-check.log` だけを回す（保持 8 週はそのまま） |
| `/usr/local/sbin/agent-bank-rkhunter-check.sh` の先頭に `#!/bin/bash` を追加 | 1 行目が `# Ansible managed` で shebang が無く、`agent-bank-rkhunter-check.service` が `203/EXEC` で毎日失敗していた（2026-12-13 以降） |

### 未対応（実態のまま。勝手に導入しない）

| 項目 | いまの扱い | 理由 | 将来こう直す |
|---|---|---|---|
| `Invalid user` のログ監視なし | 何もしない | 監視基盤が無い | journald の集約か、`lastb` の日次レポート |
| Sphinx 検索基盤（searchd）が無い（#208） | 検索は DB 経路（`SPHINX_HOST` 未設定） | 1.9GiB VPS（実測 1961 MiB 中 1050 available・swap 765 used）に searchd とインデックス再構築の運用を増やさない。データは小さい（MySQL ダンプ gzip 48K） | 出品が数千件規模になりキーワード検索が遅くなったら、compose に searchd を足して `SPHINX_HOST` を設定（条件は `documents/plans/dev/20261228_issue208_sphinx_search_engine.md`） |
| Docker の build cache 18GB が未管理 | 何もしない | `docker builder prune` は次のビルドを遅くする。実行タイミングは人の判断 | systemd timer で `docker builder prune --keep-storage 5GB` を週次 |
| journald に 6 か月より古いログが残らない（#184） | 180 日 / 2G が上限 | 6 か月より前の障害調査は journal では追えない | 必要になったら外部（別ホスト / オブジェクトストレージ）へ退避する。今は退避先がない |
| `ADMIN_ALLOWED_IPS` が空（管理画面の IP 制限なし） | 変数だけ用意 | オーナーの固定 IP が決まっていない | IP 確定後に `-e admin_allowed_ips=...` で `app.yml` |
| `ubuntu` に OS パスワードが設定されている | 触らない | パスワード削除は締め出しリスク。実効は鍵のみ | 9 章の 5 番（`passwd -l`）を、鍵ログイン確認後に |
| `.env` 30 キー / `.env.example` 44 キー | 触らない | 秘密の正本は VPS の `.env`。差分の解消は秘密の棚卸しが必要 | `.env.example` を「実際に使うキー」に整理（秘密は移さない） |
| `/etc/docker/daemon.json` が無い（ログ上限は compose 側） | 作らない | ホスト既定を変えると docker の再起動が要る（コンテナが一瞬止まる） | ホスト既定で揃えたくなったら daemon.json を管理下に |
| 未適用更新 24 件・`reboot-required`（2026-12-10〜、稼働 7.0.0-38 / 導入 42/43/44/48） | `os_upgrade: true` で適用するが**再起動しない** | 再起動のタイミングはオーナーが決める（自動再起動なしの方針） | メンテナンス枠で `apt full-upgrade` → `reboot` → スモーク。手順書は未作成 |
| バックアップ cron は失敗を通知しない | cron のまま | 実態が cron。MTA も無い | systemd timer + `OnFailure=` で `systemctl --failed` に出す |
| ClamAV のスキャンは週次・アップロード領域のみ | 実態どおり | 1.9GiB / 3vCPU で時間を抑える | 対象を広げるなら夜間 + `MemoryMax` の再調整 |
| `ansible-lint` 未導入 | 導入しない | このリポジトリの依存を増やさない方針 | CI で回すなら別 Issue |

### 変えないもの（方針）

- UFW は「許可を足す」だけ。`ufw reset` / `delete` は使わない（SSH 締め出し防止）。
- `/dev/shm` の `noexec` は適用しない（Docker の `/dev/shm` に伝播して
  アプリが落ちる）。代わりに「`noexec` になっていないこと」を毎回検査する。
- `compose.production.yaml` / `Caddyfile` / `script/` の本体は触らない。
- バックアップ本体の世代（`script/db_backup.sh` の `KEEP=14`）は変えない。
  ログの保持（#184 の 180 日）とは別物（11 章）。
- `ForwardToSyslog` は触らない（journald と rsyslog の二重記録を維持。
  fail2ban が journald を正本にしている。10 章）。
