# frozen_string_literal: true

require 'spec_helper'

# 決済設定画面の Stripe ウィザード（Issue #173）
describe "Stripe onboarding settings page", type: :request do
  let(:domain) { "stripe-onboarding.custom.org" }
  let!(:community) do
    FactoryBot.create(:community, domain: domain, use_domain: true, settings: { "locales" => ["ja"] })
  end
  let!(:person) do
    FactoryBot.create(:person, username: "stripeonb", community_id: community.id, member_of: community)
  end

  before do
    private_key = TransactionService::Store::PaymentSettings.encrypt_value('sk_test_123456789012345678901234', false)
    FactoryBot.create(:payment_settings,
                      community_id: community.id,
                      payment_gateway: 'stripe',
                      api_verified: true,
                      commission_from_seller: 10,
                      api_private_key: private_key,
                      api_publishable_key: 'pk_test_123456789012345678901234')
    token = UserService::API::AuthTokens.create_login_token(person.id)[:token]
    get "http://#{domain}/ja?auth=#{token}"
  end

  def settings_page
    get "http://#{domain}/ja/#{person.username}/settings/payments"
    Nokogiri::HTML(response.body)
  end

  it '事業者区分だけを聞き、国選択とアカウントトークンの項目を出さない' do
    doc = settings_page

    expect(response.status).to eq(200)
    expect(doc.at_css("input[name='stripe_account_form_onboarding[business_type]'][value='individual']")).to be_present
    expect(doc.at_css("input[name='stripe_account_form_onboarding[business_type]'][value='individual'][checked]")).to be_present
    expect(doc.at_css("input[name='stripe_account_form_onboarding[business_type]'][value='company']")).to be_present
    expect(doc.at_css("input[name='stripe_account_form_onboarding[token]']")).to be_nil
    expect(doc.at_css("select[name='stripe_account_form_onboarding[address_country]']")).to be_nil
  end

  it 'オンボーディング済みなら編集リンクと、メールでダッシュボードに入る案内を出す' do
    FactoryBot.create(:stripe_account,
                      community_id: community.id,
                      person_id: person.id,
                      stripe_seller_id: 'acct_express_1',
                      details_submitted: true,
                      charges_enabled: true,
                      payouts_enabled: true)

    links = settings_page.css("a").map { |a| a["href"].to_s }

    expect(response.status).to eq(200)
    # 制限キーでは login_links を使えないため、ダッシュボードへのリンクは出さない
    expect(links).not_to include(a_string_matching(%r{/settings/stripe_dashboard\z}))
    expect(links).to include(a_string_matching(%r{/settings/redirect_to_stripe\z}))
    expect(settings_page.text).to include(I18n.t("stripe_accounts.express_dashboard_via_email", locale: :ja))
  end
end
