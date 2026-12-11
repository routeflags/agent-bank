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
    it "返金日時と累計返金額を記録する" do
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
      payment.reload
      expect(payment.refunded_at).to be_present
      expect(payment.refunded_amount_cents).to eq(1200)
    end

    it "部分返金の累計を記録する（Issue #172）" do
      payment = create_stripe_payment(stripe_charge_id: "ch_refunded_2")
      payload = event_payload(
        id: "evt_refund_2",
        type: "charge.refunded",
        object: {
          id: "ch_refunded_2",
          object: "charge",
          amount_refunded: 500,
          refunded: false
        }
      )

      signed_post(payload)

      expect(response).to have_http_status(:ok)
      payment.reload
      expect(payment.refunded_amount_cents).to eq(500)
      expect(payment.refunded_cents).to eq(500)
      expect(payment.fully_refunded?).to be(false)
    end

    it "同じイベントの再送では累計返金額を増やさない" do
      payment = create_stripe_payment(stripe_charge_id: "ch_refunded_3")
      payload = event_payload(
        id: "evt_refund_3",
        type: "charge.refunded",
        object: {
          id: "ch_refunded_3",
          object: "charge",
          amount_refunded: 500,
          refunded: false
        }
      )

      signed_post(payload)
      signed_post(payload)

      expect(payment.reload.refunded_amount_cents).to eq(500)
    end
  end

  # Issue #175: 差し止め → 勝訴 → ジョブ実行までを署名付き webhook で通しで確認する。
  describe "charge.dispute.closed 後の送金再開" do
    let(:transaction) { double(id: 42, community_id: 1, listing_author_id: "seller_175") }
    let(:accounts_api) { double("stripe_accounts") }
    let(:report) { double("StripeService::Report").as_null_object }

    before do
      allow(Transaction).to receive(:find).with(42).and_return(transaction)
      allow(StripeService::API::API).to receive(:accounts).and_return(accounts_api)
      allow(accounts_api).to receive(:get)
        .and_return(Result::Success.new({ stripe_seller_id: "acct_seller_175" }))
      allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:separate)
      allow(StripeService::Report).to receive(:new).and_return(report)
    end

    def dispute_closed_payload(status:, event_id: "evt_175_won", charge: "ch_175_e2e")
      event_payload(
        id: event_id,
        type: "charge.dispute.closed",
        object: {
          id: "dp_175",
          object: "dispute",
          charge: charge,
          amount: 1200,
          reason: "fraudulent",
          status: status,
          created: Time.current.to_i
        }
      )
    end

    it "won で送金が1回だけ再開され、再送やジョブ再実行でも二重送金しない" do
      payment = create_stripe_payment(stripe_charge_id: "ch_175_e2e", transaction_id: 42)
      payment.update!(
        dispute_status: "under_review",
        disputed_at: 1.day.ago,
        payout_blocked_at: Time.current,
        payout_blocked_reason: "チャージバック対応中（under_review）のため送金を中止しました"
      )
      allow(StripeService::API::StripeAPIWrapper).to receive(:perform_transfer)
        .and_return(double(id: "tr_175_e2e"))

      signed_post(dispute_closed_payload(status: "won"))
      expect(response).to have_http_status(:ok)
      expect(Delayed::Job.count).to eq(1)

      process_jobs
      expect(StripeService::API::StripeAPIWrapper).to have_received(:perform_transfer).once
      expect(payment.reload.status).to eq("transfered")

      # 同じイベントの再送
      signed_post(dispute_closed_payload(status: "won"))
      expect(response).to have_http_status(:ok)
      expect(Delayed::Job.count).to eq(0)

      # 別 ID の closed won が遅れて届いても再投入しない
      signed_post(dispute_closed_payload(status: "won", event_id: "evt_175_won_late"))
      expect(response).to have_http_status(:ok)
      expect(Delayed::Job.count).to eq(0)

      # ジョブを手で再実行しても二重送金しない
      Delayed::Job.enqueue(StripePayoutJob.new(42, 1), priority: 9)
      process_jobs
      expect(StripeService::API::StripeAPIWrapper).to have_received(:perform_transfer).once
    end

    it "lost では送金を再開しない" do
      payment = create_stripe_payment(stripe_charge_id: "ch_175_lost", transaction_id: 42)
      payment.update!(dispute_status: "under_review", payout_blocked_at: Time.current)

      signed_post(dispute_closed_payload(status: "lost", event_id: "evt_175_lost", charge: "ch_175_lost"))

      expect(response).to have_http_status(:ok)
      expect(Delayed::Job.count).to eq(0)
      expect(payment.reload.dispute_status).to eq("lost")
      expect(payment.payout_blocked_at).to be_present
    end
  end

  def create_stripe_payment(stripe_charge_id:, transaction_id: 1)
    StripePayment.create!(
      community_id: 1,
      transaction_id: transaction_id,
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
