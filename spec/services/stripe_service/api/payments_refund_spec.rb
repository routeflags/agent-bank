# frozen_string_literal: true

require 'rails_helper'

# Issue #172: Stripe 経由の返金
RSpec.describe StripeService::API::Payments do
  # 返金対象の取引。refund は id / community_id しか見ない。
  let(:tx) { double(id: 42, community_id: 1) }
  let(:report) { double("StripeService::Report").as_null_object }

  before do
    allow(StripeService::Report).to receive(:new).and_return(report)
    allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:destination)
  end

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
        fee_cents: 0,
        real_fee_cents: 0,
        stripe_charge_id: "ch_172"
      }.merge(overrides)
    )
  end

  def stub_refund(id: "re_172", amount: 1200)
    allow(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
      .and_return(double(id: id, amount: amount))
  end

  describe "全額返金" do
    it "未送金の取引を全額返金し、金額を記録する" do
      create_payment
      stub_refund

      expect(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
        .with(hash_including(
          charge_id: "ch_172",
          amount_cents: 1200,
          reverse_transfer: true,
          refund_application_fee: false,
          idempotency_key: "lamprey-refund-tx-42-0-1200-rt1"
        ))
        .once

      result = described_class.refund(tx, executed_by_id: "admin_1", reason: "購入者の申告")

      expect(result.success).to be(true)
      payment = StripePayment.find_by(transaction_id: 42)
      expect(payment.refunded_amount_cents).to eq(1200)
      expect(payment.refunded_at).to be_present

      refund = payment.stripe_refunds.last
      expect(refund.status).to eq("succeeded")
      expect(refund.amount_cents).to eq(1200)
      expect(refund.reason).to eq("購入者の申告")
      expect(refund.executed_by_id).to eq("admin_1")
      expect(refund.executed_from).to eq("admin")
      expect(refund.reverse_transfer).to be(true)
      expect(refund.stripe_refund_id).to eq("re_172")
    end

    it "送金済みの取引でも返金できる" do
      create_payment(status: "transfered", transfered_at: Time.current)
      stub_refund

      result = described_class.refund(tx, reason: "商品未着")

      expect(result.success).to be(true)
      payment = StripePayment.find_by(transaction_id: 42)
      expect(payment.status).to eq("transfered")
      expect(payment.refunded_amount_cents).to eq(1200)
      expect(payment.stripe_refunds.last.status).to eq("succeeded")
    end

    it "出品者からの取り戻しをしない指定もできる" do
      create_payment(status: "transfered")
      allow(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
        .and_return(double(id: "re_172", amount: 1200))

      expect(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
        .with(hash_including(reverse_transfer: false, idempotency_key: "lamprey-refund-tx-42-0-1200-rt0"))
        .once

      expect(described_class.refund(tx, reverse_transfer: false).success).to be(true)
      expect(StripePayment.find_by(transaction_id: 42).stripe_refunds.last.reverse_transfer).to be(false)
    end
  end

  describe "部分返金" do
    it "指定金額だけ返金し、累計を記録する" do
      create_payment
      allow(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
        .and_return(double(id: "re_500", amount: 500))

      result = described_class.refund(tx, amount_cents: 500, reason: "一部返品")

      expect(result.success).to be(true)
      payment = StripePayment.find_by(transaction_id: 42)
      expect(payment.refunded_amount_cents).to eq(500)
      expect(payment.stripe_refunds.last.amount_cents).to eq(500)
    end

    it "2 回の部分返金を合算する" do
      create_payment
      allow(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
        .and_return(double(id: "re_500", amount: 500), double(id: "re_700", amount: 700))

      described_class.refund(tx, amount_cents: 500)
      described_class.refund(tx, amount_cents: 700)

      payment = StripePayment.find_by(transaction_id: 42)
      expect(payment.refunded_amount_cents).to eq(1200)
      expect(payment.stripe_refunds.succeeded.count).to eq(2)
    end
  end

  describe "返金しないケース" do
    it "既に全額返金済みなら Stripe を呼ばない" do
      create_payment(refunded_at: Time.current, refunded_amount_cents: 1200)
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:create_refund)

      result = described_class.refund(tx)

      expect(result).to be_a(Result::Error)
      expect(result.error_msg).to include("全額返金済み")
      expect(StripeRefund.count).to eq(0)
    end

    it "refunded_at だけある旧レコードも全額返金済みとして扱う" do
      create_payment(refunded_at: Time.current, refunded_amount_cents: 0)
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:create_refund)

      expect(described_class.refund(tx)).to be_a(Result::Error)
    end

    it "返金可能額を超える指定は拒否する" do
      create_payment
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:create_refund)

      result = described_class.refund(tx, amount_cents: 1300)

      expect(result).to be_a(Result::Error)
      expect(result.error_msg).to include("超えています")
      expect(StripeRefund.count).to eq(0)
    end

    it "チャージが無ければ返金しない" do
      create_payment(stripe_charge_id: nil)
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:create_refund)

      result = described_class.refund(tx)

      expect(result).to be_a(Result::Error)
      expect(result.error_msg).to include("チャージが作成されていません")
    end

    it "キャンセル済みの支払いは返金しない" do
      create_payment(status: "canceled")
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:create_refund)

      expect(described_class.refund(tx)).to be_a(Result::Error)
    end

    it "支払い記録がなければエラーを返す" do
      expect(described_class.refund(tx)).to be_a(Result::Error)
    end

    it "未決着のチャージバックがあるチャージは返金しない" do
      create_payment(dispute_status: "under_review")
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:create_refund)

      result = described_class.refund(tx)

      expect(result).to be_a(Result::Error)
      expect(result.error_msg).to include("チャージバック対応中")
    end

    it "勝訴したチャージバックは返金できる" do
      create_payment(dispute_status: "won")
      stub_refund

      expect(described_class.refund(tx).success).to be(true)
    end

    it "カンマや通貨記号を含む金額は拒否する" do
      create_payment
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:create_refund)

      %w[1,200 1200円 -100 abc].each do |amount|
        expect(described_class.refund(tx, amount_cents: amount)).to be_a(Result::Error)
      end
      expect(StripeRefund.count).to eq(0)
    end

    it "結果待ちの返金がある間は次の返金を保留する" do
      payment = create_payment
      FactoryBot.create(:stripe_refund, stripe_payment_id: payment.id,
                                        stripe_refund_id: "re_pending", amount_cents: 1200,
                                        status: "pending")
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:create_refund)

      result = described_class.refund(tx)

      expect(result).to be_a(Result::Error)
      expect(result.error_msg).to include("処理中")
    end
  end

  describe "失敗時" do
    it "残高不足は failed として記録し、状態を変えない" do
      create_payment(status: "transfered", transfered_at: Time.current)
      allow(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
        .and_raise(Stripe::InvalidRequestError.new("Insufficient funds", nil, code: "balance_insufficient"))

      result = described_class.refund(tx, reason: "返金")

      expect(result).to be_a(Result::Error)

      payment = StripePayment.find_by(transaction_id: 42)
      expect(payment.refunded_amount_cents).to eq(0)
      expect(payment.refunded_at).to be_nil

      refund = payment.stripe_refunds.last
      expect(refund.status).to eq("failed")
      expect(refund.error_code).to eq("balance_insufficient")
      expect(refund.error_message).to be_present
    end

    it "Stripe が pending を返したら pending として記録し、累計返金額は増やさない" do
      create_payment
      allow(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
        .and_return(double(id: "re_pending", amount: 1200, status: "pending"))

      result = described_class.refund(tx)

      expect(result.success).to be(true)
      expect(result.data.status).to eq("pending")
      expect(result.data.succeeded_at).to be_nil
      expect(StripePayment.find_by(transaction_id: 42).refunded_amount_cents).to eq(0)
    end
  end

  describe "冪等性" do
    it "同じ返金が二重に記録されない（idempotency key の再送）" do
      payment = create_payment
      FactoryBot.create(:stripe_refund, stripe_payment_id: payment.id, stripe_refund_id: "re_dupe", amount_cents: 1200, status: "succeeded")

      allow(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
        .and_return(double(id: "re_dupe", amount: 1200))

      result = described_class.refund(tx)

      expect(result.success).to be(true)
      expect(StripeRefund.where(stripe_refund_id: "re_dupe").count).to eq(1)
      # 既存記録を返すだけなので累計は増えない
      expect(payment.reload.refunded_amount_cents).to eq(0)
    end

    # refund は支払い行の with_lock の中で失敗を記録する。通常の example は
    # DB トランザクションで包まれるため、ロールバックで記録が消える実装ミスを
    # 検出できない（#175 と同じ理由）。
    describe "失敗記録の永続性", :'no-transaction' => true do
      it "残高不足でも failed の記録が残る" do
        create_payment(status: "transfered", transfered_at: Time.current)
        allow(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
          .and_raise(Stripe::InvalidRequestError.new("Insufficient funds", nil, code: "balance_insufficient"))

        described_class.refund(tx, reason: "返金")

        expect(StripeRefund.where(status: "failed").count).to eq(1)
      end
    end
  end
end
