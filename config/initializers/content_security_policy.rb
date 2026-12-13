# Be sure to restart your server when you modify this file.

# Define an application-wide content security policy.
# See the Securing Rails Applications Guide for more information:
# https://guides.rubyonrails.org/security.html#content-security-policy-header

# Rails.application.configure do
#   config.content_security_policy do |policy|
#     policy.default_src :self, :https
#     policy.font_src    :self, :https, :data
#     policy.img_src     :self, :https, :data
#     policy.object_src  :none
#     policy.script_src  :self, :https
#     policy.style_src   :self, :https
#     # Specify URI for violation reports
#     # policy.report_uri "/csp-violation-report-endpoint"
#   end
#
#   # Generate session nonces for permitted importmap, inline scripts, and inline styles.
#   config.content_security_policy_nonce_generator = ->(request) { request.session.id.to_s }
#   config.content_security_policy_nonce_directives = %w(script-src style-src)
#
#   # Automatically add `nonce` to `javascript_tag`, `javascript_include_tag`, and `stylesheet_link_tag`
#   # if the corresponding directives are specified in `content_security_policy_nonce_directives`.
#   # config.content_security_policy_nonce_auto = true
#
#   # Report violations without enforcing the policy.
#   # config.content_security_policy_report_only = true
# end

# Issue #191: CSP を「報告のみ（Report-Only）」で導入する。
#
# 違反レポートは `/csp-report`（config/routes.rb の proc）で受けて
# 1 行の `[csp] ...` として残す。外部サービスへは送らない。
# 実測と判断の記録は documents/guides/security_hardening.md の 9.8。
#
# 実測（2026-12-13、本番 `rakuichi-rakumon.jp`、Caddy のアクセスログ 14 時間・
# 約 550 リクエスト、うちブラウザ UA 264）: CSP 違反レポートは **0 件**。
# 受け口そのものはダミー 1 件を送って 204 とログ行が出ることを確認した。
# 0 件は「違反が無い」ではなく「下の緩和が必要なものをすべて許可している」
# ためなので、締め直しは静的棚卸しを根拠に決めた。
#
# 緩和を残す根拠（いずれも外すと壊れる）:
# - script-src 'unsafe-eval': 配信バンドルが初期化時に `Function("return this")()`
#   を呼ぶ（lodash / core-js / html5shiv / closure）。外すと EvalError で
#   初期化が止まる。
# - script-src 'unsafe-inline': インライン script は Haml の `:javascript`
#   フィルタが生の `<script>` を出す（`javascript_tag` ではない）ので
#   `content_security_policy_nonce_auto` の対象外。加えて `onclick=` 等の
#   属性ハンドラが `app/views` に 14 箇所あり、`script-src-attr` も絞れない。
# - style-src 'unsafe-inline': テンプレートに `style="..."` が 73 箇所ある
#   （nonce では属性を許可できない）。
# - img-src の `https:`: 計測したページの画像は自ホストだけだったが、ランディング
#   ページの画像 URL は管理画面の入力（外部 URL 可）由来なので絞らない。
#
# 強制に切り替えない理由: `unsafe-inline` が残る限り、注入されたインライン
# script は実行でき、`img-src https:` 経由の持ち出しも止まらない。強制で
# 増える保護は「外部オリジンの script を読み込ませない」程度で、代わりに
# 未計測の画面（管理画面・デザイン編集・決済の途中・チャット）を壊す危険が
# 残る。nonce 化を先に済ませてから切り替える。
#
# nonce 化の設計案（未実装）: `content_security_policy_nonce_generator` と
# `content_security_policy_nonce_directives = %w[script-src]` を入れ、
# `script-src` から `unsafe-inline` を外す。前提は (1) Haml の `:javascript` を
# `javascript_tag(nonce: true)` へ置き換える、(2) `onclick=` を data 属性 +
# イベント委譲へ置き換える、(3) 未計測の画面を Report-Only で一通り観測する。
# 画面が壊れる危険があるので Issue #191 では行わない。
Rails.application.configure do
  config.content_security_policy do |policy|
    policy.default_src :self
    policy.base_uri    :self
    policy.object_src  :none
    policy.frame_ancestors :self
    # フォームの送信先は自ホストだけ（外部フォームへ POST させない）。
    # Report-Only なので、見落としがあっても壊れずレポートだけが増える。
    policy.form_action :self
    # 下の 3 つは上に書いたとおり「外すと壊れる」と確認済みの緩和。
    policy.script_src  :self, :unsafe_inline, :unsafe_eval
    policy.style_src   :self, :unsafe_inline
    policy.img_src     :self, :data, :https
    policy.font_src    :self, :data
    policy.connect_src :self, :wss
    policy.report_uri  "/csp-report"
  end

  config.content_security_policy_report_only = true
end
