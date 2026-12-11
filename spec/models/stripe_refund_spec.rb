# frozen_string_literal: true

require 'rails_helper'

# Issue #172: 返金の記録と、返金に伴う支払いの金額計算
RSpec.describe StripeRefund do
  def create_payment(overrides = {})
    FactoryBot.create(
      :stripe_payment,
      {
        community_id: 1,
        transaction_id: 42,
        status: "paid",
        currency: "JPY",
        sum_cents: 1200,
        commission_cents: 120,
        buyer_commission_cents: 0,
        subtotal_cents: 1080,
        stripe_charge_id: "ch_172"
      }.merge(overrides)
    )
  end

  describe "記録" do
    it "既定は pending で作られ、状態ごとの述語を持つ" do
      refund = described_class.new(stripe_payment_id: 1, status: "pending")

      expect(refund.pending?).to be(true)
      expect(refund.succeeded?).to be(false)
      expect(refund.failed?).to be(false)
    end

    it "未知の status は受け付けない" do
      refund = described_class.new(stripe_payment_id: 1, status: "unknown")

      expect(refund).not_to be_valid
    end

    it "失敗は unsuccessful スコープで拾える" do
      failed = FactoryBot.create(:stripe_refund, stripe_refund_id: nil, status: "failed")
      FactoryBot.create(:stripe_refund, stripe_refund_id: "re_ok", status: "succeeded")

      expect(described_class.unsuccessful).to eq([failed])
    end
  end

  describe "StripePayment の返金計算" do
    it "返金が無ければ残額は全額" do
      payment = create_payment

      expect(payment.refunded_cents).to eq(0)
      expect(payment.remaining_refundable_cents).to eq(1200)
      expect(payment.fully_refunded?).to be(false)
    end

    it "部分返金は残額から差し引く" do
      payment = create_payment(refunded_amount_cents: 500)

      expect(payment.remaining_refundable_cents).to eq(700)
      expect(payment.fully_refunded?).to be(false)
    end

    it "全額返金を判定できる" do
      payment = create_payment(refunded_amount_cents: 1200)

      expect(payment.fully_refunded?).to be(true)
      expect(payment.remaining_refundable_cents).to eq(0)
    end

    it "refunded_at のみの旧レコードは全額返金として扱う" do
      payment = create_payment(refunded_at: Time.current, refunded_amount_cents: 0)

      expect(payment.refunded_cents).to eq(1200)
      expect(payment.fully_refunded?).to be(true)
    end

    it "出品者取り分は手数料を差し引いた額" do
      payment = create_payment(commission_cents: 120, buyer_commission_cents: 80)

      expect(payment.seller_share_cents).to eq(1000)
    end

    it "チャージがあり paid/transfered なら返金可能" do
      expect(create_payment(status: "paid").refundable?).to be(true)
      expect(create_payment(transaction_id: 43, status: "transfered").refundable?).to be(true)
      expect(create_payment(transaction_id: 44, status: "canceled").refundable?).to be(false)
      expect(create_payment(transaction_id: 45, stripe_charge_id: nil).refundable?).to be(false)
    end

    it "未決着のチャージバックは返金不可と判定する" do
      expect(create_payment(dispute_status: "under_review").unresolved_dispute?).to be(true)
      expect(create_payment(transaction_id: 43, dispute_status: "won").unresolved_dispute?).to be(false)
    end
  end
end
