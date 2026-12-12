# frozen_string_literal: true

# 月額プラン画面の表示ヘルパー（Issue #179）。
#
# 金額は JPY（ゼロ小数通貨）なので「円」を整数のまま 3 桁区切りで見せる。
module MonthlyPlansHelper
  # @param cents [Numeric] 円
  # @return [String] 例: "¥1,100"
  def money_label(cents)
    "¥#{number_with_delimiter(cents.to_i)}"
  end

  # 契約状態の表示名（I18n が無ければ生の status を返す）。
  def monthly_plan_status_label(subscription)
    key = "monthly_plans.statuses.#{subscription.status}"
    I18n.t(key, default: subscription.status.to_s)
  end
end
