# frozen_string_literal: true

require 'spec_helper'

# Issue #202（第 2 段階）: 変換したページを実際に描画して確かめる。
#
# 目的は 2 つ。(1) Haml / ERB の `javascript_tag(nonce: true)` + `:plain` への
# 変換で構文ミスや補間の取りこぼしが無いこと（ページが期待どおりのステータスで
# 返る）、(2) 実行されるインライン `<script>` がすべてヘッダの nonce と一致する
# こと（nonce の付け忘れが無い）。
#
# ページ群ごとに describe を分けている。変換したページを追加したら、ここにも
# 1 例以上追加する。
describe "CSP nonce: 変換したページの描画（Issue #202）", type: :request do
  # 実行されるインライン script の開始タグだけを返す（src 付きと JSON /
  # テンプレート型は除く）。
  def inline_script_tags(body)
    body.scan(/<script\b([^>]*)>/).flatten.reject do |attrs|
      attrs.include?("src=") || attrs =~ /type="(application\/json|text\/template|text\/plain)"/
    end
  end

  def csp_header_nonce
    header = response.headers["Content-Security-Policy-Report-Only"]
    expect(header).to be_present, "CSP のヘッダが無い"
    header[/'nonce-([^']+)'/, 1]
  end

  # ページのインライン script がすべてヘッダと同じ nonce を持つこと。
  def expect_nonce_on_inline_scripts(page, status: :ok)
    expect(response).to have_http_status(status), "#{page}: 期待したステータスでない"

    header_nonce = csp_header_nonce
    expect(header_nonce).to be_present, "#{page}: ヘッダに nonce が無い"

    tags = inline_script_tags(response.body)
    expect(tags).not_to be_empty, "#{page}: インライン script が 1 つも無い"

    nonces = tags.map { |attrs| attrs[/\bnonce="([^"]+)"/, 1] }
    expect(nonces).to all(eq(header_nonce)),
                        "#{page}: nonce の無いインライン script がある（#{tags.reject { |a| a[/\bnonce=/] }.inspect}）"
  end

  # 指定のマーカーを含む最初の `<script>` の開始タグの属性文字列を返す。
  # 未変換のインライン script が同居するページで、狙った 1 個だけを見るため。
  def script_start_tag_around(marker)
    idx = response.body.index(marker)
    return nil unless idx

    start = response.body.rindex("<script", idx)
    return nil unless start

    response.body[(start + 7)...response.body.index(">", start)]
  end

  # マーカーを含む script がヘッダと同じ nonce を持つこと。
  def expect_marker_script_nonce(marker, page)
    attrs = script_start_tag_around(marker)
    expect(attrs).to be_present, "#{page}: #{marker} を含む <script> が描画されていない"
    expect(attrs[/\bnonce="([^"]+)"/, 1]).to eq(csp_header_nonce),
                                                "#{page}: #{marker} の script に nonce が無い"
  end

  def sign_in(domain, person)
    token = UserService::API::AuthTokens.create_login_token(person.id)[:token]
    get "http://#{domain}/ja?auth=#{token}"
  end

  # --- 共通レイアウト（application / admin / design / react_page）と解析タグ ---
  #
  # `analytics/*` の解析タグは設定でしか描画されないので、APP_CONFIG / コミュニ
  # ティ設定を一時的に有効にして描画させる。
  describe "共通レイアウトと解析タグ" do
    before(:all) do
      DatabaseCleaner.start

      @domain = "csp-nonce-layout.custom.org"
      @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                                 settings: { "locales" => ["ja"] })
      @community.reload
      @admin = FactoryBot.create(:person, username: "cspadmin",
                                          community_id: @community.id,
                                          member_of: @community, member_is_admin: true)
      @person = FactoryBot.create(:person, username: "cspuser",
                                          community_id: @community.id)
      FactoryBot.create(:community_membership, person: @person, community: @community)
    end

    after(:all) do
      DatabaseCleaner.clean
    end

    it "トップ（application レイアウト + bottom_scripts）" do
      get "http://#{@domain}/ja/"
      expect_nonce_on_inline_scripts("/ja/")
    end

    it "一覧（react_page レイアウトの 3 箇所の :javascript）" do
      get "http://#{@domain}/ja/browse"
      expect_nonce_on_inline_scripts("/ja/browse")
    end

    it "管理画面（admin レイアウトの JSONTranslations スクリプト）" do
      sign_in(@domain, @admin)
      get "http://#{@domain}/ja/admin"
      expect(response).to have_http_status(:ok)
      expect_marker_script_nonce("window.ST.jsonTranslations", "/ja/admin")
    end

    it "デザイン編集（design レイアウトの initialize_defaults スクリプト）" do
      get "http://#{@domain}/design"
      expect(response).to have_http_status(:ok)
      expect_marker_script_nonce("initialize_defaults", "/design")
    end

    it "設定画面（_markdown_help の lightbox スクリプト）" do
      sign_in(@domain, @person)
      get "http://#{@domain}/ja/#{@person.username}/settings"
      expect_nonce_on_inline_scripts("/ja/:username/settings")
    end

    it "Google Analytics（gtag.js）のインライン初期化" do
      @community.update!(google_analytics_key: "G-CSPNONCE01")
      begin
        get "http://#{@domain}/ja/"
        expect_nonce_on_inline_scripts("/ja/ + GA")
        expect(response.body).to include("gtag('config', 'G-CSPNONCE01')")
      ensure
        @community.update!(google_analytics_key: nil)
      end
    end

    it "Kissmetrics（設定で有効にしたときの解析タグ）" do
      previous = APP_CONFIG.use_kissmetrics
      APP_CONFIG.use_kissmetrics = true
      begin
        get "http://#{@domain}/ja/"
        expect_nonce_on_inline_scripts("/ja/ + kissmetrics")
        expect(response.body).to include("_kmq")
      ensure
        APP_CONFIG.use_kissmetrics = previous
      end
    end

    it "Facebook SDK（ログインページの生 <script>）" do
      community = FactoryBot.create(:community, domain: "csp-nonce-fb.custom.org",
                                                use_domain: true,
                                                facebook_connect_enabled: true,
                                                facebook_connect_id: "1234567890",
                                                settings: { "locales" => ["ja"] })

      get "http://#{community.domain}/ja/login"
      expect_nonce_on_inline_scripts("/ja/login + facebook sdk")
      expect(response.body).to include("window.fbAsyncInit")
    end

    it "Intercom（admin レイアウトの ERB 生 <script>）" do
      previous_enabled = APP_CONFIG.admin_intercom_respond_enabled
      previous_app_id = APP_CONFIG.admin_intercom_app_id
      APP_CONFIG.admin_intercom_respond_enabled = "true"
      APP_CONFIG.admin_intercom_app_id = "csp-test-app"
      begin
        sign_in(@domain, @admin)
        get "http://#{@domain}/ja/admin"
        expect(response).to have_http_status(:ok)
        expect_marker_script_nonce("initIntercom", "/ja/admin + intercom")
      ensure
        APP_CONFIG.admin_intercom_respond_enabled = previous_enabled
        APP_CONFIG.admin_intercom_app_id = previous_app_id
      end
    end
  end

end
