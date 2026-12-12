# frozen_string_literal: true

# `usage_records` を期間で集計する読み取り専用のレポート（Issue #122 / #188）。
#
# 集計の軸は 3 つで、どれも同じ 1 クエリ（モデル × 日）から作る。
#
#   model_rows — モデル別
#   day_rows   — 日別
#   cells      — 日 × モデル（CSV の 1 行）
#
# 原価は 2 通り出す:
#
#   stored_cost_cents — 保存済みの `usage_records.cost_cents` の合計
#   cost_cents        — 現在の `ai_models` 単価でトークン数から計算し直した値
#
# 保存値だけに頼らないのは、#94（原価の小数化）より前の行が `to_i` で 0 に
# 潰れているため。突合（#122）と原価率（#188）は再計算値を使う。再計算は
# 「集計後のトークン数 × 単価」で行う（1 行ずつ丸めると行数ぶんの端数が
# 積み上がり、プロバイダーの請求額と比べにくくなる）。
#
# `cost_cents` が nil の行は単価未設定（無料ではなく「算出できない」）。
# 日付は UTC（`DATE(created_at)` と既定の `Time.zone` に一致）。
module BillingUsageReport
  DAY_SQL = "DATE(usage_records.created_at)"
  UNKNOWN_MODEL_LABEL = "（モデル不明）"

  # 生の集計行（モデル × 日）。
  Fact = Struct.new(
    :model_id, :date, :runs, :input_tokens, :output_tokens,
    :stored_cost_cents, :charge_cents,
    keyword_init: true
  )

  # モデル別の集計行。
  Row = Struct.new(
    :model, :runs, :input_tokens, :output_tokens,
    :stored_cost_cents, :cost_cents, :charge_cents,
    keyword_init: true
  ) do
    def total_tokens
      input_tokens + output_tokens
    end

    def priced?
      !cost_cents.nil?
    end

    def label
      BillingUsageReport.model_label(model)
    end
  end

  # 日別の集計行。
  DayRow = Struct.new(
    :date, :runs, :input_tokens, :output_tokens,
    :stored_cost_cents, :cost_cents, :charge_cents,
    keyword_init: true
  ) do
    def total_tokens
      input_tokens + output_tokens
    end
  end

  # 日 × モデルの集計行（CSV の 1 行）。
  Cell = Struct.new(
    :date, :model, :runs, :input_tokens, :output_tokens,
    :stored_cost_cents, :cost_cents, :charge_cents,
    keyword_init: true
  ) do
    def total_tokens
      input_tokens + output_tokens
    end

    def label
      BillingUsageReport.model_label(model)
    end
  end

  # 期間全体の合計。単価未設定のモデルが 1 つでもあれば `cost_cents` は nil
  # （一部だけ足した値を「合計」として出さない）。
  Totals = Struct.new(
    :runs, :input_tokens, :output_tokens, :stored_cost_cents, :cost_cents,
    :charge_cents, :unpriced_labels,
    keyword_init: true
  ) do
    def total_tokens
      input_tokens + output_tokens
    end

    def priced?
      !cost_cents.nil?
    end
  end

  # 期間ぶんの集計結果。クエリは生成時 1 回だけ。
  class Report
    attr_reader :from, :to, :facts

    def initialize(from:, to:, facts:)
      @from = from
      @to = to
      @facts = facts
    end

    def empty?
      facts.empty?
    end

    def model_rows
      @model_rows ||= facts
                      .group_by(&:model_id)
                      .map { |model_id, group| build_row(model_for(model_id), group) }
                      .sort_by { |row| [-row.runs, row.label] }
    end

    def day_rows
      @day_rows ||= facts
                    .group_by(&:date)
                    .map { |date, group| build_day_row(date, group) }
                    .sort_by(&:date)
    end

    def cells
      @cells ||= facts
                 .map { |fact| build_cell(fact) }
                 .sort_by { |cell| [cell.date, cell.label] }
    end

    def totals
      @totals ||= begin
        rows = model_rows
        unpriced = rows.reject(&:priced?).map(&:label)
        Totals.new(
          runs: rows.sum(&:runs),
          input_tokens: rows.sum(&:input_tokens),
          output_tokens: rows.sum(&:output_tokens),
          stored_cost_cents: rows.sum { |row| row.stored_cost_cents.to_d },
          cost_cents: unpriced.empty? ? rows.sum { |row| row.cost_cents.to_d } : nil,
          charge_cents: rows.sum { |row| row.charge_cents.to_d },
          unpriced_labels: unpriced
        )
      end
    end

    # 保存値が再計算値より小さいか（#94 以前の切り捨て行があるかの目安）。
    def stored_shortfall?
      totals.priced? && totals.stored_cost_cents < totals.cost_cents
    end

    private

    def models
      @models ||= AiModel
                  .where(id: facts.map(&:model_id).compact.uniq)
                  .includes(:ai_provider)
                  .index_by(&:id)
    end

    def model_for(model_id)
      model_id && models[model_id]
    end

    def build_row(model, group)
      input_tokens = group.sum(&:input_tokens)
      output_tokens = group.sum(&:output_tokens)
      Row.new(
        model: model,
        runs: group.sum(&:runs),
        input_tokens: input_tokens,
        output_tokens: output_tokens,
        stored_cost_cents: group.sum { |fact| fact.stored_cost_cents.to_d },
        cost_cents: recomputed_cost(model, input_tokens, output_tokens),
        charge_cents: group.sum { |fact| fact.charge_cents.to_d }
      )
    end

    def build_day_row(date, group)
      DayRow.new(
        date: date,
        runs: group.sum(&:runs),
        input_tokens: group.sum(&:input_tokens),
        output_tokens: group.sum(&:output_tokens),
        stored_cost_cents: group.sum { |fact| fact.stored_cost_cents.to_d },
        # 日別はモデルごとの再計算を足す（モデルを跨いだ単価の平均は取らない）。
        cost_cents: sum_recomputed_costs(group),
        charge_cents: group.sum { |fact| fact.charge_cents.to_d }
      )
    end

    def build_cell(fact)
      Cell.new(
        date: fact.date,
        model: model_for(fact.model_id),
        runs: fact.runs,
        input_tokens: fact.input_tokens,
        output_tokens: fact.output_tokens,
        stored_cost_cents: fact.stored_cost_cents.to_d,
        cost_cents: recomputed_cost(model_for(fact.model_id), fact.input_tokens, fact.output_tokens),
        charge_cents: fact.charge_cents.to_d
      )
    end

    def recomputed_cost(model, input_tokens, output_tokens)
      model&.cost_cents(input_tokens, output_tokens)
    end

    # 1 つでも単価未設定があれば nil（一部だけ足した値を出さない）。
    def sum_recomputed_costs(group)
      costs = group.map do |fact|
        recomputed_cost(model_for(fact.model_id), fact.input_tokens, fact.output_tokens)
      end
      return nil if costs.any?(&:nil?)

      costs.sum(BigDecimal("0"))
    end
  end

  module_function

  # @param from [Date, String] 開始日（含む）
  # @param to [Date, String] 終了日（含む）
  # @return [Report]
  def for_period(from:, to:)
    from_date = to_date(from, "from")
    to_date_value = to_date(to, "to")
    if from_date > to_date_value
      raise ArgumentError, "開始日が終了日より後です: #{from_date} > #{to_date_value}"
    end

    Report.new(
      from: from_date,
      to: to_date_value,
      facts: facts_between(from_date.beginning_of_day, to_date_value.end_of_day)
    )
  end

  # モデル別ラベル（`OpenAI/gpt-4.1`）。
  def model_label(model)
    return UNKNOWN_MODEL_LABEL if model.nil?

    provider = model.ai_provider&.name
    provider.present? ? "#{provider}/#{model.model_id}" : model.model_id.to_s
  end

  # @return [Array<Fact>]
  def facts_between(from_time, to_time)
    UsageRecord
      .where(created_at: from_time..to_time)
      .group(:ai_model_id, Arel.sql(DAY_SQL))
      .order(Arel.sql(DAY_SQL))
      .pluck(
        :ai_model_id,
        Arel.sql(DAY_SQL),
        Arel.sql("COUNT(*)"),
        Arel.sql("SUM(input_tokens)"),
        Arel.sql("SUM(output_tokens)"),
        Arel.sql("SUM(cost_cents)"),
        Arel.sql("SUM(charge_cents)")
      )
      .map { |values| build_fact(values) }
  end

  def build_fact(values)
    model_id, date, runs, input_tokens, output_tokens, stored, charge = values
    Fact.new(
      model_id: model_id,
      date: date.to_s,
      runs: runs.to_i,
      input_tokens: input_tokens.to_i,
      output_tokens: output_tokens.to_i,
      stored_cost_cents: stored.to_d,
      charge_cents: charge.to_d
    )
  end

  # YYYY-MM-DD / YYYY-MM を受ける（YYYY-MM は月初・月末に展開）。
  def to_date(value, name)
    text = value.to_s.strip
    raise ArgumentError, "#{name} が空です" if text.empty?

    if text.match?(/\A\d{4}-\d{2}\z/)
      year, month = text.split("-").map(&:to_i)
      date = Date.new(year, month, 1)
      return name == "to" ? date.end_of_month.to_date : date
    end

    Date.parse(text)
  rescue Date::Error
    raise ArgumentError, "#{name} の日付を解釈できません: #{value}（例: 2026-10-01 / 2026-10）"
  end
end
