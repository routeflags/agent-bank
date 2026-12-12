# frozen_string_literal: true

# 月額プランの原価・粗利・付与率の感度を計算する（Issue #188）。
#
# 前提（呼び出し側が出力に印字する）:
#   * 1 クレジット = 1 円（ウォレットは円建て、消費は `charge_cents`）
#   * 消費時の請求額 = 出品単価（円 / 100 万トークン）× トークン数
#   * 原価 = プロバイダー単価（USD / 1,000 トークン）× トークン数 × 為替
#
# したがって「1 クレジットあたりの原価」k は、観測した入出力比で混ぜた
# 100 万トークンあたり原価（円）を出品単価で割った比になる。k はモデルと
# 出品単価だけで決まり、過去の `charge_cents`（#94 以前の 0 円請求が混ざる）
# には依存しない。
#
# 原価はプラットフォームが負担し、消費されたクレジットはプラットフォーム
# 手数料（`payment_settings.platform_commission_rate`）を引いて出品者へ渡る。
# 入金には決済手数料（Stripe）がかかる。したがってプラットフォームの現金収支は
#
#   P×(1 − f/100) − C×(1 − c/100) − C×k
#
# （P = 月額、C = P × 付与率 / 100、c = プラットフォーム手数料率、
#   f = 決済手数料率、k = 1 クレジットあたり原価）。付与率が 100% を超えると、
# その分のクレジットは現金で裏付の無い値引きになる。そこで「売上 − 原価」の
# 粗利と、上の現金収支（プラットフォーム粗利）を別物として両方出す。
#
# 決済手数料 `f` の既定は 0（未考慮）。Stripe の国内カードは 3.6% だが、
# 料率は契約で変わりうるのでコードに埋めず、呼び出し側（Rake の
# `PAYMENT_FEE_PCT`）が渡す。
module BillingPlanMargin
  DEFAULT_GRANT_RATES = (100..150).step(5).to_a.freeze

  Margin = Struct.new(
    :name, :price_cents, :credit_rate_percent, :credits,
    :provider_cost_yen, :seller_payout_yen,
    :gross_profit_yen, :gross_margin_pct,
    :platform_profit_yen, :platform_margin_pct,
    keyword_init: true
  )

  module_function

  # 観測した入出力比で混ぜた「100 万トークンあたり」の原価（円）。
  #
  # @param fx_rate [Numeric] 1 USD = 何円
  # @return [BigDecimal, nil] 単価未設定・トークン 0 は nil
  def cost_per_million_yen(model:, input_tokens:, output_tokens:, fx_rate:)
    return nil unless model&.cost_per_1k_input && model.cost_per_1k_output

    tokens = input_tokens.to_i + output_tokens.to_i
    return nil if tokens <= 0

    usd = (BigDecimal(input_tokens.to_s) * BigDecimal(model.cost_per_1k_input.to_s) +
           BigDecimal(output_tokens.to_s) * BigDecimal(model.cost_per_1k_output.to_s)) / 1000
    (usd / tokens * 1_000_000 * BigDecimal(fx_rate.to_s)).round(2)
  end

  # 1 クレジットあたりの原価（円）。= 原価率（原価 / 売上）。
  #
  # @return [BigDecimal, nil] 出品単価が 0 以下なら nil
  def cost_per_credit(unit_price_yen_per_million:, cost_per_million_yen:)
    return nil if cost_per_million_yen.nil?

    unit_price = BigDecimal(unit_price_yen_per_million.to_s)
    return nil unless unit_price.positive?

    (BigDecimal(cost_per_million_yen.to_s) / unit_price).round(4)
  end

  # 1 本ぶんの損益（付与クレジットを全部使ったと仮定）。
  #
  # 付与クレジットは `MonthlyPlan#credit_cents_for` と同じく切り捨てる
  # （`credits`）。
  #
  # @param commission_percent [Numeric] プラットフォーム手数料率（消費額に占める）
  # @param payment_fee_percent [Numeric] 入金にかかる決済手数料率（既定 0）
  # @return [Margin]
  def margin(name:, price_cents:, credit_rate_percent:, cost_per_credit:,
             commission_percent:, payment_fee_percent: 0)
    price = BigDecimal(price_cents.to_s)
    rate = BigDecimal(credit_rate_percent.to_s)
    commission = BigDecimal(commission_percent.to_s)
    payment_fee = (price * BigDecimal(payment_fee_percent.to_s) / 100).round(2)
    credits = (price * rate / 100).floor

    provider_cost = (credits * cost_per_credit).round(2)
    seller_payout = (credits * (BigDecimal(1) - commission / 100)).round(2)
    gross_profit = (price - provider_cost).round(2)
    platform_profit = (price - payment_fee - provider_cost - seller_payout).round(2)

    Margin.new(
      name: name,
      price_cents: price_cents,
      credit_rate_percent: credit_rate_percent,
      credits: credits,
      provider_cost_yen: provider_cost,
      seller_payout_yen: seller_payout,
      gross_profit_yen: gross_profit,
      gross_margin_pct: percent(gross_profit, price),
      platform_profit_yen: platform_profit,
      platform_margin_pct: percent(platform_profit, price)
    )
  end

  # 付与率を振ったときの損益（感度分析）。
  #
  # @return [Array<Margin>]
  def sensitivity(price_cents:, cost_per_credit:, commission_percent:,
                  grant_rates: DEFAULT_GRANT_RATES, payment_fee_percent: 0)
    grant_rates.map do |rate|
      margin(name: nil, price_cents: price_cents, credit_rate_percent: rate,
             cost_per_credit: cost_per_credit, commission_percent: commission_percent,
             payment_fee_percent: payment_fee_percent)
    end
  end

  # 粗利が 0 になる付与率（%）。これを超えると売上 < トークン原価になる。
  #
  # @return [Integer, nil] k が 0 以下なら上限は無い（nil）
  def max_grant_rate(cost_per_credit:)
    return nil if cost_per_credit.nil? || !cost_per_credit.to_d.positive?

    (BigDecimal(100) / cost_per_credit.to_d).floor
  end

  # 付与クレジットのうち何割を使うと現金収支が 0 になるか（%）。
  #
  # 消費率 m（付与クレジットのうち実際に使われた割合）の現金収支は
  # `P×(1−f) − m×C×(1−c+k)`。これが 0 になる m は
  #
  #   m* = P×(1−f/100) / (C×(1 − c/100 + k))
  #
  # この値より使われると赤字、少なければ黒字。すなわち「全消費前提の損益」は
  # 最も悪い場合で、実際の損益は消費率で決まる。
  #
  # @return [BigDecimal, nil] 割合を出せないとき（C=0・原価率なし）は nil
  def break_even_consumption_pct(price_cents:, credit_rate_percent:, cost_per_credit:,
                                 commission_percent:, payment_fee_percent: 0)
    price = BigDecimal(price_cents.to_s)
    credits = (price * BigDecimal(credit_rate_percent.to_s) / 100).floor
    return nil if cost_per_credit.nil? || credits.zero?

    numerator = price * (BigDecimal(1) - BigDecimal(payment_fee_percent.to_s) / 100)
    denominator = credits * (BigDecimal(1) - BigDecimal(commission_percent.to_s) / 100 +
                             cost_per_credit.to_d)
    return nil unless denominator.positive?

    (numerator / denominator * 100).round(1)
  end

  # プラットフォーム粗利が 0 になる付与率（%）。
  #
  # プラットフォームの現金収支は「P×(1−f) − 出品者支払 C×(1−c) − 原価 C×k」
  # （C = P × 付与率 / 100）。これが 0 になる付与率は
  # `100 × (1 − f/100) / (1 − c/100 + k)`。粗利の上限（100/k）より必ず小さい。
  #
  # @return [Integer, nil] k が 0 以下なら nil（上限なし）
  def max_grant_rate_for_commission(cost_per_credit:, commission_percent:,
                                    payment_fee_percent: 0)
    return nil if cost_per_credit.nil? || !cost_per_credit.to_d.positive?

    denominator = BigDecimal(1) - BigDecimal(commission_percent.to_s) / 100 + cost_per_credit.to_d
    numerator = BigDecimal(100) * (BigDecimal(1) - BigDecimal(payment_fee_percent.to_s) / 100)
    (numerator / denominator).floor
  end

  def percent(part, base)
    return nil if base.nil? || !base.to_d.positive?

    (part.to_d / base.to_d * 100).round(1)
  end

  # 為替レートの厳密な読み取り（正の有限値のみ）。
  def fx_rate(value)
    rate = parse_decimal(value)
    return rate if rate.finite? && rate.positive?

    raise ArgumentError, "為替レートは正の数で指定してください: #{value}"
  end

  def parse_decimal(value)
    BigDecimal(value.to_s.strip)
  rescue ArgumentError, TypeError
    raise ArgumentError, "数値を読み取れません: #{value}"
  end
end
