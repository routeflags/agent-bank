# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# 課金の実測校正（#122）とプラン原価の道具（#188）の Rake タスク。
#
# タスクは SELECT だけで、DB を書き換えない。CSV は `OUT` を指定したときだけ
# ファイルに出る（既定は標準出力 = dry-run）。
RSpec.describe "lamprey:billing", type: :task do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("lamprey:billing:usage_export")
  end

  after { ENV.delete("OUT") }

  let(:community) { FactoryBot.create(:community) }
  let(:openai) { FactoryBot.create(:ai_provider, name: "OpenAI") }
  let(:model) do
    FactoryBot.create(
      :ai_model, ai_provider: openai, model_id: "gpt-4.1",
                 cost_per_1k_input: 0.002, cost_per_1k_output: 0.008
    )
  end

  # 100,000 in + 50,000 out = 0.20 + 0.40 = 0.60 USD（60 セント）
  def record_usage
    UsageRecord.create!(
      ai_model: model, input_tokens: 100_000, output_tokens: 50_000,
      created_at: Time.zone.parse("2026-10-01 09:00")
    )
  end

  def run_task(name, *args)
    task = Rake::Task[name]
    task.reenable
    task.invoke(*args)
  end

  def capture
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end

  describe "lamprey:billing:usage_export" do
    it "モデル別のサマリと 日 × モデル の CSV を出す" do
      record_usage

      output = capture { run_task("lamprey:billing:usage_export", "2026-10-01", "2026-10-31") }

      expect(output).to include("期間 2026-10-01 〜 2026-10-31")
      expect(output).to include("OpenAI/gpt-4.1: 1 回 / 150,000 トークン")
      expect(output).to include("原価 0.6000 USD")
      expect(output).to include("日付,モデル,実行数,input_tokens,output_tokens,原価_usd_cents,請求額_jpy")
      expect(output).to include("2026-10-01,gpt-4.1,1,100000,50000,60.0,0.0")
    end

    it "OUT を指定すると CSV をファイルに書き、標準出力には書き出さない" do
      record_usage
      Dir.mktmpdir do |dir|
        path = File.join(dir, "usage.csv")
        ENV["OUT"] = path

        output = capture { run_task("lamprey:billing:usage_export", "2026-10-01", "2026-10-31") }

        expect(output).to include("を書き出しました: #{path}")
        expect(File.read(path)).to include("2026-10-01,gpt-4.1")
      end
    end

    it "対象 0 件でもその旨を出して CSV は書かない" do
      output = capture { run_task("lamprey:billing:usage_export", "2026-01-01", "2026-01-31") }

      expect(output).to include("対象 0 件")
    end
  end

  describe "lamprey:billing:invoice_template" do
    it "期間とモデルを埋め、実請求額は空で出す" do
      record_usage

      output = capture { run_task("lamprey:billing:invoice_template", "2026-10-01", "2026-10-31") }

      expect(output).to include("期間,モデル,input_tokens,output_tokens,実請求額")
      expect(output).to include("2026-10-01..2026-10-31,gpt-4.1,100000,50000,")
      expect(output).to include("実請求額の列を USD で埋めてください")
    end
  end

  describe "lamprey:billing:reconcile" do
    def invoice_file(dir, amount)
      path = File.join(dir, "invoice.csv")
      File.write(path, <<~CSV)
        期間,モデル,input_tokens,output_tokens,実請求額
        2026-10,#{model.model_id},100000,50000,#{amount}
      CSV
      path
    end

    it "閾値内なら一致と出す" do
      record_usage
      Dir.mktmpdir do |dir|
        output = capture do
          run_task("lamprey:billing:reconcile", "2026-10-01", "2026-10-31", invoice_file(dir, "0.60"))
        end

        expect(output).to include("閾値 ±10%")
        expect(output).to include("一致")
        expect(output).to include("すべて閾値内です")
      end
    end

    it "閾値を超えたら警告する" do
      record_usage
      Dir.mktmpdir do |dir|
        output = capture do
          run_task("lamprey:billing:reconcile", "2026-10-01", "2026-10-31", invoice_file(dir, "0.40"))
        end

        expect(output).to include("差異大")
        expect(output).to include("+50.0%")
        expect(output).to include("閾値を超えた行があります")
      end
    end
  end

  describe "lamprey:billing:effective_cost" do
    it "1 クレジットあたりの原価をモデル別に出す" do
      record_usage
      Listing.create!(
        community_id: community.id, title: "ペルソナ", description: "d",
        author: FactoryBot.create(:person, community_id: community.id),
        category: TestHelpers.find_or_build_category("item"),
        valid_until: Time.current + 3.months, privacy: "public",
        listing_shape_id: 123, price_cents: 1_000, currency: "JPY"
      )

      output = capture { run_task("lamprey:billing:effective_cost", "2026-10-01", "2026-10-31") }

      expect(output).to include("為替 150.0 円/USD")
      expect(output).to include("出品単価 1,000 円/100万トークン")
      # 1,500 トークンで $0.006 → 100 万トークン $4.00 → 600 円 → 原価率 0.6
      expect(output).to include("OpenAI/gpt-4.1")
      expect(output).to include("600 / 0.6000")
    end
  end

  describe "lamprey:billing:plan_margins" do
    it "プランごとの粗利と付与率の感度を出す" do
      record_usage
      Listing.create!(
        community_id: community.id, title: "ペルソナ", description: "d",
        author: FactoryBot.create(:person, community_id: community.id),
        category: TestHelpers.find_or_build_category("item"),
        valid_until: Time.current + 3.months, privacy: "public",
        listing_shape_id: 123, price_cents: 1_000, currency: "JPY"
      )
      FactoryBot.create(:payment_settings, community_id: community.id,
                                           platform_commission_rate: 10)
      FactoryBot.create(:monthly_plan, community: community, name: "ライト",
                                       price_cents: 1_000, credit_rate_percent: 110)

      output = capture { run_task("lamprey:billing:plan_margins", "2026-10-01", "2026-10-31") }

      expect(output).to include("1クレジット原価 0.6000 円")
      expect(output).to include("粗利が残る付与率の上限 166%")
      # 入金 1,000 − 出品者支払 990 − 原価 660 = -650
      expect(output).to include("ライト / 1,000 円 / 110% / 1,100 / 660 / +340 / 34.0% / 990 / -650")
      expect(output).to include("感度分析")
    end

    it "利用記録が無ければモデル指定を促す" do
      output = capture { run_task("lamprey:billing:plan_margins", "2026-01-01", "2026-01-31") }

      expect(output).to include("対象モデルがありません")
    end
  end
end
