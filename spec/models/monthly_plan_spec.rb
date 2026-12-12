# frozen_string_literal: true

require 'rails_helper'

# 月額プランの定義（Issue #179）。
RSpec.describe MonthlyPlan do
  let(:community) { FactoryBot.create(:community) }

  def build_plan(attrs = {})
    described_class.new({
      community: community,
      name: "ライト",
      price_cents: 1_000,
      credit_rate_percent: 110
    }.merge(attrs))
  end

  describe "付与額の計算" do
    it "月額 1,000 円・110% なら 1,100 クレジット" do
      plan = build_plan
      expect(plan.credit_cents_for(1_000)).to eq(1_100)
    end

    it "月額 3,000 円・120% なら 3,600 クレジット" do
      plan = build_plan(price_cents: 3_000, credit_rate_percent: 120)
      expect(plan.monthly_credit_cents).to eq(3_600)
    end

    it "端数は切り捨てる（999 円 × 110% = 1,098.9 → 1,098）" do
      plan = build_plan
      expect(plan.credit_cents_for(999)).to eq(1_098)
    end

    it "0 円・負の金額は 0 クレジット" do
      plan = build_plan
      expect(plan.credit_cents_for(0)).to eq(0)
      expect(plan.credit_cents_for(-100)).to eq(0)
    end
  end

  describe "検証" do
    it "正常な値なら有効" do
      expect(build_plan).to be_valid
    end

    it "名前が空なら無効" do
      expect(build_plan(name: "")).not_to be_valid
    end

    it "同じコミュニティで名前が重複したら無効" do
      build_plan.save!
      expect(build_plan).not_to be_valid
    end

    it "別のコミュニティなら同じ名前でも有効" do
      build_plan.save!
      other = FactoryBot.create(:community)
      expect(build_plan(community: other)).to be_valid
    end

    it "金額が下限未満なら無効" do
      expect(build_plan(price_cents: 49)).not_to be_valid
    end

    it "金額が上限超過なら無効" do
      expect(build_plan(price_cents: 100_001)).not_to be_valid
    end

    it "小数の金額は切り捨てで通さない" do
      plan = build_plan
      plan.price_cents = "1000.5"
      expect(plan).not_to be_valid
    end

    it "付与率が 100% 未満なら無効" do
      expect(build_plan(credit_rate_percent: 99)).not_to be_valid
    end
  end

  describe "スコープ" do
    it "available_for は有効プランを表示順で返す" do
      second = FactoryBot.create(:monthly_plan, community: community,
                                                name: "B", position: 2)
      first = FactoryBot.create(:monthly_plan, community: community,
                                               name: "A", position: 1)
      FactoryBot.create(:monthly_plan, community: community, name: "C",
                                       position: 3, active: false)

      expect(described_class.available_for(community.id)).to eq([first, second])
    end

    it "catalog_for は停止中も含む" do
      FactoryBot.create(:monthly_plan, community: community, active: false)
      expect(described_class.catalog_for(community.id).count).to eq(1)
    end
  end

  describe "#subscribable?" do
    it "有効かつ Price ID があれば true" do
      expect(build_plan(stripe_price_id: "price_1")).to be_subscribable
    end

    it "Price ID が無ければ false" do
      expect(build_plan(stripe_price_id: nil)).not_to be_subscribable
    end

    it "停止中なら false" do
      plan = build_plan(stripe_price_id: "price_1")
      plan.active = false
      expect(plan).not_to be_subscribable
    end
  end
end
