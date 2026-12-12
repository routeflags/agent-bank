# frozen_string_literal: true

# == Schema Information
#
# Table name: wallet_topup_attempts
#
#  id                         :bigint           not null, primary key
#  wallet_id                  :bigint           not null
#  person_id                  :string(22)       not null
#  community_id               :integer          not null
#  stripe_checkout_session_id :string(255)
#  stripe_payment_intent_id   :string(255)
#  amount_cents               :bigint           not null
#  amount_total_cents         :bigint
#  currency                   :string(255)      not null, default("JPY")
#  status                     :string(255)      not null, default("pending")
#  error_message              :string(255)
#  credited_transaction_id    :bigint
#  created_at                 :datetime         not null
#  updated_at                 :datetime         not null
#
# Indexes
#
#  index_wallet_topup_attempts_on_stripe_checkout_session_id  (stripe_checkout_session_id) UNIQUE
#  index_wallet_topup_attempts_on_status                      (status)
#  index_wallet_topup_attempts_on_person_id_and_created_at    (person_id,created_at)
#

# Stripe Checkout によるウォレットチャージの試行記録（Issue #178）。
#
# 1 行 = 1 Checkout Session。Webhook は `stripe_checkout_session_id` でこの行を
# 引き、次の 3 つを判定する:
#   - 自アプリが作ったセッションかどうか
#   - リクエスト時の金額と Stripe の `amount_total` が一致するか
#   - 既に加算済みか（再送対策）
#
# 残高の台帳は `credit_transactions` が持つ。このモデルは「決済試行の監査」
# であり、残高の正ではない。
class WalletTopupAttempt < ApplicationRecord
  STATUSES = %w[pending paid expired amount_mismatch failed].freeze

  belongs_to :wallet
  belongs_to :person
  belongs_to :community

  validates :amount_cents, presence: true,
                           numericality: { only_integer: true,
                                           greater_than_or_equal_to: 0 }
  validates :currency, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :stripe_checkout_session_id, uniqueness: true, allow_nil: true

  # 加算済みか。Webhook 再送で二重加算しないための一次判定。
  def paid?
    status == "paid"
  end

  # 加算に成功したことを記録する。
  #
  # 既に `credited_transaction_id` がある場合（再送・重複検知）は nil で
  # 上書きしない（監査リンクを消さない）。
  #
  # @param amount_total_cents [Integer] Stripe の amount_total
  # @param payment_intent_id [String, nil] 監査用の PaymentIntent ID
  # @param transaction_id [Integer, nil] 作成された credit_transactions.id
  def mark_paid!(amount_total_cents:, payment_intent_id: nil, transaction_id: nil)
    update!(
      status: "paid",
      amount_total_cents: amount_total_cents,
      stripe_payment_intent_id: payment_intent_id.presence || stripe_payment_intent_id,
      credited_transaction_id: transaction_id.presence || credited_transaction_id,
      error_message: nil
    )
  end

  # 金額または通貨が食い違っていたことを記録する（加算しない）。
  #
  # 例外は投げない。投げると Stripe が無期限に再送して
  # stripe_webhook_events が failed のまま溜まる。自動再試行で解決する事象では
  # なく、運用がこの status を見て確認する。
  def mark_amount_mismatch!(amount_total_cents:, currency:, message:)
    update!(
      status: "amount_mismatch",
      amount_total_cents: amount_total_cents,
      currency: currency.presence || self.currency,
      error_message: message.to_s.truncate(255)
    )
  end

  # Checkout Session が期限切れになった（加算しない）。
  #
  # `pending` のときだけ遷移させる。失敗・不一致の記録を上書きしない
  # （運用が原因を追えなくなるため）。
  def mark_expired!
    return unless status == "pending"

    update!(status: "expired")
  end

  # 加算できなかった（wallet/person の消失など、アプリ側の異常）。
  def mark_failed!(message)
    update!(status: "failed", error_message: message.to_s.truncate(255))
  end
end
