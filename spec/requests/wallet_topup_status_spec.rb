# frozen_string_literal: true

require "spec_helper"

# チャージ可否のステータス API（Issue #34, #62）。課金は Stripe に統一済み
# （Issue #180 で旧プロバイダの固定額プランは撤去）。
#
# ChatPanel は起動時に GET /api/v1/wallet_topup/status を叩く。
# Issue #85: ボタン文言は常に「追加する」。topup_enabled=false のときは
# ボタンを disabled にし、理由行（wallet_topup_unavailable_reason）を出す。
describe "チャージ可否のステータス API", type: :request do
  before(:all) do
    DatabaseCleaner.start
    @domain = "topup-status.custom.org"
    @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                               settings: { "locales" => ["ja"] })
    @person = FactoryBot.create(:person, username: "topupstatus", community_id: @community.id)
    FactoryBot.create(:community_membership, person: @person, community: @community)
    @community.reload
  end

  after(:all) do
    DatabaseCleaner.clean
  end

  def sign_in
    token = UserService::API::AuthTokens.create_login_token(@person.id)[:token]
    get "http://#{@domain}/ja?auth=#{token}"
  end

  it "Stripe のキーが設定済みなら topup_enabled=true と任意額範囲を返す（Issue #178）" do
    enable_stripe_for(@community)

    sign_in
    get "http://#{@domain}/api/v1/wallet_topup/status"

    expect(response.status).to eq(200)
    payload = JSON.parse(response.body)
    expect(payload["topup_enabled"]).to be(true)
    expect(payload["provider"]).to eq("stripe")
    expect(payload["reason"]).to be_nil
    expect(payload["min_amount_cents"]).to eq(100)
    expect(payload["max_amount_cents"]).to eq(10_000)
    expect(payload["currency"]).to eq("JPY")
    # 固定額プランは無い（キー自体を返さない）。
    expect(payload).not_to have_key("denominations")
  ensure
    PaymentSettings.where(community_id: @community.id).delete_all
  end

  it "未設定なら topup_enabled=false と理由を返す（ボタン無効化の分岐）" do
    PaymentSettings.where(community_id: @community.id).delete_all

    sign_in
    get "http://#{@domain}/api/v1/wallet_topup/status"

    expect(response.status).to eq(200)
    payload = JSON.parse(response.body)
    expect(payload["topup_enabled"]).to be(false)
    expect(payload["reason"]).to eq("payment_unconfigured")
  end
end
