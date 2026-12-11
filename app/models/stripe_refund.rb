class StripeRefund < ApplicationRecord
  # 1 回の返金要求 = 1 行。
  #   pending   — Stripe 呼び出し中（この段階で落ちたら要確認）
  #   succeeded — 返金完了
  #   failed    — Stripe がエラーを返した（error_code / error_message を参照）
  STATUSES = %w[pending succeeded failed].freeze

  belongs_to :stripe_payment, optional: true

  validates :stripe_payment_id, presence: true
  validates :status, inclusion: { in: STATUSES }

  # 管理者の確認が必要な返金（失敗・中断）。
  scope :unsuccessful, -> { where(status: %w[pending failed]) }
  scope :succeeded, -> { where(status: "succeeded") }

  def succeeded?
    status == "succeeded"
  end

  def pending?
    status == "pending"
  end

  def failed?
    status == "failed"
  end
end
