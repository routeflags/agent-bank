# frozen_string_literal: true

require 'spec_helper'

# 管理画面の月額プラン管理（Issue #179）。
describe "Admin2 monthly plans", type: :request do
  around do |example|
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = false
    example.run
    ActionController::Base.allow_forgery_protection = original
  end

  before(:all) do
    DatabaseCleaner.start

    @domain = "admin2-plans.custom.org"
    @community = FactoryBot.create(:community, domain: @domain,
                                               use_domain: true,
                                               settings: { "locales" => ["ja"] })
    @community.community_customizations.find_or_create_by(locale: "ja")
    @admin = FactoryBot.create(:person, username: "admin2plans",
                                        community_id: @community.id,
                                        member_of: @community,
                                        member_is_admin: true)
    @member = FactoryBot.create(:person, username: "planmember2",
                                         community_id: @community.id,
                                         member_of: @community)
  end

  after(:all) { DatabaseCleaner.clean }

  def sign_in(person)
    token = UserService::API::AuthTokens.create_login_token(person.id)[:token]
    get "http://#{@domain}/ja?auth=#{token}"
  end

  def index_url
    "http://#{@domain}/ja/admin/payment-system/monthly-plans"
  end

  def params(attrs = {})
    { monthly_plan: { name: "ライト", price_cents: 1_000,
                      credit_rate_percent: 110, position: 1,
                      active: "1" }.merge(attrs) }
  end

  it "プランを作成できる" do
    sign_in(@admin)

    expect do
      post index_url, params: params
    end.to change { MonthlyPlan.count }.by(1)

    plan = MonthlyPlan.sole
    expect(plan.community_id).to eq(@community.id)
    expect(plan.credit_rate_percent).to eq(110)
    expect(response).to redirect_to(%r{/admin/payment-system/monthly-plans})
  end

  it "不正な金額では作成しない" do
    sign_in(@admin)

    expect do
      post index_url, params: params(price_cents: "")
    end.not_to(change { MonthlyPlan.count })
  end

  it "小数の金額は受け付けない" do
    sign_in(@admin)

    expect do
      post index_url, params: params(price_cents: "1000.5")
    end.not_to(change { MonthlyPlan.count })
  end

  it "プランを更新できる" do
    plan = FactoryBot.create(:monthly_plan, community: @community,
                                            name: "ライト")
    sign_in(@admin)

    patch "#{index_url}/#{plan.id}",
          params: params(name: "ライト2", price_cents: 2_000,
                         credit_rate_percent: 120)

    plan.reload
    expect(plan.name).to eq("ライト2")
    expect(plan.price_cents).to eq(2_000)
    expect(plan.credit_rate_percent).to eq(120)
  end

  it "受付を停止できる" do
    plan = FactoryBot.create(:monthly_plan, community: @community,
                                            name: "ライト")
    sign_in(@admin)

    patch "#{index_url}/#{plan.id}/toggle_active"

    expect(plan.reload.active).to be(false)
  end

  it "Stripe に Product / Price を作成できる" do
    plan = FactoryBot.create(:monthly_plan, community: @community, name: "ライト",
                                            stripe_product_id: nil,
                                            stripe_price_id: nil)
    enable_stripe_for(@community)
    allow(Stripe::Product).to receive(:create)
      .and_return(double("product", id: "prod_admin"))
    allow(Stripe::Price).to receive(:create)
      .and_return(double("price", id: "price_admin"))
    sign_in(@admin)

    post "#{index_url}/#{plan.id}/create_on_stripe"

    expect(plan.reload.stripe_price_id).to eq("price_admin")
    expect(response).to redirect_to(%r{/admin/payment-system/monthly-plans})
  end

  it "制限キーで権限不足でもエラー表示だけで一覧に戻る" do
    plan = FactoryBot.create(:monthly_plan, community: @community, name: "ライト",
                                            stripe_product_id: "prod_1",
                                            stripe_price_id: nil)
    enable_stripe_for(@community)
    allow(Stripe::Product).to receive(:retrieve)
      .and_raise(Stripe::PermissionError.new("restricted key"))
    sign_in(@admin)

    post "#{index_url}/#{plan.id}/create_on_stripe"

    expect(response).to redirect_to(%r{/admin/payment-system/monthly-plans})
    expect(flash[:error]).to include("Price ID を手入力")
    expect(plan.reload.stripe_price_id).to be_nil
  end

  it "一般会員は管理画面を開けない" do
    sign_in(@member)

    get index_url

    expect(response.status).not_to eq(200)
  end
end
