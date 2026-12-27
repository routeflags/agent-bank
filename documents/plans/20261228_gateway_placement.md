# ChatGPT プラグイン用 MCP ゲートウェイ — 本番配置設計（`chatgpt.rakuichi-rakumon.jp`）

- 作成日: 2026-12-28
- 対象: `chatgpt.rakuichi-rakumon.jp` に置く **MCP ゲートウェイの配置**（DNS / Caddy / compose / Ansible / `.env` / バックアップ / 監視 / カットオーバー）
- ゲートウェイの**アプリ実装は別タスク**（別リポジトリ・別デプロイ）。この文書は agent-bank 側の配置だけを扱う
- 仕様の正本: ec-cube-ai-chat-assistant42 リポジトリの `Documents/GATEWAY_IMPLEMENTATION_PLAN.md`（§14.4 が本配置の決定）。プラグイン側の店舗 MCP（`/mcp` + OAuth）は 1.4.1 以降が前提
- 決定済み（オーナー / 前スレッド回答）: 本番 origin `https://chatgpt.rakuichi-rakumon.jp`、この VPS（`rakuichi-rakumon.jp` / `153.126.189.79`）に Docker サービスとして同居、Caddy は独立ブロック、`lamprey` ネットワークに追加、DNS は A `chatgpt` → `153.126.189.79`、`GATEWAY_BASE_URL` は公開後固定

---

## 0. 提案の要約

| # | 論点 | 提案 | 一言の理由 |
|---|---|---|---|
| 1 | イメージ取得 | **別リポジトリで CI ビルド → GHCR（private）へ push**。compose は `image:` で参照（タグ固定）し、デプロイ時に `compose pull` | VPS は 1.9GiB で swap 767MiB 使用中。Node のビルドを VPS で回さない。コードの正本と実行物を分ける |
| 2 | compose サービス | `gateway`（Node / 8080）と `gateway-db`（`postgres:17-alpine`）を `lamprey` に追加。ホストへポート公開なし | 既存 5 サービスと同じ流儀。UFW / パケットフィルタ変更不要 |
| 3 | DB 共用 | **不可**（既存は MariaDB 11.4、仕様は PostgreSQL 15+）。専用コンテナ・専用ロール・専用 DB・専用ボリューム | 接続エンジンが違う。テナント／接続／監査ログはゲートウェイの信頼境界に置く |
| 4 | `TRUSTED_PROXY_CIDRS` | `172.18.0.0/16`（実測した `agent-bank_lamprey` のサブネット） | Caddy はこのブリッジ上で `172.18.0.x` から接続する |
| 5 | シークレット | VPS の `/opt/agent-bank/.env`（600）に `GATEWAY_*` を追加。compose は**明示 `environment:` で必要な値だけ**渡す（`env_file: .env` は使わない） | Stripe / DB / SECRET_KEY_BASE をゲートウェイに渡さない |
| 6 | 監視 | compose healthcheck に `/healthz`（DB 接続確認込み）、`app.yml` に `https://chatgpt.…/healthz` の 200 検証を追加 | 既存にメトリクス基盤は無い（同じ前提を維持） |
| 7 | バックアップ | `script/gateway_db_backup.sh`（`pg_dump` → gzip）を新設し、既存 cron に 1 行追加。KEEP=30 | 失うと全 ChatGPT 接続が再認可になる。MySQL の 18:00 の 10 分後に回す |
| 8 | Ansible | `app.yml`: managed_env / required_env_keys / `pull gateway` / **Caddyfile 差分時の caddy 再作成** | 現状の穴（§2.4）: rsync で変えた Caddyfile は caddy が古い inode を掴んだまま |
| 9 | 管理画面 | 同一オリジンの `/admin`（別認証）を想定。IP 制限はゲートウェイ側か Caddy かは未決（§15 Q3） | 別ホストにすると Caddy ブロックと証明書がもう 1 組増える |

---

## 1. 仕様のうち配置に効くもの

ゲートウェイ本体の詳細は仕様書に譲り、配置設計が依存する前提だけ列挙する。

| 項目 | 内容 |
|---|---|
| 公開 URL | `https://chatgpt.rakuichi-rakumon.jp/mcp`（固定）。`GATEWAY_BASE_URL` は `https://chatgpt.rakuichi-rakumon.jp`。Host ヘッダから組み立てない |
| 公開パス | `/.well-known/oauth-protected-resource`（＋ `/mcp`）、`/.well-known/oauth-authorization-server`、`/.well-known/openai-apps-challenge`、`/oauth/*`（authorize / store/callback / store/consent / token / revoke / register / client.json）、`/mcp`、`/healthz`、管理用 API / 画面 |
| プロトコル | Stateless Streamable HTTP（JSON 応答）。`GET /mcp` は 405、`OPTIONS /mcp` は 204。**SSE は使わない**（`flush_interval` 不要） |
| ボディ | `/mcp` は最大 256 KiB。受付 `application/json` と `application/octet-stream` |
| タイムアウト | 店舗への外向きは接続 3 秒 / 全体 15 秒。応答 1 MiB 上限 |
| DB | PostgreSQL 15+。テーブル 9 種。トークンは SHA-256 ハッシュ、店舗トークンは暗号化（鍵 32 バイト） |
| 環境変数 | `GATEWAY_BASE_URL`, `DATABASE_URL`, `TOKEN_ENCRYPTION_KEY`, `OPENAI_APPS_CHALLENGE_TOKEN`, `TRUSTED_PROXY_CIDRS`, `AUDIT_RETENTION_DAYS`（ほか管理用） |
| ヘルス | `GET /healthz` → 200（DB 接続確認を含む。詳細は返さない） |
| 監査 | 90 日保持。本文とトークンはログに残さない |

---

## 2. 実測（2026-12-28 JST・変更なしの読み取りのみ）

### 2.1 ホスト

