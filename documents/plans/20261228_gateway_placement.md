# ChatGPT プラグイン用 MCP ゲートウェイ — 本番配置設計（`chatgpt.rakuichi-rakumon.jp`）

- 作成日: 2026-12-28
- 対象: `chatgpt.rakuichi-rakumon.jp` に置く **MCP ゲートウェイの配置**（DNS / Caddy / compose / Ansible / `.env` / バックアップ / 監視 / カットオーバー）
- ゲートウェイの**アプリ実装は別タスク**（別リポジトリ・別デプロイ）。この文書は agent-bank 側の配置だけを扱う
- 仕様の正本: ec-cube-ai-chat-assistant42 リポジトリの `Documents/GATEWAY_IMPLEMENTATION_PLAN.md`（§14.4 が本配置の決定、§10.1 が検証の 3 層）。プラグイン側の店舗 MCP（`/mcp` + OAuth）は
  **1.5.0 以降**が前提（11 ツール・`orders.write`・`termsAcknowledged`・`mcp_enabled`）
- 決定済み（オーナー / 前スレッド回答）: 本番 origin `https://chatgpt.rakuichi-rakumon.jp`、この VPS（`rakuichi-rakumon.jp` / `153.126.189.79`）に Docker サービスとして同居、Caddy は独立ブロック、`lamprey` ネットワークに追加、DNS は A `chatgpt` → `153.126.189.79`、`GATEWAY_BASE_URL` は公開後固定、**実装言語は Go（クリーンアーキテクチャー、§17）**

---

## 0. 提案の要約

| # | 論点 | 提案 | 一言の理由 |
|---|---|---|---|
| 1 | イメージ取得 | **別リポジトリで CI ビルド → GHCR（private）へ push**。compose は `image:` で参照（タグ固定）し、デプロイ時に `compose pull` | VPS は 1.9GiB で swap 767MiB 使用中。Go のビルドを VPS で回さない。コードの正本と実行物を分ける |
| 2 | compose サービス | `gateway`（Go / 8080）と `gateway-db`（`postgres:17-alpine`）を `lamprey` に追加。ホストへポート公開なし | 既存 5 サービスと同じ流儀。UFW / パケットフィルタ変更不要 |
| 3 | DB 共用 | **不可**（既存は MariaDB 11.4、仕様は PostgreSQL 15+）。専用コンテナ・専用ロール・専用 DB・専用ボリューム | 接続エンジンが違う。テナント／接続／監査ログはゲートウェイの信頼境界に置く |
| 4 | `TRUSTED_PROXY_CIDRS` | `172.18.0.0/16`（実測した `agent-bank_lamprey` のサブネット） | Caddy はこのブリッジ上で `172.18.0.x` から接続する |
| 5 | シークレット | VPS の `/opt/agent-bank/.env`（600）に `GATEWAY_*` を追加。compose は**明示 `environment:` で必要な値だけ**渡す（`env_file: .env` は使わない） | Stripe / DB / SECRET_KEY_BASE をゲートウェイに渡さない |
| 6 | 監視 | compose healthcheck に `/healthz`（DB 接続確認込み）、`app.yml` に `https://chatgpt.…/healthz` の 200 検証を追加 | 既存にメトリクス基盤は無い（同じ前提を維持） |
| 7 | バックアップ | `script/gateway_db_backup.sh`（`pg_dump` → gzip）を新設し、既存 cron に 1 行追加。KEEP=30 | 失うと全 ChatGPT 接続が再認可になる。MySQL の 18:00 の 10 分後に回す |
| 8 | Ansible | `app.yml`: managed_env / required_env_keys / `pull gateway` / **Caddyfile 差分時の caddy 再作成** | 現状の穴（§2.4）: rsync で変えた Caddyfile は caddy が古い inode を掴んだまま |
| 9 | 管理 UI | **持たない**（`/admin` 配下は 404）。テナント登録・承認・停止、接続失効、監査閲覧、クリーンアップは operator CLI（`tenant` / `connection` / `audit` / `cleanup`、§17.11） | HTTP の管理画面を公開しないので攻撃面と Caddy ブロックが増えない |
| 10 | 実装 | **Go（クリーンアーキテクチャー）**。単一バイナリ・distroless・`gateway healthcheck`（§17） | 仕様 §12 #1 の未決（TS + Fastify 推奨）を置き換える。メモリとイメージが小さい |

---

## 1. 仕様のうち配置に効くもの

ゲートウェイ本体の詳細は仕様書に譲り、配置設計が依存する前提だけ列挙する。

