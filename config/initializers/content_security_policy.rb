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
# nonce 化の第 1 段階（Issue #202、実装済み）: `content_security_policy_nonce_generator`
# と `nonce_directives = %w[script-src]` を入れ、`javascript_tag(nonce: true)` で
# 出す inline script に nonce が付くようにした。`script-src` から `unsafe-inline`
# はまだ外していない。ポリシーは Report-Only のまま。
#
# 注意（次の段階で必ず読むこと）: CSP3 では、ディレクティブに nonce が 1 つでも
# 入ると、そのディレクティブの `'unsafe-inline'` は無視される。つまりこの
# nonce の追加だけで、ブラウザから見た Report-Only は「nonce の無い inline
# script と属性ハンドラを違反として報告する」状態になる（強制はしていないので
# 画面は壊れない）。未変換の `:javascript` が残っているページでは `[csp]` の
# 違反行が増える。これは想定内で、残りの作業量を測るためのシグナル。
#
# 次の段階（この Issue ではやらない）: 残件は 2026-12-13 の機械的な
# 再計測（`ruby script/csp_inventory.rb`）で次のとおり。
#   1. 残りの Haml `:javascript` を `javascript_tag(nonce: true)` + `:plain` へ
#      置換する（着手時 99 箇所 / 79 ファイル。#191 のあとの初回棚卸しで
#      数え直すこと）。
#   2. `onclick=` などの属性ハンドラを data 属性 + 1 箇所のイベント委譲へ
#      置き換える（`script-src-attr` を締めるため。nonce では属性は許可できない。
#      着手時に 15 箇所 / 9 ファイル。#191 の「14 箇所」は
#      `landing_page.erb` の `onload=` を 1 つ数え漏れていた）。
#   3. `style="..."` を CSS クラスへ移す（`style-src` の `unsafe-inline` を外す
#      ため。nonce は要素の style 属性を許可できない。着手時に 96 箇所。
#      内訳は `style="` が 73、Haml の `style:` が 23）。
#   4. 残りが 0 になったら、1 週間 Report-Only で `[csp]` が 0 件であることを
#      確認してから `config.content_security_policy_report_only = false` にする。
#
# 棚卸しの取り方: `ruby script/csp_inventory.rb` が `app/views` を走査して
# `:javascript` / 属性ハンドラ / style 属性 / 生の `<script>` の一覧を Markdown で
# 出す。描画結果は `ruby script/csp_inventory.rb --html saved/*.html` で
# 「nonce あり / なし」をページごとに数えられる。
#
# 切り戻し: この nonce の追加だけを戻すときは、下の
# `content_security_policy_nonce_directives` の行をコメントアウトする（ヘッダから
# `'nonce-...'` が消え、ブラウザは再び `'unsafe-inline'` を尊重する）。
# 強制への切り替え（`content_security_policy_report_only = false`）は、上の 1〜4 が
# 終わるまで行わない。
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

  # Issue #202（第 1 段階）: inline script 用の nonce を発行する。
  # 生成器はリクエストごとの乱数（セッション ID を nonce に使わない）。
  # 同じリクエスト内の `javascript_tag(nonce: true)` はメモ化された同じ値を使う。
  config.content_security_policy_nonce_generator = ->(_request) { SecureRandom.base64(16) }
  # nonce を付けるディレクティブ。`style-src` は style 属性に nonce が使えない
  # ため入れない（→ 次の段階でクラス化して unsafe-inline を外す）。
  config.content_security_policy_nonce_directives = %w[script-src]

  config.content_security_policy_report_only = true
end
