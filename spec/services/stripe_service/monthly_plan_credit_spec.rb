# frozen_string_literal: true

require 'rails_helper'

# `invoice.paid` の付与と契約行の同期（Issue #179）。
RSpec.describe "Monthly plan billing" do
  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }
  let(:plan) do
    FactoryBot.create(:monthly_plan, community: community,
                                     price_cents: 1_000,
                                     credit_rate_percent: 110)
  end

  def subscription(rate: 110, status: "active")
    FactoryBot.create(:monthly_plan_subscription,
                      person: person,
                      monthly_plan: plan,
                      credit_rate_percent: rate,
                      status: status)
  end

  def wallet
    Wallet.find_by(person_id: person.id, community_id: community.id)
  end

  def invoice(id: "in_1", amount_paid: 1_000, currency: "jpy",
              subscription_id: "sub_test_1", period: nil)
    period ||= { "start" => 1.month.ago.to_i, "end" => 1.month.from_now.to_i }
    {
      "id" => id,
      "object" => "invoice",
      "amount_paid" => amount_paid,
      "currency" => currency,
      "subscription" => subscription_id,
      "customer" => "cus_1",
      "lines" => { "data" => [{ "period" => period }] }
    }
  end

  describe StripeService::MonthlyPlanCredit do
    it "請求額 × 付与率をウォレットに加算する" do
      sub = subscription
      result = described_class.call(invoice(subscription_id: sub.stripe_subscription_id))

      expect(result.status).to eq(:credited)
      expect(result.credit_cents).to eq(1_100)
      expect(wallet.balance_cents).to eq(1_100)

      tx = wallet.credit_transactions.sole
      expect(tx.transaction_type).to eq("topup")
      expect(tx.metadata).to include("in_1")
      expect(tx.metadata).to include("monthly_plan")
    end

    it "同じ請求を再処理しても二重加算しない" do
      sub = subscription
      first = described_class.call(invoice(subscription_id: sub.stripe_subscription_id))
      second = described_class.call(invoice(subscription_id: sub.stripe_subscription_id))

      expect(first.status).to eq(:credited)
      expect(second.status).to eq(:duplicate)
      expect(wallet.balance_cents).to eq(1_100)
      expect(wallet.credit_transactions.count).to eq(1)
    end

    it "0 円の請求では付与しない" do
      sub = subscription
      result = described_class.call(
        invoice(amount_paid: 0, subscription_id: sub.stripe_subscription_id)
      )

      expect(result.status).to eq(:no_amount)
      expect(result.credit_cents).to eq(0)
      expect(wallet).to be_nil
    end

    it "JPY 以外の請求は付与しない" do
      sub = subscription
      result = described_class.call(
        invoice(currency: "usd", subscription_id: sub.stripe_subscription_id)
      )

      expect(result.status).to eq(:currency_mismatch)
      expect(wallet).to be_nil
    end

    it "未知の契約は付与せず ignored にする" do
      result = described_class.call(invoice(subscription_id: "sub_unknown"))
      expect(result.status).to eq(:unknown_subscription)
    end

    it "請求の対象期間を契約に反映する" do
      sub = subscription
      period = { "start" => Time.zone.parse("2026-01-01"), "end" => Time.zone.parse("2026-02-01") }
      described_class.call(
        invoice(subscription_id: sub.stripe_subscription_id,
                period: { "start" => period["start"].to_i, "end" => period["end"].to_i })
      )

      sub.reload
      expect(sub.current_period_start).to eq(period["start"])
      expect(sub.current_period_end).to eq(period["end"])
    end

    it "未払いだった契約は入金で active に戻る" do
      sub = subscription(status: "past_due")
      sub.update!(past_due_since: 3.days.ago)

      described_class.call(invoice(subscription_id: sub.stripe_subscription_id))

      expect(sub.reload.status).to eq("active")
      expect(sub.past_due_since).to be_nil
    end
  end

  describe StripeService::MonthlyPlanSync do
    def stripe_subscription(id: "sub_new_1", status: "active",
                            cancel_at_period_end: false,
                            metadata: nil, customer: "cus_new")
      metadata ||= {
        "source" => "monthly_plan",
        "person_id" => person.id,
        "plan_id" => plan.id.to_s,
        "community_id" => community.id.to_s
      }
      {
        "id" => id,
        "object" => "subscription",
        "status" => status,
        "customer" => customer,
        "cancel_at_period_end" => cancel_at_period_end,
        "current_period_start" => 1.month.ago.to_i,
        "current_period_end" => 1.month.from_now.to_i,
        "metadata" => metadata
      }
    end

    it "created: metadata から契約行を作る（listing なし・付与率を保存）" do
      row = described_class.from_subscription(stripe_subscription)

      expect(row).to be_persisted
      expect(row.listing_id).to be_nil
      expect(row.monthly_plan_id).to eq(plan.id)
      expect(row.credit_rate_percent).to eq(110)
      expect(row.stripe_customer_id).to eq("cus_new")
      expect(row.status).to eq("active")
      expect(row.billing_model).to eq("monthly_plan")
    end

    it "自アプリの契約でなければ nil（:ignored）" do
      row = described_class.from_subscription(
        stripe_subscription(metadata: { "source" => "other" })
      )
      expect(row).to be_nil
    end

    it "updated: cancel_at_period_end と期間を同期する" do
      sub = subscription
      described_class.from_subscription(
        stripe_subscription(id: sub.stripe_subscription_id,
                            cancel_at_period_end: true)
      )
      expect(sub.reload.cancel_at_period_end).to be(true)
    end

    it "updated: past_due を反映する" do
      sub = subscription
      described_class.from_subscription(
        stripe_subscription(id: sub.stripe_subscription_id, status: "past_due")
      )
      expect(sub.reload.status).to eq("past_due")
      expect(sub.past_due_since).to be_present
    end

    it "deleted: canceled にする" do
      sub = subscription
      described_class.from_subscription(
        stripe_subscription(id: sub.stripe_subscription_id, status: "canceled"),
        canceled: true
      )
      expect(sub.reload.status).to eq("canceled")
      expect(sub.canceled_at).to be_present
    end

    it "二重契約の 2 件目は行を作らない" do
      subscription
      row = described_class.from_subscription(stripe_subscription)
      expect(row).to be_nil
      expect(UserPlanSubscription.plan_subscriptions.count).to eq(1)
    end

    it "incomplete は past_due として作り、付与しない" do
      row = described_class.from_subscription(
        stripe_subscription(status: "incomplete")
      )
      expect(row.status).to eq("past_due")
    end
  end
end
