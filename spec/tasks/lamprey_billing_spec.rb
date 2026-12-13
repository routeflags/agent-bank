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

  after do
    %w[OUT COMMISSION_PCT PAYMENT_FEE_PCT].each { |key| ENV.delete(key) }
  end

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

  # 出品単価 1,000 円/100 万トークン（原価率の分母）。
  def create_listing
    Listing.create!(
      community_id: community.id, title: "ペルソナ", description: "d",
      author: FactoryBot.create(:person, community_id: community.id),
      category: TestHelpers.find_or_build_category("item"),
      valid_until: Time.current + 3.months, privacy: "public",
      listing_shape_id: 123, price_cents: 1_000, currency: "JPY"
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

  # --- 請求 CSV fixture での E2E（#122） -------------------------------------
  #
  # 実請求 CSV が無い間は「突合ツールが動くか」を確かめられなかった。ここでは
  # spec/fixtures/files/ の請求 CSV（列の意味は同ディレクトリの README.md）を
  # 使い、一致・しきい値内・しきい値超え・列欠損・未知モデルの 5 パターンを
  # 固定する。CSV はファイル指定と標準入力（`-`）の両経路で流す。
  #
  # 利用記録（`record_invoice_usage`）と fixture の金額は対になっている。
  # fixture を変えるときは両方を合わせること。
  describe "lamprey:billing:reconcile（請求 CSV fixture）" do
    let!(:gpt41) do
      FactoryBot.create(:ai_model, ai_provider: openai, model_id: "gpt-4.1",
                                   cost_per_1k_input: 0.002, cost_per_1k_output: 0.008)
    end
    let!(:mini) do
      FactoryBot.create(:ai_model, ai_provider: openai, model_id: "gpt-4o-mini",
                                   cost_per_1k_input: 0.00015, cost_per_1k_output: 0.0006)
    end

    before { record_invoice_usage }

    # gpt-4.1: 0.36 USD（10/05）+ 0.24 USD（10/20）= 0.60 USD
    # gpt-4o-mini: 0.09 USD（10/25）
    def record_invoice_usage
      UsageRecord.create!(ai_model: gpt41, input_tokens: 60_000, output_tokens: 30_000,
                          created_at: Time.zone.parse("2026-10-05 09:00"))
      UsageRecord.create!(ai_model: gpt41, input_tokens: 40_000, output_tokens: 20_000,
                          created_at: Time.zone.parse("2026-10-20 09:00"))
      UsageRecord.create!(ai_model: mini, input_tokens: 200_000, output_tokens: 100_000,
                          created_at: Time.zone.parse("2026-10-25 09:00"))
    end

    def fixture_path(name)
      Rails.root.join("spec/fixtures/files", name).to_s
    end

    # @return [String] 標準出力
    def reconcile(fixture, via:, from: "2026-10-01", to: "2026-10-31")
      path = fixture_path(fixture)
      if via == :stdin
        with_stdin(File.read(path)) do
          capture { run_task("lamprey:billing:reconcile", from, to, "-") }
        end
      else
        capture { run_task("lamprey:billing:reconcile", from, to, path) }
      end
    end

    # 失敗する実行の [標準出力, 標準エラー] を返す。
    def reconcile_failure(fixture, via:)
      path = fixture_path(fixture)
      source = via == :stdin ? "-" : path
      input = via == :stdin ? File.read(path) : ""
      out = StringIO.new
      err = StringIO.new
      stdin = StringIO.new(input)
      original = [$stdout, $stderr, $stdin]
      $stdout = out
      $stderr = err
      $stdin = stdin
      begin
        expect { run_task("lamprey:billing:reconcile", "2026-10-01", "2026-10-31", source) }
          .to raise_error(SystemExit)
      ensure
        $stdout, $stderr, $stdin = original
      end
      [out.string, err.string]
    end

    def with_stdin(text)
      original = $stdin
      $stdin = StringIO.new(text)
      yield
    ensure
      $stdin = original
    end

    %i[path stdin].each do |via|
      context "#{via} 経由" do
        it "一致: 金額もトークンも合う" do
          output = reconcile("openai_invoice_sample.csv", via: via)

          expect(output).to include("請求 CSV: 2 行 / 期間 2026-10-01 〜 2026-10-31")
          expect(output).to include("OpenAI/gpt-4.1 / 0.6000 / 0.6000 / 0.0% / 一致")
          expect(output).to include("合計 / 0.6900 / 0.6864 / +0.5% / 一致")
          expect(output).to include("すべて閾値内です")
        end

        it "しきい値内の差: +4.2% は一致として出す" do
          output = reconcile("openai_invoice_sample.csv", via: via)

          expect(output).to include("OpenAI/gpt-4o-mini / 0.0900 / 0.0864 / +4.2% / 一致")
          # トークン列が空の行は金額だけを突合する（黙って 0 扱いにしない）。
          expect(output).to include("input/output_tokens が空の行が 1 行あります")
          expect(output).not_to include("閾値を超えた行があります")
        end

        it "しきい値超え: 差異大にし、どのモデルのどの期間かを内訳で出す" do
          output = reconcile("openai_invoice_over_threshold.csv", via: via)

          expect(output).to include("OpenAI/gpt-4.1 / 0.6000 / 0.4000 / +50.0% / 差異大")
          expect(output).to include("● OpenAI/gpt-4.1（差異大）の請求 CSV の内訳")
          expect(output).to include(
            "CSV 2 行目 / 2026-10-01..2026-10-15 / 見積り 0.3600 / 実請求 0.2500 / +44.0%"
          )
          expect(output).to include(
            "CSV 3 行目 / 2026-10-16..2026-10-31 / 見積り 0.2400 / 実請求 0.1500 / +60.0%"
          )
          expect(output).to include("合計 / 0.6900 / 0.4900 / +40.8% / 差異大")
          expect(output).to include("閾値を超えた行があります")
        end

        it "列欠損: スタックトレースではなく 1 行のエラーにし、見つかった見出しを出す" do
          _output, error = reconcile_failure("openai_invoice_missing_amount.csv", via: via)

          expect(error).to include("[lamprey:billing:reconcile] 請求 CSV に「実請求額」の列がありません")
          expect(error).to include(
            "見つかった見出し: period, model, input_tokens, output_tokens, total_cost_usd"
          )
          expect(error).not_to include("ParseError")
        end

        it "未知モデル: 見積りなしとして生の名前を出し、結論を「閾値内」にしない" do
          output = reconcile("openai_invoice_unknown_model.csv", via: via)

          expect(output).to include("gpt-5-preview-2026-01-01 / - / 0.0400 / - / 見積りなし")
          expect(output).to include("OpenAI/gpt-4o-mini / 0.0900 / - / - / 実請求なし")
          expect(output).to include("突合できていない行があります")
          expect(output).not_to include("すべて閾値内です")
        end

        it "期間の取り違え: CSV の期間が対象期間の外なら注記する" do
          output = reconcile(
            "openai_invoice_sample.csv", via: via, from: "2026-09-01", to: "2026-09-30"
          )

          expect(output).to include("対象期間の利用記録が 0 件です")
          expect(output).to include(
            "請求 CSV の期間（2026-10-01 〜 2026-10-31）が対象期間（2026-09-01 〜 2026-09-30）の外です"
          )
          # 記録 0 件の「見積り 0」を -100% の差として出さない。
          expect(output).to include("合計 / - / 0.6864 / - / 見積りなし")
          expect(output).to include("突合できていない行があります")
          expect(output).not_to include("-100.0%")
        end
      end
    end
  end

  describe "lamprey:billing:effective_cost" do
    it "1 クレジットあたりの原価をモデル別に出す" do
      record_usage
      create_listing

      output = capture { run_task("lamprey:billing:effective_cost", "2026-10-01", "2026-10-31") }

      expect(output).to include("為替 150.0 円/USD")
      expect(output).to include("出品単価 1,000 円/100万トークン")
      # 1,500 トークンで $0.006 → 100 万トークン $4.00 → 600 円 → 原価率 0.6
      expect(output).to include("OpenAI/gpt-4.1")
      expect(output).to include("600 / 0.6000")
    end
  end

  describe "lamprey:billing:plan_margins" do
    def plan_fixture(commission: 10)
      record_usage
      create_listing
      FactoryBot.create(:payment_settings, community_id: community.id,
                                           platform_commission_rate: commission)
      FactoryBot.create(:monthly_plan, community: community, name: "ライト",
                                       price_cents: 1_000, credit_rate_percent: 110)
    end

    it "プランごとの粗利と付与率の感度を出す" do
      plan_fixture

      output = capture { run_task("lamprey:billing:plan_margins", "2026-10-01", "2026-10-31") }

      expect(output).to include("1クレジット原価 0.6000 円")
      expect(output).to include("粗利が残る付与率の上限 166%")
      expect(output).to include("プラットフォーム手数料 10%（payment_settings）")
      # 決済手数料は既定で未考慮（0%）。
      expect(output).to include("決済手数料 0.0%")
      # 入金 1,000 − 出品者支払 990 − 原価 660 = -650
      expect(output).to include("ライト / 1,000 円 / 110% / 1,100 / 660 / +340 / 34.0% / 990 / -650")
      expect(output).to include("感度分析")
      # k=0.6, c=10% → 1,000/(1,100×1.5) = 60.6%（損益分岐の消費率）
      expect(output).to include("損益分岐（付与クレジットのうち使うと赤字になる割合）")
      expect(output).to include("ライト: 60.6% を超えると赤字")
    end

    # 本番の月額プラン行は community 1（存在しない）にあり、消費時に使われる
    # 購入者側の実効手数料は 0%（community 6）。設定値と実態がずれる間は
    # `COMMISSION_PCT` で実効値を渡して分析する。
    it "COMMISSION_PCT でプランの設定より実効手数料を優先する" do
      plan_fixture(commission: 10)
      ENV["COMMISSION_PCT"] = "0"

      output = capture { run_task("lamprey:billing:plan_margins", "2026-10-01", "2026-10-31") }

      expect(output).to include("プラットフォーム手数料 0%（COMMISSION_PCT）")
      # 入金 1,000 − 出品者支払 1,100 − 原価 660 = -760
      expect(output).to include("-760")
      # k=0.6, c=0% → 100 / 1.6 = 62.5 → 62
      expect(output).to include("手数料ベースは 62%")
    end

    it "PAYMENT_FEE_PCT で決済手数料を現金収支に入れる" do
      plan_fixture
      ENV["PAYMENT_FEE_PCT"] = "3.6"

      output = capture { run_task("lamprey:billing:plan_margins", "2026-10-01", "2026-10-31") }

      expect(output).to include("決済手数料 3.6%")
      # 入金 1,000 − 決済手数料 36 − 出品者支払 990 − 原価 660 = -686
      expect(output).to include("-686")
    end

    it "PAYMENT_FEE_PCT が範囲外なら止まる" do
      plan_fixture
      ENV["PAYMENT_FEE_PCT"] = "150"

      expect { capture { run_task("lamprey:billing:plan_margins", "2026-10-01", "2026-10-31") } }
        .to raise_error(SystemExit)
    end

    it "利用記録が無ければモデル指定を促す" do
      output = capture { run_task("lamprey:billing:plan_margins", "2026-01-01", "2026-01-31") }

      expect(output).to include("対象モデルがありません")
    end
  end
end