| 項目 | 実測 |
|---|---|
| ホスト | `ik1-330-25325`（さくらのVPS）/ `153.126.189.79` |
| メモリ | total 1961 MiB / used 926 MiB / available 1034 MiB（`free -m`） |
| swap | 2047 MiB 中 767 MiB 使用（`free -m`） |
| ディスク | `/dev/vda2` 99G / 45G 使用 / 49G 空き（`df -h /`） |
| Docker | Docker 29.10.2 / Compose v5.8.1 |
| コンテナのメモリ | caddy 26.35 MiB / web 283.5 MiB / worker 88.45 MiB / redis 10.09 MiB / mysql 32.43 MiB（`docker stats --no-stream`） |
| イメージ | agent-bank-web 3.9GB / agent-bank-worker 3.9GB / zaproxy 3.49GB / mysql:8.4 1.12GB / mariadb:11.4 455MB / caddy:2-alpine 93.1MB / redis:7-alpine 57.8MB |
| ブリッジ | `docker0` 172.17.0.0/16、`br-2f824388adab` 172.18.0.0/16（= `agent-bank_lamprey`） |
| ボリューム | `agent-bank_caddy_config` / `_caddy_data` / `_mysql_data` / `_public_system` / `_redis_data` |
| `.env` | `/opt/agent-bank/.env`、`-rw------- ubuntu ubuntu`（1566 バイト） |

確認コマンド:

```bash
ssh ubuntu@153.126.189.79 'free -m; df -h /'
ssh ubuntu@153.126.189.79 'ip -4 route'                      # 172.18.0.0/16 dev br-...
ssh ubuntu@153.126.189.79 'cd /opt/agent-bank && . ./script/lib/sudo_stdin.sh \
  && sudo_run docker network inspect agent-bank_lamprey --format "{{range .IPAM.Config}}{{.Subnet}}{{end}}"'
```

### 2.2 DNS（変更前）

| 項目 | 実測 |
|---|---|
| `rakuichi-rakumon.jp` | A `153.126.189.79`（`www` は CNAME で apex） |
| `chatgpt.rakuichi-rakumon.jp` | **NXDOMAIN**（未登録） |
| ゾーン | 登録はさくらインターネット（JPRS WHOIS）。NS は `ns1/ns2.dns.ne.jp`、SOA は `master.dns.ne.jp` → **さくらのDNS** |
| 80/443 | UFW は 22/80/443 許可、apex は Let's Encrypt を http-01 で取得済み |

> `documents/guides/domain_setup.md` は DNS を「GoDaddy（ns39/ns40.domaincontrol.com）」と
> 書いているが、実測は さくらのDNS。同ガイドは再現手順として残っているため、実装時に
> この行も直す（任意）。

### 2.3 現行 Caddy と compose

