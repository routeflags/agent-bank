# frozen_string_literal: true

require 'rails_helper'

RSpec.describe StripePayoutJob do
  let(:tx) { double(id: 42, community_id: 1) }
  let(:payments_api) { double("StripeService::API::Payments") }
  let(:report) { double("StripeService::Report", create_payout_failed: {}) }

  before do
    allow(Transaction).to receive(:find).with(42).and_return(tx)
    allow(StripeService::API::API).to receive(:payments).and_return(payments_api)
    allow(StripeService::Report).to receive(:new).and_return(report)
  end

  def create_payment(overrides = {})
    FactoryBot.create(
      :stripe_payment,
      { community_id: 1, transaction_id: 42, status: "paid", currency: "JPY" }.merge(overrides)
    )
  end

  it "送金に成功したら失敗記録を残さない" do
    payment = create_payment
    allow(payments_api).to receive(:payout).and_return(status: :transfered)

    described_class.new(42, 1).perform

    expect(payment.reload.payout_failed_at).to be_nil
    expect(payment.payout_error).to be_nil
  end

  it "Stripe エラー（Result::Error）を追跡できるよう記録する" do
    payment = create_payment
    allow(payments_api).to receive(:payout)
      .and_return(Result::Error.new("カードが拒否されました"))

    described_class.new(42, 1).perform

    payment.reload
    expect(payment.status).to eq("paid")
    expect(payment.payout_failed_at).to be_present
    expect(payment.payout_error).to eq("カードが拒否されました")
  end

  it "例外を記録して再送出する" do
    payment = create_payment
    allow(payments_api).to receive(:payout).and_raise(StandardError, "network down")

    expect { described_class.new(42, 1).perform }
      .to raise_error(StandardError, "network down")

    payment.reload
    expect(payment.payout_failed_at).to be_present
    expect(payment.payout_error).to eq("network down")
  end

  it "差し止め（PayoutBlocked）は失敗として記録しない" do
    payment = create_payment
    allow(payments_api).to receive(:payout)
      .and_raise(StripeService::API::Payments::PayoutBlocked, "チャージバック対応中")

    expect { described_class.new(42, 1).perform }
      .to raise_error(StripeService::API::Payments::PayoutBlocked)

    payment.reload
    expect(payment.payout_failed_at).to be_nil
    expect(payment.payout_error).to be_nil
  end
end
