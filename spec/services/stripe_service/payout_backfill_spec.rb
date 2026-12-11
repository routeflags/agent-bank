# frozen_string_literal: true

require 'rails_helper'

# Issue #175 デプロイ前に差し止められた送金のバックフィル。
RSpec.describe StripeService::PayoutBackfill do
  def create_payment(overrides = {})
    FactoryBot.create(
      :stripe_payment,
      {
        community_id: 1,
        transaction_id: 42,
        status: "paid",
        currency: "JPY",
        stripe_charge_id: "ch_backfill_175"
      }.merge(overrides)
    )
  end

  def create_failed_payout_job(transaction_id: 42, community_id: 1, failed_at: 1.hour.ago)
    job = Delayed::Job.enqueue(StripePayoutJob.new(transaction_id, community_id), priority: 9)
    job.update_columns(failed_at: failed_at)
    job
  end

  it "dispute 中の失敗ジョブから差し止めを復元する" do
    payment = create_payment(dispute_status: "under_review")
    create_failed_payout_job

    result = described_class.run!

    expect(result.blocked).to eq(1)
    expect(result.resumed).to eq(0)
    payment.reload
    expect(payment.payout_blocked_at).to be_present
    expect(payment.payout_blocked_reason).to include("バックフィル")
  end

  it "決着済み（won）なら差し止めを復元して再開ジョブを積む" do
    payment = create_payment(dispute_status: "won")
    create_failed_payout_job

    result = described_class.run!

    expect(result.resumed).to eq(1)
    expect(payment.reload.payout_blocked_at).to be_nil
    pending = Delayed::Job.where(failed_at: nil).map(&:payload_object)
    expect(pending).to include(instance_of(StripePayoutJob))
    expect(pending.map(&:transaction_id)).to eq([42])
  end

  it "lost では再開ジョブを積まない" do
    payment = create_payment(dispute_status: "lost")
    create_failed_payout_job

    result = described_class.run!

    expect(result.resumed).to eq(0)
    expect(Delayed::Job.where(failed_at: nil)).to be_empty
    expect(payment.reload.payout_blocked_at).to be_present
  end

  it "送金済みの支払いは対象外" do
    payment = create_payment(status: "transfered", stripe_transfer_id: "tr_done")
    create_failed_payout_job

    result = described_class.run!

    expect(result.scanned).to eq(1)
    expect(result.blocked).to eq(0)
    expect(payment.reload.payout_blocked_at).to be_nil
  end

  it "dispute のない失敗は送金失敗として記録する" do
    payment = create_payment
    create_failed_payout_job

    result = described_class.run!

    expect(result.failed).to eq(1)
    payment.reload
    expect(payment.payout_failed_at).to be_present
    expect(payment.payout_error).to include("バックフィル")
  end

  it "再実行しても二重に積まない" do
    create_payment(dispute_status: "won")
    create_failed_payout_job

    described_class.run!
    described_class.run!

    expect(Delayed::Job.where(failed_at: nil).count).to eq(1)
  end

  it "dry_run では書き換えも enqueue もしない" do
    payment = create_payment(dispute_status: "won")
    create_failed_payout_job

    summary = described_class.run!(dry_run: true)

    expect(summary.targets.size).to eq(1)
    expect(summary.targets.first).to include("transaction_id=42")
    expect(summary.resumed).to eq(1)
    expect(Delayed::Job.where(failed_at: nil)).to be_empty
    expect(payment.reload.payout_blocked_at).to be_nil
  end

  it "同じ取引の失敗ジョブが複数あっても再開ジョブは1件だけ" do
    create_payment(dispute_status: "won")
    create_failed_payout_job
    create_failed_payout_job

    described_class.run!

    expect(Delayed::Job.where(failed_at: nil).count).to eq(1)
  end
end
