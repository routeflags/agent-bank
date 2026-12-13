# frozen_string_literal: true

require 'rails_helper'

# Issue #177: 本番で一度だけ行う「送金の差し止め → 勝訴 → 再開」を、本番と同じ
# 経路で通しで検証する。
#
# 通す経路（差し替えるのは Stripe との境界だけ）:
#   署名付き webhook POST → StripeService::WebhookHandler#handle_dispute
#   → Delayed::Job → StripePayoutJob#perform
#   → StripeService::API::Payments#payout → StripeService::API::StripeAPIWrapper
#
# Stripe API へは実通信しない。既存の spec/services/stripe_service/ と同じく
# StripeAPIWrapper のクラスメソッドをスタブする。
#
# destination charges（config/config.defaults.yml の stripe_charges_mode）が
# 本番の既定なので、この spec も :destination で通す。
RSpec.describe "送金の差し止めと再開（本番と同じコードパス）", type: :request do
  let(:secret) { "whsec_test_secret" }
  let(:price_cents) { 12_000 }        # 出品価格 ¥12,000
  let(:commission_rate) { 10 }        # 販売手数料 10% → ¥1,200
  let(:charge_id) { "ch_177" }
  let(:transfer_id) { "tr_177" }

  # 本番と同じく Transaction / StripePayment を実レコードで作る。
  # 手数料は Transaction#commission（出品価格 × 販売手数料率）で決まる。
  let(:tx) do
    FactoryBot.create(
      :transaction,
      unit_price: Money.new(price_cents, "JPY"),
      listing_quantity: 1,
      commission_from_seller: commission_rate,
      payment_gateway: :stripe
    )
  end
  let(:community_id) { tx.community_id }
  let(:seller_account_id) { "acct_177" }

  # 送金予定日（available_on + 24h）を過ぎた状態にする。
  # これで charge.dispute.closed が積むジョブの run_at が過去になり、
  # ワーカーが即座に実行する（本番では送金予定日まで待つ部分）。
  let!(:payment) do
    StripePayment.create!(
      community_id: community_id,
      transaction_id: tx.id,
      payer_id: tx.starter_id,
      receiver_id: tx.listing_author_id,
      status: "paid",
      currency: "JPY",
      sum_cents: price_cents,
      commission_cents: tx.commission.cents,
      buyer_commission_cents: 0,
      fee_cents: 0,
      real_fee_cents: 0,
      subtotal_cents: price_cents,
      available_on: 2.days.ago,
      stripe_charge_id: charge_id
    )
  end

  let(:accounts_api) { double("stripe_accounts") }
  let(:report) { double("StripeService::Report").as_null_object }

  # 出品者が受け取る額（出品価格 − 手数料）。
  let(:expected_payout_cents) { price_cents - tx.commission.cents }

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("STRIPE_WEBHOOK_SECRET").and_return(secret)

    allow(StripeService::Report).to receive(:new).and_return(report)
    allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:destination)
    allow(StripeService::API::API).to receive(:accounts).and_return(accounts_api)
    allow(accounts_api).to receive(:get)
      .and_return(Result::Success.new({ stripe_seller_id: seller_account_id }))
  end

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

  def dispute_event(type:, status:, event_id: "evt_177")
    {
      id: event_id,
      object: "event",
      api_version: "2019-12-03",
      created: Time.current.to_i,
      type: type,
      data: {
        object: {
          id: "dp_177",
          object: "dispute",
          charge: charge_id,
          amount: price_cents,
          reason: "fraudulent",
          status: status,
          created: Time.current.to_i
        }
      }
    }
  end

  # 本番の destination charges では、送金額はチャージ時の Transfer 残額
  # （amount − amount_reversed）で決まる。返金がなければ amount がそのまま
  # 出品者の取り分（出品価格 − 手数料）になる。
  def stub_stripe_transfer(amount_cents:, reversed_cents: 0)
    allow(StripeService::API::StripeAPIWrapper).to receive(:get_charge)
      .and_return(double(transfer: transfer_id))
    allow(StripeService::API::StripeAPIWrapper).to receive(:get_transfer)
      .and_return(double(amount: amount_cents, amount_reversed: reversed_cents, currency: "jpy"))
  end

  # 未実行の StripePayoutJob（再開ジョブが積まれたかを見る）
  def pending_payout_jobs
    Delayed::Job.where(failed_at: nil).order(:id).map(&:payload_object)
      .select { |job| job.is_a?(StripePayoutJob) }
  end

  # 送金予定日を迎えた StripePayoutJob（TransactionConfirmedJob が積むものと
  # 同じ）を、ワーカーと同じ経路で実行する。
  def run_scheduled_payout_job
    Delayed::Job.enqueue(StripePayoutJob.new(tx.id, community_id), priority: 9)
    process_jobs
  end

  it "前提: 手数料は出品価格 × 販売手数料率で決まる" do
    expect(tx.commission.cents).to eq(1_200)
    expect(expected_payout_cents).to eq(10_800)
  end

  it "チャージバック中は送金されず、差し止めが記録されて運用一覧に出る" do
    expect(StripeService::API::StripeAPIWrapper).not_to receive(:perform_payout)
    stub_stripe_transfer(amount_cents: expected_payout_cents)

    signed_post(dispute_event(type: "charge.dispute.created", status: "needs_response"))
    expect(response).to have_http_status(:ok)
    expect(payment.reload.dispute_status).to eq("needs_response")

    # 差し止めは異常ではないので、ジョブは失敗にせず正常終了する（max_attempts=1）。
    expect { run_scheduled_payout_job }.not_to raise_error

    payment.reload
    expect(payment.status).to eq("paid")
    expect(payment.stripe_transfer_id).to be_nil
    expect(payment.payout_blocked_at).to be_present
    expect(payment.payout_blocked_reason).to include("needs_response")
    expect(payment.payout_failed_at).to be_nil

    # lamprey:stripe:payout:status が表示する対象
    expect(StripePayment.payout_attention.pluck(:id)).to eq([payment.id])
  end

  it "勝訴（won）で1回だけ再開し、送金額は出品価格から手数料を引いた額になる" do
    payment.update!(
      dispute_status: "needs_response",
      payout_blocked_at: Time.current,
      payout_blocked_reason: "チャージバック対応中（needs_response）のため送金を中止しました"
    )
    stub_stripe_transfer(amount_cents: expected_payout_cents)
    expect(StripeService::API::StripeAPIWrapper).to receive(:perform_payout)
      .with(hash_including(
        account_id: seller_account_id,
        amount_cents: expected_payout_cents,
        currency: "jpy",
        idempotency_key: "lamprey-payout-tx-#{tx.id}"
      ))
      .once
      .and_return(double(id: "po_177"))

    signed_post(dispute_event(type: "charge.dispute.closed", status: "won"))
    expect(response).to have_http_status(:ok)
    expect(pending_payout_jobs.size).to eq(1)

    process_jobs

    payment.reload
    expect(payment.status).to eq("transfered")
    expect(payment.stripe_transfer_id).to eq("po_177")
    expect(payment.transfered_at).to be_present
    expect(payment.dispute_status).to eq("won")
    expect(payment.payout_blocked_at).to be_nil
    expect(payment.payout_blocked_reason).to be_nil
    expect(payment.payout_failed_at).to be_nil
    expect(StripePayment.payout_attention).to be_empty
  end

  it "勝訴イベントの再送・ジョブの再実行でも二重送金しない" do
    payment.update!(dispute_status: "needs_response", payout_blocked_at: Time.current)
    stub_stripe_transfer(amount_cents: expected_payout_cents)
    allow(StripeService::API::StripeAPIWrapper).to receive(:perform_payout)
      .and_return(double(id: "po_177"))

    signed_post(dispute_event(type: "charge.dispute.closed", status: "won"))
    process_jobs
    expect(StripeService::API::StripeAPIWrapper).to have_received(:perform_payout).once

    # 1. 同じイベントの再送（Stripe のリトライ）
    signed_post(dispute_event(type: "charge.dispute.closed", status: "won"))
    expect(response).to have_http_status(:ok)
    expect(pending_payout_jobs).to be_empty

    # 2. 別 ID の closed(won) が遅れて届く
    signed_post(dispute_event(type: "charge.dispute.closed", status: "won", event_id: "evt_177_late"))
    expect(response).to have_http_status(:ok)
    expect(pending_payout_jobs).to be_empty

    # 3. 運用タスク lamprey:stripe:payout:retry と同じ手動再投入
    expect { run_scheduled_payout_job }.not_to raise_error

    expect(StripeService::API::StripeAPIWrapper).to have_received(:perform_payout).once
    expect(payment.reload.status).to eq("transfered")
  end

  it "敗訴（lost）では再開せず、差し止めたまま残る" do
    payment.update!(dispute_status: "needs_response", payout_blocked_at: Time.current)
    expect(StripeService::API::StripeAPIWrapper).not_to receive(:perform_payout)

    signed_post(dispute_event(type: "charge.dispute.closed", status: "lost"))
    expect(response).to have_http_status(:ok)
    expect(pending_payout_jobs).to be_empty

    payment.reload
    expect(payment.dispute_status).to eq("lost")
    expect(payment.payout_blocked_at).to be_present
  end

  it "Stripe エラーで失敗した送金は一覧に残り、原因解消後の再実行で1回だけ送金される" do
    payment.update!(dispute_status: "needs_response", payout_blocked_at: Time.current)
    stub_stripe_transfer(amount_cents: expected_payout_cents)
    allow(StripeService::API::StripeAPIWrapper).to receive(:perform_payout)
      .and_raise(StandardError, "balance_insufficient")

    signed_post(dispute_event(type: "charge.dispute.closed", status: "won"))
    process_jobs

    payment.reload
    expect(payment.status).to eq("paid")
    expect(payment.payout_failed_at).to be_present
    expect(payment.payout_error).to eq("balance_insufficient")
    expect(StripePayment.payout_attention.pluck(:id)).to eq([payment.id])

    # 残高が戻ったあとの再実行（lamprey:stripe:payout:retry と同じ経路）
    allow(StripeService::API::StripeAPIWrapper).to receive(:perform_payout)
      .and_return(double(id: "po_177_retry"))

    expect { run_scheduled_payout_job }.not_to raise_error

    payment.reload
    expect(payment.status).to eq("transfered")
    expect(payment.stripe_transfer_id).to eq("po_177_retry")
    expect(payment.payout_failed_at).to be_nil
    expect(payment.payout_error).to be_nil
    expect(StripePayment.payout_attention).to be_empty
  end
end
