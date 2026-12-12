# frozen_string_literal: true

require 'rails_helper'

# 月額プランの契約行（Issue #179）。
RSpec.describe UserPlanSubscription do
  describe "状態の同期" do
    def plan_subscription(status: "active")
      FactoryBot.create(:monthly_plan_subscription, status: status)
    end

    it "past_due → active に戻せる（入金時）" do
      sub = plan_subscription(status: "past_due")
      expect(sub.sync_status!("active", reason: "invoice_paid")).to be(true)
      expect(sub.reload.status).to eq("active")
    end

    it "canceled は巻き戻さない" do
      sub = plan_subscription(status: "past_due")
      sub.sync_status!("canceled", reason: "dunning")

      expect(sub.sync_status!("active", reason: "late_event")).to be(false)
      expect(sub.reload.status).to eq("canceled")
    end

    it "定義に無い遷移は状態を変えない" do
      sub = plan_subscription(status: "paused")
      expect(sub.sync_status!("past_due")).to be(false)
      expect(sub.reload.status).to eq("paused")
    end

    it "mark_past_due! は past_due_since を初回だけ残す" do
      sub = plan_subscription
      started = 2.days.ago
      sub.mark_past_due!(at: started)
      sub.mark_past_due!(at: Time.current)

      expect(sub.reload.past_due_since).to be_within(1.second).of(started)
    end

    it "listing も monthly_plan も無い行は保存できない" do
      row = UserPlanSubscription.new(person: FactoryBot.create(:person),
                                     billing_model: "monthly_plan",
                                     status: "active")
      expect(row).not_to be_valid
    end
  end

  describe ".live_plan_for" do
    it "同じ人の継続中プラン契約を返す" do
      sub = FactoryBot.create(:monthly_plan_subscription)
      found = described_class.live_plan_for(
        person_id: sub.person_id,
        community_id: sub.monthly_plan.community_id
      )
      expect(found).to eq(sub)
    end

    it "解約済みは返さない" do
      sub = FactoryBot.create(:monthly_plan_subscription, status: "canceled")
      found = described_class.live_plan_for(
        person_id: sub.person_id,
        community_id: sub.monthly_plan.community_id
      )
      expect(found).to be_nil
    end

    it "別コミュニティのプランは返さない" do
      sub = FactoryBot.create(:monthly_plan_subscription)
      other = FactoryBot.create(:community)
      found = described_class.live_plan_for(person_id: sub.person_id,
                                            community_id: other.id)
      expect(found).to be_nil
    end
  end

  describe ".dunning_due" do
    it "3 日を過ぎた past_due だけを返す" do
      due = FactoryBot.create(:monthly_plan_subscription, status: "past_due",
                                                          past_due_since: 4.days.ago)
      FactoryBot.create(:monthly_plan_subscription, status: "past_due",
                                                    past_due_since: 1.day.ago)
      FactoryBot.create(:monthly_plan_subscription, status: "active")

      expect(described_class.dunning_due(days: 3).to_a).to eq([due])
    end
  end
end
