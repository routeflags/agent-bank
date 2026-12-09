# frozen_string_literal: true

require 'rails_helper'

RSpec.describe "StripeWebhooks", type: :request do
  let(:secret) { "whsec_test_secret" }

  # Stripe と同じ形式の署名ヘッダを作る（t=<timestamp>,v1=<hmac>）
  def signed_post(payload, signing_secret: secret, timestamp: Time.current.to_i)
    raw = payload.to_json
    v1 = OpenSSL::HMAC.hexdigest("SHA256", signing_secret, "#{timestamp}.#{raw}")

    post "/webhooks/stripe",
         params: raw,
         headers: {
           "CONTENT_TYPE" => "application/json",
           "HTTP_STRIPE_SIGNATURE" => "t=#{timestamp},v1=#{v1}"
         }
  end

  def event_payload(id:, type:, object:)
    {
      id: id,
      object: "event",
      api_version: "2019-12-03",
      created: Time.current.to_i,
      type: type,
      data: { object: object }
    }
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("STRIPE_WEBHOOK_SECRET").and_return(secret)
  end

  describe "署名検証" do
    it "正しい署名なら 200 を返し、受信を記録する" do
      payload = event_payload(
        id: "evt_ok_1",
        type: "account.updated",
        object: { id: "acct_unknown", object: "account", charges_enabled: true }
      )

      expect { signed_post(payload) }.to change { StripeWebhookEvent.count }.by(1)
      expect(response).to have_http_status(:ok)
      expect(StripeWebhookEvent.find_by(event_id: "evt_ok_1").status).to eq("processed")
    end

    it "署名が不正なら 400 を返し、記録しない" do
      payload = event_payload(id: "evt_bad_sig", type: "account.updated", object: { id: "acct_1" })

      expect { signed_post(payload, signing_secret: "wrong") }
        .not_to(change { StripeWebhookEvent.count })
      expect(response).to have_http_status(:bad_request)
    end

    it "シークレット未設定なら 500 を返す（Stripe に再送させる）" do
      allow(ENV).to receive(:[]).with("STRIPE_WEBHOOK_SECRET").and_return(nil)
      allow(APP_CONFIG).to receive(:stripe_webhook_secret).and_return(nil)

      payload = event_payload(id: "evt_no_secret", type: "account.updated", object: { id: "acct_1" })
      signed_post(payload)

      expect(response).to have_http_status(:internal_server_error)
    end
  end

  describe "冪等性" do
    it "同じイベントの再送では処理を繰り返さず 200 を返す" do
      payload = event_payload(
        id: "evt_duplicate",
        type: "account.updated",
        object: { id: "acct_1", object: "account" }
      )

      allow(StripeService::WebhookHandler).to receive(:handle).and_call_original
      signed_post(payload)
      signed_post(payload)

      expect(response).to have_http_status(:ok)
      expect(StripeWebhookEvent.where(event_id: "evt_duplicate").count).to eq(1)
    end
  end

  describe "複数の署名シークレット" do
    it "カンマ区切りのいずれかで検証できれば受理する（送信先ごとにシークレットが異なるため）" do
      allow(ENV).to receive(:[]).with("STRIPE_WEBHOOK_SECRET")
        .and_return("whsec_from_another_destination,#{secret}")
      payload = event_payload(id: "evt_multi_1", type: "account.updated", object: { id: "acct_1" })

      signed_post(payload)

      expect(response).to have_http_status(:ok)
    end
  end

  describe "account.updated" do
    it "出品者アカウントの状態を保存する" do
      account = StripeAccount.create!(person_id: "seller_id", community_id: 1, stripe_seller_id: "acct_seller_1")
      payload = event_payload(
        id: "evt_account_1",
        type: "account.updated",
        object: {
          id: "acct_seller_1",
          object: "account",
          charges_enabled: true,
          payouts_enabled: false,
          details_submitted: true,
          requirements: {
            currently_due: ["external_account"],
            disabled_reason: "requirements.past_due"
          }
        }
      )

      signed_post(payload)

      expect(response).to have_http_status(:ok)
      account.reload
      expect(account.charges_enabled).to be(true)
      expect(account.payouts_enabled).to be(false)
      expect(account.details_submitted).to be(true)
      expect(JSON.parse(account.requirements_currently_due)).to eq(["external_account"])
      expect(account.requirements_disabled_reason).to eq("requirements.past_due")
      expect(account.connect_updated_at).to be_present
    end
  end

  describe "charge.dispute.created" do
    it "支払いにチャージバックの状態を記録する" do
      payment = create_stripe_payment(stripe_charge_id: "ch_disputed_1")
      payload = event_payload(
        id: "evt_dispute_1",
        type: "charge.dispute.created",
        object: {
          id: "dp_1",
          object: "dispute",
          charge: "ch_disputed_1",
          amount: 1200,
          reason: "fraudulent",
          status: "needs_response",
          created: Time.current.to_i
        }
      )

      signed_post(payload)

      expect(response).to have_http_status(:ok)
      payment.reload
      expect(payment.dispute_status).to eq("needs_response")
      expect(payment.dispute_amount_cents).to eq(1200)
      expect(payment.dispute_reason).to eq("fraudulent")
      expect(payment.disputed_at).to be_present
    end
  end

  describe "charge.refunded" do
    it "返金日時を記録する" do
      payment = create_stripe_payment(stripe_charge_id: "ch_refunded_1")
      payload = event_payload(
        id: "evt_refund_1",
        type: "charge.refunded",
        object: {
          id: "ch_refunded_1",
          object: "charge",
          amount_refunded: 1200,
          refunded: true
        }
      )

      signed_post(payload)

      expect(response).to have_http_status(:ok)
      expect(payment.reload.refunded_at).to be_present
    end
  end

  def create_stripe_payment(stripe_charge_id:)
    StripePayment.create!(
      community_id: 1,
      transaction_id: 1,
      payer_id: "buyer_id",
      receiver_id: "seller_id",
      status: "paid",
      currency: "JPY",
      sum_cents: 1200,
      commission_cents: 100,
      fee_cents: 0,
      real_fee_cents: 0,
      subtotal_cents: 1100,
      buyer_commission_cents: 0,
      stripe_charge_id: stripe_charge_id
    )
  end
end
