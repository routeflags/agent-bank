# frozen_string_literal: true

require 'rails_helper'

# 月額プランのダニング（Issue #179）。
RSpec.describe MonthlyPlanDunningJob do
  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }
  let(:plan) { FactoryBot.create(:monthly_plan, community: community) }
  let(:now) { Time.zone.parse("2026-02-10 12:00:00") }

  def subscription(status: "past_due", past_due_since: nil)
    FactoryBot.create(:monthly_plan_subscription,
                      person: person, monthly_plan: plan, status: status,
                      past_due_since: past_due_since)
  end

  before do
    enable_stripe_for(community)
    allow(Stripe::Subscription).to receive(:cancel)
    ActionMailer::Base.deliveries.clear
  end

  it "3 日経過した past_due を停止し、メールを送る" do
    sub = subscription(past_due_since: 4.days.before(now))

    result = described_class.new(community.id, now: now).perform

    expect(result).to eq({ suspended: 1, failed: 0 })
    expect(Stripe::Subscription).to have_received(:cancel)
      .with(sub.stripe_subscription_id, {}, anything)

    sub.reload
    expect(sub.status).to eq("canceled")
    expect(sub.cancel_reason).to eq("dunning")
    expect(ActionMailer::Base.deliveries.size).to eq(1)
  end

  it "2 日しか経っていなければ何もしない" do
    sub = subscription(past_due_since: 2.days.before(now))

    result = described_class.new(community.id, now: now).perform

    expect(result).to eq({ suspended: 0, failed: 0 })
    expect(sub.reload.status).to eq("past_due")
    expect(ActionMailer::Base.deliveries).to be_empty
  end

  it "active の契約は対象外" do
    sub = subscription(status: "active", past_due_since: 10.days.before(now))

    described_class.new(community.id, now: now).perform

    expect(sub.reload.status).to eq("active")
  end

  it "Stripe の解約に失敗したら状態を変えない（次回再試行）" do
    sub = subscription(past_due_since: 5.days.before(now))
    allow(Stripe::Subscription).to receive(:cancel)
      .and_raise(Stripe::APIConnectionError.new("boom"))

    result = described_class.new(community.id, now: now).perform

    expect(result).to eq({ suspended: 0, failed: 1 })
    expect(sub.reload.status).to eq("past_due")
    expect(ActionMailer::Base.deliveries).to be_empty
  end

  it "別コミュニティの契約は対象外" do
    other_community = FactoryBot.create(:community)
    other_plan = FactoryBot.create(:monthly_plan, community: other_community)
    other_person = FactoryBot.create(:person,
                                     community_id: other_community.id)
    other_sub = FactoryBot.create(:monthly_plan_subscription,
                                  person: other_person, monthly_plan: other_plan,
                                  status: "past_due",
                                  past_due_since: 5.days.before(now))

    result = described_class.new(community.id, now: now).perform

    expect(result).to eq({ suspended: 0, failed: 0 })
    expect(other_sub.reload.status).to eq("past_due")
  end
end
