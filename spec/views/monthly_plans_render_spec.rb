# frozen_string_literal: true

require 'rails_helper'

# 月額プラン画面のテンプレートが実際に描画できることを確かめる（Issue #179）。
#
# 通常の request spec は application レイアウト（webpack 成果物）を必要とする
# ため、レイアウトだけを外してテンプレート単体を描画する。HAML の構文
# 誤り・locale キーの欠け・helper の欠けをここで検出する。
RSpec.describe "Monthly plan views" do
  # `ApplicationController.render` は community の locale を引かないため、
  # テストでは日本語 locale を明示する。
  around do |example|
    I18n.with_locale(:ja) { example.run }
  end

  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }
  let(:plan) do
    FactoryBot.create(:monthly_plan, community: community, name: "ライト",
                                     price_cents: 1_000,
                                     credit_rate_percent: 110,
                                     stripe_price_id: "price_render_1")
  end

  def render_member(plans:, subscription:, checkout_result: nil,
                    checkout_enabled: true)
    ApplicationController.render(
      template: "monthly_plans/index",
      layout: false,
      assigns: {
        plans: plans, subscription: subscription,
        checkout_result: checkout_result, checkout_enabled: checkout_enabled
      }
    )
  end

  def render_admin_index(plans:, plan: nil, stripe_configured: false)
    ApplicationController.render(
      template: "admin2/payment_system/monthly_plans/index",
      layout: false,
      assigns: {
        plans: plans, plan: plan || MonthlyPlan.new(name: "", price_cents: 1_000,
                                                    credit_rate_percent: 110),
        stripe_configured: stripe_configured
      }
    )
  end

  it "会員向け: 未契約ならプラン・価格・付与クレジット・契約ボタンを出す" do
    html = render_member(plans: [plan], subscription: nil)

    expect(html).to include("ライト")
    expect(html).to include("¥1,000")
    expect(html).to include("¥1,100")
    expect(html).to include("このプランを契約する")
  end

  it "会員向け: 契約中なら状態・次回更新日・解約ボタンを出す" do
    subscription = FactoryBot.create(:monthly_plan_subscription,
                                     person: person, monthly_plan: plan,
                                     current_period_end: Time.zone.parse("2026-03-01 09:00"))
    html = render_member(plans: [plan], subscription: subscription)

    expect(html).to include("有効")
    expect(html).to include("2026/03/01")
    expect(html).to include("期間末に解約する")
    expect(html).to include("すでに契約中です")
  end

  it "会員向け: 期間末解約の予約中なら解約取消を出す" do
    subscription = FactoryBot.create(:monthly_plan_subscription,
                                     person: person, monthly_plan: plan,
                                     cancel_at_period_end: true)
    html = render_member(plans: [plan], subscription: subscription)

    expect(html).to include("現在の期間の末日で解約されます")
    expect(html).to include("解約を取り消す")
  end

  it "会員向け: Checkout からの戻りをメッセージで知らせる" do
    html = render_member(plans: [plan], subscription: nil,
                         checkout_result: "success")
    expect(html).to include("お申し込みを受け付けました")
  end

  it "会員向け: Stripe 未設定なら注意書きを出す" do
    html = render_member(plans: [plan], subscription: nil,
                         checkout_enabled: false)
    expect(html).to include("ただいま決済を停止しています")
  end

  it "会員向け: プランが無ければ空状態を出す" do
    html = render_member(plans: [], subscription: nil)
    expect(html).to include("現在お申し込みいただけるプランはありません")
  end

  it "管理画面: 一覧に金額・付与率・付与クレジット・未作成を出す" do
    html = render_admin_index(plans: [plan])

    expect(html).to include("ライト")
    expect(html).to include("¥1,000")
    expect(html).to include("¥1,100")
    expect(html).to include("110%")
  end

  it "管理画面: Price ID が無ければ「未作成」と作成ボタンを出す" do
    pending_plan = FactoryBot.create(:monthly_plan, community: community,
                                                    name: "未作成プラン",
                                                    stripe_price_id: nil)
    html = render_admin_index(plans: [pending_plan])

    expect(html).to include("未作成")
    expect(html).to include("Stripe に作成")
  end

  it "管理画面: Stripe 未設定なら注意書きを出す" do
    html = render_admin_index(plans: [plan], stripe_configured: false)
    expect(html).to include("Stripe が未設定です")
  end
end
