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

# Issue #191 / #202: CSP を「報告のみ（Report-Only）」で運用する。
#
# 違反レポートは `/csp-report`（config/routes.rb の proc）で受けて
# 1 行の `[csp] ...` として残す。外部サービスへは送らない。
# 実測と判断の記録は documents/guides/security_hardening.md の 9.8。
#
# 現在の状態（Issue #202 の最終段階）:
#   ポリシーは **Report-Only のまま**。強制化
#   （`content_security_policy_report_only = false`）はしていない。
#   inline script は nonce 化済みで、`script-src` の `unsafe-eval` は外した
#   （下の「unsafe-eval を外した根拠」）。1 週間の違反観測が強制化の前提。
#
# 残している緩和と、外せない根拠（いずれも 2026-12-13 の実測）:
#
# - script-src 'unsafe-inline'
#   1. ランディングページ（`LandingPageController`）は `CLP::Caching` で
#      HTML をキャッシュするため nonce を焼き込めない（このコントローラの
#      レスポンスだけ nonce を出さない）。この画面には生の `<script>` が
#      5 つ（`landing_page.erb` 4・`_hero.erb`・`_topbar.erb`）と `onload=`
#      が 1 つ残るので、`unsafe-inline` を外すと強制化後にここが止まる。
#   2. 管理画面の「カスタムスクリプト」（`custom_head_script` /
#      `custom_body_script`）は管理者が任意の HTML/JS を書ける仕様で、
#      nonce を付けられない。`custom_script_enabled?` が真なら全ページに
#      出る（`app/views/layouts/_head_script.haml` ほか）。
#
# - style-src 'unsafe-inline'
#   1. ランディングページのセクション背景は管理画面の入力
#      （画像 URL・背景色）から `style="..."` を組み立てている
#      （`landing_page/_categories.erb`・`_info.erb`・`_listings.erb`・
#      `_locations.haml` の 7 箇所）。値が動的なので CSS クラスにできない。
#   2. 同じ理由で `homepage/_persona_card.haml` が `--tone` を inline で渡す。
#   3. `landing_page/_icon.erb` の SVG 8 つが `<defs><style>` を持つ
#      （`style` 属性ではないので CSS クラス化では消えない）。
#   4. 管理画面の「カスタム CSS」（`custom_css_script`）は `<style>` 要素で
#      出るので nonce が要るが、nonce を焼き込めない画面がある（上記 1）。
#   なお `style` 属性そのものは 96 → 15 箇所に減らした（残りは上の 8 箇所と
#   メール本文 6 箇所と `_persona_card`）。
#
# unsafe-eval を外した根拠（配信バンドルの実測、2026-12-13）:
#   本番の `/ja/` が読み込む 4 本（application / webpack_bundles / modernizr /
#   i18n）を取得して数えると `Function("return this")()` が 9 箇所、
#   `eval(` が 3 箇所、`new Function(` が 1 箇所あった。内訳は core-js v2 の
#   `__g`、lodash の `root`（4 箇所）、regenerator-runtime、webpack の
#   `__webpack_require__.g`、Google Closure Library の `eval`。ただし
#   **いずれも読み込み時に評価されない**:
#     - core-js / lodash / Closure のものは `typeof window`・`typeof self`
#       のガードで短絡し、ブラウザでは `Function(...)` 側に到達しない。
#     - regenerator-runtime（`vendor/assets/javascripts/regenerator-runtime/
#       runtime.js:729`）も `(function(){ return this })()` が sloppy の
#       グローバルを返すので短絡する。
#     - webpack の `__webpack_require__.g` は `globalThis` があれば即 return、
#       無ければ `try { ... new Function(...) } catch { window }` で、CSP に
#       ブロックされても catch して `window` を返す。
#     - Closure の `eval` は debug loader（`goog.loadModuleFromSource_`）専用で
#       このアプリでは呼ばれない。
#   よって強制化しても初期化は止まらない見込み。**Report-Only なので外しても
#   画面は壊れない**ため、先に外して 1 週間 `[csp]` を観測し、`unsafe-eval`
#   由来の違反が出ないことを確認してから強制化する（出たらこの 1 語を戻す）。
#
# 強制化に進む条件（この Issue では進めない）:
#   1. `content_security_policy_report_only = false` にした状態で 1 週間、
#      `[csp] violated_directive=...` が 0 件（ランディングページの
#      `script-src` / `style-src` を除く）。
#   2. ランディングページのインライン script をバンドルへ出す（または
#      nonce を焼き込まない範囲で外部ファイル化する）。これが最後の壁。
#
# 切り戻し:
#   - `unsafe-eval` を戻す: `policy.script_src` に `:unsafe_eval` を足す。
#   - nonce を止める: `content_security_policy_nonce_directives` の行を
#     コメントアウトする（ヘッダから `'nonce-...'` が消え、ブラウザは再び
#     `'unsafe-inline'` を尊重する）。`javascript_tag(nonce: true)` 側は
#     nonce が返らなくなるだけで壊れない。
#
# 棚卸しの道具: `ruby script/csp_inventory.rb` が `app/views` を走査して
# `:javascript` / 属性ハンドラ / style 属性 / 生の `<script>` の一覧を
# Markdown で出す。描画結果は `ruby script/csp_inventory.rb --html saved/*.html`
# で「nonce あり / なし」をページごとに数えられる。
Rails.application.configure do
  config.content_security_policy do |policy|
    policy.default_src :self
    policy.base_uri    :self
    policy.object_src  :none
    policy.frame_ancestors :self
    # フォームの送信先は自ホストだけ（外部フォームへ POST させない）。
    # Report-Only なので、見落としがあっても壊れずレポートだけが増える。
    policy.form_action :self
    # `unsafe-eval` は外した（根拠は冒頭のコメント）。
    # `unsafe-inline` はランディングページ（nonce なし）と管理画面のカスタム
    # スクリプトのために残す。`script-src` に nonce が入っているので、ブラウザは
    # nonce の無い inline script を違反として報告する（CSP3）。
    policy.script_src  :self, :unsafe_inline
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
  # nonce を付けるディレクティブ。`style-src` は style 属性に nonce が使えず、
  # `<style>` 要素を出す画面（ランディングページ・SVG アイコン）があるので
  # 入れない。
  config.content_security_policy_nonce_directives = %w[script-src]

  # Report-Only。強制化（false）は 9.8 の観測が済むまで行わない。
  config.content_security_policy_report_only = true
end
