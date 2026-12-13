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
end
