# frozen_string_literal: true

require "csv"

# OpenAI の実請求と `usage_records` の見積りを突合する（Issue #122）。
#
# 突き合わせる相手は OpenAI 管理画面から書き出した請求 CSV。列は
#   期間 / モデル / input_tokens / output_tokens / 実請求額
# で、`実請求額` は USD（OpenAI の請求通貨）。見積り（`cost_cents`）も USD
# セント建てなので、この突合に為替は挟まない。円建ての `charge_cents` は
# 利用者への請求額であり、原価の突合対象ではない（原価分析は
# `BillingPlanMargin`）。
#
# `モデル` が空の行は「期間全体の手入力金額」として扱う（管理画面から合計
# だけを採る場合）。
#
# モデル名は OpenAI 側の表記（`gpt-4.1-2025-04-14` など）を許す。`ai_models`
# の `model_id` と完全一致 → 前方一致（`model_id-`）の順に解決し、複数候補が
# あるときは最も長い `model_id` を採る（`gpt-4o` と `gpt-4o-mini` の取り違え
# を防ぐ）。
#
# 突合の結果はモデル単位だが、差が出たときに「どの期間が原因か」を見られる
# ように、請求 CSV の行ごとの内訳（`Breakdown`）も併せて返す。請求 CSV の
# 期間が対象期間とずれているときは注記する（期間の取り違えは差の原因になる）。
# 集計（`BillingUsageReport`）はここからは変えない。
module BillingInvoiceReconciliation
  HEADER = ["期間", "モデル", "input_tokens", "output_tokens", "実請求額"].freeze
  DEFAULT_THRESHOLD_PCT = 10
  TOTAL_LABEL = "合計"
  MANUAL_TOTAL_LABEL = "合計（手入力）"

  class ParseError < StandardError; end

  # 請求 CSV の 1 行ぶんの内訳（差が出たときの期間の切り分け用）。
  # `estimated_usd` は `report.cells`（日 × モデル）を請求行の期間で
  # 切り出した値。期間が読めない行では nil（推測で埋めない）。
  Breakdown = Struct.new(
    :line, :period, :estimated_usd, :actual_usd, keyword_init: true
  ) do
    # 見積りが実請求より何 % 多いか（負なら見積り不足）。
    def diff_pct
      BillingInvoiceReconciliation.diff_pct(estimated_usd, actual_usd)
    end
  end

  # OpenAI の書き出しは BOM 付きのことがある。
  UTF8_BOM = "\uFEFF"

  # 正規化した列名 → 列の種類。空白・アンダースコアは無視する。
  HEADER_ALIASES = {
    period: %w[期間 period],
    model: %w[モデル model],
    input_tokens: %w[inputtokens 入力トークン],
    output_tokens: %w[outputtokens 出力トークン],
    actual_usd: %w[実請求額 実請求額usd actualusd usd]
  }.freeze

  STATUS_LABELS = {
    ok: "一致",
    over: "差異大",
    no_actual: "実請求なし",
    no_estimate: "見積りなし"
  }.freeze

  # 突合が完了していない判定（結論の文言を「すべて閾値内」にしない）。
  UNRESOLVED_STATUSES = %i[no_actual no_estimate].freeze

  # 請求 CSV の 1 行（1 モデル × 1 期間）。
  InvoiceRow = Struct.new(
    :line, :period, :model_name, :input_tokens, :output_tokens, :actual_usd,
    keyword_init: true
  )

  # 1 モデルぶんの突合結果。`actual_usd` が nil なら実請求の行が無い。
  #
  # `model` は解決できた AiModel（見つからなければ nil）、`breakdown` は
  # そのモデルの実請求を請求 CSV の行（期間）ごとに割った内訳。
  Comparison = Struct.new(
    :label, :estimated_usd, :actual_usd,
    :estimated_input_tokens, :actual_input_tokens,
    :estimated_output_tokens, :actual_output_tokens,
    :status, :model, :breakdown, keyword_init: true
  ) do
    # 見積りが実請求より何 % 多いか（負なら見積り不足）。
    # 実請求が 0、または見積りが無いときは率を出さない。
    def diff_pct
      BillingInvoiceReconciliation.diff_pct(estimated_usd, actual_usd)
    end

    def over?
      status == :over
    end

    def status_label
      STATUS_LABELS.fetch(status, status.to_s)
    end
  end

  Result = Struct.new(
    :from, :to, :threshold_pct, :comparisons, :total, :notes,
    :invoice_range, :invoice_row_count,
    keyword_init: true
  ) do
    def over_threshold?
      comparisons.any?(&:over?) || !!total&.over?
    end

    # 突合できなかった行（実請求なし・見積りなし）が残っているか。
    def unresolved?
      (comparisons + [total]).compact.any? { |row| UNRESOLVED_STATUSES.include?(row.status) }
    end
  end

  module_function

  # @param report [BillingUsageReport::Report] 集計済みの利用記録
  # @param invoice_rows [Array<InvoiceRow>] 請求 CSV の行
  # @param threshold_pct [Numeric] 變動を許す差（%）。これを超えたら :over
  # @param ai_models [Array<AiModel>, nil] モデル名の解決に使う（既定は全件）
  # @return [Result]
  def compare(report:, invoice_rows:, threshold_pct: DEFAULT_THRESHOLD_PCT, ai_models: nil)
    threshold = validate_threshold(threshold_pct)
    models = ai_models || AiModel.includes(:ai_provider).to_a
    named, manual = invoice_rows.partition { |row| row.model_name.present? }

    comparisons = named
                  .group_by { |row| resolve_model(row.model_name, models) || row.model_name.strip }
                  .map { |key, rows| build_comparison(report, key, rows, threshold) }
    comparisons += missing_invoice_rows(report, comparisons) if manual.empty?

    Result.new(
      from: report.from,
      to: report.to,
      threshold_pct: threshold,
      comparisons: comparisons.sort_by { |row| [-row.actual_usd.to_d, row.label] },
      total: build_total(report, invoice_rows, manual, comparisons, threshold),
      notes: build_notes(report, invoice_rows),
      invoice_range: invoice_range(invoice_rows),
      invoice_row_count: invoice_rows.size
    )
  end

  # 請求 CSV の文字列を読む。
  #
  # @param text [String] CSV 全体
  # @param source [String] エラー表示に使う名前
  # @return [Array<InvoiceRow>]
  def parse(text, source: "請求 CSV")
    body = strip_bom(text.to_s)
    raise ParseError, "#{source} が空です" if body.strip.empty?

    table = CSV.parse(body, headers: true)
    map = header_map(table.headers, source)
    rows = []
    table.each_with_index do |row, index|
      invoice_row = build_invoice_row(row, map, index + 2, source)
      rows << invoice_row if invoice_row
    end
    raise ParseError, "#{source} にデータ行がありません" if rows.empty?

    rows
  rescue CSV::MalformedCSVError => e
    raise ParseError, "#{source} の解析に失敗しました: #{e.message}"
  end

  # 見積りから請求 CSV の雛形を作る（期間とモデルの行だけを埋める）。
  #
  # @param report [BillingUsageReport::Report]
  # @return [String] CSV 全体
  def template(report)
    period = "#{report.from.iso8601}..#{report.to.iso8601}"
    rows = report.model_rows.map do |row|
      [period, row.model&.model_id.to_s, row.input_tokens, row.output_tokens, nil]
    end
    CSV.generate do |csv|
      csv << HEADER
      rows.each { |row| csv << row }
    end
  end

  # 1 行ぶんの突合。`key` は解決済みの AiModel か、見つからなかったモデル名。
  def build_comparison(report, key, rows, threshold)
    model = key.is_a?(AiModel) ? key : nil
    usage = model && report.model_rows.find { |row| row.model&.id == model.id }
    estimated_usd = usage&.cost_cents && usage.cost_cents / 100
    actual_usd = rows.sum { |row| row.actual_usd.to_d }

    Comparison.new(
      label: model ? BillingUsageReport.model_label(model) : key.to_s,
      estimated_usd: estimated_usd,
      actual_usd: actual_usd,
      estimated_input_tokens: usage&.input_tokens,
      actual_input_tokens: sum_or_nil(rows.map(&:input_tokens)),
      estimated_output_tokens: usage&.output_tokens,
      actual_output_tokens: sum_or_nil(rows.map(&:output_tokens)),
      status: status_for(estimated_usd, actual_usd, threshold),
      model: model,
      breakdown: breakdown(report, model, rows)
    )
  end

  # 利用記録にあるが請求 CSV に無いモデル（突合漏れの可視化）。
  def missing_invoice_rows(report, comparisons)
    invoiced = comparisons.filter_map { |row| row.label if row.actual_usd }
    report.model_rows.reject { |row| invoiced.include?(row.label) }.map do |row|
      Comparison.new(
        label: row.label,
        estimated_usd: row.cost_cents && row.cost_cents / 100,
        actual_usd: nil,
        estimated_input_tokens: row.input_tokens,
        estimated_output_tokens: row.output_tokens,
        status: :no_actual,
        model: row.model,
        breakdown: []
      )
    end
  end

  def build_total(report, invoice_rows, manual, comparisons, threshold)
    totals = report.totals
    # 利用記録が 0 件のときの「見積り 0」は、計算結果の 0 ではなく「見積りが
    # 無い」。差 -100% として出すと原因を見誤るので nil（見積りなし）にする。
    estimated_usd = report.empty? ? nil : totals.cost_cents && totals.cost_cents / 100
    actual_usd = manual.any? ? manual.sum { |row| row.actual_usd.to_d } : total_actual(comparisons)

    Comparison.new(
      label: manual.any? ? MANUAL_TOTAL_LABEL : TOTAL_LABEL,
      estimated_usd: estimated_usd,
      actual_usd: actual_usd,
      estimated_input_tokens: totals.input_tokens,
      actual_input_tokens: sum_or_nil(invoice_rows.map(&:input_tokens)),
      estimated_output_tokens: totals.output_tokens,
      actual_output_tokens: sum_or_nil(invoice_rows.map(&:output_tokens)),
      status: status_for(estimated_usd, actual_usd, threshold)
    )
  end

  def total_actual(comparisons)
    actuals = comparisons.map(&:actual_usd)
    return nil if actuals.empty? || actuals.any?(&:nil?)

    actuals.sum { |value| value.to_d }
  end

  def build_notes(report, invoice_rows = [])
    notes = []
    notes << "対象期間の利用記録が 0 件です（usage_records が空。期間と記録の有無を確認）" if report.empty?
    if report.stored_shortfall?
      notes << "保存値 cost_cents の合計が再計算値より少ない（#94 以前の切り捨て行）。" \
               "突合には再計算値を使った。"
    end
    if report.totals.unpriced_labels.any?
      notes << "単価未設定のモデルがある: #{report.totals.unpriced_labels.join('、')}"
    end
    notes.concat(period_notes(report, invoice_rows))
    notes.concat(column_notes(invoice_rows))
    notes
  end

  # 請求 CSV の期間と対象期間のずれ。期間の取り違えは差の原因になるので、
  # モデル別の差とは別に必ず出す（読めない期間は何も言わない）。
  def period_notes(report, invoice_rows)
    from, to = invoice_range(invoice_rows)
    return [] if from.nil?

    period = "対象期間（#{report.from} 〜 #{report.to}）"
    if to < report.from || from > report.to
      ["請求 CSV の期間（#{from} 〜 #{to}）が#{period}の外です。期間の取り違えを確認してください"]
    elsif from > report.from || to < report.to
      ["請求 CSV の期間（#{from} 〜 #{to}）が#{period}を覆っていません（部分的な突合として扱う）"]
    else
      []
    end
  end

  # 列が欠けている行の扱いを黙って変えないための注記。
  def column_notes(invoice_rows)
    notes = []
    without_period = invoice_rows.count { |row| row.period.blank? }
    if without_period.positive?
      notes << "請求 CSV の期間が空の行が #{without_period} 行あります（期間での切り分けはしない）"
    end
    without_tokens = invoice_rows.count { |row| row.input_tokens.nil? && row.output_tokens.nil? }
    if without_tokens.positive?
      notes << "請求 CSV の input/output_tokens が空の行が #{without_tokens} 行あります" \
               "（金額だけを突合する）"
    end
    notes
  end

  # 請求 CSV 全体の期間（最も早い開始日と最も遅い終了日）。
  def invoice_range(invoice_rows)
    dates = invoice_rows.flat_map { |row| period_dates(row.period) }
    return [nil, nil] if dates.empty?

    dates.minmax
  end

  # 「2026-10」「2026-10-01」「2026-10-01..2026-10-31」から期間の両端を読む。
  # 読めない値は空配列（切り分けをしないだけで、突合は続ける）。
  def period_dates(text)
    value = text.to_s
    return [] if value.strip.empty?

    value.scan(/(\d{4})-(\d{2})(?:-(\d{2}))?/).flat_map do |year, month, day|
      if day
        [Date.new(year.to_i, month.to_i, day.to_i)]
      else
        first = Date.new(year.to_i, month.to_i, 1)
        [first, first.end_of_month.to_date]
      end
    end
  rescue Date::Error
    []
  end

  # 差が出たモデルを、請求 CSV の行（期間）ごとに分解する（#122 の切り分け）。
  #
  # 見積りは `report.cells`（日 × モデル）を請求行の期間で切り出して足す。
  # モデル単位の見積りしか無いため、まず期間で割って「どの期間がずれたか」を
  # 見えるようにする。
  #
  # @return [Array<Breakdown>]
  def breakdown(report, model, rows)
    rows.map do |row|
      Breakdown.new(
        line: row.line,
        period: row.period,
        estimated_usd: model && estimate_between(report, model, row.period),
        actual_usd: row.actual_usd
      )
    end
  end

  def estimate_between(report, model, period_text)
    dates = period_dates(period_text)
    return nil if dates.empty?

    from = dates.min.iso8601
    to = dates.max.iso8601
    cells = report.cells.select do |cell|
      cell.model&.id == model.id && cell.date.to_s.between?(from, to)
    end
    return nil if cells.empty? || cells.any? { |cell| cell.cost_cents.nil? }

    cells.sum(BigDecimal("0")) { |cell| cell.cost_cents.to_d } / 100
  end

  # 見積りが実請求より何 % 多いか（負なら見積り不足）。
  # 実請求が 0、または見積りが無いときは率を出さない（ゼロ除算・誤解を避ける）。
  def diff_pct(estimated_usd, actual_usd)
    return nil if estimated_usd.nil? || actual_usd.nil? || actual_usd.to_d.zero?

    ((estimated_usd.to_d - actual_usd.to_d) / actual_usd.to_d * 100).round(2)
  end

  # --- CSV 読み取り ---------------------------------------------------------

  def build_invoice_row(row, map, line, source)
    values = map.transform_values { |header| row[header].to_s.strip.presence }
    return nil if values.values.all?(&:nil?)

    InvoiceRow.new(
      line: line,
      period: values[:period],
      model_name: values[:model],
      input_tokens: parse_integer(values[:input_tokens], "input_tokens", line, source),
      output_tokens: parse_integer(values[:output_tokens], "output_tokens", line, source),
      actual_usd: parse_amount(values[:actual_usd], line, source)
    )
  end

  def header_map(headers, source)
    raise ParseError, "#{source} に見出し行がありません" if headers.blank?

    map = {}
    headers.each do |header|
      field = field_for(header)
      map[field] = header if field
    end
    return map if map.key?(:actual_usd)

    raise ParseError, missing_amount_message(headers, source)
  end

  # 列が無いときは「何が足りないか」と「実際に何が来たか」を並べる
  # （エクスポートの列名が違うときに、リネームだけで済むと分かるように）。
  def missing_amount_message(headers, source)
    found = headers.map { |header| header.to_s.strip.presence || "(空)" }.join(", ")
    "#{source} に「実請求額」の列がありません（USD で記入する列）。" \
      "必要な見出し: #{HEADER.join(' / ')}。" \
      "「実請求額」の別名: #{HEADER_ALIASES.fetch(:actual_usd).join(' / ')}。" \
      "見つかった見出し: #{found}"
  end

  def field_for(header)
    key = canonical(header)
    HEADER_ALIASES.each { |field, names| return field if names.include?(key) }
    nil
  end

  def canonical(value)
    value.to_s.strip.downcase.gsub(/[\s\u3000_]/, "")
  end

  def parse_amount(value, line, source)
    text = value.to_s.strip
    if text.empty?
      raise ParseError, "#{source} #{line} 行目の実請求額が空です（USD で記入してください）"
    end

    if text.match?(/[¥￥円]/)
      raise ParseError,
            "#{source} #{line} 行目の実請求額に円が入っています。USD で記入してください: #{text}"
    end

    BigDecimal(text.delete("$,\s"))
  rescue ArgumentError
    raise ParseError, "#{source} #{line} 行目の実請求額を数値として読めません: #{text}"
  end

  def parse_integer(value, name, line, source)
    text = value.to_s.strip.delete(",")
    return nil if text.empty?

    Integer(text, 10)
  rescue ArgumentError
    raise ParseError, "#{source} #{line} 行目の#{name}を整数として読めません: #{value}"
  end

  def strip_bom(text)
    text.delete_prefix(UTF8_BOM)
  end

  # --- モデル名の解決 -------------------------------------------------------

  def resolve_model(name, models)
    normalized = name.to_s.strip.downcase
    return nil if normalized.empty?

    # 雛形（`lamprey:billing:invoice_template`）は `OpenAI/gpt-4.1` の形で
    # 出力する（`BillingUsageReport.model_label`）。そのまま戻すと model_id と
    # 一致せず「見積りなし」になるため、provider 付きのラベルも受ける（Issue #122）。
    bare = normalized.split("/").last.to_s
    [normalized, bare].uniq.reject(&:empty?).each do |candidate|
      exact = models.find { |model| model.model_id.to_s.downcase == candidate }
      return exact if exact
    end

    exact = models.find do |model|
      BillingUsageReport.model_label(model).to_s.downcase == normalized
    end
    return exact if exact

    prefix = "#{bare}-"
    matches = models.select do |model|
      candidate = model.model_id.to_s.downcase
      !candidate.empty? && prefix.start_with?("#{candidate}-")
    end
    matches.max_by { |model| model.model_id.to_s.length }
  end

  # --- 差の判定 -------------------------------------------------------------

  def status_for(estimated_usd, actual_usd, threshold)
    return :no_actual if actual_usd.nil?
    return :no_estimate if estimated_usd.nil?

    actual = actual_usd.to_d
    if actual.zero?
      return estimated_usd.to_d.zero? ? :ok : :over
    end

    (estimated_usd.to_d - actual).abs / actual * 100 > threshold ? :over : :ok
  end

  def validate_threshold(value)
    threshold = value.is_a?(Numeric) ? value.to_d : parse_threshold(value)
    if !threshold.finite? || !threshold.positive?
      raise ArgumentError, "閾値は正の数で指定してください: #{value}"
    end

    threshold
  end

  def parse_threshold(value)
    BigDecimal(value.to_s.strip)
  rescue ArgumentError, TypeError
    raise ArgumentError, "閾値を数値として読めません: #{value}（例: 10）"
  end

  def sum_or_nil(values)
    return nil if values.empty? || values.any?(&:nil?)

    values.sum
  end
end
