# frozen_string_literal: true

# Issue #178: Stripe Checkout によるウォレットチャージの試行記録。
#
# 1 行 = 1 Checkout Session。Webhook（checkout.session.completed）は
# `stripe_checkout_session_id` でこの行を引き、
#   - リクエスト時の金額（amount_cents）と Stripe の amount_total を突き合わせる
#   - 自アプリが作ったセッションかどうかを判定する
#   - 加算済みかどうか（status='paid'）を再送に備えて記録する
# ために使う。残高そのものの台帳は credit_transactions が持つ。
class CreateWalletTopupAttempts < ActiveRecord::Migration[8.1]
  def change
    create_table :wallet_topup_attempts do |t|
      t.references :wallet, null: false, foreign_key: true
      t.string :person_id, limit: 22, null: false
      t.integer :community_id, null: false

      # Stripe Checkout Session（cs_...）と PaymentIntent（pi_...）
      t.string :stripe_checkout_session_id
      t.string :stripe_payment_intent_id

      # amount_cents: リクエスト時の金額（円）
      # amount_total_cents: Stripe が返した amount_total（円）
      t.bigint :amount_cents, null: false
      t.bigint :amount_total_cents
      t.string :currency, null: false, default: "JPY"

      # pending / paid / expired / amount_mismatch / failed
      t.string :status, null: false, default: "pending"
      t.string :error_message
      t.bigint :credited_transaction_id

      t.timestamps

      t.index :stripe_checkout_session_id, unique: true
      t.index :status
      t.index %i[person_id created_at]
    end
  end
end
