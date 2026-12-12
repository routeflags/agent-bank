# frozen_string_literal: true

require "csv"

# 課金の実測校正（#122）と月額プランの原価分析（#188）の道具。
#
#   bin/rails 'lamprey:billing:usage_export[2026-10-01,2026-10-31]'
#   bin/rails 'lamprey:billing:invoice_template[2026-10-01,2026-10-31]'
#   bin/rails 'lamprey:billing:reconcile[2026-10-01,2026-10-31,tmp/openai_2026-10.csv]'
#   bin/rails 'lamprey:billing:effective_cost[2026-10-01,2026-10-31]'
#   bin/rails 'lamprey:billing:plan_margins[2026-10-01,2026-10-31,gpt-4.1]'
#
# すべて SELECT のみ（DB は書き換えない）。セッションを READ ONLY にして
# 読み取りだけであることを DB 側でも担保する。
#
# CSV は既定で標準出力へ出す（dry-run）。`OUT=<path>` を指定したときだけ
# ファイルに書く。reconcile の請求 CSV はパスか `-`（標準入力）で渡す:
#
#   bin/rails 'lamprey:billing:reconcile[2026-10-01,2026-10-31,-]' < invoice.csv
#
# 手順・閾値の考え方は documents/guides/usage_billing_reconciliation.md。
module LampreyBilling
  DEFAULT_DAYS = 30
  DEFAULT_FX_RATE = 150
  DEFAULT_THRESHOLD_PCT = 10

  module_function

  def period(args)
    to = args[:to].to_s.strip.presence || Date.current.iso8601
    to_date = BillingUsageReport.to_date(to, "to")
    from = args[:from].to_s.strip.presence || (to_date - (DEFAULT_DAYS - 1)).iso8601
    [BillingUsageReport.to_date(from, "from").iso8601, to_date.iso8601]
  end

  # 集計はこのブロックの中だけで行う（READ ONLY セッション）。
  def read_only
    ActiveRecord::Base.connection.execute("SET SESSION TRANSACTION READ ONLY")
    yield
  ensure
    ActiveRecord::Base.connection.execute("SET SESSION TRANSACTION READ WRITE")
  end

  def fx_rate
    BillingPlanMargin.fx_rate(ENV.fetch("USD_JPY_RATE", DEFAULT_FX_RATE))
  end

  def threshold_pct
    BillingInvoiceReconciliation.validate_threshold(
      ENV.fetch("THRESHOLD_PCT", DEFAULT_THRESHOLD_PCT)
    )
  end

  # 出品単価（円 / 100 万トークン）。`UNIT_PRICE` が無ければ、価格が設定
  # された出品の最頻値を使う（複数価格がある場合は代表値としての最頻値）。
  def unit_price_yen
    override = ENV["UNIT_PRICE"].to_s.strip
    return Integer(override, 10) if override.present?

    counts = Listing.where("price_cents > 0").group(:price_cents).count
    price = counts.max_by { |_price, count| count }&.first
    return price.to_i if price

    abort "[lamprey:billing] 出品単価が取れません。UNIT_PRICE=<円/100万トークン> を指定してください"
  end

  def write_or_print(text, out:, heading:)
    path = ENV["OUT"].to_s.strip
    if path.empty?
      out.print(text)
      out.puts
    else
      File.write(path, text)
      out.puts "[lamprey:billing] #{heading} を書き出しました: #{path}（#{text.lines.size - 1} 行）"
    end
  end

  # --- 表示 -----------------------------------------------------------------

  def number(value)
    ActiveSupport::NumberHelper.number_to_delimited(value.to_i)
  end

  def yen(value)
    return "-" if value.nil?

    formatted = Kernel.format("%.2f", value.to_d).delete_suffix('.00')
    ActiveSupport::NumberHelper.number_to_delimited(formatted)
  end

  def usd(value)
    return "-" if value.nil?

    Kernel.format("%.4f", value.to_d)
  end

  def percent(value, digits: 1)
    return "-" if value.nil?

    Kernel.format("%.#{digits}f", value.to_d)
  end

  def print_period(report, out:, heading:)
    out.puts "[lamprey:billing:#{heading}] 期間 #{report.from} 〜 #{report.to}（UTC）"
  end

  def print_usage_summary(report, out: $stdout)
    print_period(report, out: out, heading: "usage_export")
    if report.empty?
      out.puts "  対象 0 件（この期間の利用記録はありません）"
      return
    end

    totals = report.totals
    out.puts "  実行 #{number(totals.runs)} 回 / #{number(totals.total_tokens)} トークン" \
             "（in #{number(totals.input_tokens)} / out #{number(totals.output_tokens)}）" \
             " / 原価 #{usd(totals.cost_cents && totals.cost_cents / 100)} USD" \
             " / 請求 #{yen(totals.charge_cents)} 円"
    report.model_rows.each do |row|
      out.puts "  #{row.label}: #{number(row.runs)} 回 / #{number(row.total_tokens)} トークン" \
               " / 原価 #{usd(row.cost_cents && row.cost_cents / 100)} USD" \
               " / 請求 #{yen(row.charge_cents)} 円"
    end
    print_usage_notes(report, out: out)
  end

  def print_usage_notes(report, out:)
    if report.stored_shortfall?
      out.puts "  ※ 保存値 cost_cents の合計が再計算値より少ない（#94 以前の切り捨て行）。" \
               "原価は再計算値（現在の ai_models 単価 × トークン数）を使っている。"
    end
    return if report.totals.unpriced_labels.empty?

    out.puts "  ※ 単価未設定のモデル: #{report.totals.unpriced_labels.join('、')}"
  end

  # --- CSV ------------------------------------------------------------------

  def usage_csv(report)
    CSV.generate do |csv|
      csv << ["日付", "モデル", "実行数", "input_tokens", "output_tokens",
              "原価_usd_cents", "請求額_jpy"]
      report.cells.each do |cell|
        csv << [cell.date, cell.model&.model_id.to_s, cell.runs, cell.input_tokens,
                cell.output_tokens, cell.cost_cents&.to_s("F"), cell.charge_cents.to_s("F")]
      end
    end
  end

  # 請求 CSV の本文。`-` は標準入力（コンテナ内にファイルを置かずに渡せる）。
  def invoice_text(source)
    reference = source.to_s.strip
    if reference.empty?
      abort "[lamprey:billing:reconcile] 請求 CSV を指定してください（パス、または標準入力の '-'）。" \
            "雛形は lamprey:billing:invoice_template で作れます"
    end
    return $stdin.read if reference == "-"
    return File.read(reference) if File.file?(reference)

    abort "[lamprey:billing:reconcile] ファイルが見つかりません: #{reference}"
  end

  # --- 突合の表示 -----------------------------------------------------------

  def print_reconciliation(result, out: $stdout)
    out.puts "[lamprey:billing:reconcile] 期間 #{result.from} 〜 #{result.to}（UTC）" \
             " / 閾値 ±#{percent(result.threshold_pct, digits: 0)}% / 通貨 USD"
    out.puts "  対象 / 見積り(USD) / 実請求(USD) / 差分率 / 判定"
    result.comparisons.each { |row| out.puts comparison_line(row) }
    out.puts "  ---"
    out.puts comparison_line(result.total)
    result.notes.each { |note| out.puts "  ※ #{note}" }
    print_token_comparison(result, out: out)
    out.puts(
      if result.over_threshold?
        "  ⚠ 閾値を超えた行があります（ai_models の単価と OpenAI の実単価を確認してください）"
      else
        "  すべて閾値内です"
      end
    )
  end

  def comparison_line(row)
    "  #{row.label} / #{usd(row.estimated_usd)} / #{usd(row.actual_usd)} / " \
      "#{diff_label(row)} / #{row.status_label}"
  end

  def diff_label(row)
    value = row.diff_pct
    return "-" if value.nil?

    sign = value.positive? ? "+" : ""
    "#{sign}#{percent(value)}%"
  end

  def print_token_comparison(result, out:)
    [*result.comparisons, result.total].compact.each do |row|
      next if row.actual_input_tokens.nil? && row.actual_output_tokens.nil?
      # モデル別は差があるときだけ出す（合計は常に出す）。
      next if !row.equal?(result.total) && same_tokens?(row)

      out.puts "  ※ #{row.label}: トークン 見積り in #{number(row.estimated_input_tokens.to_i)}" \
               " / out #{number(row.estimated_output_tokens.to_i)}、実請求 in " \
               "#{number(row.actual_input_tokens.to_i)} / out #{number(row.actual_output_tokens.to_i)}"
    end
  end

  def same_tokens?(row)
    row.estimated_input_tokens.to_i == row.actual_input_tokens.to_i &&
      row.estimated_output_tokens.to_i == row.actual_output_tokens.to_i
  end

  # --- 実効原価の表示 -------------------------------------------------------

  def print_effective_cost(report, fx:, unit_price: nil, out: $stdout)
    out.puts "[lamprey:billing:effective_cost] 期間 #{report.from} 〜 #{report.to}（UTC）" \
             " / 為替 #{percent(fx)} 円/USD"
    if report.empty?
      out.puts "  対象 0 件（この期間の利用記録はありません）"
      return
    end

    unit_price ||= unit_price_yen
    out.puts "  出品単価 #{number(unit_price)} 円/100万トークン"
    out.puts "  モデル / 実行 / トークン / 原価(USD) / 原価(円) / 100万トークン原価(円)" \
             " / 1クレジット原価(円) / 実測請求(円)"
    report.model_rows.each { |row| out.puts cost_line(row, fx: fx, unit_price: unit_price) }
    out.puts "  ---"
    out.puts total_cost_line(report, fx: fx, unit_price: unit_price)
    out.puts "  ※ 1 クレジット = 1 円。1クレジット原価 = 出品単価に対する原価の比。" \
             "実測請求(円) は #94 以前の 0 円請求を含むので原価率には使わない"
  end

  def cost_line(row, fx:, unit_price:)
    per_million = BillingPlanMargin.cost_per_million_yen(
      model: row.model, input_tokens: row.input_tokens, output_tokens: row.output_tokens, fx_rate: fx
    )
    cost_yen = row.cost_cents && (row.cost_cents / 100 * fx).round(2)
    per_credit = BillingPlanMargin.cost_per_credit(
      unit_price_yen_per_million: unit_price, cost_per_million_yen: per_million
    )
    "  #{row.label} / #{number(row.runs)} 回 / #{number(row.total_tokens)} トークン" \
      " / #{usd(row.cost_cents && row.cost_cents / 100)} / #{yen(cost_yen)}" \
      " / #{yen(per_million)} / #{percent(per_credit, digits: 4)} / #{yen(row.charge_cents)}"
  end

  def total_cost_line(report, fx:, unit_price:)
    totals = report.totals
    per_million = blended_per_million(report, fx: fx)
    per_credit = BillingPlanMargin.cost_per_credit(
      unit_price_yen_per_million: unit_price, cost_per_million_yen: per_million
    )
    cost_yen = totals.cost_cents && (totals.cost_cents / 100 * fx).round(2)
    "  合計 / #{number(totals.runs)} 回 / #{number(totals.total_tokens)} トークン" \
      " / #{usd(totals.cost_cents && totals.cost_cents / 100)} / #{yen(cost_yen)}" \
      " / #{yen(per_million)} / #{percent(per_credit, digits: 4)} / #{yen(totals.charge_cents)}"
  end

  # トークン数で重み付けした 100 万トークンあたり原価。
  def blended_per_million(report, fx:)
    total_tokens = report.totals.total_tokens
    return nil if total_tokens.zero?

    costs = report.model_rows.map do |row|
      BillingPlanMargin.cost_per_million_yen(
        model: row.model, input_tokens: row.input_tokens, output_tokens: row.output_tokens, fx_rate: fx
      )
    end
    return nil if costs.any?(&:nil?)

    (report.model_rows.zip(costs).sum(BigDecimal("0")) { |row, cost| cost * row.total_tokens } /
      total_tokens).round(2)
  end

  # --- プラン粗利の表示 -----------------------------------------------------

  def print_plan_margins(report, model_name:, fx:, unit_price: nil, out: $stdout)
    out.puts "[lamprey:billing:plan_margins] 期間 #{report.from} 〜 #{report.to}（UTC）" \
             " / 為替 #{percent(fx)} 円/USD"
    models = target_models(report, model_name)
    if models.empty?
      out.puts "  対象モデルがありません（期間に利用記録がないときはモデル名を指定してください）"
      return
    end

    plans = MonthlyPlan.active.ordered.to_a
    if plans.empty?
      out.puts "  有効な月額プランがありません（管理画面で作成してください）"
      return
    end

    unit_price ||= unit_price_yen
    out.puts "  出品単価 #{number(unit_price)} 円/100万トークン"
    models.each { |row| print_model_margins(row, plans, fx: fx, unit_price: unit_price, out: out) }
  end

  def target_models(report, model_name)
    rows = report.model_rows.select { |row| row.model && row.priced? }
    name = model_name.to_s.strip
    return rows if name.empty?

    rows.select { |row| [row.model.model_id, row.label].include?(name) }
  end

  def print_model_margins(row, plans, fx:, unit_price:, out:)
    per_million = BillingPlanMargin.cost_per_million_yen(
      model: row.model, input_tokens: row.input_tokens, output_tokens: row.output_tokens, fx_rate: fx
    )
    per_credit = BillingPlanMargin.cost_per_credit(
      unit_price_yen_per_million: unit_price, cost_per_million_yen: per_million
    )
    out.puts ""
    out.puts "■ #{row.label}（in #{number(row.input_tokens)} / out #{number(row.output_tokens)}、" \
             "出力比 #{percent(output_ratio(row))}%）"
    out.puts "  100万トークン原価 #{yen(per_million)} 円 / 1クレジット原価 " \
             "#{percent(per_credit, digits: 4)} 円"
    out.puts "  粗利が残る付与率の上限 #{grant_cap(per_credit)}%" \
             "（手数料ベースは #{commission_cap(per_credit, plans)}）"
    out.puts "  プラン / 月額 / 付与率 / 付与クレジット / 原価 / 粗利 / 粗利率 / 出品者支払" \
             " / プラットフォーム粗利"
    plans.each do |plan|
      out.puts margin_line(plan_margin(plan, per_credit), commission: commission_percent(plan))
    end
    print_sensitivity(plans, per_credit, out: out)
  end

  def output_ratio(row)
    total = row.total_tokens
    return nil if total.zero?

    (row.output_tokens.to_d / total * 100).round(1)
  end

  def grant_cap(per_credit)
    BillingPlanMargin.max_grant_rate(cost_per_credit: per_credit) || "上限なし"
  end

  def commission_cap(per_credit, plans)
    caps = plans.map do |plan|
      BillingPlanMargin.max_grant_rate_for_commission(
        cost_per_credit: per_credit, commission_percent: commission_percent(plan)
      )
    end
    "#{caps.max}%"
  end

  def plan_margin(plan, per_credit)
    BillingPlanMargin.margin(
      name: plan.name,
      price_cents: plan.price_cents,
      credit_rate_percent: plan.credit_rate_percent,
      cost_per_credit: per_credit,
      commission_percent: commission_percent(plan)
    )
  end

  def margin_line(margin, commission:)
    "  #{margin.name} / #{number(margin.price_cents)} 円 / #{margin.credit_rate_percent}%" \
      " / #{number(margin.credits)} / #{yen(margin.provider_cost_yen)}" \
      " / #{signed_yen(margin.gross_profit_yen)} / #{percent(margin.gross_margin_pct)}%" \
      " / #{yen(margin.seller_payout_yen)} / #{signed_yen(margin.platform_profit_yen)}" \
      "（手数料 #{commission}%）"
  end

  def signed_yen(value)
    return "-" if value.nil?

    sign = value.to_d.positive? ? "+" : ""
    "#{sign}#{yen(value)}"
  end

  def print_sensitivity(plans, per_credit, out:)
    rates = BillingPlanMargin::DEFAULT_GRANT_RATES
    out.puts "  感度分析（月額に対する粗利率 %。行 = プラン、列 = 付与率）"
    out.puts "    付与率#{rates.map { |rate| rate.to_s.rjust(6) }.join}"
    plans.each do |plan|
      margins = BillingPlanMargin.sensitivity(
        price_cents: plan.price_cents, cost_per_credit: per_credit,
        commission_percent: commission_percent(plan), grant_rates: rates
      )
      values = margins.map { |margin| percent(margin.gross_margin_pct).rjust(6) }
      out.puts "    #{plan.name}#{values.join}"
    end
  end

  # プランのコミュニティのプラットフォーム手数料率（%）。
  def commission_percent(plan)
    settings = PaymentSettings.find_by(community_id: plan.community_id)
    (settings&.platform_commission_rate || 0).to_i
  end
