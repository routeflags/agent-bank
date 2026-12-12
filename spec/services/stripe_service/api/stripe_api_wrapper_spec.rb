# frozen_string_literal: true

require 'rails_helper'

# Stripe の idempotency key が SDK 呼び出しまで渡ることを固定する（Issue #175）。
RSpec.describe StripeService::API::StripeAPIWrapper do
  before do
    # 設定・DB 依存を避け、SDK 引数の組み立てだけを見る。
    allow(described_class).to receive(:with_stripe_payment_config).and_yield(nil)
  end

  describe ".create_checkout_session" do
    it "Checkout Session を JPY・price_data・stripe_version 付きで作る（Issue #178）" do
      expect(Stripe::Checkout::Session).to receive(:create)
        .with(
          hash_including(
            mode: "payment",
            payment_method_types: ["card"],
            success_url: "https://example.com/s",
            cancel_url: "https://example.com/c",
            metadata: { source: "wallet_topup" }
          ),
          hash_including(
            stripe_version: described_class::CHECKOUT_API_VERSION,
            idempotency_key: "wallet_topup_attempt_1"
          )
        )
        .and_return(double(id: "cs_1", url: "https://checkout.stripe.com/cs_1"))

      described_class.create_checkout_session(
        community: 1,
        amount_cents: 500,
        currency: "JPY",
        success_url: "https://example.com/s",
        cancel_url: "https://example.com/c",
        metadata: { source: "wallet_topup" },
        idempotency_key: "wallet_topup_attempt_1"
      )
    end
  end

  describe ".with_stripe_payment_config" do
    before do
      # この describe では実物の実装を検証する。
      allow(described_class).to receive(:with_stripe_payment_config).and_call_original
    end

    let(:settings) do
      double(api_private_key: "encrypted", key_encryption_padding: false)
    end

    it "ブロックが例外を投げても Stripe.api_key を戻す（鍵を残さない）" do
      allow(described_class).to receive(:payment_settings_for).and_return(settings)
      allow(described_class).to receive(:configure_payment_for) do
        Stripe.api_key = "rk_live_should_not_leak"
      end

      expect {
        described_class.with_stripe_payment_config(1) { raise Stripe::APIError, "boom" }
      }.to raise_error(Stripe::APIError)

      expect(Stripe.api_key).to eq("")
    end

    it "決済設定の行が無ければ nil を返し、ブロックを呼ばない" do
      allow(described_class).to receive(:payment_settings_for).and_return(nil)
      called = false

      result = described_class.with_stripe_payment_config(1) { called = true }

      expect(result).to be_nil
      expect(called).to be(false)
    end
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
