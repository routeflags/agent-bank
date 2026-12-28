#!/usr/bin/env bash
# VPS（さくらのVPS）へ本番デプロイする（Issue #99）。
#
# やること:
#   1. 作業ツリーを VPS の REMOTE_DIR へ rsync（.env とビルド成果物は除外）
#   2. VPS 上で `docker compose build web worker` → `up -d`
#      （worker は web と同じイメージを別タグで持つため、web だけ build すると
#       バッチ・メールなど非同期処理が旧コードのまま残る。Issue #181）
#   3. web の healthcheck が通るまで待つ
#   4. コンテナ内から script/smoke_check.rb を実行して回帰確認
#
# 使い方（ローカルのリポジトリ直下で実行）:
#   bash script/deploy_production.sh
#   HOST=ubuntu@1.2.3.4 bash script/deploy_production.sh
#   SKIP_SMOKE=1 bash script/deploy_production.sh     # スモークを省略
#
# 前提:
# - VPS の `~/.sudo_pass`（600、1 行だけの sudo パスワード）があること。
#   無い場合は従来どおり `~/.env` の `ROOT_PASSWORD` を読む（移行途中のフォールバック）。
# - VPS の `${REMOTE_DIR}/.env` は rsync で上書きしない（秘密情報の置き場）。
# - 秘密情報は一切表示しない。コマンドは VPS 側で組み立て、パスワードは
#   `sudo -S` に標準入力で直接流す（script/lib/sudo_stdin.sh）。値はシェル変数に
#   載らないため、このスクリプトを `bash -x` で動かしてもトレースに出ない。
#   置き場所と移行手順は documents/ops/secret_handling.md。
set -euo pipefail

HOST="${HOST:-ubuntu@153.126.189.79}"
REMOTE_DIR="${REMOTE_DIR:-/opt/agent-bank}"
COMPOSE_FILE="${COMPOSE_FILE:-compose.production.yaml}"
SKIP_SMOKE="${SKIP_SMOKE:-0}"

cd "$(dirname "$0")/.."

echo "==> 1/4 rsync: $(pwd) -> ${HOST}:${REMOTE_DIR}"
rsync -az --delete \
  --exclude '.git' \
  --exclude '.delta' \
  --exclude '.env' \
  --exclude 'config/database.yml' \
  --exclude 'node_modules' \
  --exclude 'client/node_modules' \
  --exclude 'vendor/bundle' \
  --exclude 'tmp' \
  --exclude 'log' \
  --exclude 'public/assets' \
  --exclude 'public/webpack' \
  --exclude 'app/assets/webpack' \
  --exclude 'app/assets/javascripts/i18n' \
  --exclude 'public/packs' \
  --exclude 'public/system' \
  --exclude 'client/app/i18n' \
  --exclude 'client/app/routes' \
  --exclude '.sass-cache' \
  --exclude 'REVISION' \
  --exclude 'ansible/.vault_pass' \
  --exclude 'ansible/inventory/group_vars/all/vault.yml' \
  --exclude '.rspec_status' \
  ./ "${HOST}:${REMOTE_DIR}/"

echo "==> 2/4 build + up（VPS 上）"
ssh -o BatchMode=yes "$HOST" "REMOTE_DIR='${REMOTE_DIR}' COMPOSE_FILE='${COMPOSE_FILE}' bash -s" <<'REMOTE'
set -euo pipefail
cd "$REMOTE_DIR"
# sudo パスワードは ~/.sudo_pass（無ければ ~/.env の ROOT_PASSWORD）から標準入力へ
# 直接流す。値は変数に載らないので `bash -x` でもトレースに出ない。
. ./script/lib/sudo_stdin.sh

# worker は web と同じ Dockerfile だが別イメージとしてタグ付けされる。
# web だけを build すると worker が旧コードのまま稼働し続けるため、両方 build する。
sudo_run docker compose -f "$COMPOSE_FILE" build web worker
# ChatGPT プラグイン用 MCP ゲートウェイのイメージを取得する（GHCR のタグは .env の GATEWAY_IMAGE_TAG）。
# private GHCR で認証が無い環境では、VPS に事前ロードした同タグのイメージを使う。
GATEWAY_IMAGE_TAG=$(sed -n 's/^GATEWAY_IMAGE_TAG=//p' .env | head -1)
if [ -z "$GATEWAY_IMAGE_TAG" ] || ! sudo_run docker image inspect "ghcr.io/routeflags/agent-bank-gateway:${GATEWAY_IMAGE_TAG}" >/dev/null 2>&1; then
  sudo_run docker compose -f "$COMPOSE_FILE" pull gateway