| 項目 | 内容 |
|---|---|
| 実装言語 | Go（クリーンアーキテクチャー、§17）。仕様 §12 #1 の未決を確定 |
| 公開 URL | `https://chatgpt.rakuichi-rakumon.jp/mcp`（固定）。`GATEWAY_BASE_URL` は `https://chatgpt.rakuichi-rakumon.jp`。Host ヘッダから組み立てない |
| 公開パス | `/.well-known/oauth-protected-resource`（＋ `/mcp`）、`/.well-known/oauth-authorization-server`、`/.well-known/openai-apps-challenge`、`/oauth/*`（authorize / store/callback / store/consent / token / revoke / register / client.json）、`/mcp`、`/healthz` |
| プロトコル | Stateless Streamable HTTP（JSON 応答）。`GET /mcp` は 405、`OPTIONS /mcp` は 204。**SSE は使わない**（`flush_interval` 不要） |
| ボディ | `/mcp` は最大 256 KiB。受付 `application/json` と `application/octet-stream` |
| タイムアウト | 店舗への外向きは接続 3 秒 / 全体 15 秒。応答 1 MiB 上限 |
| ツールカタログ | プラグイン 1.5.0 の **11 ツール**（商品 7 + 注文履歴 2 + 注文 2）。`prepare_order` / `place_order` を含む。必要スコープは各ツールの `_meta.securitySchemes` で示し、`tools/list` は接続のスコープに関係なく 11 ツールを返す |
| スコープ | `catalog.read`（商品 7）/ `orders.read`（注文履歴 2）/ `orders.write`（注文 2）。店舗 OAuth にも同じ名前で要求する |
| 店舗へのヘッダ | 店舗 `POST <store>/mcp` の全リクエストに `X-Ec-Cube-Client: gateway`（店舗の注文レポートで `channel = mcp_gateway` に集計） |
| テナント要件 | プラグイン **1.5.0 以降**。Discovery の `termsAcknowledged: true` が必須、店舗が MCP を停止（`mcp_enabled = 0`）すると Discovery・`/mcp`・OAuth がすべて 404 `{"error":"mcp_disabled"}` → 登録拒否／定期再確認で `suspended` |
| DB | PostgreSQL 15+。テーブル 9 種。トークンは SHA-256 ハッシュ、店舗トークンは暗号化（鍵 32 バイト） |
| 環境変数 | `GATEWAY_BASE_URL`, `DATABASE_URL`, `TOKEN_ENCRYPTION_KEY`, `OPENAI_APPS_CHALLENGE_TOKEN`, `TRUSTED_PROXY_CIDRS`, `AUDIT_RETENTION_DAYS`, `CORS_ALLOWED_ORIGINS`, `RUN_MIGRATIONS`（ほか `PORT`）。管理画面用の資格情報は無い |
| 管理操作 | HTTP の管理画面は持たない（`/admin` 配下はどのメソッドも 404）。テナント登録・承認・停止・再確認、接続の一覧・失効、監査閲覧、クリーンアップは operator CLI（§17.11） |
| ヘルス | `GET /healthz` → 200（DB 接続確認を含む。詳細は返さない） |
| 監査 | 90 日保持。本文とトークンはログに残さない。例外は `place_order` 成功時の `order_no` で、`audit_logs.order_no` に記録する（引数・本文・PII は記録しない） |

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
  P -->|"reverse_proxy gateway:8080"| G["gateway (Go, :8080)"]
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
      # Go ランタイムのソフト上限。cgroup の mem_limit より少し内側に置く（§17.8）。
      GOMEMLIMIT: "96MiB"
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
      # distroless にはシェルも curl も無いので、同じバイナリのサブコマンドで叩く（§17.7）。
      test: ["CMD", "/gateway", "healthcheck"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 20s
    # 初期値。M0 で docker stats を実測してから決める（compose 冒頭のコメントどおり）。
    mem_limit: 128m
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
- healthcheck は **ゲートウェイ自身の `healthcheck` サブコマンド**（`GET
  http://127.0.0.1:8080/healthz` を叩いて 0/1 で返す）。distroless にはシェルも
  curl も無い。`/healthz` は DB 接続確認を含むので、これが通ればゲートウェイと
  DB の両方が生きている。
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
- **実装（2026-12-28）**: `serve` は自動マイグレーションしないため、`app.yml` と
  `script/deploy_production.sh` が `docker compose run --rm --no-deps gateway migrate`
  をデプロイのたびに実行する（冪等）。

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
- 依存ロック（`go.mod` / `go.sum`）を固定し、`CGO_ENABLED=0` で build（§17.8）。CI は `go test -race ./...` / `go vet` / `govulncheck` を回す（仕様 §8）。
- ロールバックは `gateway_image_tag` を戻して再デプロイ（`compose up -d` がイメージ
  差分で gateway を再作成する）。

### 7.2 代替: VPS 上でビルド（推奨しない）

`Dockerfile` をゲートウェイリポジトリに置き、そのソースを VPS の別ディレクトリ
（例: `/opt/agent-bank-gateway`）へ rsync して、`app.yml` の build 対象に追加する。

- 既存の `web` / `worker` と同じ流儀ではあるが、`rsync --delete` はこの
  リポジトリを `/opt/agent-bank` に送るので、別リポジトリのソースを送る経路を
  もう 1 本足す必要がある。
- Go のビルド（`go build`）は軽いが、モジュール取得とキャッシュ、既存の Rails の
  アセットビルドとの同時実行を 1.9GiB（swap 767MiB 使用中）の VPS に載せる利点が
  無い。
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
| `GATEWAY_IMAGE_TAG` | 取得するイメージのタグ | `vars.yml` の `gateway_image_tag` から ansible が書く | リリースごと |
| `GATEWAY_BASE_URL` | origin 固定 | ansible（`https://chatgpt.{{ app_domain }}`） | **公開後は変更不可** |
| `TRUSTED_PROXY_CIDRS` | 信頼するプロキシ | ansible（§5.2） | ネットワーク変更時 |
| `AUDIT_RETENTION_DAYS` | 監査ログ保持（既定 90） | ansible | ポリシー変更時 |

- **手入力が要るのは秘密の 3 行だけ**（表の 1〜3 行目）。残りは `app.yml` の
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
   private GHCR で読み取り認証が無い環境では、VPS に事前ロードした同タグの
   イメージを使えるよう、先に `docker image inspect` でローカル有無を確認し、
   無いときだけ pull する（実装は `app.yml` と `deploy_production.sh`）。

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

6. **DB マイグレーション**（`スタックを起動する` の後、`/healthz` 待ちの前）:

   ```yaml
       - name: ゲートウェイの DB マイグレーションを実行する
         ansible.builtin.command:
           cmd: sudo -S -p '' docker compose -f {{ compose_file }} run --rm --no-deps gateway migrate
           chdir: "{{ app_dir }}"
           stdin: "{{ vault_sudo_password | default('') }}"
         changed_when: false
   ```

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

### 10.4 保持期限の掃除（`gateway cleanup`）

`serve` からの定期実行は無い（`gateway cleanup` は別プロセス）。日次の cron を追加する（例: 03:40。18:00 のバックアップ・日曜 04:30 の ClamAV と重ねない）:

```cron
40 3 * * * root cd {{ app_dir }} && docker compose -f compose.production.yaml exec -T gateway /gateway cleanup >> /var/log/agent-bank/gateway-cleanup.log 2>&1
```

- 削除するのは期限切れの認可一時データ・アクセス/リフレッシュトークン・`AUDIT_RETENTION_DAYS` より古い監査ログ・終了したレートカウンタの窓。出力は表ごとの件数だけ（秘密・行の値は出さない）。終了コードは 0/1/2。
- `roles/backup` の `agent-bank-backup.cron.j2` に追加し、ログは `roles/malware/templates/logrotate-agent-bank.j2` の対象（`gateway-cleanup.log`）にも足す。
- `docker compose exec` は `gateway` が起動している必要がある。再起動直後を避け 03:40 に置く。

### 10.5 その他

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
| compose healthcheck | コンテナ内で `/gateway healthcheck`（`GET http://127.0.0.1:8080/healthz`）。`depends_on` は `gateway-db` の `pg_isready` |
| `app.yml` | `GET https://chatgpt.{{ app_domain }}/healthz` が 200（デプロイのたび） |
| VPS 上 | `docker compose ps` に `gateway` / `gateway-db` が healthy で出る |
| ログ | `docker compose logs gateway`（JSON を stdout、json-file 10m×3）。失敗はここを見る |
| メトリクス | なし（既存に Prometheus 等が無いため、今回も足さない）。必要なら次段で `/healthz` の外形監視を足す |

---

## 12. リソース見積もり

| 項目 | 見積もり | 根拠 |
|---|---|---|
| `gateway` の常駐メモリ | 15〜40 MiB（ピークも 100 MiB 未満） | Go の単一バイナリ + pgxpool。`GOMEMLIMIT=96MiB` / `mem_limit: 128m` は実測までの上限 |
| `gateway-db` の常駐メモリ | 90〜130 MiB | `shared_buffers=64MB` + プロセス + 接続数個。`mem_limit: 192m` |
| 追加メモリ合計 | 約 105〜170 MiB（上限 320 MiB） | 実測 926 MiB used / 1034 MiB available / swap 767 MiB used。上限まで使っても合計 ~1.25 GiB。**swap 使用が増える前提で実測すること** |
| ディスク（イメージ） | +300〜350 MB | `postgres:17-alpine` ≈ 270MB、Go の distroless イメージ ≈ 30MB（§17.8） |
| ディスク（DB） | 数 MB〜数百 MB | 下表 |
| ディスク空き | 49 GB | 影響は小さい。ただし**タグ付きイメージは消さない運用**（ansible/README §12）なので、ゲートウェイのリリースごとに ~30MB 増える |

### DB サイズの見積もり

支配的なのは `audit_logs`（1 行 ≒ 250〜350 バイト、インデックス込み）。

| シナリオ | `tools/call` 件数 | 90 日（保持上限）の監査ログ |
|---|---|---|
| 立ち上げ期 | 1,000 件/日 | 約 30 MB |
| 中規模 | 20,000 件/日 | 約 550〜630 MB |

- `tenants` / `connections` / `access_tokens` / `refresh_tokens` は件数が少なく無視できる。
- 1.5.0 で `audit_logs.order_no` が増えるが、`place_order` の成功行だけに入る任意列なので行サイズへの影響は軽微。
- WAL（既定 `max_wal_size=1GB`）と vacuum の余裕。実測は `SELECT pg_size_pretty(pg_database_size('gateway'));`。
- 保持期限の掃除（認可の一時データ 1 時間、期限切れトークン 30 日、監査 90 日）が
  動いていれば上限は上記の範囲に収まる。

---

## 13. カットオーバー手順と検証

### 13.1 前提

1. ゲートウェイのイメージが GHCR にあり、単体で `/healthz` が 200（別タスク）。
2. §15 の未決事項（Q1〜Q3 は決定済み）が決まっている。
3. `gateway_image_tag` / イメージ名 / ポート（8080）が実装に一致している。
4. ゲートウェイの埋め込みカタログが**プラグイン 1.5.0 の 11 ツール**（`orders.write` を含む）で、契約テストが通っている。
5. テナント候補の店舗が**プラグイン 1.5.0 以降**（`termsAcknowledged` あり）。`www.thch-vape.shop` は現在 1.1.2 なので 1.5.0 へ更新してから登録する（§17.4・§17.5）。

### 13.2 手順（順序を守る）

| # | 作業 | 場所 | 確認 |
|---|---|---|---|
| 1 | A `chatgpt` → `153.126.189.79` を追加 | さくらのDNS | `dig +short chatgpt.rakuichi-rakumon.jp @1.1.1.1` |
| 2 | `.env` に秘密を追記（§9.3） | VPS | `grep -cE '^(GATEWAY_POSTGRES_PASSWORD|GATEWAY_TOKEN_ENCRYPTION_KEY|OPENAI_APPS_CHALLENGE_TOKEN)=' .env` が 3（値は見ない） |
| 3 | GHCR の読み取り用の認証を置く（private の場合） | VPS | `/root/.docker/config.json` が存在（中身は見ない） |
| 4 | 実装（compose / Caddyfile / ansible）を反映 | リポジトリ | `--check` → 本体（`--diff` は付けない） |
| 5 | 検証（§13.3） | 手元 / VPS | 全部通る |
| 6 | テナント登録・承認（§13.4） | VPS / オーナー | `tenant list` に登録した店舗が `active` で出る |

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

3 層の検証手順（① モック店舗の自動テスト → ② 実 EC-CUBE 1.5.0 との結合 → ③ 公開 URL +
実機 ChatGPT）は仕様 `GATEWAY_IMPLEMENTATION_PLAN.md` §10.1 が正本。上のコマンドは入口
（層 2 の前半）を抜いたもの。

### 13.4 テナント登録と承認（operator CLI）

カットオーバー後のテナント追加は HTTP の管理画面ではなく、VPS 上の operator CLI で行う（§17.11）。`tenant register` は店舗へ通信せず `pending` で保存し、`tenant approve` が最初の疎通（Discovery と `/mcp` の所有確認）になる。

```bash
# VPS 上（docker を実行できる権限。sudo が要る場合は root シェルで実行する）
cd /opt/agent-bank
docker compose -f compose.production.yaml exec -T gateway \
  /gateway tenant register --url https://www.thch-vape.shop --name 店舗名 < /path/to/connection-token
docker compose -f compose.production.yaml exec -T gateway /gateway tenant list
docker compose -f compose.production.yaml exec -T gateway /gateway tenant show <id>
# オーナーが tenant show の店舗 URL と規約確認を確認してから承認する
docker compose -f compose.production.yaml exec -T gateway /gateway tenant approve <id> --by <operator>
docker compose -f compose.production.yaml exec -T gateway /gateway audit list --limit 20
```

- 接続トークンは標準入力から渡す（値は引数・シェル変数・履歴に載せない）。`sudo_run` は標準入力を sudo のパスワードに使うため、`sudo` が要る場合は `sudo -i` で root シェルに入ってから実行する。
- `tenant approve` が失敗したときは状態を変えず、stderr に理由コード（`mcp_disabled` / `terms_acknowledged` / `store_unavailable` / `ownership`）が出る。未承認テナントにはゲートウェイは一切通信しない。
- `connection list <tenant-id>` / `connection revoke <id>`、`tenant recheck [<id>]`、`tenant suspend <id>` も同じ経路（§17.11）。

### 13.5 ロールバック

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
- **HTTP の管理画面は無い**（`/admin` 配下はどのメソッドも 404）。管理操作は operator CLI を VPS 上で実行し、管理用の資格情報は持たない（§17.11）。
- **監査ログの例外は `place_order` 成功時の `order_no` だけ**（1.5.0）。引数・応答本文・会員情報・PII は記録しない。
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
| Q2 | ゲートウェイの待受ポートと、管理画面の公開範囲 | **決定（2026-12-28）**: `8080`。HTTP の管理画面は作らない（`/admin` 配下は 404） | オーナー（決定済み） |
| Q3 | 管理画面の管理者の渡し方 | **決定（2026-12-28）**: HTTP 管理画面は廃止し、管理画面用の資格情報は持たない。操作は operator CLI（§17.11） | オーナー（決定済み） |
| Q4 | `mem_limit` の初期値と見直し | `gateway: 128m` / `gateway-db: 192m`。M0 と M6 で `docker stats` を実測して確定 | オーナー（承認）/ 実測は実装 |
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
| `.env.example` | `GATEWAY_*` キーと説明（値は空。管理画面用のキーは置かない） |
| `ansible/inventory/group_vars/all/vars.yml` | `gateway_image_tag` / `gateway_trusted_proxy_cidrs` / `gateway_audit_retention_days` |
| `ansible/playbooks/app.yml` | managed_env / required_env_keys / pull / Caddyfile 差分検出 / healthz 検証 |
| `ansible/roles/backup/defaults/main.yml` | `gateway_backup_keep` |
| `ansible/roles/backup/templates/agent-bank-backup.cron.j2` | gateway DB のダンプ行と `gateway cleanup` の日次行（§10.4） |
| `ansible/roles/malware/templates/logrotate-agent-bank.j2` | `gateway-cleanup.log` を対象に追加 |
| `script/gateway_db_backup.sh` | 新規 |
| `script/deploy_production.sh` | `pull gateway` を追加 |
| `ansible/README.md` | 13 章 / 18 章に追記 |
| `documents/guides/domain_setup.md` | DNS 事業者の記述を修正（任意） |

ゲートウェイ側（`routeflags/agent-bank-gateway`）は M1〜M5 と Issue #1〜#17 を実装済み（作業ブランチ `feat/gateway-m1-m5`、owner 承認待ち）。1.5.0 対応の主な箇所:

| ファイル | 変更 |
|---|---|
| `internal/adapter/catalog/tool-catalog.json` | プラグイン 1.5.0 の `openai-plugin/tool-catalog.json`（11 ツール）へ差し替え |
| `internal/domain/scope.go` | `orders.write` を追加 |
| `internal/adapter/store/mcp.go` | 店舗 `POST /mcp` に `X-Ec-Cube-Client: gateway` を付与 |
| `internal/adapter/postgres/migrations/0004_audit_order_no.sql` | `audit_logs.order_no text` を追加 |
| `internal/usecase/`（M3/M4） | `termsAcknowledged: true` 必須、404 `mcp_disabled` → `suspended`、`place_order` 成功時の `order_no` 記録 |
| `internal/cli/` / `internal/usecase/operator.go` | operator CLI（§17.11）に置き換え。HTTP の `/admin` と管理画面用の資格情報は削除（owner 決定 2026-12-28） |

テナント側（オーナー / 店舗）: `www.thch-vape.shop` のプラグインを 1.1.2 → **1.5.0 以降**へ更新してから登録する（1.4.x は `termsAcknowledged` が無く掲載対象外）。

DNS のレコード追加（さくらのDNS）だけはオーナー作業。VPS と `.env` への秘密の
記入も運用者（オーナー）が行う。

ゲートウェイ側リポジトリの成果物（`Dockerfile`・`tool-catalog.json`・CI・Go の
実装）は §17。

---

## 17. ゲートウェイ実装設計（Go + クリーンアーキテクチャー）

仕様 §12 #1 の「実装言語・スタック（未決）」は **Go + クリーンアーキテクチャー**
に決めた（オーナー決定）。この節は、配置設計（§1〜§16）と噛み合う範囲で、
ゲートウェイ側リポジトリの実装の形を定める。実装そのものは別リポジトリ
（`routeflags/agent-bank-gateway`。M0〜M5・Issue #1〜#17 を実装済み、作業ブランチ `feat/gateway-m1-m5`、owner 承認待ち）。

### 17.1 言語・実行形

| 項目 | 決定 |
|---|---|
| 言語 | Go 1.27（`go.mod` の go ディレクティブは 1.27.5。初回 CI の govulncheck が 1.27.4 の net/http・encoding/json の既知脆弱性を指摘したため上げた） |
| 実行形 | 単一バイナリ（`CGO_ENABLED=0`）。`gcr.io/distroless/static-debian12:nonroot` に置く（CA 証明書入り・シェル無し・nonroot） |
| 待受 | `PORT`（既定 8080）。§6.1 の compose と一致させる |
| サブコマンド | `gateway serve`（既定）/ `gateway migrate` / `gateway healthcheck` / `gateway version` / `gateway hash-password`（汎用ユーティリティ）/ operator CLI（`tenant` / `connection` / `audit` / `cleanup`、§17.11） |
| 管理操作 | HTTP の管理画面は持たない（`/admin` 配下は 404）。VPS 上で `docker compose exec gateway /gateway ...`（または root 実行）を使う |
| 依存 | 標準ライブラリ中心。追加は `github.com/jackc/pgx/v5`（+ `pgxpool`）と `golang.org/x/crypto`（argon2）だけ |
| 外部フレームワークを入れない理由 | エンドポイントは 13 本。標準の `net/http`（Go 1.22+ の `GET /path` パターン）、`html/template`、`log/slog`、`crypto/*`、`net/netip` で足りる。依存を減らすことが仕様 §8 のサプライチェーン要件にも合う |

### 17.2 レイヤと依存方向

```mermaid
flowchart LR
  D["delivery/http（ハンドラ・ミドルウェア・テンプレート）"] --> U["usecase（フロー・ポート定義）"]
  U --> M["domain（エンティティ・値オブジェクト・エラー）"]
  A1["adapter/postgres"] --> U
  A2["adapter/store（店舗 OAuth / MCP）"] --> U
  A3["adapter/crypto / clock / rand / catalog"] --> U
  C["cmd/gateway（composition root）"] --> D
  C --> CLI["cli（operator CLI）"]
  CLI --> U
  C --> A1
  C --> A2
  C --> A3
```

- **依存は内側へだけ**。`domain` は標準ライブラリだけ（`net/url`・`net/netip`・`time`・`crypto/rand` 程度）。`usecase` は `domain` にだけ依存し、外部 I/O は自分が定義した**ポート（interface）**越しに使う。
- **adapter はポートの実装**。`postgres` / `store` / `crypto` は `usecase` が定義した interface を満たす。SQL・HTTP・鍵形式などの都合を内側に漏らさない。
- **delivery は HTTP の都合だけ**を扱う（パース・認証ヘッダ・ステータス・JSON-RPC の封筒）。業務判断は usecase に置く。
- **composition root は `cmd/gateway/main.go`**。設定読込・マイグレーション・DI・HTTP サーバ起動・シグナル処理を行う。
- **operator CLI も composition root から usecase を呼ぶ**。`internal/cli` が引数を解釈し、`OperatorService` / `CleanupService` を呼ぶ（§17.11）。
- トランザクション境界は **usecase**（`TxManager.WithinTx(ctx, func(r Repos) error)`）。adapter はトランザクションを跨がない。

### 17.3 ディレクトリ構成（ゲートウェイ側リポジトリ）

```text
agent-bank-gateway/                  # 別リポジトリ（routeflags/agent-bank-gateway）
├── cmd/gateway/main.go              # composition root とサブコマンド
├── internal/
│   ├── domain/
│   │   ├── tenant.go   connection.go   client.go
│   │   ├── authrequest.go   flows.go   token.go   audit.go
│   │   └── storeurl.go   scope.go   errors.go
│   ├── usecase/
│   │   ├── port.go                  # リポジトリ・外部クライアント・暗号・時計・乱数・カタログ
│   │   └── tenant.go / authorize.go / token.go / mcp.go / operator.go / cleanup.go / ratelimit.go
│   ├── cli/                         # operator CLI（tenant / connection / audit / cleanup）
│   ├── adapter/
│   │   ├── postgres/                # pgxpool・マイグレーション（migrations/ を embed）
│   │   │   └── migrations/              # 連番 SQL（0001_init.sql 〜 0004_audit_order_no.sql）
│   │   ├── store/                   # SSRF 安全な Dialer・店舗 MCP クライアント
│   │   ├── crypto/                  # AES-256-GCM 鍵リング・argon2id
│   │   ├── clock/
│   │   └── catalog/                 # tool-catalog.json（go:embed）
│   └── delivery/http/               # package httpapi
│       ├── router.go  middleware.go  respond.go
│       ├── wellknown.go  health.go  mcp.go
│       └── （M2 以降: oauth.go / consent.go / store.go / templates/）
├── Dockerfile
├── .github/workflows/ci.yml
└── go.mod / go.sum
```

`tool-catalog.json` と `migrations/*.sql` は `go:embed` が同じパッケージ配下の
ファイルしか埋め込めないため、`internal/adapter/catalog/` と
`internal/adapter/postgres/migrations/` に置く。

`tool-catalog.json` は**プラグイン 1.5.0 の `openai-plugin/tool-catalog.json`（11 ツール、
`prepare_order` / `place_order` を含む）のコピー**。手で編集しない。1.4.1 の 9 ツールの
ままだと契約テストと注文ツールで落ちる。

### 17.4 ドメインの要点

- **値オブジェクト**
  - `StoreURL`: 構築時に正規化（スキーム・ホストを小文字化、既定ポート除去）し、`https` のみ・ポート 443 のみ・クエリ / フラグメント / userinfo 禁止・IP リテラル禁止・パスは保持。`Origin()` を持ち、`GATEWAY_BASE_URL` と origin が一致するテナントを拒否（仕様 D13）。
  - `Scope`: `catalog.read` / `orders.read` / `orders.write` の 3 値だけを定義。
  - `Token`: 平文は発行時に 1 回だけ返し、保存は `TokenHash`（SHA-256 の 16 進）。
- **エンティティ**: `Tenant`（`pending` / `active` / `suspended`）、`Connection`（`active` / `needs_reauth` / `revoked`、スコープ、店舗トークンは暗号文のまま保持）、`OAuthClient`、`AuthRequest`（10 分・1 回限り）、`StoreAuthFlow` / `PendingConnection`（10 分）、`AuditLog`（`place_order` 成功時のみ `order_no` を持つ。引数・本文・PII は持たない）。
- **不変条件**: 1 接続 = 1 テナント = 1 クライアント。`Tenant` が `active` でなければ
  認可も `tools/call` も拒否。リフレッシュの再利用を検出したら接続ごと失効。
  **テナント登録は店舗へ通信せず `pending`** で保存し、**承認（`Approve`）が最初の疎通**
  （Discovery の `termsAcknowledged: true` と `/mcp` の所有確認）。未承認のテナントには
  どの経路も通信しない（再確認も未承認 ID は拒否）。テナントにできるのはプラグイン
  1.5.0 以降の店舗だけ。`mcp_enabled = 0`（404 `mcp_disabled`）は承認失敗の理由コードにし、
  定期再確認では `suspended` にする。
- **ドメインエラー**: `ErrNotFound` / `ErrExpired` / `ErrReplay` / `ErrInvalidScope` / `ErrTenantSuspended` / `ErrConsentDenied` / `ErrInvalidToken` / `ErrStoreUnavailable` / `ErrTermsNotAcknowledged` / `ErrMCPDisabled` /
  `ErrOwnershipNotVerified`。HTTP / JSON-RPC への写像は delivery の表で行う。

### 17.5 ユースケースとポート

| ユースケース | 主な流れ | 主なポート |
|---|---|---|
| `tenant.Register` / `Approve` / `Suspend` / `Recheck` | 登録は URL 正規化・重複・自 origin を検証し、接続トークンを暗号化保存して **店舗へ通信せず `pending`**。**`Approve` が最初の疎通**で、Discovery（`termsAcknowledged: true`）と `/mcp` の所有確認（`initialize` の `serverInfo.name == "ec-mcp"` と **11 ツール名**、1.5.0）を通ったときだけ `active`（`suspended` からの再有効化も `Approve`）。失敗は状態を変えず理由コード（`mcp_disabled` / `terms_acknowledged` / `store_unavailable` / `ownership`）を返す。`Recheck` は `active` かつ承認済みのみ対象で、未承認 ID は店舗を呼ばず拒否 | `TenantRepo`, `StoreMCPClient`, `StoreOAuthClient`, `TokenCipher`, `Clock` |
| `authorize.Start` | `/oauth/authorize` の検証（`client_id`・`redirect_uri` 完全一致・`scope` が `catalog.read` / `orders.read` / `orders.write` の範囲・PKCE S256・`resource`）→ `auth_requests` 保存 | `ClientRepo`, `AuthRequestRepo`, `Clock` |
| `authorize.ToStore` | 店舗 URL の照合（active テナントのみ）→ 店舗 `/authorize` への 302 URL を組み立てる → `store_auth_flows` | `TenantRepo`, `StoreAuthFlowRepo`, `StoreOAuthClient` |
| `authorize.StoreCallback` | `state` / `iss` 検証 → 店舗 `/token` で交換 → `pending_connections` → 同意画面 | `StoreAuthFlowRepo`, `PendingConnectionRepo`, `StoreOAuthClient`, `TokenCipher` |
| `authorize.Consent` | 許可なら `connections` を作り認可コードを発行して ChatGPT へ 302（`iss` 付き）。拒否は `error=access_denied` | `PendingConnectionRepo`, `ConnectionRepo`, `AuthRequestRepo` |
| `token.Exchange` | PKCE 検証・コード 60 秒・1 回限り・再利用で接続失効 → アクセス（1 時間）/リフレッシュ（30 日・回転） | `AuthRequestRepo`, `ConnectionRepo`, `TokenRepo` |
| `token.Refresh` / `Revoke` | 回転と再利用検出。失効は店舗 `/revoke` をベストエフォート | `TokenRepo`, `ConnectionRepo`, `StoreOAuthClient` |
| `client.Register` | DCR（公開クライアント・redirect_uri 制限・10 回/時/IP・総数上限） | `ClientRepo`, `RateLimiter` |
| `mcp.Handle` | 認証 → メソッド分岐（`tools/list` は 11 ツール）。`tools/call` のみスコープ検査（`catalog.read` / `orders.read` / `orders.write`）→ 店舗トークン取得（期限切れなら refresh）→ `StoreMCPClient.CallTool`（`X-Ec-Cube-Client: gateway`）→ 監査（`place_order` 成功時は `order_no`） | `TokenRepo`, `ConnectionRepo`, `TenantRepo`, `StoreMCPClient`, `ToolCatalog`, `AuditRepo`, `Clock` |
| `operator.*` / `cleanup.Run` | operator CLI（§17.11）。`tenant list` / `show` / `approve` / `suspend` / `recheck`、`connection list` / `revoke`（`RevokeAllForConnection` + `connections.status = revoked` + 店舗 revoke ベストエフォート）、`audit list`（`AUDIT_RETENTION_DAYS` の範囲・新しい順・既定 100 / 上限 200 件・`order_no` を含む）、`cleanup`（期限切れの認可一時データ・トークン・監査ログ・レートカウンタの窓を表ごとに削除） | 各 Repo |

ポート（`usecase/port.go`）は `TenantRepo` / `ClientRepo` / `ConnectionRepo` /
`AuthRequestRepo` / `StoreAuthFlowRepo` / `PendingConnectionRepo` / `TokenRepo` /
`AuditRepo` / `RateLimiter` / `TxManager` / `StoreOAuthClient` / `StoreMCPClient` /
`ToolCatalog` / `TokenCipher` / `PasswordHasher` / `Clock` / `IDGen` / `Rand`。
**interface は使う側（usecase）に置く**。

### 17.6 アダプタの要点

- **Postgres（`adapter/postgres`）**
  - `pgxpool`（`MaxConns=10`、`statement_timeout=5s` を DSN か pool config で設定）。SQL は手書き。
  - コード消費は `UPDATE auth_requests SET consumed_at = now() WHERE id = $1 AND consumed_at IS NULL RETURNING ...`、リフレッシュ回転は `SELECT ... FOR UPDATE` で同じ接続を直列化。どちらも 1 トランザクション。
  - マイグレーションは `embed.FS` の連番 SQL を `schema_migrations` で管理し、`gateway migrate` で適用（起動時自動は `RUN_MIGRATIONS=true` のときだけ）。
  - 期限切れ行の削除は `gateway cleanup`（別プロセスで実行。`serve` からの定期実行は無い）。1 トランザクションにまとめず、子テーブルから先に消す（各 DELETE は冪等）。件数だけ stdout に出す。
- **店舗クライアント（`adapter/store`）**
  - SSRF 対策は**カスタム `DialContext`**: `net.Resolver` で解決 → 全アドレスを `netip.Addr` で判定（loopback / private / link-local / CGNAT `100.64.0.0/10` / multicast / unspecified `0.0.0.0/8` / ULA `fc00::/7` / IPv4-mapped `::ffff:0:0/96` を拒否）→ 解決した IP に固定して `tls.Dialer`（`ServerName = host`）。
  - `http.Client` は `CheckRedirect: func(...) error { return http.ErrUseLastResponse }`、`Timeout: 15s`、`net.Dialer.Timeout: 3s`、応答は `io.LimitReader(resp.Body, 1<<20)`。`Resolver` と `Dialer` を差し替え可能にして SSRF 行列を単体テストする。
  - 証明書検証は標準のまま（`InsecureSkipVerify` は使わない）。
  - 店舗 `POST <store>/mcp` には常に `X-Ec-Cube-Client: gateway` を付ける（1.5.0 D14。無いと店舗の注文レポートが `mcp_direct` になる）。
- **暗号（`adapter/crypto`）**
  - 店舗トークン: AES-256-GCM（`crypto/aes` + `cipher.NewGCM`）。保存形式は `kid || nonce(12B) || ciphertext` を base64。`TOKEN_ENCRYPTION_KEY` は `kid:base64(32B)`（将来はカンマ区切りで複数鍵、先頭が現行）。
  - トークン: `crypto/rand` 32 バイト → 64 文字の 16 進。ハッシュは SHA-256 の 16 進。
  - パスワードハッシュ: `golang.org/x/crypto/argon2`（PHC 文字列 `$argon2id$v=19$m=...,t=...,p=...$salt$hash`）。`gateway hash-password` で生成するが、HTTP 管理画面の廃止後は汎用ユーティリティ（ゲートウェイ自身は照合しない）。
- **ツールカタログ（`adapter/catalog`）**
  - `tool-catalog.json`（プラグイン 1.5.0 の 11 ツール）を `go:embed` して読み込み。`_meta.securitySchemes` による必要スコープの判定は usecase の `Scope`（`catalog.read` / `orders.read` / `orders.write`）で行う。
- **時計 / 乱数 / ID** は interface にして、テストでは固定値・連番を差し込む。

### 17.7 HTTP の境界（`delivery/http`）

- **ルーター**: 標準の `http.ServeMux`。`GET /mcp` に 405 を返すため、`/mcp` はメソッド無しで登録してハンドラ内で分岐（`OPTIONS` → 204、`GET` → 405、`POST` → 認証 → JSON-RPC）。
- **管理用 HTTP は無い**: `/admin` 配下はどのメソッドも 404。管理操作は operator CLI（§17.11）。
- **ミドルウェア**（`http.Handler` のラップ）: リクエスト ID（`X-Request-Id` を返す）、構造化アクセスログ（`log/slog` の JSON。トークン・本文・認可コードは出さない）、パニック回復、タイムアウト、`http.MaxBytesReader`（`/mcp` 256 KiB、OAuth 16 KiB）、セキュリティヘッダ、レート制限（超過は 429 + `Retry-After`。limiter 障害は fail open）。
- **クライアント IP**: `RemoteAddr` を `netip.ParseAddrPort` し、`TRUSTED_PROXY_CIDRS` に含まれるときだけ `X-Forwarded-For` の右端から最初の未信頼ホップを採る（`netip.Prefix.Contains`）。監査ログには SHA-256 でハッシュして入れる。
- **Content-Type**: `/mcp` は `application/json` と `application/octet-stream` のみ。それ以外は 415。
- **未認証**: `WWW-Authenticate: Bearer resource_metadata="<BASE>/.well-known/oauth-protected-resource/mcp"`（トークン提示時は `error="invalid_token"` を付ける）。
- **エラーの写像**: ドメインエラー → 表で 4xx / JSON-RPC エラーへ。内部エラーの文言は返さない。
- **HTML（`/oauth/authorize`・同意画面・エラー）**: `html/template` の自動エスケープ。CSP は `default-src 'self'; style-src 'self'; form-action 'self'; base-uri 'none'`（外部リソースなし。CSS は埋め込みを `/static/` で配信する）。CSRF はフロー行に保持したランダム値と `SameSite=Lax` Cookie の二重化。
- **サーバ設定**: `ReadHeaderTimeout 5s` / `ReadTimeout 10s` / `WriteTimeout 30s`（`tools/call` は店舗応答込みで最大 15 秒）/ `IdleTimeout 60s` / `MaxHeaderBytes 16 KiB`。SIGTERM で `Shutdown`。
- **`/healthz`**: `pgxpool.Ping` を 2 秒のタイムアウトで呼び、OK なら 200、失敗なら 503。本文は最小限（詳細は返さない）。`gateway healthcheck` は同じ `/healthz` を HTTP で叩いて 0/1 を返す。

### 17.8 Dockerfile とビルド（案）

```dockerfile
# ゲートウェイ側リポジトリ（go.mod の go ディレクティブに合わせる）
FROM golang:1.27-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
ARG VERSION=dev
RUN CGO_ENABLED=0 go build -trimpath \
      -ldflags "-s -w -X main.version=${VERSION}" \
      -o /out/gateway ./cmd/gateway

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/gateway /gateway
USER nonroot:nonroot
EXPOSE 8080
ENTRYPOINT ["/gateway"]
CMD ["serve"]
```

- `distroless/static` は CA 証明書と `/etc/passwd` を含むので、店舗への HTTPS と nonroot 実行がそのまま成立する。シェルは無いので、compose の healthcheck は `["CMD", "/gateway", "healthcheck"]`（§6.1）。
- イメージサイズは約 30 MB（Node ベースの 150〜250 MB に対して小さい）。タグ付きイメージを残す運用（ansible/README §12）でもディスクの増え方が小さい。
- 環境変数は起動時に検証して fail fast（`GATEWAY_BASE_URL` は https の origin でパスを持たない、`TRUSTED_PROXY_CIDRS` は CIDR として解釈できる、`TOKEN_ENCRYPTION_KEY` は 32 バイトに復号できる、`PORT` は 1〜65535、など）。
- `GOMEMLIMIT=96MiB`（§6.1）でランタイムのソフト上限を cgroup の `mem_limit: 128m` より内側に置く。

### 17.9 テスト

| 種別 | 対象 | 手段 |
|---|---|---|
| Unit（domain） | StoreURL の正規化・SSRF 分類・スコープ・状態遷移 | table-driven の `go test`。`net/netip` の行列（`127.0.0.1`, `10.0.0.1`, `172.16.0.1`, `192.168.1.1`, `169.254.169.254`, `100.64.0.1`, `0.0.0.0`, `::1`, `fc00::1`, `::ffff:127.0.0.1`, マルチキャスト） |
| Unit（usecase） | 認可・同意・トークン交換・回転・再利用検出・停止・MCP 分岐、`tenant register` が店舗へ通信しないこと・`approve`/`recheck`（未承認は拒否）、`orders.write` のスコープ検査、`termsAcknowledged: false` と 404 `mcp_disabled` の拒否／`suspended`、`place_order` 成功時の `order_no`、operator CLI（tenant / connection / audit / cleanup） | インメモリのフェイクポート |
| Adapter（postgres） | リポジトリ・トランザクション・条件付き UPDATE（コード消費の単一性） | 使い捨ての Postgres（Docker / 一時スキーマ） |
| HTTP（delivery） | メタデータ・401 + `WWW-Authenticate`・405・OPTIONS/CORS・HTML エスケープ・CSRF・レート制限・`/admin` 404 | `net/http/httptest` |
| SSRF | 解決後に private 等を拒否・IP 固定・リダイレクト不追従・応答 1 MiB 上限 | フェイクの `Resolver` / `Dialer` |
| Contract | 埋め込み `tool-catalog.json` とプラグイン 1.5.0 の `openai-plugin/tool-catalog.json` の完全一致（**11 ツール**の name / title / description / inputSchema / annotations / `_meta.securitySchemes` とサーバー `instructions`） | プラグイン側は `php bin/export-tool-catalog.php --check` でも固定（別リポジトリ） |
| Integration | モック店舗（OAuth + MCP）で認可〜refresh〜revoke、`X-Ec-Cube-Client: gateway` ヘッダ、`audit_logs.order_no`、店舗エラー・タイムアウト、テナント停止、operator CLI | `httptest.Server` のモック店舗 |
| 静的 | `gofmt` / `go vet ./...` / `govulncheck ./...`、ユニットは `-race` | CI |

### 17.10 M0 の範囲と配置の関係

配置（DNS / Caddy / compose / Ansible）を通すのに必要なのは、**M0 の `/healthz`
（DB ping）と `gateway healthcheck` / `gateway migrate` だけ**。ここまでできれば
§13.3 のうち `/healthz`・TLS 証明書・apex の回帰は先に確認できる。OAuth メタデータ・
`401 + WWW-Authenticate`・`GET /mcp` の 405 などの検証は M1〜M2 の完了後に通る。
M1 以降は同じコンテナ・同じイメージタグの更新で入る（`gateway_image_tag` を上げる
だけ）。operator CLI は M3（HTTP 管理画面は作らない）。M1 の `tools/list` は 1.5.0 の 11 ツール。

検証は仕様 `GATEWAY_IMPLEMENTATION_PLAN.md` §10.1 の 3 層に従う: 層 1 = モック店舗での
自動テスト（`go test -race ./...`）、層 2 = 実 EC-CUBE 1.5.0 との結合、層 3 = 公開 URL +
実機 ChatGPT（M6）。

### 17.11 operator CLI（HTTP 管理画面なし）

HTTP の管理画面（`/admin`）は廃止した（owner 決定 2026-12-28）。テナント・接続・監査・クリーンの操作は、`serve` と同じ環境変数（`GATEWAY_BASE_URL` / `DATABASE_URL` / `TOKEN_ENCRYPTION_KEY` など）で動く operator CLI で行う。コンテナのイメージは distroless（シェル無し）なので、`/gateway` を直接実行する。

| コマンド | 内容 |
|---|---|
| `gateway tenant register --url <store> --name <表示名>` | 店舗 URL を正規化して保存（接続トークンは標準入力から読む。**店舗へ通信せず** `pending`） |
| `gateway tenant list` / `gateway tenant show <id>` | 店舗 URL・状態・承認記録・接続トークンの有無（`stored` / `none`） |
| `gateway tenant approve <id> --by <name>` | 承認 = **最初の疎通**（Discovery と `/mcp` の所有確認）。成功で `active`。失敗は状態を変えず、stderr に理由コード（`mcp_disabled` / `terms_acknowledged` / `store_unavailable` / `ownership`） |
| `gateway tenant suspend <id>` / `gateway tenant recheck [<id>]` | 停止。再確認は `active` かつ承認済みのみ対象（未承認 ID は店舗を呼ばず拒否） |
| `gateway connection list <tenant-id>` / `gateway connection revoke <id>` | 接続の一覧・失効（失効は店舗の `/oauth/revoke` へベストエフォートで伝播） |
| `gateway audit list [--limit N]` | `AUDIT_RETENTION_DAYS` の範囲で新しい順。既定 100・上限 200 件。`order_no` を含む |
| `gateway cleanup` | 期限切れの認可一時データ・トークン・古い監査ログ・レートカウンタの窓を削除（別プロセス。§10.4） |

- 実行例（VPS 上。`gateway` が起動していること）:

  ```bash
  cd /opt/agent-bank
  docker compose -f compose.production.yaml exec -T gateway /gateway tenant list
  docker compose -f compose.production.yaml exec -T gateway /gateway tenant approve <id> --by <operator>
  ```

  `docker` に sudo が要る環境では `sudo_run` の標準入力と競合するため、`sudo -i` で root シェルに入ってから実行し、接続トークンは標準入力（ファイル等）から渡す。トークン値を引数・シェル変数・履歴に載せない（`documents/ops/secret_handling.md`）。
- 出力は平文テキストで、接続トークン・店舗トークン・暗号文は一切出さない。終了コードは 0（成功）/ 1（操作失敗）/ 2（使用法エラー）。実行全体に 2 分のタイムアウト。
- `--by` は省略すると OS ユーザー名になるが、distroless では引けないので **必ず `--by <name>` を渡す**。
- `tenant approve` はオーナーが `tenant show` で店舗 URL を確認し、規約違反商品がないことを見てから実行する（承認するまでゲートウェイは店舗へ一切通信しない）。
- `hash-password` は HTTP 管理画面の廃止後も argon2id の汎用ユーティリティとして残す（ゲートウェイ自身はパスワード照合をしない）。

---

## 18. 参考

- 仕様の正本: ec-cube-ai-chat-assistant42 `Documents/GATEWAY_IMPLEMENTATION_PLAN.md`
  （特に §3 エンドポイント、§4 データモデル、§8 セキュリティ要件、§10.1 検証の 3 層、§14.4 配置先）
- [documents/guides/domain_setup.md](../guides/domain_setup.md) — ドメイン・DNS・HTTPS の既存手順
- [ansible/README.md](../../ansible/README.md) — 13 章 アプリ反映、14 章 実行順序、18 章 未対応事項
- [documents/ops/secret_handling.md](../ops/secret_handling.md) — 秘密の置き場所と禁止事項
- [documents/plans/20261028-vps-phase4.md](20261028-vps-phase4.md) — Caddy 導入時の設計
- Issue #121（ドメイン・HTTPS）、#181（Caddyfile とランタイムのずれ）、#184（ログ保持）
