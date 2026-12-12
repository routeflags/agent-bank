#!/usr/bin/env bash
# sudo パスワードを「シェル変数に載せず」標準入力で渡すための共通処理。
#
# 背景（再発防止の対象）:
#   以前は `PW=$(sed -n ...); S() { echo "$PW" | sudo -S -p "" "$@"; }` の形で
#   パスワードをシェル変数へ代入していたため、`bash -x` で実行すると xtrace が
#   `+ PW=<実際の値>` と `+ echo <実際の値>` を stderr へ出し、ログに秘密が残った。
#
# このファイルが守る規則（AGENTS.md「7. 秘密情報の扱い」）:
#   - パスワードはファイルから sudo の標準入力へ直接流す
#     （変数・コマンドライン引数・環境変数に載せない）
#   - 秘密を扱う区間は set +x で閉じる
#     （呼び出し側が `bash -x` で動かしても値はトレースに出ない）
#
# 使い方（source して sudo_run を呼ぶ）:
#   . ./script/lib/sudo_stdin.sh
#   sudo_run docker compose -f compose.production.yaml ps
#
# パスワードファイルの探索順:
#   1. 環境変数 SUDO_PASS_FILE（明示指定。読み取り可能なファイルのみ）
#   2. ~/.sudo_pass（1 行だけのパスワード。600 で運用。推奨）
#   3. ~/.env の ROOT_PASSWORD 行（従来の置き場所。移行途中のフォールバック）
#
# 運用手順と漏洩時の初動は documents/ops/secret_handling.md を参照。
# このファイルは秘密の値を表示しないので、`bash -x` で追いかけても安全。

# 使用するパスワードファイルの「パス」を返す（秘密の値は返さない）。
sudo_pw_file() {
  if [ -n "${SUDO_PASS_FILE:-}" ]; then
    [ -r "$SUDO_PASS_FILE" ] || return 1
    printf '%s\n' "$SUDO_PASS_FILE"
  elif [ -r "${HOME}/.sudo_pass" ]; then
    printf '%s\n' "${HOME}/.sudo_pass"
  elif [ -r "${HOME}/.env" ]; then
    printf '%s\n' "${HOME}/.env"
  else
    return 1
  fi
}

# パスワードを標準出力へ書く。sudo -S の標準入力へパイプするためだけに使う。
# 端末・ログ・シェル変数へ出さないこと。
sudo_pw_stream() {
  case "${SUDO_PW_FILE##*/}" in
    .env)
      # 従来の .env 形式。`ROOT_PASSWORD=` 行の値を最初の一致から取る。
      # （`head -1` で打ち切ると pipefail 下で SIGPIPE になり得るため awk で抜ける）
      awk 'sub(/^ROOT_PASSWORD=/, "") { print; exit }' "$SUDO_PW_FILE"
      ;;
    *)
      # ~/.sudo_pass など。1 行だけのパスワードをそのまま使う。
      sed -n '1p' "$SUDO_PW_FILE"
      ;;
  esac
}

# 事前確認: source した時点で止める（ssh 越しのデプロイを途中で失敗させないため）。
SUDO_PW_FILE="$(sudo_pw_file)" || {
  echo "error: sudo 用パスワードが見つかりません。~/.sudo_pass（600・1 行）を用意するか、~/.env に ROOT_PASSWORD を置いてください（documents/ops/secret_handling.md）" >&2
  exit 1
}
if [ ! -s "$SUDO_PW_FILE" ]; then
  echo "error: ${SUDO_PW_FILE} が空です。1 行のパスワードを書いてください（documents/ops/secret_handling.md）" >&2
  exit 1
fi
if [ "${SUDO_PW_FILE##*/}" = ".env" ] && ! grep -q '^ROOT_PASSWORD=.' "$SUDO_PW_FILE"; then
  echo "error: ${SUDO_PW_FILE} に ROOT_PASSWORD がありません。~/.sudo_pass を作成してください（documents/ops/secret_handling.md）" >&2
  exit 1
fi

# sudo にパスワードを標準入力で渡してコマンドを実行する。
#   sudo_run docker compose -f "$COMPOSE_FILE" ps
# 秘密はこの関数の中だけを通る。xtrace は関数内で止め、元の状態に戻す。
sudo_run() {
  local restore_xtrace=0 rc=0
  case "$-" in *x*) restore_xtrace=1 ;; esac
  # ここから秘密を扱う。`bash -x` でも値がログに出ないよう必ず止める。
  set +x
  sudo_pw_stream | sudo -S -p "" "$@"
  rc=$?
  if [ "$restore_xtrace" -eq 1 ]; then
    set -x
  fi
  return "$rc"
}
