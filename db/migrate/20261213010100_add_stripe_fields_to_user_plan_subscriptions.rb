# frozen_string_literal: true

# Issue #179: 月額プラン契約を `user_plan_subscriptions` で表すための追加。
#
# - listing_id を NULL 許容に（月額プランは出品に紐付かない）
# - monthly_plan_id / credit_rate_percent（契約時点の付与率スナップショット）
# - stripe_customer_id（Checkout で作られた Customer を再利用するため）
# - past_due_since / canceled_at / cancel_reason（失敗・解約の監査）
# - stripe_subscription_id を UNIQUE に（同じサブスクの重複行を作らない）
class AddStripeFieldsToUserPlanSubscriptions < ActiveRecord::Migration[8.1]
  def change
    change_column_null :user_plan_subscriptions, :listing_id, true

    change_table :user_plan_subscriptions, bulk: true do |t|
      t.bigint :monthly_plan_id
      t.integer :credit_rate_percent
      t.string :stripe_customer_id
      t.datetime :past_due_since
      t.datetime :canceled_at
      t.string :cancel_reason

      t.index :monthly_plan_id
      t.index :stripe_customer_id
      t.index :past_due_since
    end

    # 既存索引（非 UNIQUE）を張り直す。MySQL の UNIQUE 索引は NULL を複数
    # 許容するので、Stripe と無関係な既存行（stripe_subscription_id = NULL）は
    # 影響を受けない。
    remove_index :user_plan_subscriptions, :stripe_subscription_id
    add_index :user_plan_subscriptions, :stripe_subscription_id, unique: true

    # プラン行が指す定義を消せないようにする（契約中のプランを削除すると
    # 付与額の根拠が消える）。
    add_foreign_key :user_plan_subscriptions, :monthly_plans
  end
end
