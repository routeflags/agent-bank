# frozen_string_literal: true

# Issue #179: 月額プランの定義。
#
# 月額プランは「継続課金でウォレットにクレジットを補充する」仕組みで、出品
# （ペルソナ）には紐付かない。Stripe 側の Product / Price は参照
# （stripe_product_id / stripe_price_id）だけを保持し、金額・付与率の正は
# このテーブルに置く（管理画面で編集できるようにするため）。
#
# price_cents / credit_rate_percent は「円」と「%」。JPY はゼロ小数通貨なので
# Stripe の unit_amount と price_cents は 1:1 で対応する。
class CreateMonthlyPlans < ActiveRecord::Migration[8.1]
  def change
    create_table :monthly_plans do |t|
      t.integer :community_id, null: false
      t.string :name, null: false
      t.text :description

      # 月額（円）。credit_rate_percent は付与率（%。100 = 同額、110 = 10% 増し）。
      t.bigint :price_cents, null: false
      t.integer :credit_rate_percent, null: false, default: 100

      # Stripe の Product（prod_...）と Price（price_...）。
      # 制限キー（rk_live_）では作成権限が足りないことがあるため、どちらも
      # NULL 許容にし、ダッシュボードで作った Price ID を手入力できるようにする。
      t.string :stripe_product_id
      t.string :stripe_price_id

      # active = false は「新規受付停止」。既存契約は継続する。
      t.boolean :active, null: false, default: true
      t.integer :position, null: false, default: 0

      t.timestamps

      t.index %i[community_id active position]
      t.index %i[community_id name], unique: true
    end
  end
end
