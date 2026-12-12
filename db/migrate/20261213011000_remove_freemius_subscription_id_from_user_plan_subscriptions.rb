# frozen_string_literal: true

# 課金を Stripe に統一した（Issue #168）ため、Freemius のサブスクリプション ID を
# 保持していた列を削除する（Issue #180）。
#
# 集客前・契約者 0 名・実入金なしなのでデータ移行は不要。過去の決済履歴は
# `credit_transactions.metadata`（文字列）に残っており、この列には依存しない。
class RemoveFreemiusSubscriptionIdFromUserPlanSubscriptions < ActiveRecord::Migration[8.1]
  def change
    remove_index :user_plan_subscriptions, :freemius_subscription_id
    remove_column :user_plan_subscriptions, :freemius_subscription_id, :string
  end
end
