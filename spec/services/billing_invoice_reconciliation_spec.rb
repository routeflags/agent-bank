# frozen_string_literal: true

require "rails_helper"

# OpenAI の実請求と見積りの突合（Issue #122）。
#
# 金額は USD。見積りは「その期間のトークン数 × 現在の単価」で計算し直す
# （保存値は #94 以前の切り捨てで 0 になっている行があるため）。
RSpec.describe BillingInvoiceReconciliation do
  let(:openai) { FactoryBot.create(:ai_provider, name: "OpenAI") }
  let(:gpt41) do
    FactoryBot.create(
      :ai_model, ai_provider: openai, model_id: "gpt-4.1",
                 cost_per_1k_input: 0.002, cost_per_1k_output: 0.008
    )
  end

  # 100,000 in + 50,000 out = 0.20 + 0.40 = 0.60 USD
  def record_usage(model, input: 100_000, output: 50_000, at: "2026-10-01 09:00")
    UsageRecord.create!(
      ai_model: model, input_tokens: input, output_tokens: output,
      created_at: Time.zone.parse(at)
    )
  end

  def report_for(from: "2026-10-01", to: "2026-10-31")
    BillingUsageReport.for_period(from: from, to: to)
  end

  describe ".parse" do
    it "日本語の見出しを読み、空のモデルは期間合計として扱う" do
      rows = described_class.parse(<<~CSV)
        期間,モデル,input_tokens,output_tokens,実請求額
        2026-10,gpt-4.1-2025-04-14,"100,000",50000,0.60
        2026-10,,,,"$1,234.56"
      CSV

      expect(rows.size).to eq(2)
      expect(rows.first.model_name).to eq("gpt-4.1-2025-04-14")
      expect(rows.first.input_tokens).to eq(100_000)
      expect(rows.first.actual_usd.to_f).to eq(0.6)
      expect(rows.last.model_name).to be_nil
      expect(rows.last.actual_usd.to_f).to eq(1234.56)
    end

    it "BOM 付き・英語の見出しでも読める" do
      csv = "\uFEFF期間,モデル,input tokens,output tokens,実請求額\n2026-10,gpt-4.1,,,0.60\n"

      expect(described_class.parse(csv).first.actual_usd.to_f).to eq(0.6)
    end

    it "実請求額の列が無ければ ParseError" do
      expect { described_class.parse("期間,モデル\n2026-10,gpt-4.1\n") }
        .to raise_error(described_class::ParseError, /実請求額/)
    end

    it "空の実請求額は行番号付きで ParseError（無言で読み飛ばさない）" do
      csv = "期間,モデル,input_tokens,output_tokens,実請求額\n2026-10,gpt-4.1,,,\n"

      expect { described_class.parse(csv) }
        .to raise_error(described_class::ParseError, /2 行目/)
    end

    it "円建ての金額は ParseError（USD で入れる列）" do
      csv = "期間,モデル,input_tokens,output_tokens,実請求額\n2026-10,gpt-4.1,,,90円\n"

      expect { described_class.parse(csv) }
        .to raise_error(described_class::ParseError, /USD/)
    end

    it "データ行が無ければ ParseError" do
      expect { described_class.parse("期間,モデル,input_tokens,output_tokens,実請求額\n") }
        .to raise_error(described_class::ParseError, /データ行がありません/)
    end

    it "空文字は ParseError" do
      expect { described_class.parse("  ") }
        .to raise_error(described_class::ParseError, /空です/)
    end
  end

  describe ".compare" do
    it "差が閾値内なら :ok" do
      record_usage(gpt41)
      rows = described_class.parse(
        "期間,モデル,input_tokens,output_tokens,実請求額\n2026-10,gpt-4.1-2025-04-14,100000,50000,0.60\n"
      )

      result = described_class.compare(report: report_for, invoice_rows: rows)
      row = result.comparisons.first

      expect(row.estimated_usd.to_f).to eq(0.6)
      expect(row.actual_usd.to_f).to eq(0.6)
      expect(row.diff_pct.to_f).to eq(0.0)
      expect(row.status).to eq(:ok)
      expect(result).not_to be_over_threshold
      expect(result.total.status).to eq(:ok)
    end

    it "差が閾値を超えたら :over と警告フラグ" do
      record_usage(gpt41)
      rows = described_class.parse(
        "期間,モデル,input_tokens,output_tokens,実請求額\n2026-10,gpt-4.1,100000,50000,0.50\n"
      )

      result = described_class.compare(report: report_for, invoice_rows: rows, threshold_pct: 10)

      expect(result.comparisons.first.diff_pct.to_f).to eq(20.0)
      expect(result.comparisons.first.status).to eq(:over)
      expect(result).to be_over_threshold
    end

    it "実請求が 0 で見積りがあるなら :over" do
      record_usage(gpt41)
      rows = described_class.parse(
        "期間,モデル,input_tokens,output_tokens,実請求額\n2026-10,gpt-4.1,100000,50000,0\n"
      )

      result = described_class.compare(report: report_for, invoice_rows: rows)

      expect(result.comparisons.first.status).to eq(:over)
      expect(result.comparisons.first.diff_pct).to be_nil
    end

    it "知らないモデル名は :no_estimate（見積りが無いまま隠さない）" do
      rows = described_class.parse(
        "期間,モデル,input_tokens,output_tokens,実請求額\n2026-10,gpt-9-unknown,,,0.10\n"
      )

      result = described_class.compare(report: report_for, invoice_rows: rows)

      expect(result.comparisons.first.status).to eq(:no_estimate)
      expect(result.comparisons.first.label).to eq("gpt-9-unknown")
    end

    it "利用記録にあるが請求 CSV に無いモデルは :no_actual で並ぶ" do
      record_usage(gpt41)
      rows = described_class.parse(
        "期間,モデル,input_tokens,output_tokens,実請求額\n2026-10,,, ,0.60\n"
      )
      # 手入力の合計だけでも、突合は合計で行う
      result = described_class.compare(report: report_for, invoice_rows: rows)

      expect(result.total.label).to eq(described_class::MANUAL_TOTAL_LABEL)
      expect(result.total.status).to eq(:ok)
    end

    it "手入力の合計が無いときは、請求に無いモデルを :no_actual で見せる" do
      record_usage(gpt41)
      rows = described_class.parse(
        "期間,モデル,input_tokens,output_tokens,実請求額\n2026-10,gpt-4o-mini,,,0.10\n"
      )

      result = described_class.compare(report: report_for, invoice_rows: rows)

      labels = result.comparisons.map(&:label)
      expect(labels).to include("OpenAI/gpt-4.1")
      expect(result.comparisons.find { |c| c.label == "OpenAI/gpt-4.1" }.status).to eq(:no_actual)
      expect(result.total.status).to eq(:no_actual)
    end
  end

  describe ".resolve_model" do
    let!(:gpt4o) do
      FactoryBot.create(:ai_model, ai_provider: openai, model_id: "gpt-4o",
                                   cost_per_1k_input: 0.0025, cost_per_1k_output: 0.01)
    end

    it "長い model_id を優先する（gpt-4o と gpt-4o-mini の取り違え防止）" do
      mini = FactoryBot.create(:ai_model, ai_provider: openai, model_id: "gpt-4o-mini",
                                          cost_per_1k_input: 0.00015,
                                          cost_per_1k_output: 0.0006)
      models = [gpt4o, mini]

      expect(described_class.resolve_model("gpt-4o-mini-2024-07-18", models)).to eq(mini)
      expect(described_class.resolve_model("gpt-4o-2024-08-06", models)).to eq(gpt4o)
    end

    it "一致しなければ nil" do
      expect(described_class.resolve_model("claude-x", [gpt4o])).to be_nil
    end
  end

  describe ".template" do
    it "期間とモデルの行を埋め、実請求額は空で出す" do
      record_usage(gpt41)

      lines = described_class.template(report_for).lines

      expect(lines.first).to eq("期間,モデル,input_tokens,output_tokens,実請求額\n")
      expect(lines[1]).to eq("2026-10-01..2026-10-31,gpt-4.1,100000,50000,\n")
    end
  end
end
