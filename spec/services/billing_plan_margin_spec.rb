# frozen_string_literal: true

require "rails_helper"

# 月額プランの原価・粗利・感度（Issue #188）。
#
# 数字はすべて「付与クレジットを全部使った」前提。1 クレジット = 1 円。
RSpec.describe BillingPlanMargin do
  let(:model) do
    FactoryBot.build(
      :ai_model, ai_provider: FactoryBot.build(:ai_provider, name: "OpenAI"),
                 model_id: "gpt-4.1",
                 cost_per_1k_input: 0.002, cost_per_1k_output: 0.008
    )
  end

  describe ".cost_per_million_yen" do
    it "入出力比で混ぜた 100 万トークンあたりの原価を円で返す" do
      # 1,000 in ($0.002) + 500 out ($0.004) = $0.006 / 1,500 トークン
      # → 100 万トークンで $4.00 → 150 円/USD なら 600 円
      expect(described_class.cost_per_million_yen(
               model: model, input_tokens: 1_000, output_tokens: 500, fx_rate: 150
             ).to_f).to eq(600.0)
    end

    it "単価未設定・トークン 0 は nil" do
      unpriced = FactoryBot.build(:ai_model, ai_provider: FactoryBot.build(:ai_provider))

      expect(described_class.cost_per_million_yen(
               model: unpriced, input_tokens: 100, output_tokens: 10, fx_rate: 150
             )).to be_nil
      expect(described_class.cost_per_million_yen(
               model: model, input_tokens: 0, output_tokens: 0, fx_rate: 150
             )).to be_nil
    end
  end

  describe ".cost_per_credit" do
    it "出品単価に対する原価の比（1 クレジット = 1 円）" do
      expect(described_class.cost_per_credit(
               unit_price_yen_per_million: 1_000, cost_per_million_yen: 600
             ).to_f).to eq(0.6)
    end

    it "出品単価が 0 以下なら nil（ゼロ除算しない）" do
      expect(described_class.cost_per_credit(
               unit_price_yen_per_million: 0, cost_per_million_yen: 600
             )).to be_nil
    end
  end

  describe ".margin" do
    it "付与クレジットを全部使った場合の原価・粗利・出品者支払を出す" do
      margin = described_class.margin(
        name: "ライト", price_cents: 1_000, credit_rate_percent: 110,
        cost_per_credit: BigDecimal("0.6"), commission_percent: 10
      )

      expect(margin.credits).to eq(1_100)
      expect(margin.provider_cost_yen.to_f).to eq(660.0)
      expect(margin.gross_profit_yen.to_f).to eq(340.0)
      expect(margin.gross_margin_pct.to_f).to eq(34.0)
      expect(margin.seller_payout_yen.to_f).to eq(990.0)
      # 入金 1,000 円 − 出品者支払 990 円 − 原価 660 円。付与率 > 100% の
      # 分（100 クレジット）はプラットフォームの値引きになる。
      expect(margin.platform_profit_yen.to_f).to eq(-650.0)
      expect(margin.platform_margin_pct.to_f).to eq(-65.0)
    end

    it "付与クレジットは切り捨て（MonthlyPlan#credit_cents_for と同じ）" do
      margin = described_class.margin(
        name: "端数", price_cents: 999, credit_rate_percent: 110,
        cost_per_credit: BigDecimal("0.6"), commission_percent: 0
      )

      expect(margin.credits).to eq(1_098)
    end
  end

  describe ".sensitivity" do
    it "100〜150% を 5% 刻みで振り、付与率が上がるほど粗利率が下がる" do
      rows = described_class.sensitivity(
        price_cents: 1_000, cost_per_credit: BigDecimal("0.6"), commission_percent: 10
      )

      expect(rows.size).to eq(11)
      expect(rows.first.credit_rate_percent).to eq(100)
      expect(rows.last.credit_rate_percent).to eq(150)
      expect(rows.first.gross_margin_pct.to_f).to eq(40.0)
      expect(rows.last.gross_margin_pct.to_f).to eq(10.0)
    end
  end

  describe ".max_grant_rate" do
    it "粗利が 0 になる付与率（売上 = 原価）を返す" do
      # 原価率 0.6 → 100/0.6 = 166.67 → 166
      expect(described_class.max_grant_rate(cost_per_credit: BigDecimal("0.6"))).to eq(166)
    end

    it "手数料ベースの上限はもっと低い（現金収支が 0 になる付与率）" do
      # k=0.6, c=10% → 100 / (1 - 0.1 + 0.6) = 66.7 → 66
      expect(
        described_class.max_grant_rate_for_commission(
          cost_per_credit: BigDecimal("0.6"), commission_percent: 10
        )
      ).to eq(66)
    end
  end

  describe ".fx_rate" do
    it "正の数だけを受ける" do
      expect(described_class.fx_rate("150").to_f).to eq(150.0)
      expect { described_class.fx_rate("abc") }.to raise_error(ArgumentError)
      expect { described_class.fx_rate("0") }.to raise_error(ArgumentError, /正の数/)
      expect { described_class.fx_rate("-150") }.to raise_error(ArgumentError, /正の数/)
    end
  end
end
