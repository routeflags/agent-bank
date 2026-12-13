# frozen_string_literal: true

require 'spec_helper'

# Issue #206: 管理画面の設定ページが 500 になる条件を固定する。
#
# 既存の admin2 spec（`admin2_general_spec.rb` / `admin2_users_spec.rb`）は
# 事前に `community_customizations` の行を作ってから描画している。そのため
# 「行が無いコミュニティ」でだけ起きる不具合（既定値の組み立て・`@community_
# customization` の未設定）を検出できない。ここでは行を作らずに開く。
#
# 4 画面とも原因は「設定画面が前提にしている値が、コントローラ / concern 側で
# 用意されていない」ことなので、view ではなくそちらで直している。
describe "管理画面の設定ページ（Issue #206）", type: :request do
  before(:all) do
    DatabaseCleaner.start

    @domain = "admin2-settings-pages.custom.org"
    @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                               settings: { "locales" => ["ja"] })
    @admin = FactoryBot.create(:person, username: "admin2settings",
                                        community_id: @community.id,
                                        member_of: @community, member_is_admin: true)
  end

  after(:all) do
    DatabaseCleaner.clean
  end

  def admin_sign_in
    token = UserService::API::AuthTokens.create_login_token(@admin.id)[:token]
    get "http://#{@domain}/ja?auth=#{token}"
  end

  def expect_page(path)
    admin_sign_in
    get "http://#{@domain}#{path}"
    expect(response).to have_http_status(:ok), "#{path}: ステータス #{response.status}"
    response
  end

  # 現在のロケール（ja）の `community_customizations` が無いコミュニティで開いても
  # 描画できること。以前は `build_customization_with_defaults` が未定義で 500 に
  # なった。
  describe "現在のロケールのカスタマイズ行が無いコミュニティ" do
    before(:each) do
      expect(@community.community_customizations.where(locale: "ja")).to be_empty
    end

    describe "privacy" do
      it "取引・プライバシー設定を描画する" do
        body = expect_page("/ja/admin/general/privacy").body
        expect(body).to include(I18n.t("admin2.sidebar.general.privacy", locale: :ja))
      end
    end

    describe "user-rights" do
      it "ユーザー権限を描画する" do
        body = expect_page("/ja/admin/users/user-rights").body
        expect(body).to include(I18n.t("admin2.sidebar.users.user_rights", locale: :ja))
      end
    end

    describe "signup-and-login" do
      it "登録とログインを描画する" do
        body = expect_page("/ja/admin/users/signup-and-login").body
        expect(body).to include(I18n.t("admin2.signup_login.signup_header", locale: :ja))
      end
    end
  end

  describe "payment-system/paypal" do
    # Stripe だけ provisioned の状態。PayPal 未接続でも画面は開け、PayPal の
    # 接続を促す案内（または国・通貨が非対応という案内）が出る。以前は
    # `order_permission_action` が locals に無く 500 になった。
    it "PayPal 未設定なら接続の案内を出す" do
      FactoryBot.create(:payment_settings, community_id: @community.id,
                                           api_verified: true,
                                           payment_gateway: "stripe")

      body = expect_page("/ja/admin/payment-system/paypal").body

      # PayPal アカウント設定の見出しは、接続状態にかかわらず出る。
      expect(body).to include(I18n.t("admin2.paypal.account_settings", locale: :ja))
      # 未接続なので「接続済み」は出ない。
      expect(body).not_to include(I18n.t("admin2.paypal.paypal_connected", locale: :ja))
      # 接続を促す案内（PayPal 非対応の国・通貨なら not_allowed と併記される）。
      expect(body).to include(I18n.t("admin2.paypal.connect_paypal", locale: :ja))
    end

    # 同じ規則の裏返し。PayPal だけ provisioned のコミュニティで Stripe のページを
    # 開いても描画できる（以前は `stripe_api_form` が無く 500）。
    it "PayPal だけ provisioned でも Stripe の設定を描画する" do
      paypal_only = FactoryBot.create(:community, domain: "admin2-paypal-only.custom.org",
                                                  use_domain: true,
                                                  settings: { "locales" => ["ja"] })
      paypal_admin = FactoryBot.create(:person, username: "admin2paypalonly",
                                                community_id: paypal_only.id,
                                                member_of: paypal_only, member_is_admin: true)
      FactoryBot.create(:payment_settings, community_id: paypal_only.id,
                                           api_verified: true,
                                           payment_gateway: "paypal")

      token = UserService::API::AuthTokens.create_login_token(paypal_admin.id)[:token]
      get "http://admin2-paypal-only.custom.org/ja?auth=#{token}"
      get "http://admin2-paypal-only.custom.org/ja/admin/payment-system/stripe"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t("admin2.stripe.configure_api_keys", locale: :ja))
    end

    # PayPal / Stripe の両方が provisioned のとき。`PaypalController` の重複した
    # `paypal_index` を削除したので、この組み合わせも固定しておく。
    it "両方 provisioned でも PayPal の設定を描画する" do
      FactoryBot.create(:payment_settings, community_id: @community.id,
                                           api_verified: true,
                                           payment_gateway: "paypal")

      body = expect_page("/ja/admin/payment-system/paypal").body
      expect(body).to include(I18n.t("admin2.paypal.account_settings", locale: :ja))
    end
  end
end
