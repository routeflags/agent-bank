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
end
