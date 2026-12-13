# frozen_string_literal: true

require 'rails_helper'

# Issue #177: 本番で一度だけ行うドリル（rake lamprey:stripe:payout:drill）の検証。
# ドリルが実行するのは StripePayoutJob と同じ処理なので、ここでも同じ境界
# （StripeAPIWrapper）をスタブする。
RSpec.describe StripeService::PayoutDrill do
  let(:price_cents) { 12_000 }
  let(:commission_rate) { 10 }
  let(:charge_id) { "ch_drill" }
  let(:transfer_id) { "tr_drill" }

  # 本番ではドリルは専用の少額取引を対象にする。ここでは実レコードで作る。
  let(:tx) do
    FactoryBot.create(
      :transaction,
      unit_price: Money.new(price_cents, "JPY"),
      listing_quantity: 1,
      commission_from_seller: commission_rate,
      payment_gateway: :stripe
    )
  end

  let(:payment) do
    StripePayment.create!(
      community_id: tx.community_id,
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

  # 出品者の取り分（出品価格 − 手数料）
  let(:expected_payout_cents) { price_cents - tx.commission.cents }

  let(:accounts_api) { double("stripe_accounts") }
  let(:report) { double("StripeService::Report").as_null_object }

  before do
    allow(StripeService::Report).to receive(:new).and_return(report)
    allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:destination)
    allow(StripeService::API::API).to receive(:accounts).and_return(accounts_api)
    allow(accounts_api).to receive(:get)
      .and_return(Result::Success.new({ stripe_seller_id: "acct_drill" }))
  end

  def stub_transfer(amount_cents: expected_payout_cents)
    allow(StripeService::API::StripeAPIWrapper).to receive(:get_charge)
      .and_return(double(transfer: transfer_id))
    allow(StripeService::API::StripeAPIWrapper).to receive(:get_transfer)
      .and_return(double(amount: amount_cents, amount_reversed: 0, currency: "jpy"))
  end

  describe "STEP=status" do
    it "何も書き換えない" do
      summary = described_class.run!(payment, step: "status")

      expect(summary.dry_run).to be(true)
      expect(summary.event_id).to be_nil
      expect(StripeWebhookEvent.count).to eq(0)
      expect(payment.reload.dispute_status).to be_nil
      expect(Delayed::Job.count).to eq(0)
    end
  end

  describe "STEP=block" do
    it "dry-run ではイベントを流さない" do
      summary = described_class.run!(payment, step: "block", dry_run: true)

      expect(summary.event_id).to include("block")
      expect(StripeWebhookEvent.count).to eq(0)
      expect(payment.reload.dispute_status).to be_nil
    end

    it "チャージバックを記録し、送金せず差し止める" do
      stub_transfer
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:perform_payout)

      summary = described_class.run!(payment, step: "block")

      expect(summary.event_id).to be_present
      expect(StripeWebhookEvent.find_by(event_id: summary.event_id).status).to eq("processed")

      payment.reload
      expect(payment.dispute_status).to eq("needs_response")
      expect(payment.payout_blocked_at).to be_present
      expect(payment.payout_blocked_reason).to include("needs_response")
      expect(payment.status).to eq("paid")
      expect(payment.payout_failed_at).to be_nil
    end

    it "差し止め条件が成立しないときは送金ジョブを実行しない" do
      # イベントが記録されなかった場合を模す（dispute_status が変わらない）。
      allow(StripeService::WebhookHandler).to receive(:handle).and_return(:ignored)
      expect(StripePayoutJob).not_to receive(:new)

      expect { described_class.run!(payment, step: "block") }
        .to raise_error(described_class::UnsafeState, /送金ジョブは実行していません/)
    end

    it "送金済みの支払いには実行しない" do
      payment.update!(status: "transfered", stripe_transfer_id: "po_done")

      expect { described_class.run!(payment, step: "block") }
        .to raise_error(described_class::UnsafeState, /送金済み/)
    end
  end

  describe "STEP=resume" do
    before do
      payment.update!(
        dispute_status: "needs_response",
        payout_blocked_at: Time.current,
        payout_blocked_reason: "チャージバック対応中（needs_response）のため送金を中止しました"
      )
    end

    it "差し止めていなければ実行しない" do
      payment.update!(payout_blocked_at: nil, payout_blocked_reason: nil)

      expect { described_class.run!(payment, step: "resume") }
        .to raise_error(described_class::UnsafeState, /payout_blocked_at がありません/)
    end

    it "won で再開ジョブを1件積み、RUN_NOW なしでは送金しない" do
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:perform_payout)

      summary = described_class.run!(payment, step: "resume")

      expect(summary.event_id).to be_present
      expect(summary.run_at).to be_present
      expect(summary.payout_run).to be(false)

      payment.reload
      expect(payment.dispute_status).to eq("won")
      expect(payment.payout_blocked_at).to be_nil
      expect(payment.status).to eq("paid")

      jobs = Delayed::Job.where(failed_at: nil).map(&:payload_object)
      expect(jobs.count { |job| job.is_a?(StripePayoutJob) }).to eq(1)
    end

    it "RUN_NOW で1回だけ送金し、積まれたジョブを後から実行しても二重送金しない" do
      stub_transfer
      allow(StripeService::API::StripeAPIWrapper).to receive(:perform_payout)
        .and_return(double(id: "po_drill"))

      summary = described_class.run!(payment, step: "resume", run_now: true)

      expect(summary.payout_run).to be(true)
      expect(StripeService::API::StripeAPIWrapper).to have_received(:perform_payout)
        .with(hash_including(amount_cents: expected_payout_cents,
                             idempotency_key: "lamprey-payout-tx-#{tx.id}"))
        .once
      payment.reload
      expect(payment.status).to eq("transfered")
      expect(payment.stripe_transfer_id).to eq("po_drill")
      expect(payment.transfered_at).to be_present
      expect(StripePayment.payout_attention).to be_empty

      # 再開時に積まれたジョブが後から走っても送金しない（冪等）。
      expect { process_jobs }.not_to raise_error
      expect(StripeService::API::StripeAPIWrapper).to have_received(:perform_payout).once

      # 送金済みの支払いに対するドリルの再実行は拒否される。
      expect { described_class.run!(payment, step: "resume", run_now: true) }
        .to raise_error(described_class::UnsafeState, /送金済み/)
    end

    it "送金が失敗したら payout_error を残し、一覧に残る" do
      stub_transfer
      allow(StripeService::API::StripeAPIWrapper).to receive(:perform_payout)
        .and_raise(StandardError, "balance_insufficient")

      described_class.run!(payment, step: "resume", run_now: true)

      payment.reload
      expect(payment.status).to eq("paid")
      expect(payment.payout_failed_at).to be_present
      expect(payment.payout_error).to eq("balance_insufficient")
      expect(StripePayment.payout_attention.pluck(:id)).to eq([payment.id])
    end
  end
end
