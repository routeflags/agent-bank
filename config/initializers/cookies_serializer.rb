# Be sure to restart your server when you modify this file.

# Specify a serializer for the signed and encrypted cookie jars.
# Valid options are :json, :marshal, and :hybrid.
#
# :marshal から :json へ切り替えた（Issue #163）。理由:
#
# - Rails 8.1 の既定は :json。:marshal は任意クラスの復元を許すため、
#   secret_key_base が漏れた場合に Marshal 経由の攻撃面（brakeman の
#   MarshalLoad 警告）を抱える。
# - セッションに入れている値は文字列・整数・nil だけで、JSON で表現できる。
#
# 影響: 旧 :marshal 形式のセッション Cookie は復号後のデシリアライズに失敗し、
# 既存のログイン状態は失われる（利用者が少数のうちに切り替える判断）。
#
# 旧 Cookie を送った利用者が 500 に遭わないためのミドルウェアや rescue_from は
# 入れていない。ActionDispatch 自身がデシリアライズ失敗を握り潰して nil を返し、
# セッションを捨てて続行するため（Rails 8.1 の
# ActionDispatch::Cookies::SerializedCookieJars#parse と
# EncryptedKeyRotatingCookieJar#parse）。重ねて rescue を置いても同じ結果になる
# だけで、状態と概念を増やす。この挙動は
# spec/requests/cookies_serializer_spec.rb で固定している。
#
# 運用・ロールバック手順は documents/guides/security_hardening.md を参照。
Rails.application.config.action_dispatch.cookies_serializer = :json
