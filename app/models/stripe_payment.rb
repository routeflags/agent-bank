# == Schema Information
#
# Table name: stripe_payments
#
#  id                                  :bigint           not null, primary key
#  community_id                        :integer
#  transaction_id                      :integer
#  payer_id                            :string(255)
#  receiver_id                         :string(255)
#  status                              :string(255)
#  sum_cents                           :integer
#  commission_cents                    :integer
#  currency                            :string(255)
#  stripe_charge_id                    :string(255)
#  stripe_transfer_id                  :string(255)
#  fee_cents                           :integer
#  real_fee_cents                      :integer
#  subtotal_cents                      :integer
#  transfered_at                       :datetime
#  available_on                        :datetime
#  created_at                          :datetime         not null
#  updated_at                          :datetime         not null
#  buyer_commission_cents              :integer          default(0)
#  stripe_payment_intent_id            :string(255)
#  stripe_payment_intent_status        :string(255)
#  stripe_payment_intent_client_secret :string(255)
#  dispute_status                      :string(255)
#  disputed_at                         :datetime
#  dispute_amount_cents                :integer
#  dispute_reason                      :string(255)
#  refunded_at                         :datetime
#  payout_blocked_at                   :datetime
#  payout_blocked_reason               :string(255)
#  payout_failed_at                    :datetime
#  payout_error                        :string(255)
#

class StripePayment < ApplicationRecord
  belongs_to :tx,       class_name: 'Transaction', foreign_key: 'transaction_id', inverse_of: :stripe_payments
  belongs_to :payer,    class_name: 'Person',      foreign_key: 'payer_id',       inverse_of: :payer_stripe_payments
  belongs_to :receiver, class_name: 'Person',      foreign_key: 'receiver_id',    inverse_of: :receiver_stripe_payments

  monetize :sum_cents,        with_model_currency: :currency
  monetize :commission_cents, with_model_currency: :currency
  monetize :fee_cents,        with_model_currency: :currency
  monetize :real_fee_cents,   with_model_currency: :currency, allow_nil: true
  monetize :subtotal_cents,   with_model_currency: :currency
  monetize :buyer_commission_cents, with_model_currency: :currency

  STATUSES = %w(pending paid canceled transfered)
  # チャージバックがこの決着なら送金してよい（won = 勝訴、warning_closed = 警告で終了）
  RESOLVED_DISPUTE_STATUSES = %w[won warning_closed].freeze
  # 送金が完了しているか、または完了扱いで再送金してはいけないステータス
  PAYOUT_FINISHED_STATUSES = %w[transfered canceled].freeze
  PAYMENT_INTENT_SUCCESS = 'success'.freeze
  PAYMENT_INTENT_REQUIRES_ACTION = 'requires_action'.freeze
  PAYMENT_INTENT_REQUIRES_CAPTURE = 'requires_capture'.freeze
  PAYMENT_INTENT_INVALID = 'invalid'.freeze
  PAYMENT_INTENT_CANCELED = 'canceled'.freeze
  PAYMENT_INTENT_FAILED = 'failed'.freeze

  # 送金が差し止め・失敗したままの支払い（管理者の確認・再実行対象）。
  # 送金済み・キャンセル済みの行は、古いフラグが残っていても対象外にする。
  scope :payout_attention, -> {
    unfinished = where.not(status: PAYOUT_FINISHED_STATUSES)
    unfinished.where.not(payout_blocked_at: nil).or(unfinished.where.not(payout_failed_at: nil))
  }

  def intent?
    stripe_payment_intent_id.present?
  end

  def intent_requires_action?
    intent? && stripe_payment_intent_status == PAYMENT_INTENT_REQUIRES_ACTION
  end
end
