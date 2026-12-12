#!/usr/bin/env bash
# 秘密情報がログに漏れないことを検証する回帰テスト（再発防止 D・E・F）。
#
# 実サーバー・実 sudo には触れない。/tmp の一時ディレクトリ内のスタブで完結する。
#
# 検証内容:
#   1. 静的点検: script/ 配下に「秘密を変数へ代入して echo する」パターンが無いこと
#      （コメント行は対象外。禁止例を説明する文章を許すため）
#   2. 動的点検: 疑似パスワードファイルと sudo スタブを用意し、
#      script/lib/sudo_stdin.sh を `bash -x` で実行して、
#      トレースに疑似パスワードが現れないこと（~/.sudo_pass と ~/.env の両方）
#   3. script/deploy_production.sh の ssh ヒアドキュメント（リモートブロック）を
#      取り出して同じく `bash -x` で実行し、トレースに値が現れないこと
#
# 「sudo がパスワードを実際に受け取ったか」はスタブが記録するバイト数で確かめる
# （値は記録も表示もしない。しきい値 0 バイトなら検証は無意味なので失敗させる）。
#
# 使い方: bash script/check_secret_handling.sh   # 成功で exit 0
set -euo pipefail

cd "$(dirname "$0")/.."

DUMMY_PLAIN="DUMMY-SECRET-FOR-TEST"
DUMMY_ENV="DUMMY-SECRET-ENV-FOR-TEST"

