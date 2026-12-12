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
# いきなり強制すると、Sprockets のインライン script と react_on_rails の
# 初期化スクリプトで画面が壊れる。まず違反を集めて unsafe-inline を外せる
# 箇所を特定し、その後に強制へ切り替える（切り替えは
# `config.content_security_policy_report_only = false` の 1 行）。
#
# 違反レポートは `/csp-report`（config/routes.rb の proc）で受けて
# `log/production.log` に 1 行残す。外部サービスへは送らない。
Rails.application.configure do
  config.content_security_policy do |policy|
    policy.default_src :self
    policy.base_uri    :self
    policy.object_src  :none
    policy.frame_ancestors :self
    # 現状の実装に合わせて緩めに始める（強制に切り替える前に外す）。
    policy.script_src  :self, :unsafe_inline, :unsafe_eval
    policy.style_src   :self, :unsafe_inline
    policy.img_src     :self, :data, :https
    policy.font_src    :self, :data
    policy.connect_src :self, :wss
    policy.report_uri  "/csp-report"
  end

  config.content_security_policy_report_only = true
end
