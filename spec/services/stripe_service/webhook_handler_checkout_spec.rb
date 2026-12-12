# frozen_string_literal: true

require 'rails_helper'

# Issue #178: `checkout.session.completed` によるウォレット加算。
#
# ここが「お金が動く」唯一の入口。冪等性（イベント再送・セッション再送・台帳）
# と金額突き合わせを重点的に検証する。
RSpec.describe StripeService::WebhookHandler, "checkout.session" do
  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }
  let(:wallet) do
    FactoryBot.create(:wallet, person: person, community: community, balance_cents: 0)
  end

  let!(:attempt) do
    FactoryBot.create(:wallet_topup_attempt,
                      wallet: wallet,
                      amount_cents: 500,
                      stripe_checkout_session_id: "cs_test_1")
  end

  def event(id:, type:, object:)
    Stripe::Event.construct_from(
      id: id,
      object: "event",
      type: type,
      created: Time.current.to_i,
      data: { object: object }
    )
  end

  def session_object(session_id: "cs_test_1", amount_total: 500, currency: "jpy",
                     payment_status: "paid", payment_intent: "pi_1",
                     client_reference_id: nil,
                     metadata: { "source" => "wallet_topup" })
    {
      id: session_id,
      object: "checkout.session",
      amount_total: amount_total,
      currency: currency,
      payment_status: payment_status,
      payment_intent: payment_intent,
      client_reference_id: client_reference_id,
      metadata: metadata
    }
  end

  def checkout_completed(id: "evt_cs_1", **overrides)
    event(
      id: id,
      type: "checkout.session.completed",
      object: session_object(**overrides)
    )
  end

  it "正常系: amount_total で加算し、attempt を paid にする" do
    expect(described_class.handle(checkout_completed)).to eq(:processed)

    expect(wallet.reload.balance_cents).to eq(500)
    tx = wallet.credit_transactions.where(transaction_type: "topup").sole
    # 冪等キーは session id（Checkout のイベントには必ず入る）
    expect(tx.metadata).to include("cs_test_1")

    attempt.reload
    expect(attempt.status).to eq("paid")
    expect(attempt.amount_total_cents).to eq(500)
    expect(attempt.stripe_payment_intent_id).to eq("pi_1")
    expect(attempt.credited_transaction_id).to eq(tx.id)
  end

  it "同じ event_id の再送は duplicate で、残高は変わらない" do
    described_class.handle(checkout_completed)

    expect { described_class.handle(checkout_completed) }.not_to(change {
      wallet.reload.balance_cents
    })
    expect(described_class.handle(checkout_completed)).to eq(:duplicate)
    expect(wallet.reload.balance_cents).to eq(500)
  end

  it "別 event_id で同じセッションが再送されても二重加算しない" do
    described_class.handle(checkout_completed(id: "evt_cs_1"))

    expect {
      described_class.handle(checkout_completed(id: "evt_cs_2"))
    }.not_to(change { wallet.reload.balance_cents })

    expect(wallet.reload.balance_cents).to eq(500)
    expect(wallet.credit_transactions.where(transaction_type: "topup").count).to eq(1)
  end

  it "金額不一致は加算せず、attempt を amount_mismatch にする" do
    expect {
      described_class.handle(checkout_completed(amount_total: 100))
    }.not_to(change { wallet.reload.balance_cents })

    attempt.reload
    expect(attempt.status).to eq("amount_mismatch")
    expect(attempt.amount_total_cents).to eq(100)
    expect(attempt.error_message).to be_present
    # 例外を投げない（Stripe の無期限再送を避ける）
    expect(StripeWebhookEvent.find_by(event_id: "evt_cs_1").status).to eq("processed")
  end

  it "通貨が jpy 以外なら加算せず amount_mismatch にする" do
    expect {
      described_class.handle(checkout_completed(currency: "usd"))
    }.not_to(change { wallet.reload.balance_cents })

    attempt.reload
    expect(attempt.status).to eq("amount_mismatch")
    expect(attempt.error_message).to include("currency")
  end

  it "payment_status が paid でなければ加算しない（attempt は pending のまま）" do
    expect {
      described_class.handle(checkout_completed(payment_status: "unpaid"))
    }.not_to(change { wallet.reload.balance_cents })

    expect(attempt.reload.status).to eq("pending")
  end

  it "attempt が見つからないセッションは加算せず警告のみ" do
    expect {
      described_class.handle(checkout_completed(session_id: "cs_unknown"))
    }.not_to(change { wallet.reload.balance_cents })

    expect(StripeWebhookEvent.find_by(event_id: "evt_cs_1").status).to eq("processed")
  end

  it "metadata.source が別機能なら ignored（残高・attempt は変わらない）" do
    result = described_class.handle(
      checkout_completed(metadata: { "source" => "persona_purchase" })
    )

    expect(result).to eq(:ignored)
    expect(wallet.reload.balance_cents).to eq(0)
    expect(attempt.reload.status).to eq("pending")
    expect(StripeWebhookEvent.find_by(event_id: "evt_cs_1").status).to eq("ignored")
  end

  it "session id 未保存でも client_reference_id で復旧して加算する" do
    attempt.update_columns(stripe_checkout_session_id: nil)

    result = described_class.handle(
      checkout_completed(client_reference_id: attempt.id.to_s)
    )

    expect(result).to eq(:processed)
    expect(wallet.reload.balance_cents).to eq(500)
    expect(attempt.reload.stripe_checkout_session_id).to eq("cs_test_1")
    expect(attempt.status).to eq("paid")
  end

  it "コネクテッドアカウント側のイベントは ignored（プラットフォーム入金がない）" do
    connected = Stripe::Event.construct_from(
      id: "evt_connected",
      object: "event",
      type: "checkout.session.completed",
      account: "acct_seller_1",
      created: Time.current.to_i,
      data: { object: session_object }
    )

    expect {
      described_class.handle(connected)
    }.not_to(change { wallet.reload.balance_cents })

    expect(StripeWebhookEvent.find_by(event_id: "evt_connected").status).to eq("ignored")
    expect(attempt.reload.status).to eq("pending")
  end

  it "amount_total が欠けていたら加算せず amount_mismatch" do
    session = session_object
    session.delete(:amount_total)
    e = event(id: "evt_no_total", type: "checkout.session.completed", object: session)

    expect { described_class.handle(e) }.not_to(change { wallet.reload.balance_cents })

    attempt.reload
    expect(attempt.status).to eq("amount_mismatch")
    expect(attempt.amount_total_cents).to eq(0)
  end

  it "payment_intent が expand 済みオブジェクトでも壊れない" do
    session = session_object
    session[:payment_intent] = Stripe::StripeObject.construct_from(id: "pi_expanded", object: "payment_intent")
    e = event(id: "evt_expanded", type: "checkout.session.completed", object: session)

    expect(described_class.handle(e)).to eq(:processed)

    expect(wallet.reload.balance_cents).to eq(500)
    expect(attempt.reload.stripe_payment_intent_id).to eq("pi_expanded")
  end

  it "wallet が消えていたら加算せず failed にする（例外は投げない）" do
    allow_any_instance_of(WalletTopupAttempt).to receive(:wallet).and_return(nil)

    expect {
      described_class.handle(checkout_completed)
    }.not_to change(CreditTransaction, :count)

    expect(attempt.reload.status).to eq("failed")
  end

  it "checkout.session.expired は加算せず attempt を expired にする" do
    expired = event(
      id: "evt_expired",
      type: "checkout.session.expired",
      object: session_object
    )

    expect(described_class.handle(expired)).to eq(:processed)
    expect(attempt.reload.status).to eq("expired")
    expect(wallet.reload.balance_cents).to eq(0)
  end

  it "expired の後に completed が届いたら（実際に入金されていれば）加算する" do
    described_class.handle(
      event(id: "evt_expired", type: "checkout.session.expired", object: session_object)
    )
    expect(attempt.reload.status).to eq("expired")

    described_class.handle(checkout_completed(id: "evt_late"))

    expect(attempt.reload.status).to eq("paid")
    expect(wallet.reload.balance_cents).to eq(500)
  end
end
