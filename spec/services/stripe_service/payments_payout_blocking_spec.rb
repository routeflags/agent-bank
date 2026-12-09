# frozen_string_literal: true

require 'rails_helper'

RSpec.describe "StripeService::API::Payments の送金中止判定" do
  let(:tx) { double(community_id: 1, id: 2) }

  def payment(overrides = {})
    {
      subtotal: Money.new(1000, "JPY"),
      commission: Money.new(100, "JPY"),
      dispute_status: nil,
      refunded_at: nil
    }.merge(overrides)
  end

  it "チャージバック対応中なら送金しない" do
    allow(StripeService::Store::StripePayment)
      .to receive(:get).and_return(payment(dispute_status: "under_review"))

    expect { StripeService::API::Payments.payout(tx) }
      .to raise_error(StripeService::API::Payments::PayoutBlocked, /under_review/)
  end

  it "返金済みなら送金しない" do
    allow(StripeService::Store::StripePayment)
      .to receive(:get).and_return(payment(refunded_at: Time.current))

    expect { StripeService::API::Payments.payout(tx) }
      .to raise_error(StripeService::API::Payments::PayoutBlocked, /返金済み/)
  end

  it "勝訴したチャージバックは送金を止めない" do
    expect(StripeService::API::Payments.payout_blocked_reason(payment(dispute_status: "won"))).to be_nil
  end

  it "警告で終了したチャージバックは送金を止めない" do
    expect(StripeService::API::Payments.payout_blocked_reason(payment(dispute_status: "warning_closed"))).to be_nil
  end

  it "支払い記録がなければ送金しない" do
    expect(StripeService::API::Payments.payout_blocked_reason(nil)).to be_present
  end

  it "チャージバックも返金もなければ止めない" do
    expect(StripeService::API::Payments.payout_blocked_reason(payment)).to be_nil
  end
end
