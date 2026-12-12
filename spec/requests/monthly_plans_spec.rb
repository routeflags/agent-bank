# frozen_string_literal: true

require 'spec_helper'

# 月額プランの会員向け画面（Issue #179）。
describe "Monthly plans page", type: :request do
  around do |example|
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = false
    example.run
    ActionController::Base.allow_forgery_protection = original
  end

  before(:all) do
    DatabaseCleaner.start

    @domain = "monthly-plans.custom.org"
    @community = FactoryBot.create(:community, domain: @domain,
                                               use_domain: true,
                                               settings: { "locales" => ["ja"] })
    @community.community_customizations.find_or_create_by(locale: "ja")
    @member = FactoryBot.create(:person, username: "planmember",
                                         community_id: @community.id,
                                         member_of: @community)
  end

  after(:all) { DatabaseCleaner.clean }

  let(:plan) do
    MonthlyPlan.create!(community_id: @community.id, name: "ライト",
                        price_cents: 1_000, credit_rate_percent: 110,
                        stripe_price_id: "price_ui_1", active: true,
                        position: 1)
  end

  def login_as(person)
    token = UserService::API::AuthTokens.create_login_token(person.id)[:token]
    get "http://#{@domain}/ja?auth=#{token}"
  end

  def page
    "http://#{@domain}/ja/monthly-plans"
  end

  it "未ログインならログインへリダイレクト" do
    get page
    expect(response.status).to eq(302)
    expect(response.location).to include("login")
  end

  it "契約 POST で Stripe Checkout にリダイレクトする" do
    login_as(@member)
    enable_stripe_for(@community)
    session = double("session", id: "cs_ui_1",
                                url: "https://checkout.stripe.com/c/pay/cs_ui_1")
    allow(Stripe::Checkout::Session).to receive(:create).and_return(session)

    post "http://#{@domain}/ja/monthly-plans/#{plan.id}/subscribe"

    expect(response.status).to eq(302)
    expect(response.location).to include("checkout.stripe.com")
  end

  it "他のコミュニティのプランは契約できない" do
    login_as(@member)
    other = FactoryBot.create(:community)
    other_plan = FactoryBot.create(:monthly_plan, community: other)

    post "http://#{@domain}/ja/monthly-plans/#{other_plan.id}/subscribe"

    expect(response.status).to eq(302)
    expect(response.location).not_to include("checkout.stripe.com")
  end

  it "解約 POST で期間末解約を予約する" do
    login_as(@member)
    enable_stripe_for(@community)
    allow(Stripe::Subscription).to receive(:update)
    sub = FactoryBot.create(:monthly_plan_subscription,
                            person: @member, monthly_plan: plan)

    post "http://#{@domain}/ja/monthly-plans/subscription/cancel"

    expect(response.status).to eq(302)
    expect(sub.reload.cancel_at_period_end).to be(true)
  end

  it "解約取消 POST で予約を戻す" do
    login_as(@member)
    enable_stripe_for(@community)
    allow(Stripe::Subscription).to receive(:update)
    sub = FactoryBot.create(:monthly_plan_subscription,
                            person: @member, monthly_plan: plan,
                            cancel_at_period_end: true)

    post "http://#{@domain}/ja/monthly-plans/subscription/resume"

    expect(sub.reload.cancel_at_period_end).to be(false)
  end

  it "契約がないのに解約 POST しても安全に戻る" do
    login_as(@member)

    post "http://#{@domain}/ja/monthly-plans/subscription/cancel"

    expect(response.status).to eq(302)
    expect(response.location).to include("monthly-plans")
  end
end
