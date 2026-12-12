# frozen_string_literal: true

# == Schema Information
#
# Table name: wallets
#
#  id            :bigint           not null, primary key
#  person_id     :string(22)       not null
#  community_id  :integer          not null
#  balance_cents :decimal(14, 2)   default(0.0), not null
#  currency      :string           default("JPY"), not null
#  created_at    :datetime         not null
#  updated_at    :datetime         not null
#
# Indexes
#
#  index_wallets_on_person_id_and_community_id  (person_id,community_id) UNIQUE
#

class Wallet < ApplicationRecord
  class InsufficientBalanceError < StandardError; end
  class PaymentMethodRequiredError < StandardError; end

  belongs_to :person
  belongs_to :community
  has_many :credit_transactions, dependent: :destroy
  # チャージ試行の監査記録。wallet を消すと外部キーで削除できなくなるため、
  # 台帳と同じく一緒に削除する（Issue #178）。
  has_many :wallet_topup_attempts, dependent: :destroy

  validates :balance_cents, numericality: { greater_than_or_equal_to: 0 }
  validates :currency, presence: true

  # Add funds to this wallet via Stripe.
  #
  # Idempotent per provider payment ID: repeated calls with the same
  # stripe_payment_id / freemius_payment_id credit only once. The check
  # and the credit run inside a row lock so concurrent duplicate
  # deliveries cannot double-credit.
  #
  # ウォレットの通貨は JPY に統一されている（Issue #178）。JPY はゼロ小数通貨
  # なので、`amount_cents` は「円」をそのまま表す（Stripe の `amount` と 1:1）。
  #

  # @param amount_cents [Numeric] amount to credit (positive, yen with up to 2 decimals)
  # @param stripe_payment_id [String, nil] Stripe PaymentIntent ID for audit trail
  # @param freemius_payment_id [String, nil] Freemius payment ID for audit trail
  # @param metadata [Hash] extra audit fields merged into the ledger metadata
  #   (e.g. 月額プランの付与: source / plan_id / subscription_id)
  # @return [CreditTransaction, nil] the created record, or nil if already credited
  def topup!(amount_cents, stripe_payment_id: nil, freemius_payment_id: nil,
             metadata: {})
    transaction do
      lock!
      if already_credited?(stripe_payment_id: stripe_payment_id,
                           freemius_payment_id: freemius_payment_id)
        return nil
      end

      increment!(:balance_cents, amount_cents)
      credit_transactions.create!(
        transaction_type: "topup",
        amount_cents: amount_cents,
        # 呼び出し側の metadata で冪等キーを上書きできないよう、予約キーは
        # 最後にマージする（レビュー指摘 🟢15）。
        metadata: metadata.stringify_keys.merge(
          {
            "stripe_payment_id" => stripe_payment_id,
            "freemius_payment_id" => freemius_payment_id
          }.compact
        ).to_json
      )
    end
  end

  # Reverse a previous top-up (e.g. Freemius payment.refunded).
  # Decrements the balance and records a refund entry atomically.
  # Idempotent per provider payment ID.
  #
  # @param freemius_payment_id [String, nil] Freemius payment ID to reverse
  # @param stripe_payment_id [String, nil] Stripe PaymentIntent ID to reverse
  # @return [CreditTransaction, nil] the refund record, or nil if already reversed / nothing to reverse
  def refund!(freemius_payment_id: nil, stripe_payment_id: nil)
    transaction do
      lock!
      original = find_credited_transaction(
        stripe_payment_id: stripe_payment_id, freemius_payment_id: freemius_payment_id
      )
      return nil unless original
      return nil if refund_recorded?(
        stripe_payment_id: stripe_payment_id, freemius_payment_id: freemius_payment_id
      )

      decrement!(:balance_cents, original.amount_cents.abs)
      credit_transactions.create!(
        transaction_type: "refund",
        amount_cents: -original.amount_cents.abs,
        metadata: {
          stripe_payment_id: stripe_payment_id,
          freemius_payment_id: freemius_payment_id
        }.compact.to_json
      )
    end
  end

  # Whether a top-up with the given provider payment ID was already recorded.
  def already_credited?(stripe_payment_id: nil, freemius_payment_id: nil)
    find_credited_transaction(
      stripe_payment_id: stripe_payment_id, freemius_payment_id: freemius_payment_id
    ).present?
  end

  # Whether a refund for the given provider payment ID was already recorded.
  def refund_recorded?(stripe_payment_id: nil, freemius_payment_id: nil)
    scope = credit_transactions.where(transaction_type: "refund")
    scope = scope_for_provider(scope,
                               stripe_payment_id: stripe_payment_id,
                               freemius_payment_id: freemius_payment_id)
    scope.exists?
  end

  private

  # Exact-match lookup of a top-up by provider payment ID.
  #
  # 件数を絞るため、まず metadata の LIKE で候補を絞ってから JSON をパースして
  # 完全一致を判定する（`refund_recorded?` と同じ手法）。LIKE だけでは
  # "pi_1" が "pi_10" に一致してしまうため、最後は必ず JSON の完全一致で決める。
  def find_credited_transaction(stripe_payment_id: nil, freemius_payment_id: nil)
    ids = [stripe_payment_id, freemius_payment_id].compact.reject(&:blank?)
    return nil if ids.empty?

    conditions = ids.map { "metadata LIKE ?" }.join(" OR ")
    values = ids.map { |id| "%\"#{sanitize_like(id)}\"%" }
    candidates = credit_transactions.where(transaction_type: "topup").where(conditions, *values).to_a

    candidates.find do |tx|
      meta = parse_metadata(tx.metadata)
      (stripe_payment_id.present? && meta["stripe_payment_id"] == stripe_payment_id) ||
        (freemius_payment_id.present? && meta["freemius_payment_id"] == freemius_payment_id)
    end
  end

  def scope_for_provider(scope, stripe_payment_id: nil, freemius_payment_id: nil)
    ids = [stripe_payment_id, freemius_payment_id].compact
    return scope.none if ids.empty?

    conditions = ids.map { |id| "metadata LIKE ?" }.join(" OR ")
    values = ids.map { |id| "%\"#{sanitize_like(id)}\"%" }
    scope.where(conditions, *values)
  end

  def sanitize_like(str)
    str.to_s.gsub(/[\\%_]/) { |m| "\\#{m}" }
  end

  def parse_metadata(raw)
    return {} if raw.blank?

    JSON.parse(raw)
  rescue JSON::ParserError
    {}
  end

  public

  # -- Public wallet operations continue below --

  # Credit seller earnings for a single usage event (Issue #59).
  #
  # Idempotent per UsageRecord: repeated calls with the same usage_record
  # credit only once. The check and the credit run inside a row lock, and a
  # unique index on (transaction_type, reference_type, reference_id) backs
  # the check so concurrent duplicate deliveries cannot double-credit.
  #
  # @param amount_cents [Numeric] amount to credit (positive, yen with up to 2 decimals)
  # @param usage_record [UsageRecord] usage the billed usage this payout belongs to
  # @param listing [Listing, nil] the persona that was used
  # @param breakdown [Hash] charge breakdown (base/fee/payout/tokens)
  # @return [CreditTransaction, nil] the created record, or nil if already credited
  def credit_seller_earning!(amount_cents, usage_record:, listing: nil, breakdown: {})
    return nil if amount_cents.nil? || amount_cents <= 0
    return nil if seller_earning_credited?(usage_record)

    created = nil
    transaction do
      lock!
      break if seller_earning_credited?(usage_record)

      increment!(:balance_cents, amount_cents)
      begin
        created = credit_transactions.create!(
          transaction_type: "seller_earning",
          amount_cents: amount_cents,
          reference_type: "UsageRecord",
          reference_id: usage_record.id,
          metadata: {
            listing_id: listing&.id,
            base_cost_cents: breakdown[:base_cost_cents]&.to_f,
            platform_commission_pct: breakdown[:platform_commission_pct],
            platform_commission_cents: breakdown[:platform_commission_cents]&.to_f,
            seller_payout_cents: breakdown[:seller_payout_cents]&.to_f || amount_cents.to_f,
            tokens: breakdown[:tokens] || usage_record.total_tokens
          }.compact.to_json
        )
      rescue ActiveRecord::RecordNotUnique
        # Lost a race with a concurrent duplicate delivery: the unique
        # index kept the payout to a single record. Roll back our balance
        # increment and report a duplicate like the pre-check above.
        raise ActiveRecord::Rollback
      end
    end
    created
  end

  # Whether seller earnings for the given usage were already credited.
  # Single aggregation point for the seller-earning idempotency check.
  #
  # @param usage_record [UsageRecord]
  # @return [Boolean]
  def seller_earning_credited?(usage_record)
    credit_transactions.where(
      transaction_type: "seller_earning",
      reference_type: "UsageRecord",
      reference_id: usage_record.id
    ).exists?
  end

  # Deduct funds for AI usage. Raises InsufficientBalanceError if balance is too low.
  # Uses row-level lock to prevent race conditions between concurrent deductions.
  #
  # @param amount_cents [Numeric] amount to debit (positive value, stored as negative)
  # @param tokens_used [Integer] number of tokens consumed
  # @return [CreditTransaction] the created transaction record
  # @raise [InsufficientBalanceError] when balance < amount
  def deduct_for_usage!(amount_cents, tokens_used: 0)
    transaction do
      lock!
      reload
      raise InsufficientBalanceError, "Insufficient balance: #{balance_cents} < #{amount_cents}" if balance_cents < amount_cents

      decrement!(:balance_cents, amount_cents)
      credit_transactions.create!(
        transaction_type: "usage_deduction",
        amount_cents: -amount_cents,
        metadata: { tokens_used: tokens_used }.to_json
      )
    end
  end

  # Automatically recharge from Stripe when balance drops below threshold.
  # Enforces a monthly spending cap to prevent runaway charges.
  #
  # @param recharge_amount_cents [Integer] target recharge amount
  # @param max_monthly_charge_cents [Integer, nil] monthly cap for auto-recharges
  # @return [Boolean] true if recharge succeeded, false otherwise
  def auto_recharge!(recharge_amount_cents, max_monthly_charge_cents: nil)
    recharge_amount_cents = apply_monthly_cap(recharge_amount_cents, max_monthly_charge_cents)
    return false if recharge_amount_cents <= 0

    payment_method = person&.default_payment_method
    raise PaymentMethodRequiredError, "No default payment method for person #{person_id}" unless payment_method

    result = Stripe::PaymentIntent.create(
      amount: recharge_amount_cents,
      currency: currency.downcase,
      customer: person.stripe_customer_id,
      payment_method: payment_method.stripe_payment_method_id,
      confirm: true,
      off_session: true,
      description: "Auto-recharge for wallet",
      idempotency_key: "auto_recharge_#{id}_#{Time.current.to_i}"
    )

    if result.status == "succeeded"
      # Create transaction FIRST with Stripe reference, THEN increment balance
      # to ensure audit trail exists before balance changes
      transaction do
        credit_transactions.create!(
          transaction_type: "auto_recharge",
          amount_cents: recharge_amount_cents,
          metadata: {
            stripe_payment_intent_id: result.id,
            triggered_by: "auto_recharge"
          }.to_json
        )
        increment!(:balance_cents, recharge_amount_cents)
      end
      true
    else
      false
    end
  rescue Stripe::CardError => e
    Rails.logger.error("[Wallet] Auto-recharge failed for wallet #{id}: #{e.message}")
    false
  end

  # Check whether the balance has fallen below a threshold.
  #
  # @param threshold_cents [Numeric] threshold in yen
  # @return [Boolean]
  def below_threshold?(threshold_cents)
    balance_cents < threshold_cents
  end

  private

  # Reduce recharge_amount_cents to not exceed the remaining monthly cap.
  #
  # @param recharge_amount_cents [Integer]
  # @param max_monthly_charge_cents [Integer, nil]
  # @return [Integer] adjusted recharge amount
  def apply_monthly_cap(recharge_amount_cents, max_monthly_charge_cents)
    return recharge_amount_cents unless max_monthly_charge_cents

    month_total = credit_transactions
      .where(transaction_type: "auto_recharge")
      .where("created_at >= ?", Time.current.beginning_of_month)
      .sum(:amount_cents)

    remaining = max_monthly_charge_cents - month_total
    [recharge_amount_cents, remaining].min
  end
end
