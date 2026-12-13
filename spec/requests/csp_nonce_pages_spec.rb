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

    it "デザイン編集（design レイアウトと design.haml）" do
      get "http://#{@domain}/design"
      expect_nonce_on_inline_scripts("/design")
    end

    it "設定画面（_markdown_help の lightbox スクリプト）" do
      sign_in(@domain, @person)
      get "http://#{@domain}/ja/#{@person.username}/settings"
      expect_nonce_on_inline_scripts("/ja/:username/settings")
      # 住所入力の `onkeyup=` は data 属性 + 委譲リスナへ置換した。
      expect(response.body).not_to match(/\sonkeyup="/)
      expect(response.body).to include('data-timed-input="true"')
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

  # --- トップ・一覧と出品 ---
  #
  # トップ（`/ja/`）と一覧（`/ja/browse`）は `homepage/index.haml` を使う
  # （`searchpage_v1` フィーチャーフラグが無い場合）。
  describe "トップ・一覧と出品" do
    before(:all) do
      DatabaseCleaner.start

      @domain = "csp-nonce-listings.custom.org"
      @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                                 settings: { "locales" => ["ja"] })
      @community.reload
      @seller = FactoryBot.create(:person, username: "cspseller",
                                          community_id: @community.id)
      FactoryBot.create(:community_membership, person: @seller, community: @community)
      category = FactoryBot.create(:category, community_id: @community.id)
      # 出品フォームはカテゴリの翻訳を引くので、ja の翻訳を付けておく。
      FactoryBot.create(:category_translation, category: category, locale: "ja",
                                               name: "CSP カテゴリ")
      @listing = FactoryBot.create(:listing, community_id: @community.id,
                                              author: @seller,
                                              title: "CSP nonce 出品")
    end

    after(:all) do
      DatabaseCleaner.clean
    end

    it "一覧（homepage/index.haml・注目のスライダー）" do
      get "http://#{@domain}/ja/browse"
      expect_nonce_on_inline_scripts("/ja/browse")
      expect(response.body).not_to match(/\son[a-z]+="/)
      expect(response.body).to include('data-featured-slide="-1"')
      expect(response.body).to include('data-featured-slide="1"')
    end

    it "出品詳細（タブ）" do
      get "http://#{@domain}/ja/listings/#{@listing.id}"
      expect_nonce_on_inline_scripts("/ja/listings/:id")
      expect(response.body).not_to match(/\son[a-z]+="/)
      expect(response.body).to include('data-raku-tab="features"')
    end

    it "出品作成フォーム（js_t の翻訳スクリプトを含む）" do
      sign_in(@domain, @seller)
      get "http://#{@domain}/ja/listings/new"
      expect_nonce_on_inline_scripts("/ja/listings/new")
    end
  end

  # --- 取引・決済 ---
  #
  # 購入の開始（`/listings/:id/initiate`）・取引の確認・受け取り確認・決済設定。
  describe "取引・決済" do
    around do |example|
      original = ActionController::Base.allow_forgery_protection
      ActionController::Base.allow_forgery_protection = false
      example.run
      ActionController::Base.allow_forgery_protection = original
    end

    before(:all) do
      DatabaseCleaner.start

      @domain = "csp-nonce-tx.custom.org"
      @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                                 settings: { "locales" => ["ja"] })
      @community.reload
      @seller = FactoryBot.create(:person, username: "csptxseller",
                                          community_id: @community.id)
      FactoryBot.create(:community_membership, person: @seller, community: @community)
      @buyer = FactoryBot.create(:person, username: "csptxbuyer",
                                         community_id: @community.id)
      FactoryBot.create(:community_membership, person: @buyer, community: @community)
      enable_stripe_for(@community)
      @listing = FactoryBot.create(:listing, community_id: @community.id,
                                              author: @seller)
    end

    after(:all) do
      DatabaseCleaner.clean
    end

    def create_transaction(state, gateway: "stripe")
      conversation = FactoryBot.create(:conversation, community: @community)
      FactoryBot.create(:participation, conversation: conversation, person: @seller,
                                        is_starter: true)
      FactoryBot.create(:participation, conversation: conversation, person: @buyer,
                                        is_starter: false)
      FactoryBot.create(:transaction,
                        community: @community,
                        listing: @listing,
                        starter: @buyer,
                        listing_author: @seller,
                        conversation: conversation,
                        current_state: state,
                        payment_gateway: gateway)
    end

    it "購入の開始（listing_conversations/initiate と決済手段の部分テンプレート）" do
      sign_in(@domain, @buyer)
      get "http://#{@domain}/ja/listings/#{@listing.id}/initiate"
      expect_nonce_on_inline_scripts("/ja/listings/:id/initiate")
    end

    it "受け取り確認（accept_preauthorized_conversations/accept）" do
      tx = create_transaction(:preauthorized)
      sign_in(@domain, @seller)
      get "http://#{@domain}/ja/#{@seller.username}/messages/#{tx.id}/accept_preauthorized"
      expect_nonce_on_inline_scripts("/messages/:id/accept_preauthorized")
    end

    it "決済設定（payment_settings/index と _paypal_wizard）" do
      sign_in(@domain, @seller)
      get "http://#{@domain}/ja/#{@seller.username}/settings/payments"
      expect_nonce_on_inline_scripts("/settings/payments")
    end

    # `transactions/new.haml` の `:javascript` を #202 の最終段階で変換した。
    it "取引の開始（transactions/new）" do
      process = FactoryBot.create(:transaction_process,
                                  community_id: @community.id,
                                  process: "none",
                                  author_is_seller: false)
      listing = FactoryBot.create(:listing, community_id: @community.id,
                                            author: @seller,
                                            transaction_process_id: process.id)

      sign_in(@domain, @buyer)
      get "http://#{@domain}/ja/transactions/new?listing_id=#{listing.id}"
      expect_nonce_on_inline_scripts("/transactions/new")
    end
  end

  # --- アカウント ---
  describe "アカウント" do
    before(:all) do
      DatabaseCleaner.start

      @domain = "csp-nonce-account.custom.org"
      @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                                 settings: { "locales" => ["ja"] })
      @community.reload
      @person = FactoryBot.create(:person, username: "cspaccount",
                                          community_id: @community.id)
      FactoryBot.create(:community_membership, person: @person, community: @community)
      @other = FactoryBot.create(:person, username: "cspother",
                                         community_id: @community.id)
      FactoryBot.create(:community_membership, person: @other, community: @community)
    end

    after(:all) do
      DatabaseCleaner.clean
    end

    it "プロフィール（people/show）" do
      get "http://#{@domain}/ja/#{@person.username}"
      expect_nonce_on_inline_scripts("/ja/:username")
    end

    it "招待（invitations/new）" do
      sign_in(@domain, @person)
      get "http://#{@domain}/ja/invitations/new"
      expect_nonce_on_inline_scripts("/invitations/new")
    end

    it "MCP 設定（settings/mcp）" do
      sign_in(@domain, @person)
      # `/settings/mcp` は本人の URL へリダイレクトするので、その先を開く。
      get "http://#{@domain}/ja/#{@person.username}/settings/mcp"
      expect_nonce_on_inline_scripts("/:username/settings/mcp")
    end

    # `admin/community_listings/_table.haml` の `:javascript` を #202 の最終段階
    # で変換した。設定画面からこの部分テンプレートが描画される。
    it "自分の出品（settings/listings。admin/community_listings/_table）" do
      FactoryBot.create(:listing, community_id: @community.id,
                                  author: @person,
                                  title: "CSP 設定画面の出品")

      sign_in(@domain, @person)
      get "http://#{@domain}/ja/#{@person.username}/settings/listings"
      expect_nonce_on_inline_scripts("/:username/settings/listings")
      expect(response.body).to include("CSP 設定画面の出品")
    end

    it "フィードバック（testimonials/new）" do
      conversation = FactoryBot.create(:conversation, community: @community)
      FactoryBot.create(:participation, conversation: conversation, person: @person,
                                        is_starter: true)
      FactoryBot.create(:participation, conversation: conversation, person: @other,
                                        is_starter: false)
      tx = FactoryBot.create(:transaction,
                             community: @community,
                             listing: FactoryBot.create(:listing, community_id: @community.id,
                                                                   author: @other),
                             starter: @person,
                             listing_author: @other,
                             conversation: conversation,
                             current_state: :confirmed)

      sign_in(@domain, @person)
      get "http://#{@domain}/ja/#{@person.username}/messages/#{tx.id}/feedbacks/new"
      expect_nonce_on_inline_scripts("/messages/:id/feedbacks/new")
    end
  end

  # --- 管理画面（admin2） ---
  #
  # `app/views/admin2/**` は画面数が多く、設定値で描画が変わる画面も多い。ここでは
  # 変換した view を描く代表的な管理画面を実際に開いて、インライン script がすべて
  # nonce 付きであることを確かめる。設定済みでしか出ない部分テンプレートは、
  # 既存の admin2 spec（`spec/requests/admin2_*.rb`）が描画している。
  #
  # 次の画面は、描画できない（view ではなくコントローラ / データ側の問題）ため
  # 対象から外している。
  # - `/ja/admin/advanced/custom-script`: エディタの script は
  #   `custom_script_enabled? && !Rails.env.test?` なのでテストでは描画されない。
  #
  # privacy / user-rights / signup-and-login は Issue #206 で 500 を直したので対象に
  # 戻した。同じ 500 の回帰は `spec/requests/admin2_settings_pages_spec.rb` が見る。
  describe "管理画面（admin2）" do
    ADMIN2_PAGES = {
      "/ja/admin/general/essentials" => "基本設定",
      "/ja/admin/general/privacy" => "プライバシー",
      "/ja/admin/users/user-rights" => "ユーザー権限",
      "/ja/admin/users/signup-and-login" => "登録とログイン",
      "/ja/admin/general/domain" => "ドメイン（_step_0 / _step_1）",
      "/ja/admin/design/top-bar" => "トップバー編集",
      "/ja/admin/design/footer" => "フッター編集",
      "/ja/admin/design/logos-and-color" => "ロゴと色",
      "/ja/admin/listings/categories" => "カテゴリ（_links の data 化）",
      "/ja/admin/listings/listing_fields" => "項目（_links の data 化）",
      "/ja/admin/listings/order-types" => "注文タイプ（_links / _category_body）",
      "/ja/admin/transactions-and-reviews/configure-transactions" => "取引の設定",
      "/ja/admin/transactions-and-reviews/manage-reviews" => "レビュー管理",
      "/ja/admin/emails/custom-outgoing-address" => "送信元アドレス",
      "/ja/admin/emails/welcome-email" => "ウェルカムメール",
      "/ja/admin/social-media/twitter" => "SNS（Twitter）",
      "/ja/admin/seo/landing-page-meta-tags" => "ランディングページの meta",
      "/ja/admin/seo/search-page-meta-tags" => "検索ページの meta",
      "/ja/admin/seo/listing-pages-meta-tags" => "出品ページの meta",
      "/ja/admin/seo/category-pages-meta-tags" => "カテゴリページの meta",
      "/ja/admin/seo/profile-pages-meta-tags" => "プロフィールの meta",
      "/ja/admin/analytics/google-analytics" => "Google Analytics",
      "/ja/admin/advanced/delete-marketplace" => "マーケットプレイスの削除"
    }.freeze

    before(:all) do
      DatabaseCleaner.start

      @domain = "csp-nonce-admin2.custom.org"
      @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                                 settings: { "locales" => ["ja"] })
      @community.reload
      @admin = FactoryBot.create(:person, username: "cspadmin2",
                                          community_id: @community.id,
                                          member_of: @community, member_is_admin: true)
      FactoryBot.create(:category, community_id: @community.id)
    end

    after(:all) do
      DatabaseCleaner.clean
    end

    ADMIN2_PAGES.each do |path, label|
      it "#{label}（#{path}）" do
        sign_in(@domain, @admin)
        get "http://#{@domain}#{path}"
        expect_nonce_on_inline_scripts(path)
      end
    end

    it "ツアー開始は onclick ではなく data 属性 + 委譲リスナで行う" do
      sign_in(@domain, @admin)
      get "http://#{@domain}/ja/admin/listings/categories"
      expect(response).to have_http_status(:ok)

      expect(response.body).not_to match(/\son[a-z]+="/)
      expect(response.body).to include('data-intercom-tour="215432"')
      # 委譲リスナは管理画面のレイアウトに 1 箇所だけ置く。
      expect(response.body.scan("data-intercom-tour]')").size).to eq(1)
    end

    # プラン期限切れの alert は、外部のプランサービスが「有効」かつ期限切れの
    # 状態でしか描画されない（`ApplicationController#set_display_expiration_notice`）。
    # その状態はテストで作れないため、部分テンプレート単体で構文と出力だけを確かめる
    # （リクエストが無いので nonce は付かない）。
    it "プラン期限切れの alert（_expired_popup_admin）が描画できる" do
      html = ApplicationController.render(
        partial: "admin2/expired_popup_admin",
        assigns: { current_user: @admin, current_community: @community }
      )

      expect(html).to include("$('#expiredModal').modal({")
      expect(html).to include("keyboard: false")
    end
  end

  # --- 管理画面（admin2）: 決済 ---
  #
  # Stripe を設定した状態でないと `/admin/payment-system/*` は `/admin` へ
  # リダイレクトする（それが既定の振る舞いで、
  # `spec/requests/admin2_payment_search_spec.rb` がそれを見ている）。
  describe "管理画面（admin2）: 決済" do
    before(:all) do
      DatabaseCleaner.start

      @domain = "csp-nonce-admin2-pay.custom.org"
      @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                                 settings: { "locales" => ["ja"] })
      @community.reload
      @admin = FactoryBot.create(:person, username: "cspadminpay",
                                          community_id: @community.id,
                                          member_of: @community, member_is_admin: true)
      enable_stripe_for(@community)
      # PayPal も provisioned にしておく（Stripe だけだと paypal の view が参照する
      # `order_permission_action` が locals に無く 500 になる）。
      FactoryBot.create(:payment_settings, community_id: @community.id,
                                           payment_gateway: "paypal")
    end

    after(:all) do
      DatabaseCleaner.clean
    end

    %w[
      /ja/admin/payment-system/stripe
      /ja/admin/payment-system/paypal
      /ja/admin/payment-system/country-currency
      /ja/admin/payment-system/minimum-listing-price
      /ja/admin/emails/compose-email
    ].each do |path|
      it "#{path}" do
        sign_in(@domain, @admin)
        get "http://#{@domain}#{path}"
        expect_nonce_on_inline_scripts(path)
      end
    end
  end
end