- サイトブロックは `{$APP_DOMAIN:localhost}`（apex、`reverse_proxy web:3000`）と
  `www.{$APP_DOMAIN:localhost}`（apex へ 301）の 2 つだけ（[Caddyfile](../../Caddyfile#L19)）。
- 証明書は `caddy_data` ボリュームに永続化。再作成しても再取得は発生しない。
- 既存のサービスは web / worker / mysql / redis / caddy。すべて `lamprey` に属する。

### 2.4 見つけた穴（今回の設計で塞ぐ）

`app.yml` が caddy を再作成するのは、**`lineinfile` が `http://` を付け外しした
ときだけ**（`notify: caddy を再作成する` は lineinfile の 2 タスクにしか付いて
いない）。リポジトリの Caddyfile にサイトブロックを足して rsync で差し替えても、
rsync はファイルを新しい inode で置き換えるため、**caddy は古い inode を掴んだ
まま**で新しいブロックが反映されない（Issue #181 と同じ機序）。

`script/deploy_production.sh` は毎回 `up -d --force-recreate caddy` するので手動
デプロイでは起きないが、`app.yml` 経由では起きる。§10 で `app.yml` 側を直す。

---

## 3. 全体構成

```mermaid
flowchart LR
  C["ChatGPT / Codex"] -->|"HTTPS (OAuth 2.1 + MCP)"| P["Caddy :443 (chatgpt.rakuichi-rakumon.jp)"]
  P -->|"reverse_proxy gateway:8080"| G["gateway (Node / Fastify)"]
  G -->|"postgres://gateway-db:5432/gateway"| D[("gateway-db (postgres:17-alpine)")]
  G -->|"HTTPS (store OAuth + /mcp)"| S["店舗 EC-CUBE (www.thch-vape.shop 等)"]
```

| 経路 | 対向 | 備考 |
|---|---|---|
| ChatGPT → Caddy | インターネット | `chatgpt.rakuichi-rakumon.jp` のサイトブロックのみ。apex とは別ブロック |
| Caddy → gateway | `lamprey`（172.18.0.0/16）内 | ホストへはポート公開しない（`expose` のみ） |
| gateway → gateway-db | `lamprey` 内 | 認証は DB ロールのパスワード。UFW 対象外 |
| gateway → 店舗 | インターネット（443 のみ） | 仕様の SSRF 検査・IP 固定・リダイレクト不追従は実装側 |

---

## 4. DNS（さくらのDNS・オーナー作業）

| 操作 | タイプ | ホスト | 値 | TTL |
|---|---|---|---|---|
| 追加 | A | `chatgpt` | `153.126.189.79` | 600（既定で可） |

- **ワイルドカードは足さない。AAAA も足さない**（VPS の IPv6 到達性が未確認）。
- 先に DNS を入れて、浸透を確認してからデプロイする（Caddy の ACME を 1 回で
  通すため。失敗が続くと Let's Encrypt の失敗レート制限に触れる）。

```bash
dig +short chatgpt.rakuichi-rakumon.jp @1.1.1.1        # => 153.126.189.79
dig +short chatgpt.rakuichi-rakumon.jp AAAA @1.1.1.1   # => （空）
```

---

## 5. Caddy

### 5.1 追加ブロック（そのまま使える形）

[Caddyfile](../../Caddyfile) の **`www` ブロックの後ろ**に足す（インデントはタブ）。

```caddyfile
# ChatGPT プラグイン用 MCP ゲートウェイ（documents/plans/20261228_gateway_placement.md）
#
# - apex ブロックとは独立。Permissions-Policy / COOP / CORP は Stripe や YouTube
#   埋め込みなどアプリ前提の設定なので流用しない。
# - ステートレス JSON 応答（GET /mcp は 405、SSE なし）なので flush_interval は
#   不要。
# - ゲートウェイ自身が nosniff / Cache-Control: no-store 等を付けるので、ここで
#   上書きしない。
chatgpt.{$APP_DOMAIN:localhost} {
	reverse_proxy gateway:8080

	# ゲートウェイのボディ上限（/mcp 256 KiB）より緩い後ろ盾。
	request_body {
		max_size 1MB
	}

	encode zstd gzip

	header {
		Strict-Transport-Security "max-age=31536000"
		-Server
		-X-Powered-By
	}

	log {
		output stdout
		format json
	}
}
```

- `www` ブロックは apex 専用なので触らない。`www.chatgpt.…` は Caddy のサイト
  アドレスに含まれないので証明書も取得しない。
- `app_domain` を空にすると（HTTP ロールバック）このブロックは `chatgpt.localhost`
  になる。ゲートウェイの origin は `https://…` 固定なので、その状態では外部から
  到達できない（想定どおり。ゲートウェイだけ HTTP に戻す運用はしない）。
- **rsync でこのファイルを差し替えただけでは反映されない**（§2.4）。caddy の
  再作成が必要（§10 で `app.yml` に検出を追加する）。

### 5.2 信頼するプロキシ（`TRUSTED_PROXY_CIDRS`）

Caddy は `reverse_proxy` で `X-Forwarded-For` と `X-Forwarded-Proto` を付ける。
ゲートウェイは **`172.18.0.0/16` からの転送だけ**を信頼する。

| 項目 | 値 |
|---|---|
| ネットワーク | `agent-bank_lamprey`（`driver: bridge`） |
| サブネット | `172.18.0.0/16`（ゲートウェイのアドレスも `172.18.0.x`） |
| ゲートウェイに渡す値 | `TRUSTED_PROXY_CIDRS=172.18.0.0/16` |

- Docker はユーザー定義ブリッジに既定プール（`172.17.0.0/16` の次 = `172.18.0.0/16`）
  を割り当てる。**別のネットワークを新設すると次は `172.19.0.0/16` になる**ので、
  将来ネットワークを増やすときは `TRUSTED_PROXY_CIDRS` を見直す。
- サブネットを `ipam` で固定すれば値は確定するが、`lamprey` の作り直し = 全コンテ
  ナの再作成（短い停止）になるため、**今回は固定しない**。値は `vars.yml` に
  コメント付きで置き、カットオーバー時に再実測する（§13）。
- この CIDR は「`lamprey` 上の任意のコンテナ」を含む。実運用で HTTP を出すのは
  Caddy だけなので実害は無いが、最小権限を詰めるなら専用ネットワークに分ける
  （§15 Q5）。

---

## 6. compose サービス定義

`compose.production.yaml` に 2 サービスと 1 ボリュームを足す。**既存 5 サービスは
変更しない**。

### 6.1 `gateway`

```yaml
  # ChatGPT プラグイン用 MCP ゲートウェイ（documents/plans/20261228_gateway_placement.md）
  # 実装は別リポジトリ。ここはイメージを取得して動かすだけ。
  gateway:
    image: ghcr.io/routeflags/agent-bank-gateway:${GATEWAY_IMAGE_TAG}
    restart: unless-stopped
    # .env を丸ごと渡さない（env_file を使わない）。必要な値だけ明示する。
    environment:
      PORT: "8080"
      GATEWAY_BASE_URL: ${GATEWAY_BASE_URL}
      # .env の DATABASE_URL は Rails の MySQL。ここで PostgreSQL の URL を組み立てる。
      DATABASE_URL: "postgres://gateway:${GATEWAY_POSTGRES_PASSWORD}@gateway-db:5432/gateway"
      TOKEN_ENCRYPTION_KEY: ${GATEWAY_TOKEN_ENCRYPTION_KEY}
      OPENAI_APPS_CHALLENGE_TOKEN: ${OPENAI_APPS_CHALLENGE_TOKEN:-}
      TRUSTED_PROXY_CIDRS: ${TRUSTED_PROXY_CIDRS}
      AUDIT_RETENTION_DAYS: ${AUDIT_RETENTION_DAYS:-90}
    # ホストへは公開しない（Caddy が lamprey 内から gateway:8080 で到達する）。
    expose:
      - "8080"
    depends_on:
      gateway-db:
        condition: service_healthy
    healthcheck:
      test:
        - CMD
        - node
        - -e
        - "fetch('http://127.0.0.1:8080/healthz').then(r => process.exit(r.ok ? 0 : 1)).catch(() => process.exit(1))"
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 20s
    # 初期値。M0 で docker stats を実測してから決める（compose 冒頭のコメントどおり）。
    mem_limit: 256m
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
    networks:
      - lamprey
```

- **`caddy` の `depends_on` に `gateway` を足さない。** 足すとゲートウェイが
  起動しないときに caddy まで起動せず、apex が落ちる。ゲートウェイ停止時は
  `chatgpt.…` だけが 502 になればよい。
- healthcheck は **Node の `fetch` を使う**（Alpine ベースでも curl / wget の有無に
  依存しない。Node 22 ならグローバル `fetch` がある）。`/healthz` は DB 接続確認を
  含むので、これが通ればゲートウェイと DB の両方が生きている。
- `mem_limit` は Compose の非 swarm 用キー（[compose.production.yaml](../../compose.production.yaml#L28)
  の TODO コメントが `mem_limit` を指している）。

### 6.2 `gateway-db`

```yaml
  gateway-db:
    # 仕様は PostgreSQL 15+。既存の mysql（MariaDB 11.4）は共用できない。
    image: postgres:17-alpine
    restart: unless-stopped
    environment:
      POSTGRES_USER: gateway
      POSTGRES_PASSWORD: ${GATEWAY_POSTGRES_PASSWORD}
      POSTGRES_DB: gateway
    # 1.9GiB の VPS に同居するため、既定値（shared_buffers=128MB）から絞る。
    command:
      - postgres
      - -c
      - shared_buffers=64MB
      - -c
      - max_connections=50
      - -c
      - work_mem=4MB
      - -c
      - maintenance_work_mem=32MB
    volumes:
      - gateway_pgdata:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U gateway -d gateway"]
      interval: 10s
      timeout: 5s
      retries: 5
      start_period: 20s
    mem_limit: 192m
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
    networks:
      - lamprey
```

### 6.3 ボリューム

```yaml
volumes:
  # ...既存の宣言に追加
  gateway_pgdata:
    driver: local
```

実際のボリューム名は `agent-bank_gateway_pgdata`（既存と同じ `agent-bank_` 接頭辞）。

### 6.4 初期化とマイグレーション

- `gateway-db` は初回起動時に `POSTGRES_USER` / `POSTGRES_DB` でロールと DB を作る。
  既存ボリュームが既にあるときは**環境変数の変更を反映しない**ので、パスワードの
  変更は `ALTER ROLE` で行う（§9.4）。
- スキーマ作成はゲートウェイの起動時（または `docker compose run --rm gateway <migrate>`）
  に寄せる。ここでは「`web` の `RUN_DB_MIGRATE` に相当するものをゲートウェイ側に
  用意する」とだけ決めておく（実装側）。

### 6.5 ネットワーク分離（任意・§15 Q5）

既定は合意どおり `lamprey` に載せる。最小権限を詰める場合の代替は、
`gateway` と `gateway-db` だけの専用ブリッジ（サブネットを `ipam` で固定）を作り、
`caddy` だけを 2 つのネットワークに接続する。こうすると `TRUSTED_PROXY_CIDRS` も
確定し、ゲートウェイから `mysql` / `redis` へ到達できない。もっとも、`web` は
既に公開面であるため、優先度は高くない。

---

## 7. イメージの取得方法

### 7.1 推奨: 別リポジトリでビルドして GHCR から pull

| 項目 | 提案 |
|---|---|
| 置き場 | ゲートウェイのリポジトリ（別リポジトリ）の CI（GitHub Actions） |
| レジストリ | `ghcr.io/routeflags/agent-bank-gateway`（private を推奨） |
| タグ | `0.1.0` のような semver（`latest` は使わない）。`vars.yml` の `gateway_image_tag` で固定 |
| compose の参照 | `image: ghcr.io/routeflags/agent-bank-gateway:${GATEWAY_IMAGE_TAG}` |
| VPS の取得 | `app.yml` に `docker compose -f compose.production.yaml pull gateway` を追加（`web worker` の build はそのまま） |
| 認証 | private の場合は `/root/.docker/config.json` に読み取り用 PAT を置く（compose は sudo で動くため**root の**設定を見る）。`sudo docker login ghcr.io -u <user> --password-stdin` に PAT を標準入力で渡す |

- `--platform linux/amd64` で push する（VPS は x86_64）。
- 依存ロック（`package-lock.json`）を含むビルド。CI で脆弱性チェック（仕様 §8）。
- ロールバックは `gateway_image_tag` を戻して再デプロイ（`compose up -d` がイメージ
  差分で gateway を再作成する）。

### 7.2 代替: VPS 上でビルド（推奨しない）

`Dockerfile` をゲートウェイリポジトリに置き、そのソースを VPS の別ディレクトリ
（例: `/opt/agent-bank-gateway`）へ rsync して、`app.yml` の build 対象に追加する。

- 既存の `web` / `worker` と同じ流儀ではあるが、`rsync --delete` はこの
  リポジトリを `/opt/agent-bank` に送るので、別リポジトリのソースを送る経路を
  もう 1 本足す必要がある。
- Node の `npm ci` とビルドが 1.9GiB（swap 767MiB 使用中）の VPS で走る。既存の
  Rails のアセットビルドと重なると OOM リスクがある。
- どちらでも動くのは確かだが、リリースの再現性とロールバックのしやすさで 7.1 が勝る。

---

## 8. データベース

| 論点 | 決定 |
|---|---|
| エンジン | PostgreSQL 17（`postgres:17-alpine`）。仕様の「15+」を満たす |
| 共用 | **しない**。既存は MariaDB 11.4 で別エンジン。専用ロール `gateway`・専用 DB `gateway`・専用ボリューム |
| 露出 | ホストへ公開しない（`expose` も不要。`lamprey` 内の `gateway` から `gateway-db:5432`） |
| 認証 | `pg_hba` は公式イメージ既定の `scram-sha-256`。`GATEWAY_POSTGRES_PASSWORD` |
| 分離 | テナント・接続・トークン・監査ログはすべてゲートウェイの信頼境界。アプリの SQL 権限と交わらせない |
| バックアップ | `pg_dump` → gzip（§10.3） |

将来、別サービスで PostgreSQL が要るなら同じ `gateway-db` に別 DB / 別ロールを
足せる。今回は専用のままにする（権限と寿命を分ける）。

---

## 9. シークレット / `.env`

`.env` は VPS の `/opt/agent-bank/.env`（`ubuntu` 所有・600・rsync 対象外）が正本。
**値はこの文書・チャット・コミットに書かない**（`documents/ops/secret_handling.md`）。

### 9.1 `.env` に足すキー

| キー | 用途 | 生成 / 入手 | ローテーション |
|---|---|---|---|
| `GATEWAY_POSTGRES_PASSWORD` | DB ロール `gateway` のパスワード | VPS で `openssl rand -hex 32`（**16 進**。URL に埋め込むため `%`・`/`・`$` を避ける） | `ALTER ROLE` + `.env` + gateway 再作成（§9.4） |
| `GATEWAY_TOKEN_ENCRYPTION_KEY` | 店舗トークンの暗号化鍵（32 バイト）+ 鍵 ID | VPS で `printf 'k1:%s\n' "$(openssl rand -base64 32)"`。形式は実装と合わせる（鍵 ID を前置き） | 鍵 ID を増やして再暗号化（仕様 §4）。`.env` に新旧を並べる形式にするかは実装側と合意 |
| `OPENAI_APPS_CHALLENGE_TOKEN` | `/.well-known/openai-apps-challenge` の平文 | OpenAI の提出画面で提示される値。未設定なら 404（実装仕様） | 審査ごとに差し替え |
| `GATEWAY_ADMIN_PASSWORD`（名前は実装次第） | 管理画面の初期管理者 | 手元で生成して VPS の `.env` へ | 管理画面から変更 |
| `GATEWAY_IMAGE_TAG` | 取得するイメージのタグ | `vars.yml` の `gateway_image_tag` から ansible が書く | リリースごと |
| `GATEWAY_BASE_URL` | origin 固定 | ansible（`https://chatgpt.{{ app_domain }}`） | **公開後は変更不可** |
| `TRUSTED_PROXY_CIDRS` | 信頼するプロキシ | ansible（§5.2） | ネットワーク変更時 |
| `AUDIT_RETENTION_DAYS` | 監査ログ保持（既定 90） | ansible | ポリシー変更時 |

- **手入力が要るのは秘密の 3〜4 行だけ**（表の 1〜4 行目）。残りは `app.yml` の
  `managed_env` が `.env` に書く（`lineinfile` は無い行を末尾に足す）。
- 秘密を書くときは `ssh` で入って `vi` などで編集する。**シェル変数に代入しない・
  `bash -x` で作業しない**（`AGENTS.md`「7. 秘密情報の扱い」）。
- `.env` の 600 は維持（`app.yml` は `.env.bak` も 600 で作る）。

### 9.2 compose への渡し方

`gateway` には **`env_file: .env` を使わない**。`.env` には Stripe / MySQL /
`SECRET_KEY_BASE` / `ADMIN_PASSWORD` があり、ゲートウェイに渡す必要がない。
§6.1 のとおり、必要な 6〜7 個だけを `environment:` で明示する。

`.env` の `DATABASE_URL` は Rails の MySQL 用なので、ゲートウェイの `DATABASE_URL`
は compose 側で `postgres://gateway:${GATEWAY_POSTGRES_PASSWORD}@gateway-db:5432/gateway`
と組み立てる（`.env` に 2 本目の `DATABASE_URL` を置かない）。

### 9.3 生成手順（VPS 上・例）

```bash
ssh ubuntu@153.126.189.79
cd /opt/agent-bank
# 値を画面に出さない・変数に載せない。出力をそのまま .env に貼る。
openssl rand -hex 32            # GATEWAY_POSTGRES_PASSWORD
printf 'k1:%s\n' "$(openssl rand -base64 32)"   # GATEWAY_TOKEN_ENCRYPTION_KEY
vi .env                          # 上の値を追記（OPENAI の値は後で）
ls -l .env                       # -rw------- を確認
```

### 9.4 ローテーション

| 対象 | 手順 |
|---|---|
| `GATEWAY_POSTGRES_PASSWORD` | `sudo docker compose exec gateway-db psql -U gateway -d gateway -c "ALTER ROLE gateway PASSWORD '<新>'"` → `.env` を更新 → `up -d --force-recreate gateway`（`gateway-db` は再作成不要。`POSTGRES_PASSWORD` は初回初期化にしか効かない） |
| `GATEWAY_TOKEN_ENCRYPTION_KEY` | 仕様の鍵 ID 方式に従い、新鍵を追加 → 再暗号化 → 旧鍵を外す。旧鍵を失うと保存済み店舗トークンが復号できず、全接続が再認可になる |
| `OPENAI_APPS_CHALLENGE_TOKEN` | `.env` 更新 → `up -d --force-recreate gateway` |
| `GATEWAY_ADMIN_*` | 管理画面から変更（初期値の `.env` は使わない） |

`.env` は `app.yml` が 1 世代だけ `.env.bak` に退避する。より古い値は残らないので、
ローテーション前後に控えが必要なら別途保管する。

---

## 10. Ansible の変更点

### 10.1 `inventory/group_vars/all/vars.yml`

```yaml
# --- ChatGPT プラグイン用 MCP ゲートウェイ（documents/plans/20261228_gateway_placement.md）---
# GHCR のイメージタグ（ゲートウェイリポジトリのリリースに合わせる）。
gateway_image_tag: "0.1.0"
# Caddy がゲートウェイへ接続するときの送信元 = lamprey のサブネット。
# 実測（2026-12-28）: docker network inspect agent-bank_lamprey -> 172.18.0.0/16
# 変わったときは次で再確認する:
#   sudo docker network inspect agent-bank_lamprey --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}'
gateway_trusted_proxy_cidrs: "172.18.0.0/16"
# 監査ログの保持日数（仕様 §7）。
gateway_audit_retention_days: 90
```

### 10.2 `playbooks/app.yml`

1. **`managed_env` に追加**（`.env` に反映される非秘密）:

   ```yaml
       GATEWAY_BASE_URL: "https://chatgpt.{{ app_domain }}"
       GATEWAY_IMAGE_TAG: "{{ gateway_image_tag }}"
       TRUSTED_PROXY_CIDRS: "{{ gateway_trusted_proxy_cidrs }}"
       AUDIT_RETENTION_DAYS: "{{ gateway_audit_retention_days }}"
   ```

   `GATEWAY_BASE_URL` は `app_domain` から導出する（Caddy の `chatgpt.{$APP_DOMAIN}` と
   必ず一致させる）。その代わり **`app_domain` を変えるとゲートウェイの origin が変わる**
   = 公開後は実質変更不可。`vars.yml` と本文の両方に注記を置く。

2. **`required_env_keys` に追加**（手入力の秘密。無ければデプロイを止める）:

   ```yaml
       - GATEWAY_POSTGRES_PASSWORD
       - GATEWAY_TOKEN_ENCRYPTION_KEY
       - OPENAI_APPS_CHALLENGE_TOKEN
   ```

   `required_env_keys` の assert は `lineinfile` より**前**に走るので、`.env` への
   追記は初回デプロイの前に済ませておく。assert はキーの行が在るかだけを見るので、
   `OPENAI_APPS_CHALLENGE_TOKEN=`（空）でも通る。値は審査のときに埋める。

3. **`build` は変えない**（イメージは 7.1 のとおり GHCR から取得）。代わりに pull
   タスクを追加:

   ```yaml
       - name: ゲートウェイのイメージを取得する
         ansible.builtin.command:
           cmd: sudo -S -p '' docker compose -f {{ compose_file }} pull gateway
           chdir: "{{ app_dir }}"
           stdin: "{{ vault_sudo_password | default('') }}"
         register: gateway_pull
         changed_when: >-
           'Downloaded newer image' in ((gateway_pull.stdout | default(''))
           ~ (gateway_pull.stderr | default('')))
   ```

   （`build web worker` の直後、`スタックを起動する` の前。）

4. **Caddyfile 差分で caddy を再作成**（§2.4 の穴）:

   ```yaml
       # rsync が Caddyfile を差し替えた場合も caddy を作り直す。
       # bind mount は古い inode を掴んだままになる（Issue #181）。
       - name: Caddyfile に差分があったときに caddy の再作成を予約する
         ansible.builtin.command: /bin/true
         changed_when: "rsync_result.stdout | default('') is search('(?m)^CHANGED:.*:Caddyfile$')"
         notify: caddy を再作成する
         when: not ansible_check_mode
   ```

   `rsync` の出力は `--out-format=CHANGED:%i:%n` なので、変更された行だけに
   `CHANGED:` が付く。`--check` では rsync 自体が走らないため `when` で外す。

5. **ゲートウェイのヘルス確認**（`/_health` の待ち合わせの後、スモークの前）:

   ```yaml
       - name: ゲートウェイの /healthz が 200 を返すまで待つ
         ansible.builtin.uri:
           url: "https://chatgpt.{{ app_domain }}/healthz"
           status_code: 200
           return_content: false
         register: gateway_health
         until: gateway_health.status | default(0) == 200
         retries: 30
         delay: 5
   ```

   `script/smoke_check.rb`（既存 21 項目）は変えない。ゲートウェイは別サービスなので、
   app.yml 側の 1 タスクにした。

### 10.3 バックアップ（`roles/backup` + `script/gateway_db_backup.sh`）

- `script/gateway_db_backup.sh` を新設（`script/db_backup.sh` と同じ流儀）:
  - `docker compose -f compose.production.yaml exec -T gateway-db pg_dump -U gateway -d gateway --no-owner --no-privileges | gzip`
  - 出力先 `/var/backups/agent-bank/gateway-db/`（700）、一時ファイル経由 + `gzip -t`
    で検証してから `mv`、`KEEP`（既定 30）で世代管理、`DRY_RUN=1` 対応
  - 復元は `gunzip -c <file> | docker compose exec -T gateway-db psql -U gateway -d gateway`
- `ansible/roles/backup/defaults/main.yml` に `gateway_backup_keep: 30`。
- `templates/agent-bank-backup.cron.j2` に 1 行追加（MySQL の 18:00 と重ねない）:

  ```cron
  10 {{ backup_schedule_hour }} * * * root cd {{ app_dir }} && KEEP={{ gateway_backup_keep }} bash script/gateway_db_backup.sh >> {{ backup_log }} 2>&1
  ```

- ログは既存の `db-backup.log` に相乗りする（logrotate の定義は変更不要）。
- 世代数を 30 にする理由: DB を失うと全 ChatGPT 接続が再認可になる（店舗トークンが
  暗号化保存のみ）。

### 10.4 その他

- `ansible/README.md` の「13. アプリ反映」「18. 実態と違うまま残した点」に、
  ゲートウェイのサービス・pull・バックアップを追記する。
- `script/deploy_production.sh`（手動経路）にも `pull gateway` を追加する。
  caddy の再作成は既に毎回やっている。
- `documents/guides/domain_setup.md` の DNS 事業者（GoDaddy → さくらのDNS）の
  記述を直す（任意）。

---

## 11. 監視・ヘルスチェック

| 層 | 何を見るか |
|---|---|
| compose healthcheck | `GET http://127.0.0.1:8080/healthz`（Node の `fetch`）。`depends_on` は `gateway-db` の `pg_isready` |
| `app.yml` | `GET https://chatgpt.{{ app_domain }}/healthz` が 200（デプロイのたび） |
| VPS 上 | `docker compose ps` に `gateway` / `gateway-db` が healthy で出る |
| ログ | `docker compose logs gateway`（JSON を stdout、json-file 10m×3）。失敗はここを見る |
| メトリクス | なし（既存に Prometheus 等が無いため、今回も足さない）。必要なら次段で `/healthz` の外形監視を足す |

---

## 12. リソース見積もり

| 項目 | 見積もり | 根拠 |
|---|---|---|
| `gateway` の常駐メモリ | 60〜150 MiB（ピーク 250 MiB 未満） | Node 22 + Fastify + pg pool。`mem_limit: 256m` は実測までの上限 |
| `gateway-db` の常駐メモリ | 90〜130 MiB | `shared_buffers=64MB` + プロセス + 接続数個。`mem_limit: 192m` |
| 追加メモリ合計 | 約 150〜280 MiB（上限 448 MiB） | 実測 926 MiB used / 1034 MiB available / swap 767 MiB used。上限まで使うと合計 ~1.4 GiB。**swap 使用が増える前提で実測すること** |
| ディスク（イメージ） | +400〜500 MB | `postgres:17-alpine` ≈ 270MB、Node イメージ ≈ 150〜250MB |
| ディスク（DB） | 数 MB〜数百 MB | 下表 |
| ディスク空き | 49 GB | 影響は小さい。ただし**タグ付きイメージは消さない運用**（ansible/README §12）なので、ゲートウェイのリリースごとに ~200MB 増える |

### DB サイズの見積もり

支配的なのは `audit_logs`（1 行 ≒ 250〜350 バイト、インデックス込み）。

| シナリオ | `tools/call` 件数 | 90 日（保持上限）の監査ログ |
|---|---|---|
| 立ち上げ期 | 1,000 件/日 | 約 30 MB |
| 中規模 | 20,000 件/日 | 約 550〜630 MB |

- `tenants` / `connections` / `access_tokens` / `refresh_tokens` は件数が少なく無視できる。
- WAL（既定 `max_wal_size=1GB`）と vacuum の余裕。実測は `SELECT pg_size_pretty(pg_database_size('gateway'));`。
- 保持期限の掃除（認可の一時データ 1 時間、期限切れトークン 30 日、監査 90 日）が
  動いていれば上限は上記の範囲に収まる。

---

## 13. カットオーバー手順と検証

### 13.1 前提

1. ゲートウェイのイメージが GHCR にあり、単体で `/healthz` が 200（別タスク）。
2. §15 の未決事項（少なくとも Q1・Q2・Q3）が決まっている。
3. `gateway_image_tag` / イメージ名 / ポート（8080）が実装に一致している。

### 13.2 手順（順序を守る）

| # | 作業 | 場所 | 確認 |
|---|---|---|---|
| 1 | A `chatgpt` → `153.126.189.79` を追加 | さくらのDNS | `dig +short chatgpt.rakuichi-rakumon.jp @1.1.1.1` |
| 2 | `.env` に秘密を追記（§9.3） | VPS | `grep -cE '^(GATEWAY_POSTGRES_PASSWORD|GATEWAY_TOKEN_ENCRYPTION_KEY|OPENAI_APPS_CHALLENGE_TOKEN)=' .env` が 3（値は見ない） |
| 3 | GHCR の読み取り用の認証を置く（private の場合） | VPS | `/root/.docker/config.json` が存在（中身は見ない） |
| 4 | 実装（compose / Caddyfile / ansible）を反映 | リポジトリ | `--check` → 本体（`--diff` は付けない） |
| 5 | 検証（§13.3） | 手元 / VPS | 全部通る |

```bash
# 4 の実行（既存の流れどおり）
cd ansible
ansible-playbook playbooks/app.yml --check
ansible-playbook playbooks/app.yml
```

### 13.3 検証コマンド

```bash
# ゲートウェイ（公開 URL）
curl -fsS -o /dev/null -w '%{http_code}\n' https://chatgpt.rakuichi-rakumon.jp/healthz   # => 200
curl -sS  -o /dev/null -w '%{http_code}\n' https://chatgpt.rakuichi-rakumon.jp/mcp        # => 405
curl -sS -X POST -H 'Content-Type: application/json' -d '{}' -D - -o /dev/null \
  https://chatgpt.rakuichi-rakumon.jp/mcp | grep -iE '^(HTTP/|www-authenticate:)'
#   => HTTP/2 401
#      www-authenticate: Bearer resource_metadata="https://chatgpt.rakuichi-rakumon.jp/.well-known/oauth-protected-resource/mcp"
curl -sS https://chatgpt.rakuichi-rakumon.jp/.well-known/oauth-authorization-server | jq -r .issuer
#   => https://chatgpt.rakuichi-rakumon.jp
curl -sS https://chatgpt.rakuichi-rakumon.jp/.well-known/oauth-protected-resource \
  | jq '{resource, authorization_servers, scopes_supported}'
curl -sS -o /dev/null -w '%{http_code}\n' https://chatgpt.rakuichi-rakumon.jp/.well-known/openai-apps-challenge
#   => 404（トークン未設定のあいだ） / 200（設定後）

# TLS
openssl s_client -servername chatgpt.rakuichi-rakumon.jp -connect chatgpt.rakuichi-rakumon.jp:443 </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates
#   => subject=CN=chatgpt.rakuichi-rakumon.jp, issuer は Let's Encrypt

# 既存ドメインの回帰
curl -fsS -o /dev/null -w '%{http_code}\n' https://rakuichi-rakumon.jp/ja        # => 200
curl -fsS -o /dev/null -w '%{http_code}\n' https://rakuichi-rakumon.jp/_health   # => 200
# 既存のスモーク（21 項目）は app.yml の最後で自動実行される
```

```bash
# VPS 上
cd /opt/agent-bank && . ./script/lib/sudo_stdin.sh
sudo_run docker compose -f compose.production.yaml ps        # gateway / gateway-db が healthy
sudo_run docker compose -f compose.production.yaml logs --tail=50 gateway
sudo_run docker stats --no-stream --format '{{.Name}} mem={{.MemUsage}}'
free -m                                                       # swap の増え方を見る
sudo_run docker compose -f compose.production.yaml exec gateway-db \
  psql -U gateway -d gateway -c 'select version();'
```

### 13.4 ロールバック

1. 実装のコミットを戻して `ansible-playbook playbooks/app.yml`（caddy が再作成され
   `chatgpt.…` ブロックが消える）。
2. 残ったコンテナを止める（`/opt/agent-bank` で `sudo_run` 経由）:
   `docker compose -f compose.production.yaml rm -sf gateway gateway-db`。
   データも捨てるなら `docker volume rm agent-bank_gateway_pgdata`（**接続とテナントが
   消える**）。
3. さくらのDNS で A `chatgpt` を削除。
4. `.env` の `GATEWAY_*` は残してよい（次回に再利用）。

一度 ChatGPT に登録した origin は変えられないため、ロールバック後に再開する場合は
同じ `chatgpt.rakuichi-rakumon.jp` に戻す（別名に移さない）。

---

## 14. セキュリティ・運用上の注意

- **ゲートウェイは `lamprey` 上で `mysql` / `redis` にも到達できる。** `env_file` で
  秘密を渡さないのはその前提でもある（ゲートウェイが漏れても DB の資格情報は
  コンテナ内に無い）。最小権限を詰めるなら §6.5 の分離。
- **`/healthz` は公開**（認証なし）。情報を返さない実装を守る（仕様）。
- **レート制限・CORS・CSRF はゲートウェイ側**（仕様 §8）。Caddy は素通しするので、
  実装側の防御が直接公開される。IP のハッシュ化・本文をログに出さないことも含む。
- **`Caddy` のアクセスログ（JSON）には URL とステータスが残る。** 本文とトークンは
  残らない。ログは `json-file` 10m×3 で上限済み。
- **`.env` の秘密をコマンドライン・変数・ログに出さない**（`documents/ops/secret_handling.md`）。
  `docker compose config` は展開後の値を出すので、共有・記録しない。
- ゲートウェイのコンテナは `read_only` / `no-new-privileges` などの強化を任意で
  検討できる（実装イメージが `/tmp` に書くなら tmpfs を足す）。

---

## 15. 未決の判断（オーナー / 実装側に確認したいこと）

| # | 論点 | 提案（既定） | 決める人 |
|---|---|---|---|
| Q1 | イメージの置き場と名前。GHCR の package を private にするか public にするか | `ghcr.io/routeflags/agent-bank-gateway`・**private**・読み取り PAT を `/root/.docker/config.json` に置く | 実装（リポジトリ名）/ オーナー（private か） |
| Q2 | ゲートウェイの待受ポートと、管理画面の公開範囲 | `8080`。管理画面は同一オリジンの `/admin`（別認証）。IP 制限はゲートウェイ側で行う | 実装 |
| Q3 | 管理画面の初期管理者の渡し方 | `.env` の `GATEWAY_ADMIN_*` を初回だけ使う（名前は実装に合わせる） | 実装 |
| Q4 | `mem_limit` の初期値と見直し | `gateway: 256m` / `gateway-db: 192m`。M0 と M6 で `docker stats` を実測して確定 | オーナー（承認）/ 実測は実装 |
| Q5 | ネットワークを分けるか | 既定は合意どおり `lamprey`。最小権限を優先するなら専用ブリッジ（§6.5） | オーナー |
| Q6 | `TRUSTED_PROXY_CIDRS` の固定 | `172.18.0.0/16` を `vars.yml` に置く（ipam 固定はしない） | オーナー（現状で可か） |
| Q7 | `GATEWAY_BASE_URL` の持ち方 | `app_domain` から導出（`https://chatgpt.{{ app_domain }}`）。`app_domain` の変更は実質禁止と注記 | オーナー |
| Q8 | バックアップの世代数とオフサイト | `gateway-db` は KEEP=30（同じ `/var/backups`）。オフサイト退避は今回のスコープ外 | オーナー |
| Q9 | 監査ログ保持日数 | 90 日（仕様どおり） | 仕様 |
| Q10 | デプロイ経路を ansible に一本化するか、`deploy_production.sh` も並行して直すか | 両方差分を同じ内容にする（`pull gateway`） | 実装 |

---

## 16. 実装タスク（agent-bank 側）

| ファイル | 変更 |
|---|---|
| `compose.production.yaml` | `gateway` / `gateway-db` サービス、`gateway_pgdata` ボリューム（§6） |
| `Caddyfile` | `chatgpt.{$APP_DOMAIN:localhost}` ブロック（§5.1） |
| `.env.example` | `GATEWAY_*` キーと説明（値は空） |
| `ansible/inventory/group_vars/all/vars.yml` | `gateway_image_tag` / `gateway_trusted_proxy_cidrs` / `gateway_audit_retention_days` |
| `ansible/playbooks/app.yml` | managed_env / required_env_keys / pull / Caddyfile 差分検出 / healthz 検証 |
| `ansible/roles/backup/defaults/main.yml` | `gateway_backup_keep` |
| `ansible/roles/backup/templates/agent-bank-backup.cron.j2` | gateway DB のダンプ行 |
| `script/gateway_db_backup.sh` | 新規 |
| `script/deploy_production.sh` | `pull gateway` を追加 |
| `ansible/README.md` | 13 章 / 18 章に追記 |
| `documents/guides/domain_setup.md` | DNS 事業者の記述を修正（任意） |

DNS のレコード追加（さくらのDNS）だけはオーナー作業。VPS と `.env` への秘密の
記入も運用者（オーナー）が行う。

---

## 17. 参考

- 仕様の正本: ec-cube-ai-chat-assistant42 `Documents/GATEWAY_IMPLEMENTATION_PLAN.md`
  （特に §3 エンドポイント、§4 データモデル、§8 セキュリティ要件、§14.4 配置先）
- [documents/guides/domain_setup.md](../guides/domain_setup.md) — ドメイン・DNS・HTTPS の既存手順
- [ansible/README.md](../../ansible/README.md) — 13 章 アプリ反映、14 章 実行順序、18 章 未対応事項
- [documents/ops/secret_handling.md](../ops/secret_handling.md) — 秘密の置き場所と禁止事項
- [documents/plans/20261028-vps-phase4.md](20261028-vps-phase4.md) — Caddy 導入時の設計
- Issue #121（ドメイン・HTTPS）、#181（Caddyfile とランタイムのずれ）、#184（ログ保持）