fi
# `up -d` は `depends_on: condition: service_healthy` を満たすまで待つ。web の
# 起動（マイグレーション + Passenger）が長引くと healthcheck の retries を使い
# 切って unhealthy と判定され、ここで異常終了して caddy が起動しないまま
# デプロイが途中で止まる。そのため失敗しても続行し、次のフェーズで
# healthy を待ってから全サービスを起動し直す。
sudo_run docker compose -f "$COMPOSE_FILE" up -d \
  || echo "note: up -d が依存関係のヘルス待ちで失敗しました（web の起動待ち）。healthcheck フェーズで再試行します。"
# Caddyfile は単一ファイルの bind mount なので、ホスト側のファイルを差し替えても
# `up -d` では再作成されず、コンテナが古い inode を掴んだまま残る（Issue #181）。
# 毎回 caddy だけ再作成し、ディスクの設定とランタイムを一致させる。
# 証明書は caddy_data ボリュームにあるため再取得は発生しない。
sudo_run docker compose -f "$COMPOSE_FILE" up -d --force-recreate caddy || true
REMOTE

echo "==> 3/4 healthcheck 待ち"
ssh -o BatchMode=yes "$HOST" "REMOTE_DIR='${REMOTE_DIR}' COMPOSE_FILE='${COMPOSE_FILE}' bash -s" <<'REMOTE'
set -euo pipefail
cd "$REMOTE_DIR"
# sudo パスワードは ~/.sudo_pass（無ければ ~/.env の ROOT_PASSWORD）から標準入力へ
# 直接流す。値は変数に載らないので `bash -x` でもトレースに出ない。
. ./script/lib/sudo_stdin.sh

for i in $(seq 1 60); do
  status=$(sudo_run docker compose -f "$COMPOSE_FILE" ps --format '{{.Service}} {{.Health}}' 2>/dev/null | grep '^web ' || true)
  case "$status" in
    "web healthy")
      echo "web: healthy"
      # 2/4 で依存関係のヘルス待ちにより起動できなかったサービス（caddy 等）を
      # ここで起動する。既に起動済みのサービスには影響しない。
      sudo_run docker compose -f "$COMPOSE_FILE" up -d
      # ゲートウェイの DB マイグレーション（冪等）。serve は自動実行しない。
      sudo_run docker compose -f "$COMPOSE_FILE" run --rm --no-deps gateway migrate
      exit 0 ;;
  esac
  sleep 10
done
echo "error: web が healthy になりません（最後の状態: ${status:-unknown}）" >&2
sudo_run docker compose -f "$COMPOSE_FILE" logs --tail=40 web >&2 || true
exit 1
REMOTE

if [ "$SKIP_SMOKE" = "1" ]; then
  echo "==> 4/4 スモーク: 省略（SKIP_SMOKE=1）"
  exit 0
fi

echo "==> 4/4 スモーク（コンテナ内から）"
ssh -o BatchMode=yes "$HOST" "REMOTE_DIR='${REMOTE_DIR}' COMPOSE_FILE='${COMPOSE_FILE}' bash -s" <<'REMOTE'
set -euo pipefail
cd "$REMOTE_DIR"
# sudo パスワードは ~/.sudo_pass（無ければ ~/.env の ROOT_PASSWORD）から標準入力へ
# 直接流す。値は変数に載らないので `bash -x` でもトレースに出ない。
. ./script/lib/sudo_stdin.sh

# 公開ホスト名は .env の APP_DOMAIN（Caddy のサイトアドレス）に合わせる。
APP_DOMAIN=$(sed -n 's/^APP_DOMAIN=//p' .env | head -1)
# 本番は Caddy が http → https にリダイレクト（308）するため https で叩く。
# http のままだと全件 308 になりスモークが誤失敗する。
BASE="https://${APP_DOMAIN:-localhost}"

echo "smoke base: $BASE"
sudo_run docker run --rm --network host \
  -v "${REMOTE_DIR}/script/smoke_check.rb:/tmp/smoke_check.rb:ro" \
  agent-bank-web ruby /tmp/smoke_check.rb "$BASE"
REMOTE

echo "==> デプロイ完了"
