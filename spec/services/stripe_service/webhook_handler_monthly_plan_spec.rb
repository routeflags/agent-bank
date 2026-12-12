# frozen_string_literal: true

require 'rails_helper'

# 月額プランの Webhook 処理（Issue #179）。
#
# ここが「契約状態」と「クレジット付与」の入口。冪等性と到着順の両方を
# 確認する。
RSpec.describe StripeService::WebhookHandler, "monthly plan" do
  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }
  let(:plan) do
    FactoryBot.create(:monthly_plan, community: community,
                                     price_cents: 1_000,
                                     credit_rate_percent: 110)
  end

  def event(id:, type:, object:, account: nil)
    payload = {
      id: id,
      object: "event",
      type: type,
      created: Time.current.to_i,
      data: { object: object }
    }
    payload[:account] = account if account
    Stripe::Event.construct_from(payload)
  end

  def metadata
    {
      "source" => "monthly_plan",
      "person_id" => person.id,
      "plan_id" => plan.id.to_s,
      "community_id" => community.id.to_s
    }
  end

  def subscription_object(id: "sub_evt_1", status: "active",
                          cancel_at_period_end: false)
    {
      id: id,
      object: "subscription",
      status: status,
      customer: "cus_evt",
      cancel_at_period_end: cancel_at_period_end,
      current_period_start: 1.month.ago.to_i,
      current_period_end: 1.month.from_now.to_i,
      metadata: metadata
    }
  end

  def invoice_object(id: "in_evt_1", amount_paid: 1_000, currency: "jpy",
                     subscription_id: "sub_evt_1", nested: false)
    payload = {
      id: id,
      object: "invoice",
      amount_paid: amount_paid,
      currency: currency,
      customer: "cus_evt",
      lines: {
        data: [{ period: { start: 1.month.ago.to_i, end: 1.month.from_now.to_i } }]
      }
    }
    if nested
      payload[:parent] = { subscription_details: { subscription: subscription_id } }
    else
      payload[:subscription] = subscription_id
    end
    payload
  end

  def wallet
    Wallet.find_by(person_id: person.id, community_id: community.id)
  end

  it "customer.subscription.created で契約行を作る" do
    result = described_class.handle(
      event(id: "evt_sub_1", type: "customer.subscription.created",
            object: subscription_object)
    )

    expect(result).to eq(:processed)
    row = UserPlanSubscription.sole
    expect(row.stripe_subscription_id).to eq("sub_evt_1")
    expect(row.status).to eq("active")
    expect(row.credit_rate_percent).to eq(110)
  end

  it "同じイベントの再送は :duplicate" do
    evt = event(id: "evt_sub_dup", type: "customer.subscription.created",
                object: subscription_object(id: "sub_dup"))
    described_class.handle(evt)
    expect(described_class.handle(evt)).to eq(:duplicate)
    expect(UserPlanSubscription.count).to eq(1)
  end

  it "customer.subscription.updated で期間末解約を反映する" do
    FactoryBot.create(:monthly_plan_subscription, person: person,
                                                  monthly_plan: plan,
                                                  stripe_subscription_id: "sub_upd")

    described_class.handle(
      event(id: "evt_sub_upd", type: "customer.subscription.updated",
            object: subscription_object(id: "sub_upd",
                                        cancel_at_period_end: true))
    )

    expect(UserPlanSubscription.sole.reload.cancel_at_period_end).to be(true)
  end

  it "customer.subscription.deleted で canceled にする" do
    FactoryBot.create(:monthly_plan_subscription, person: person,
                                                  monthly_plan: plan,
                                                  stripe_subscription_id: "sub_del")

    described_class.handle(
      event(id: "evt_sub_del", type: "customer.subscription.deleted",
            object: subscription_object(id: "sub_del", status: "canceled"))
    )

    expect(UserPlanSubscription.sole.reload.status).to eq("canceled")
  end

  it "invoice.paid で請求額 × 付与率を加算する" do
    FactoryBot.create(:monthly_plan_subscription, person: person,
                                                  monthly_plan: plan,
                                                  stripe_subscription_id: "sub_inv")

    result = described_class.handle(
      event(id: "evt_inv_1", type: "invoice.paid",
            object: invoice_object(subscription_id: "sub_inv"))
    )

    expect(result).to eq(:processed)
    expect(wallet.balance_cents).to eq(1_100)
  end

  it "invoice.paid の新しいペイロード（parent.subscription_details）も扱える" do
    FactoryBot.create(:monthly_plan_subscription, person: person,
                                                  monthly_plan: plan,
                                                  stripe_subscription_id: "sub_new")

    described_class.handle(
      event(id: "evt_inv_new", type: "invoice.paid",
            object: invoice_object(subscription_id: "sub_new", nested: true))
    )

    expect(wallet.balance_cents).to eq(1_100)
  end

  it "別イベントで同じ請求が再送されても二重付与しない" do
    FactoryBot.create(:monthly_plan_subscription, person: person,
                                                  monthly_plan: plan,
                                                  stripe_subscription_id: "sub_twice")
    invoice = invoice_object(id: "in_twice", subscription_id: "sub_twice")

    described_class.handle(event(id: "evt_a", type: "invoice.paid", object: invoice))
    described_class.handle(
      event(id: "evt_b", type: "invoice.payment_succeeded", object: invoice)
    )

    expect(wallet.balance_cents).to eq(1_100)
    expect(wallet.credit_transactions.count).to eq(1)
  end

  it "invoice.payment_failed で past_due にする（付与しない）" do
    FactoryBot.create(:monthly_plan_subscription, person: person,
                                                  monthly_plan: plan,
                                                  stripe_subscription_id: "sub_fail")

    described_class.handle(
      event(id: "evt_fail", type: "invoice.payment_failed",
            object: invoice_object(subscription_id: "sub_fail"))
    )

    row = UserPlanSubscription.sole.reload
    expect(row.status).to eq("past_due")
    expect(row.past_due_since).to be_present
    expect(wallet).to be_nil
  end

  it "コネクテッドアカウントの invoice は無視する" do
    FactoryBot.create(:monthly_plan_subscription, person: person,
                                                  monthly_plan: plan,
                                                  stripe_subscription_id: "sub_con")

    result = described_class.handle(
      event(id: "evt_con", type: "invoice.paid", account: "acct_seller",
            object: invoice_object(subscription_id: "sub_con"))
    )

    expect(result).to eq(:ignored)
    expect(wallet).to be_nil
  end

  it "未知の契約の invoice は付与せず :ignored" do
    result = described_class.handle(
      event(id: "evt_unknown", type: "invoice.paid",
            object: invoice_object(subscription_id: "sub_unknown"))
    )

    expect(result).to eq(:ignored)
  end
end
