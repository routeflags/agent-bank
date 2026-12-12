# frozen_string_literal: true

require 'rails_helper'

# 3DS チャレンジを含む決済の失敗（Issue #153）。
#
# ブラウザ側の失敗通知が届かなかった場合でも、支払いを失敗として記録し、
# 認証待ちのまま残った取引を終わらせる。
RSpec.describe StripeService::WebhookHandler, "payment_intent.payment_failed" do
  let(:community) { FactoryBot.create(:community) }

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

  def payment_intent_object(id: "pi_153", error_code: "authentication_failure",
                            decline_code: nil)
    error = { code: error_code, message: "Your card was not authenticated" }
    error[:decline_code] = decline_code if decline_code
    {
      id: id,
      object: "payment_intent",
      status: "requires_payment_method",
      last_payment_error: error
    }
  end

  def failed_event(id: "evt_pi_failed", **overrides)
    event(id: id, type: "payment_intent.payment_failed",
          object: payment_intent_object(**overrides))
  end

  # 3DS の認証待ちで止まっている取引と、その支払い行を作る。
  def awaiting_authentication(intent_id: "pi_153")
    tx = FactoryBot.create(:transaction,
                           current_state: "payment_intent_requires_action",
                           payment_gateway: "stripe")
    FactoryBot.create(:transaction_transition,
                      to_state: "payment_intent_requires_action",
                      transaction_id: tx.id,
                      most_recent: true)
    payment = FactoryBot.create(:stripe_payment,
                                community_id: tx.community_id,
                                transaction_id: tx.id,
                                payer_id: tx.starter_id,
                                receiver_id: tx.listing_author_id,
                                status: "pending",
                                stripe_payment_intent_id: intent_id,
                                stripe_payment_intent_status: "requires_action")
    [tx, payment]
  end

  it "認証失敗を記録し、認証待ちの取引を終わらせる" do
    tx, payment = awaiting_authentication

    expect(described_class.handle(failed_event)).to eq(:processed)

    expect(payment.reload.stripe_payment_intent_status)
      .to eq(StripePayment::PAYMENT_INTENT_FAILED)
    tx.reload
    expect(tx.current_state).to eq("payment_intent_failed")
    expect(tx.deleted?).to be(true)
  end

  it "支払い行が無い PaymentIntent（Checkout 由来）は対象外" do
    result = described_class.handle(failed_event(id: "evt_pi_checkout"))

    expect(result).to eq(:ignored)
    expect(StripeWebhookEvent.find_by(event_id: "evt_pi_checkout").status)
      .to eq("ignored")
  end

  it "支払い行が無いときは他の取引を巻き込まない" do
    tx, = awaiting_authentication(intent_id: "pi_other")

    described_class.handle(failed_event(id: "evt_pi_unknown"))

    expect(tx.reload.current_state).to eq("payment_intent_requires_action")
  end

  it "既に失敗を記録済みでも二度目も成功する（再送で 500 にしない）" do
    _tx, payment = awaiting_authentication
    described_class.handle(failed_event(id: "evt_pi_twice"))

    expect(payment.reload.stripe_payment_intent_status)
      .to eq(StripePayment::PAYMENT_INTENT_FAILED)
    expect(described_class.handle(failed_event(id: "evt_pi_twice_later")))
      .to eq(:processed)
  end

  it "コネクテッドアカウント側の PaymentIntent は無視する" do
    _tx, payment = awaiting_authentication

    result = described_class.handle(
      event(id: "evt_pi_connected", type: "payment_intent.payment_failed",
            account: "acct_seller_153", object: payment_intent_object)
    )

    expect(result).to eq(:ignored)
    expect(payment.reload.stripe_payment_intent_status).to eq("requires_action")
  end
end
