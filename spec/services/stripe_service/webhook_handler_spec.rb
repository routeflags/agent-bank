# frozen_string_literal: true

require 'rails_helper'

RSpec.describe StripeService::WebhookHandler do
  def event(id:, type:, object:)
    Stripe::Event.construct_from(
      id: id,
      object: "event",
      type: type,
      created: Time.current.to_i,
      data: { object: object }
    )
  end

  it "対象外のイベントは ignored として記録する" do
    e = event(id: "evt_unsupported", type: "customer.created", object: { id: "cus_1" })

    expect(described_class.handle(e)).to eq(:ignored)
    expect(StripeWebhookEvent.find_by(event_id: "evt_unsupported").status).to eq("ignored")
  end

  it "処理済みのイベントは duplicate を返し、再処理しない" do
    StripeWebhookEvent.create!(event_id: "evt_done", event_type: "account.updated", status: "processed")
    e = event(id: "evt_done", type: "account.updated", object: { id: "acct_1" })

    expect(described_class.handle(e)).to eq(:duplicate)
    expect(StripeWebhookEvent.find_by(event_id: "evt_done").attempts).to eq(0)
  end

  it "処理に失敗したら failed を記録して例外を再送出する" do
    e = event(id: "evt_fail", type: "account.updated", object: { id: "acct_1" })
    allow(StripeAccount).to receive(:find_by).and_raise(ActiveRecord::StatementInvalid, "db down")

    expect { described_class.handle(e) }.to raise_error(ActiveRecord::StatementInvalid)

    record = StripeWebhookEvent.find_by(event_id: "evt_fail")
    expect(record.status).to eq("failed")
    expect(record.attempts).to eq(1)
    expect(record.error_message).to be_present
  end

  it "failed のイベントは再送で再処理する" do
    record = StripeWebhookEvent.create!(event_id: "evt_retry", event_type: "account.updated", status: "failed")
    e = event(id: "evt_retry", type: "account.updated", object: { id: "acct_1" })

    expect(described_class.handle(e)).to eq(:processed)
    expect(record.reload.status).to eq("processed")
    expect(record.attempts).to eq(1)
  end

  # Issue #175: 勝訴したチャージバックの後、実際に差し止めていた送金だけを
  # 1回だけ再開する。
  describe "charge.dispute.closed による送金の再開" do
    def create_payment(overrides = {})
      FactoryBot.create(
        :stripe_payment,
        {
          community_id: 1,
          transaction_id: 42,
          status: "paid",
          currency: "JPY",
          stripe_charge_id: "ch_175",
          dispute_status: "under_review",
          disputed_at: 1.day.ago,
          payout_blocked_at: Time.current,
          payout_blocked_reason: "チャージバック対応中（under_review）のため送金を中止しました"
        }.merge(overrides)
      )
    end

    def dispute_event(type:, status:, event_id: "evt_175_closed", charge: "ch_175")
      event(
        id: event_id,
        type: type,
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

    def enqueued_payouts
      Delayed::Job.order(:id).map(&:payload_object).select { |job| job.is_a?(StripePayoutJob) }
    end

    it "won なら差し止めを解除してジョブを1件積む" do
      payment = create_payment

      expect { described_class.handle(dispute_event(type: "charge.dispute.closed", status: "won")) }
        .to change { Delayed::Job.count }.by(1)

      payment.reload
      expect(payment.dispute_status).to eq("won")
      expect(payment.payout_blocked_at).to be_nil
      expect(payment.payout_blocked_reason).to be_nil

      job = enqueued_payouts.first
      expect(job.transaction_id).to eq(42)
      expect(job.community_id).to eq(1)
    end

    it "warning_closed でも差し止めを解除してジョブを積む" do
      payment = create_payment

      expect { described_class.handle(dispute_event(type: "charge.dispute.closed", status: "warning_closed")) }
        .to change { Delayed::Job.count }.by(1)

      expect(payment.reload.dispute_status).to eq("warning_closed")
      expect(payment.payout_blocked_at).to be_nil
    end

    it "送金可能日が未来なら初回と同じスケジュールで run_at を合わせる" do
      allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:destination)
      available_on = 1.day.from_now
      create_payment(available_on: available_on)

      described_class.handle(dispute_event(type: "charge.dispute.closed", status: "won"))

      job = Delayed::Job.where(failed_at: nil).order(:id).last
      expect(job.run_at).to be_within(1.minute).of(available_on + 24.hours)
    end

    it "separate モードでは即時に再開する" do
      allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:separate)
      create_payment(available_on: 1.day.from_now)

      described_class.handle(dispute_event(type: "charge.dispute.closed", status: "won"))

      job = Delayed::Job.where(failed_at: nil).order(:id).last
      expect(job.run_at).to be_within(1.minute).of(Time.current)
    end

    it "lost では再開しない" do
      payment = create_payment

      expect { described_class.handle(dispute_event(type: "charge.dispute.closed", status: "lost")) }
        .not_to(change { Delayed::Job.count })

      payment.reload
      expect(payment.dispute_status).to eq("lost")
      expect(payment.payout_blocked_at).to be_present
    end

    it "実際に差し止めていなければ再開しない（予定より早い送金を防ぐ）" do
      create_payment(payout_blocked_at: nil, payout_blocked_reason: nil)

      expect { described_class.handle(dispute_event(type: "charge.dispute.closed", status: "won")) }
        .not_to(change { Delayed::Job.count })
    end

    it "送金済みなら再開しない" do
      create_payment(status: "transfered", stripe_transfer_id: "tr_done")

      expect { described_class.handle(dispute_event(type: "charge.dispute.closed", status: "won")) }
        .not_to(change { Delayed::Job.count })
    end

    it "全額返金済みなら再開しない" do
      create_payment(refunded_at: Time.current)

      expect { described_class.handle(dispute_event(type: "charge.dispute.closed", status: "won")) }
        .not_to(change { Delayed::Job.count })
    end

    it "部分返金なら残額の送金を再開する（Issue #172）" do
      create_payment(refunded_at: Time.current, refunded_amount_cents: 500, sum_cents: 1200)

      expect { described_class.handle(dispute_event(type: "charge.dispute.closed", status: "won")) }
        .to change { Delayed::Job.count }.by(1)
    end

    it "キャンセル済みなら再開しない" do
      create_payment(status: "canceled")

      expect { described_class.handle(dispute_event(type: "charge.dispute.closed", status: "won")) }
        .not_to(change { Delayed::Job.count })
    end

    it "同じイベントの再送では二重に積まない" do
      create_payment
      e = dispute_event(type: "charge.dispute.closed", status: "won")

      described_class.handle(e)
      expect { described_class.handle(e) }.not_to(change { Delayed::Job.count })
    end

    it "別の closed イベントが重なっても二重に積まない" do
      create_payment

      described_class.handle(dispute_event(type: "charge.dispute.closed", status: "won", event_id: "evt_175_a"))
      expect do
        described_class.handle(dispute_event(type: "charge.dispute.closed", status: "won", event_id: "evt_175_b"))
      end.not_to(change { Delayed::Job.count })
    end

    it "dispute.created では再開しない" do
      create_payment

      expect { described_class.handle(dispute_event(type: "charge.dispute.created", status: "won")) }
        .not_to(change { Delayed::Job.count })
    end
  end
end
