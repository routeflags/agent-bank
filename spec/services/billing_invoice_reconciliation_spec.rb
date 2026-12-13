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

    it "列名が違うときは、見つかった見出しも出す（リネームだけで済むと分かるように）" do
      expect { described_class.parse("period,model,total_cost_usd\n2026-10,gpt-4.1,0.60\n") }
        .to raise_error(described_class::ParseError) { |e|
          expect(e.message).to include("見つかった見出し: period, model, total_cost_usd")
          expect(e.message).to include("「実請求額」の別名")
        }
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

    it "雛形のままの provider 付きラベル（OpenAI/gpt-4.1）でも突合できる" do
      record_usage(gpt41)
      rows = described_class.parse(
        "期間,モデル,input_tokens,output_tokens,実請求額\n" \
        "2026-10,OpenAI/gpt-4.1,100000,50000,0.60\n"
      )

      result = described_class.compare(report: report_for, invoice_rows: rows, threshold_pct: 10)

      row = result.comparisons.first
      # ラベルで引けずに「見積りなし」になると、合計だけ一致して原因が分からなくなる。
      expect(row.status).to eq(:ok)
      expect(row.estimated_usd.to_f).to eq(0.6)
      expect(row.label).to eq("OpenAI/gpt-4.1")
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

    it "請求 CSV の期間が対象期間の外なら注記する（期間の取り違え）" do
      record_usage(gpt41)
      rows = described_class.parse(
        "期間,モデル,input_tokens,output_tokens,実請求額\n2026-09-01..2026-09-30,gpt-4.1,,,0.60\n"
      )

      result = described_class.compare(report: report_for, invoice_rows: rows)

      expect(result.invoice_range).to eq([Date.new(2026, 9, 1), Date.new(2026, 9, 30)])
      expect(result.notes.join).to include("が対象期間（2026-10-01 〜 2026-10-31）の外です")
    end

    it "請求 CSV が対象期間を覆わないときは部分的な突合として注記する" do
      record_usage(gpt41)
      rows = described_class.parse(
        "期間,モデル,input_tokens,output_tokens,実請求額\n2026-10-01..2026-10-15,gpt-4.1,,,0.60\n"
      )

      result = described_class.compare(report: report_for, invoice_rows: rows)

      expect(result.notes.join).to include("を覆っていません（部分的な突合として扱う）")
    end

    it "利用記録が 0 件ならその旨を注記する（黙って -100% にしない）" do
      rows = described_class.parse("期間,モデル,実請求額\n2026-10,gpt-4.1,0.60\n")

      result = described_class.compare(report: report_for, invoice_rows: rows)

      expect(result.notes).to include(a_string_including("対象期間の利用記録が 0 件です"))
      # 見積り 0 は「計算結果の 0」ではなく「見積りが無い」。
      expect(result.total.estimated_usd).to be_nil
      expect(result.total.status).to eq(:no_estimate)
      expect(result.total.diff_pct).to be_nil
    end

    it "見積りが無い行の差分率は nil（-100% と書かない）" do
      rows = described_class.parse(
        "期間,モデル,input_tokens,output_tokens,実請求額\n2026-10,gpt-9-unknown,,,0.10\n"
      )

      row = described_class.compare(report: report_for, invoice_rows: rows).comparisons.first

      expect(row.status).to eq(:no_estimate)
      expect(row.diff_pct).to be_nil
    end
  end

  describe ".breakdown" do
    # 見積りは日 × モデル（`report.cells`）から請求行の期間で切り出す。
    it "請求 CSV の行（期間）ごとに、その期間の見積りと並べる" do
      record_usage(gpt41, input: 60_000, output: 30_000, at: "2026-10-05 09:00")
      record_usage(gpt41, input: 40_000, output: 20_000, at: "2026-10-20 09:00")
      rows = described_class.parse(<<~CSV)
        期間,モデル,input_tokens,output_tokens,実請求額
        2026-10-01..2026-10-15,gpt-4.1,"60,000","30,000",0.25
        2026-10-16..2026-10-31,gpt-4.1,"40,000","20,000",0.15
      CSV

      parts = described_class.compare(report: report_for, invoice_rows: rows)
                                .comparisons.first.breakdown

      expect(parts.map(&:line)).to eq([2, 3])
      expect(parts.map(&:period)).to eq(["2026-10-01..2026-10-15", "2026-10-16..2026-10-31"])
      expect(parts.map { |part| part.estimated_usd.to_f }).to eq([0.36, 0.24])
      expect(parts.map { |part| part.actual_usd.to_f }).to eq([0.25, 0.15])
      expect(parts.map { |part| part.diff_pct.to_f }).to eq([44.0, 60.0])
    end

    it "期間が読めない行の見積りは nil（推測で埋めない）" do
      record_usage(gpt41)
      rows = described_class.parse("期間,モデル,,,実請求額\n未設定,gpt-4.1,,,0.60\n")

      part = described_class.compare(report: report_for, invoice_rows: rows)
                            .comparisons.first.breakdown.first

      expect(part.period).to eq("未設定")
      expect(part.estimated_usd).to be_nil
      expect(part.diff_pct).to be_nil
    end
  end

  describe ".period_dates" do
    it "暦月は月初と月末に展開する" do
      expect(described_class.period_dates("2026-10"))
        .to eq([Date.new(2026, 10, 1), Date.new(2026, 10, 31)])
    end

    it "範囲の両端を読む" do
      expect(described_class.period_dates("2026-10-01..2026-10-31"))
        .to eq([Date.new(2026, 10, 1), Date.new(2026, 10, 31)])
    end

    it "1 日だけ・空・壊れた値も安全に扱う" do
      expect(described_class.period_dates("2026-10-05")).to eq([Date.new(2026, 10, 5)])
      expect(described_class.period_dates("")).to eq([])
      expect(described_class.period_dates(nil)).to eq([])
      expect(described_class.period_dates("2026-13-01")).to eq([])
      expect(described_class.period_dates("10月")).to eq([])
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