FAILED=0
ok() { echo "[OK]   $*"; }
ng() {
  echo "[NG]   $*" >&2
  FAILED=1
}
# sudo スタブが記録した「受け取ったパスワードのバイト数」の先頭行を返す（値は扱わない）。
pw_bytes() { awk -F'[ =]' '/^pw-bytes=/ { print $2; exit }' "$1"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/blocks" "$TMP/home-plain" "$TMP/home-env"

# sudo スタブ: 標準入力（＝パスワード）を読み捨て、呼ばれ方とバイト数だけ記録する。
# 値は記録も表示もしない。
cat >"$TMP/bin/sudo" <<'STUB'
#!/usr/bin/env bash
bytes=$(wc -c | tr -d ' ')
printf 'pw-bytes=%s args=%s\n' "$bytes" "$*" >>"${STUB_LOG:?}"
exit "${STUB_RC:-0}"
STUB
# deploy の healthcheck ループ（最大 60 回 × sleep 10）を待たないためのスタブ。
cat >"$TMP/bin/sleep" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$TMP/bin/sudo" "$TMP/bin/sleep"

# --- 1. 静的点検 --------------------------------------------------------------
# 「秘密らしい名前の変数にコマンド出力を代入する」「それを echo する」形を禁止する。
# 行頭（インデントなし）の代入も拾うため `(^|[[:space:]])` で前を緩く括る。
FORBIDDEN=(
  '(^|[[:space:]])PW=\$\('
  '(^|[[:space:]])PASSWORD=\$\('
  'echo "\$\{?PW'
  'echo "\$\{?PASSWORD'
  'echo "\$\{?SECRET'
  '(^|[[:space:]])awk -v pw="\$'
)
for pattern in "${FORBIDDEN[@]}"; do
  hits="$(grep -rnE "$pattern" script --include='*.sh' --exclude='check_secret_handling.sh' || true)"
  # `path:行:# ...` 形式のコメント行は除外する（禁止例を説明する文章を許すため）。
  hits="$(printf '%s\n' "$hits" | grep -vE '^[^:]*:[0-9]+:[[:space:]]*#' | grep -v '^$' || true)"
  if [ -n "$hits" ]; then
    ng "静的: /${pattern}/ が残っています"
    printf '%s\n' "$hits"
  fi
done
[ "$FAILED" = 0 ] && ok "静的: script/ に禁止パターン（秘密の変数代入・echo）なし"

# --- 2. 動的点検（lib 単体）---------------------------------------------------
printf 'OTHER=value\nROOT_PASSWORD=%s\n' "$DUMMY_ENV" >"$TMP/home-env/.env"
chmod 600 "$TMP/home-env/.env"
printf '%s\n' "$DUMMY_PLAIN" >"$TMP/home-plain/.sudo_pass"
chmod 600 "$TMP/home-plain/.sudo_pass"

cat >"$TMP/lib_case.sh" <<'WRAP'
set -euo pipefail
. ./script/lib/sudo_stdin.sh
sudo_run docker compose -f compose.production.yaml ps
WRAP

run_case() {
  local label="$1" home="$2" secret="$3" out="$TMP/case-$1"
  : >"$TMP/stub.log"
  HOME="$home" PATH="$TMP/bin:$PATH" STUB_LOG="$TMP/stub.log" \
    bash -x "$TMP/lib_case.sh" >"$out.out" 2>"$out.err" || true

  if grep -qF -- "$secret" "$out.out" "$out.err"; then
    ng "lib/${label}: bash -x の出力に疑似秘密が現れた"
  elif ! grep -q '^pw-bytes=' "$TMP/stub.log"; then
    ng "lib/${label}: sudo が呼ばれていない（検証が空振り）"
  elif grep -q '^pw-bytes=0 ' "$TMP/stub.log"; then
    ng "lib/${label}: sudo が受け取ったパスワードが 0 バイト"
  else
    ok "lib/${label}: bash -x の出力に値なし（sudo が $(pw_bytes "$TMP/stub.log") バイトのパスワードを受領）"
  fi
}

run_case sudo_pass "$TMP/home-plain" "$DUMMY_PLAIN"
run_case env_fallback "$TMP/home-env" "$DUMMY_ENV"

# --- 3. 動的点検（deploy_production.sh のリモートブロック）----------------------
awk -v dir="$TMP/blocks" '
  /<<.REMOTE.$/ { inside = 1; n++; file = sprintf("%s/block%d.sh", dir, n); next }
  inside && /^REMOTE$/ { inside = 0; close(file); next }
  inside { print > file }
' script/deploy_production.sh

block_count=0
for block in "$TMP"/blocks/block*.sh; do
  [ -f "$block" ] || continue
  name="$(basename "$block" .sh)"
  block_count=$((block_count + 1))

  # cd 先の疑似リモートツリー。本物の .env は rsync で除外されるため、
  # スモークブロックが読む APP_DOMAIN だけを置く。
  rm -rf "$TMP/remote"
  mkdir -p "$TMP/remote/script/lib"
  cp script/lib/sudo_stdin.sh "$TMP/remote/script/lib/"
  printf 'APP_DOMAIN=example.test\n' >"$TMP/remote/.env"

  : >"$TMP/stub.log"
  HOME="$TMP/home-plain" PATH="$TMP/bin:$PATH" \
    REMOTE_DIR="$TMP/remote" COMPOSE_FILE=compose.production.yaml STUB_LOG="$TMP/stub.log" \
    bash -x "$block" >"$TMP/$name.out" 2>"$TMP/$name.err" || true

  if grep -qF -- "$DUMMY_PLAIN" "$TMP/$name.out" "$TMP/$name.err"; then
    ng "deploy/${name}: bash -x の出力に疑似秘密が現れた"
  elif ! grep -q '^pw-bytes=' "$TMP/stub.log"; then
    ng "deploy/${name}: sudo が呼ばれていない（検証が空振り）"
  elif grep -q '^pw-bytes=0 ' "$TMP/stub.log"; then
    ng "deploy/${name}: sudo が受け取ったパスワードが 0 バイト"
  else
    ok "deploy/${name}: bash -x の出力に値なし（sudo $(wc -l <"$TMP/stub.log" | tr -d ' ') 回・$(pw_bytes "$TMP/stub.log") バイト受領）"
  fi
done

if [ "$block_count" -eq 0 ]; then
  ng "deploy: リモートブロックを取り出せなかった（ヒアドキュメントの形が変わった可能性）"
fi

if [ "$FAILED" != 0 ]; then
  echo "失敗: 秘密が出力に現れるか、検証が空振りしています" >&2
  exit 1
fi
echo "すべて OK: 秘密は bash -x の出力にも argv にも現れない"
