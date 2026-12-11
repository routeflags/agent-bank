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
#  refunded_amount_cents               :integer          default(0)
#  payout_blocked_at                   :datetime
#  payout_blocked_reason               :string(255)
#  payout_failed_at                    :datetime
#  payout_error                        :string(255)
#

class StripePayment < ApplicationRecord
  belongs_to :tx,       class_name: 'Transaction', foreign_key: 'transaction_id', inverse_of: :stripe_payments
  belongs_to :payer,    class_name: 'Person',      foreign_key: 'payer_id',       inverse_of: :payer_stripe_payments
  belongs_to :receiver, class_name: 'Person',      foreign_key: 'receiver_id',    inverse_of: :receiver_stripe_payments

  has_many :stripe_refunds, dependent: :destroy

  monetize :sum_cents,        with_model_currency: :currency
  monetize :commission_cents, with_model_currency: :currency
  monetize :fee_cents,        with_model_currency: :currency
  monetize :real_fee_cents,   with_model_currency: :currency, allow_nil: true
  monetize :subtotal_cents,   with_model_currency: :currency
  monetize :buyer_commission_cents, with_model_currency: :currency

  STATUSES = %w(pending paid canceled transfered)
  # 返金できる支払い状態（チャージが作られ代金が引き落とされている）
  REFUNDABLE_STATUSES = %w(paid transfered).freeze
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

  # 返金できる支払いか（チャージが作られ、代金が引かれている状態）。
  # プリオーソリのキャンセル済み（canceled）は返金対象外。
  def refundable?
    stripe_charge_id.present? && %w(paid transfered).include?(status.to_s)
  end

  # チャージバックが未決着か（決着まで Stripe は返金を受け付けない）。
  def unresolved_dispute?
    status = dispute_status.to_s
    status.present? && !RESOLVED_DISPUTE_STATUSES.include?(status)
  end

  # 累計返金額（部分返金を合算）。
  #
  # refunded_amount_cents 導入前（#171 までの charge.refunded のみ）の行は
  # 金額が未設定なので、refunded_at があれば全額返金とみなす。
  def refunded_cents
    amount = refunded_amount_cents.to_i
    return amount if amount.positive?

    refunded_at.present? ? sum_cents.to_i : 0
  end

  # 返金を差し引いた出品者の受け取り分
  # （destination charges の transfer_data.amount と同額）。
  def seller_share_cents
    [sum_cents.to_i - commission_cents.to_i - buyer_commission_cents.to_i, 0].max
  end
  def remaining_refundable_cents
    [sum_cents.to_i - refunded_cents, 0].max
  end

  def fully_refunded?
    sum_cents.to_i.positive? && refunded_cents >= sum_cents.to_i
  end
end