end

namespace :lamprey do
  namespace :billing do
    desc "usage_records を 日 × モデル で集計し CSV を出力する（読み取り専用）"
    task :usage_export, %i[from to] => :environment do |_task, args|
      from, to = LampreyBilling.period(args)
      report = LampreyBilling.read_only { BillingUsageReport.for_period(from: from, to: to) }
      LampreyBilling.print_usage_summary(report)
      next if report.empty?

      LampreyBilling.write_or_print(
        LampreyBilling.usage_csv(report), out: $stdout, heading: "利用記録の集計"
      )
    end

    desc "請求 CSV の雛形を出力する（期間とモデルだけ埋める）"
    task :invoice_template, %i[from to] => :environment do |_task, args|
      from, to = LampreyBilling.period(args)
      report = LampreyBilling.read_only { BillingUsageReport.for_period(from: from, to: to) }
      LampreyBilling.write_or_print(
        BillingInvoiceReconciliation.template(report), out: $stdout, heading: "請求 CSV の雛形"
      )
      $stdout.puts "[lamprey:billing:invoice_template] 実請求額の列を USD で埋めてください"
    end

    desc "見積りと実請求を突合する（閾値は THRESHOLD_PCT、既定 ±10%）"
    task :reconcile, %i[from to source] => :environment do |_task, args|
      from, to = LampreyBilling.period(args)
      text = LampreyBilling.invoice_text(args[:source])
      report = LampreyBilling.read_only { BillingUsageReport.for_period(from: from, to: to) }
      invoice_rows = BillingInvoiceReconciliation.parse(text, source: "請求 CSV")
      result = BillingInvoiceReconciliation.compare(
        report: report, invoice_rows: invoice_rows, threshold_pct: LampreyBilling.threshold_pct
      )
      LampreyBilling.print_reconciliation(result)
    end

    desc "1 クレジットあたりの実効原価をモデル別に出す"
    task :effective_cost, %i[from to] => :environment do |_task, args|
      from, to = LampreyBilling.period(args)
      report = LampreyBilling.read_only { BillingUsageReport.for_period(from: from, to: to) }
      LampreyBilling.print_effective_cost(report, fx: LampreyBilling.fx_rate)
    end

    desc "月額プランの粗利と付与率の感度分析（MODEL を省略すると使用中の全モデル）"
    task :plan_margins, %i[from to model] => :environment do |_task, args|
      from, to = LampreyBilling.period(args)
      report = LampreyBilling.read_only { BillingUsageReport.for_period(from: from, to: to) }
      LampreyBilling.print_plan_margins(report, model_name: args[:model], fx: LampreyBilling.fx_rate)
    end
  end
end
