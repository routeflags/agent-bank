# frozen_string_literal: true

require "rails_helper"

# Issue #177: 本番で一度だけ使うドリルの Rake タスクの入口を検証する。
# 処理本体は StripeService::PayoutDrill（spec/services/stripe_service/payout_drill_spec.rb）。
# ここでは「既定が dry-run であること」「STEP 未指定で止まること」を担保する。
RSpec.describe "lamprey:stripe:payout:drill", type: :task do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("lamprey:stripe:payout:drill")
  end

  let(:price_cents) { 1_000 }
  let(:tx) do
    FactoryBot.create(
      :transaction,
      unit_price: Money.new(price_cents, "JPY"),
      listing_quantity: 1,
      commission_from_seller: 10,
      payment_gateway: :stripe
    )
  end
  let!(:payment) do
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
      stripe_charge_id: "ch_drill_task"
    )
  end

  let(:accounts_api) { double("stripe_accounts") }
  let(:report) { double("StripeService::Report").as_null_object }

  before do
    allow(StripeService::Report).to receive(:new).and_return(report)
    allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:destination)
    allow(StripeService::API::API).to receive(:accounts).and_return(accounts_api)
    allow(accounts_api).to receive(:get)
      .and_return(Result::Success.new({ stripe_seller_id: "acct_drill_task" }))
  end

  after do
    %w[STEP CONFIRM RUN_NOW].each { |key| ENV.delete(key) }
  end

  def run_task(transaction_id: tx.id, community_id: tx.community_id, **env)
    env.each { |key, value| ENV[key.to_s] = value }
    task = Rake::Task["lamprey:stripe:payout:drill"]
    task.reenable
    task.invoke(transaction_id.to_s, community_id.to_s)
  end

  it "STEP 未指定なら使い方を出して止まる" do
    payment

    expect { run_task }.to raise_error(SystemExit)
    expect(StripeWebhookEvent.count).to eq(0)
  end

  it "存在しない取引では何もしない" do
    payment

    expect { run_task(transaction_id: tx.id + 1) }.to raise_error(SystemExit)
    expect(payment.reload.dispute_status).to be_nil
  end

  it "STEP=status は読み取りのみ" do
    expect { run_task(STEP: "status") }.to output(/送金予定/).to_stdout

    expect(payment.reload.dispute_status).to be_nil
    expect(StripeWebhookEvent.count).to eq(0)
    expect(Delayed::Job.count).to eq(0)
  end

  it "CONFIRM なしの STEP=block は dry-run で何も書き換えない" do
    expect { run_task(STEP: "block") }.to output(/DRY RUN/).to_stdout

    expect(payment.reload.dispute_status).to be_nil
    expect(StripeWebhookEvent.count).to eq(0)
  end

  it "CONFIRM=1 の STEP=block で差し止めを記録し、送金は起こさない" do
    allow(StripeService::API::StripeAPIWrapper).to receive(:get_charge)
      .and_return(double(transfer: "tr_drill_task"))
    allow(StripeService::API::StripeAPIWrapper).to receive(:get_transfer)
      .and_return(double(amount: 900, amount_reversed: 0, currency: "jpy"))
    expect(StripeService::API::StripeAPIWrapper).not_to receive(:perform_payout)

    expect { run_task(STEP: "block", CONFIRM: "1") }.to output(/差し止め/).to_stdout

    payment.reload
    expect(payment.dispute_status).to eq("needs_response")
    expect(payment.payout_blocked_at).to be_present
    expect(payment.status).to eq("paid")
  end
end
