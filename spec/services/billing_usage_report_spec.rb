# frozen_string_literal: true

require "rails_helper"

# 利用記録の集計（Issue #122 / #188）。
#
# 保存値 `cost_cents` と、現在の単価で計算し直した値の両方を出すことを固定する。
# 本番には #94（小数化）以前の行が 0 で残っているため、突合と原価率は
# 再計算値を使う。
RSpec.describe BillingUsageReport do
  let(:openai) { FactoryBot.create(:ai_provider, name: "OpenAI") }
  let(:gpt4o_mini) do
    FactoryBot.create(
      :ai_model, ai_provider: openai, model_id: "gpt-4o-mini",
                 cost_per_1k_input: 0.15, cost_per_1k_output: 0.6
    )
  end
  let(:gpt41) do
    FactoryBot.create(
      :ai_model, ai_provider: openai, model_id: "gpt-4.1",
                 cost_per_1k_input: 0.002, cost_per_1k_output: 0.008
    )
  end

  def record(model:, input:, output:, at:, stored_cost: nil)
    usage = UsageRecord.create!(
      ai_model: model, input_tokens: input, output_tokens: output, created_at: at
    )
    # 保存値が潰れている行（#94 以前）を再現する。
    usage.update_column(:cost_cents, stored_cost) unless stored_cost.nil?
    usage
  end

  describe ".for_period" do
    it "モデル別にトークン・再計算原価・請求額をまとめる" do
      record(model: gpt4o_mini, input: 1_000, output: 500, at: Time.zone.parse("2026-10-01 09:00"))
      record(model: gpt4o_mini, input: 1_000, output: 500, at: Time.zone.parse("2026-10-02 09:00"))
      record(model: gpt41, input: 2_000, output: 1_000, at: Time.zone.parse("2026-10-02 10:00"))

      report = described_class.for_period(from: "2026-10-01", to: "2026-10-31")
      mini = report.model_rows.find { |row| row.model == gpt4o_mini }

      expect(mini.label).to eq("OpenAI/gpt-4o-mini")
      expect(mini.runs).to eq(2)
      expect(mini.input_tokens).to eq(2_000)
      expect(mini.output_tokens).to eq(1_000)
      # (2,000/1000*0.15 + 1,000/1000*0.6) USD = 0.9 USD = 90 セント
      expect(mini.cost_cents.to_f).to eq(90.0)
      big = report.model_rows.find { |row| row.model == gpt41 }
      # (2,000/1000*0.002 + 1,000/1000*0.008) USD = 0.012 USD = 1.2 セント
      expect(big.cost_cents.to_f).to eq(1.2)
    end

    it "期間外の記録は含めない" do
      record(model: gpt41, input: 100, output: 10, at: Time.zone.parse("2026-09-30 23:59"))
      record(model: gpt41, input: 100, output: 10, at: Time.zone.parse("2026-11-01 00:00"))

      report = described_class.for_period(from: "2026-10-01", to: "2026-10-31")

      expect(report).to be_empty
    end

    it "YYYY-MM は月初と月末に展開する" do
      report = described_class.for_period(from: "2026-10", to: "2026-10")

      expect(report.from).to eq(Date.new(2026, 10, 1))
      expect(report.to).to eq(Date.new(2026, 10, 31))
    end

    it "開始日が終了日より後なら ArgumentError" do
      expect { described_class.for_period(from: "2026-10-31", to: "2026-10-01") }
        .to raise_error(ArgumentError, /開始日が終了日より後/)
    end

    it "解釈できない日付は ArgumentError" do
      expect { described_class.for_period(from: "not-a-date", to: "2026-10-31") }
        .to raise_error(ArgumentError, /日付を解釈できません/)
    end
  end

  describe "保存値と再計算値" do
    it "保存値が 0 に潰れていても再計算値で原価を出し、不足を検知する" do
      record(model: gpt41, input: 397, output: 34, at: Time.zone.parse("2026-10-27 17:00"),
             stored_cost: 0)

      report = described_class.for_period(from: "2026-10-27", to: "2026-10-27")

      expect(report.totals.stored_cost_cents.to_f).to eq(0.0)
      expect(report.totals.cost_cents.to_f).to eq(0.11)
      expect(report.stored_shortfall?).to be(true)
    end

    it "単価未設定のモデルは nil（0 円ではない）" do
      unpriced = FactoryBot.create(:ai_model, ai_provider: openai, model_id: "whisper-1")
      record(model: unpriced, input: 100, output: 0, at: Time.zone.parse("2026-10-27 17:00"))

      report = described_class.for_period(from: "2026-10-27", to: "2026-10-27")

      expect(report.model_rows.first.cost_cents).to be_nil
      expect(report.totals.cost_cents).to be_nil
      expect(report.totals.unpriced_labels).to eq(["OpenAI/whisper-1"])
    end
  end

  describe "日別・日×モデル" do
    it "日別は昇順で、日×モデルはモデルごとに分かれる" do
      record(model: gpt4o_mini, input: 10, output: 5, at: Time.zone.parse("2026-10-02 09:00"))
      record(model: gpt41, input: 20, output: 5, at: Time.zone.parse("2026-10-01 09:00"))

      report = described_class.for_period(from: "2026-10-01", to: "2026-10-02")

      expect(report.day_rows.map(&:date)).to eq(%w[2026-10-01 2026-10-02])
      expect(report.cells.map(&:date)).to eq(%w[2026-10-01 2026-10-02])
      expect(report.cells.map(&:label)).to eq(["OpenAI/gpt-4.1", "OpenAI/gpt-4o-mini"])
      expect(report.day_rows.last.runs).to eq(1)
    end
  end
end
