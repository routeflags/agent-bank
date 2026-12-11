# frozen_string_literal: true

require 'rails_helper'

# Stripe の idempotency key が SDK 呼び出しまで渡ることを固定する（Issue #175）。
RSpec.describe StripeService::API::StripeAPIWrapper do
  before do
    # 設定・DB 依存を避け、SDK 引数の組み立てだけを見る。
    allow(described_class).to receive(:with_stripe_payment_config).and_yield(nil)
  end

  it "Payout に stripe_account と idempotency_key を渡す" do
    expect(Stripe::Payout).to receive(:create)
      .with(
        hash_including(amount: 1000, currency: "jpy"),
        hash_including(stripe_account: "acct_seller_175", idempotency_key: "lamprey-payout-tx-42")
      )
      .and_return(double(id: "po_175"))

    described_class.perform_payout(
      community: 1,
      account_id: "acct_seller_175",
      amount_cents: 1000,
      currency: "jpy",
      idempotency_key: "lamprey-payout-tx-42"
    )
  end

  it "Transfer に idempotency_key を渡す" do
    allow(Stripe::Charge).to receive(:retrieve).and_return(double(balance_transaction: "txn_175"))
    allow(Stripe::BalanceTransaction).to receive(:retrieve)
      .and_return(double(currency: "jpy", amount: 1000))
    expect(Stripe::Transfer).to receive(:create)
      .with(
        hash_including(amount: 1000, currency: "JPY", destination: "acct_seller_175"),
        hash_including(idempotency_key: "lamprey-transfer-tx-42")
      )
      .and_return(double(id: "tr_175"))

    described_class.perform_transfer(
      community: 1,
      account_id: "acct_seller_175",
      amount_cents: 1000,
      amount_currency: "JPY",
      initial_amount: 1000,
      charge_id: "ch_175",
      idempotency_key: "lamprey-transfer-tx-42"
    )
  end

  it "idempotency_key を省略したときは渡さない" do
    expect(Stripe::Payout).to receive(:create)
      .with(hash_including(amount: 1000), hash_including(stripe_account: "acct_seller_175"))
      .and_return(double(id: "po_175"))

    described_class.perform_payout(
      community: 1,
      account_id: "acct_seller_175",
      amount_cents: 1000,
      currency: "jpy"
    )
  end
end
