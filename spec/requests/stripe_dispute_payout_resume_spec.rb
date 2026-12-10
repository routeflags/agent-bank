# frozen_string_literal: true

require 'rails_helper'

# Issue #175: won な dispute の後に未送金の payout を安全に再開する。
# - won / warning_closed でちょうど1回だけ StripePayoutJob を再投入
# - lost では再開しない / 返金済み・送金済みでは再開しない
# - 同じ webhook の再送でも二重 payout にならない
RSpec.describe "Stripe dispute payout resume (#175)", type: :request do
  let(:secret) { "whsec_test_secret" }

  def signed_post(payload)
    raw = payload.to_json
    ts = Time.current.to_i
    v1 = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{ts}.#{raw}")
    post "/webhooks/stripe", params: raw, headers: {
      "CONTENT_TYPE" => "application/json",
      "HTTP_STRIPE_SIGNATURE" => "t=#{ts},v1=#{v1}"
    }
  end

  def dispute_event(id:, charge:, status:)
    {
      id: id, object: "event", api_version: "2019-12-03", created: Time.current.to_i,
      type: "charge.dispute.closed",
      data: { object: { id: "dp_x", object: "dispute", charge: charge, amount: 1200,
                         reason: "fraudulent", status: status, created: Time.current.to_i } }
    }
  end

  def create_payment(charge:, status: "paid", refunded_at: nil)
    StripePayment.create!(
      community_id: 1, transaction_id: 42, payer_id: "buyer_id", receiver_id: "seller_id",
      status: status, currency: "JPY", sum_cents: 1200, commission_cents: 100,
      fee_cents: 0, real_fee_cents: 0, subtotal_cents: 1100, buyer_commission_cents: 0,
      stripe_charge_id: charge, dispute_status: "under_review", refunded_at: refunded_at
    )
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("STRIPE_WEBHOOK_SECRET").and_return(secret)
  end

  it "won 決着で未送金の payout をちょうど1回再投入する" do
    create_payment(charge: "ch_won_1")
    expect(StripePayoutJob).to receive(:new).with(42, 1).and_call_original

    signed_post(dispute_event(id: "evt_won_1", charge: "ch_won_1", status: "won"))

    expect(response).to have_http_status(:ok)
  end

  it "warning_closed でも再投入する" do
    create_payment(charge: "ch_warn_1")
    expect(StripePayoutJob).to receive(:new).with(42, 1).and_call_original

    signed_post(dispute_event(id: "evt_warn_1", charge: "ch_warn_1", status: "warning_closed"))

    expect(response).to have_http_status(:ok)
  end

  it "lost 決着では再投入しない" do
    create_payment(charge: "ch_lost_1")
    expect(StripePayoutJob).not_to receive(:new)

    signed_post(dispute_event(id: "evt_lost_1", charge: "ch_lost_1", status: "lost"))

    expect(response).to have_http_status(:ok)
  end

  it "返金済みでは再投入しない" do
    create_payment(charge: "ch_ref_1", refunded_at: Time.current)
    expect(StripePayoutJob).not_to receive(:new)

    signed_post(dispute_event(id: "evt_ref_1", charge: "ch_ref_1", status: "won"))

    expect(response).to have_http_status(:ok)
  end

  it "送金済みでは再投入しない" do
    create_payment(charge: "ch_done_1", status: "transfered")
    expect(StripePayoutJob).not_to receive(:new)

    signed_post(dispute_event(id: "evt_done_1", charge: "ch_done_1", status: "won"))

    expect(response).to have_http_status(:ok)
  end

  it "同じ charge.dispute.closed の再送で二重に再投入しない" do
    create_payment(charge: "ch_dup_1")
    allow(StripePayoutJob).to receive(:new).and_call_original

    payload = dispute_event(id: "evt_dup_1", charge: "ch_dup_1", status: "won")
    signed_post(payload)
    signed_post(payload)

    expect(response).to have_http_status(:ok)
    expect(StripePayoutJob).to have_received(:new).once
  end
end
