# frozen_string_literal: true

# == Schema Information
#
# Table name: user_plan_subscriptions
#
#  id                      :bigint           not null, primary key
#  person_id               :string(22)       not null
#  listing_id              :integer
#  billing_model           :string           not null
#  status                  :string           default("active"), not null
#  current_period_start    :datetime
#  current_period_end      :datetime
#  period_usage_tokens     :integer          default(0)
#  cancel_at_period_end    :boolean          default(FALSE)
#  stripe_subscription_id  :string
#  monthly_plan_id         :bigint
#  credit_rate_percent     :integer
#  stripe_customer_id      :string
#  past_due_since          :datetime
#  canceled_at             :datetime
#  cancel_reason           :string
#  created_at              :datetime         not null
#  updated_at              :datetime         not null
#
# Indexes
#
#  index_user_plan_subscriptions_on_listing_id_and_person_id    (listing_id,person_id)
#  index_user_plan_subscriptions_on_person_id_and_status        (person_id,status)
#  index_user_plan_subscriptions_on_stripe_subscription_id      (stripe_subscription_id) UNIQUE
#  index_user_plan_subscriptions_on_status                      (status)
#

# 契約（サブスクリプション）の行。
#
# 2 種類を同じテーブルに持つ:
#   - ペルソナ購入に伴う行（listing_id が入る。従来からの経路）
#   - 月額プランの行（listing_id は NULL、monthly_plan_id が入る。Issue #179）
#
# 月額プランの行は「継続課金でウォレットにクレジットを補充する」ための器で、
# 出品には紐付かない。付与額の計算に使う付与率は、契約時点の値を
# credit_rate_percent にスナップショットする（管理画面で後から変更しても、
# 既に契約した人の付与率は遡って変わらない）。
class UserPlanSubscription < ApplicationRecord
  # 月額プラン契約の billing_model。
  #
  # トークン込みのペルソナ課金（"subscription"）とは別の値にしてある。
  # `BillingService` は "subscription" を「10 万トークン込み」として扱うため、
  # 月額プラン行が紛れ込むと意図しない付与になる（レビュー指摘 🟡7）。
  PLAN_BILLING_MODEL = "monthly_plan"

  # 状態遷移表。`status` カラムが正であり、この表で遷移可否を判定する。
  # Statesman（UserPlanSubscriptionStateMachine）は監査履歴用に併記する。
  ALLOWED_TRANSITIONS = {
    "active" => %w[past_due paused canceled],
    "paused" => %w[active canceled],
    "past_due" => %w[active canceled],
    "canceled" => []
  }.freeze

  belongs_to :person
  belongs_to :listing, optional: true
  belongs_to :monthly_plan, optional: true

  # 行の種類を 1 つに定める: ペルソナ購入（listing）か月額プラン
  # （monthly_plan）か。両方 NULL / 両方ありは保存させない（レビュー指摘 🟢16）。
  #
  # `build` 直後は関連の id が未確定なので、関連オブジェクトの有無も見る。
  validate :listing_or_monthly_plan

  has_many :user_plan_subscription_transitions, class_name: "UserPlanSubscriptionTransition", autosave: false, dependent: :destroy
  has_many :transitions, class_name: "UserPlanSubscriptionTransition", autosave: false, dependent: :destroy

  # Read the current state from the most recent transition record.
  def current_state
    last = transitions.where(most_recent: true).last
    last&.to_state || "active"
  end

  # Delegate to the state machine for transitions.
  #
  # Usage:
  #   sub.transition_to!(:paused)
  #   sub.transition_to!(:active)
  def transition_to!(new_state, metadata = {})
    state_machine.transition_to!(new_state, metadata)
  end

  def transition_to(new_state, metadata = {})
    state_machine.transition_to(new_state, metadata)
  end

  def can_transition_to?(new_state)
    state_machine.can_transition_to?(new_state)
  end

  # -- 月額プラン（Issue #179） ------------------------------------------

  scope :plan_subscriptions, -> { where.not(monthly_plan_id: nil) }

  # ダニング対象: past_due のまま日数が経過した月額プラン契約。
  scope :dunning_due, lambda { |days: 3, now: Time.current|
    plan_subscriptions
      .where(status: "past_due")
      .where("past_due_since IS NOT NULL AND past_due_since <= ?", now - days.days)
  }

  # その人がそのコミュニティで継続中の月額プラン契約（あれば）。
  #
  # 画面の「現在のご契約」と、二重契約の防止に使う。
  # @return [UserPlanSubscription, nil]
  def self.live_plan_for(person_id:, community_id:)
    plan_ids = MonthlyPlan.where(community_id: community_id).select(:id)
    plan_subscriptions
      .where(person_id: person_id, monthly_plan_id: plan_ids)
      .where(status: %w[active past_due])
      .order(updated_at: :desc)
      .first
  end

  # 「継続中の契約」か（新規契約の二重開始を防ぐ判定に使う）。
  # 期間末解約待ち（cancel_at_period_end）も継続中として扱う。
  def live?
    %w[active past_due].include?(status)
  end

  # 月額プランの契約か（出品に紐付かない契約）。
  def plan_subscription?
    monthly_plan_id.present?
  end

  # 請求額に対する付与クレジット（契約時点の付与率を使う）。
  #
  # @param amount_cents [Numeric] 請求額（円）
  # @return [Integer] 付与クレジット（円）
  def credit_cents_for(amount_cents)
    amount = amount_cents.to_d
    return 0 if amount <= 0

    rate = credit_rate_percent || monthly_plan&.credit_rate_percent || 100
    (amount * rate / 100).floor
  end

  # Stripe の状態をローカルに反映する。
  #
  # 状態の正（source of truth）は `status` カラム。Statesman の遷移履歴は
  # 監査用に併記する（`current_state` は履歴を読むので、既存の 2 つの流儀が
  # ある。ここでは `status` に揃える）。
  #
  # Webhook の到着順は保証されないため:
  #   - 同じ状態への遷移はスキップする
  #   - 終端状態（canceled）は巻き戻さない
  #   - 遷移表に無い遷移は状態を変えない（監査記録も残さない）
  #
  # @param new_status [String] active / past_due / paused / canceled
  # @param metadata [Hash] 遷移記録に残す補足
  # @return [Boolean] 状態を変えたか
  def sync_status!(new_status, metadata = {})
    return false if status == new_status
    # 遷移表に無い遷移は状態を変えない（canceled からの巻き戻しもここで弾く）。
    return false unless ALLOWED_TRANSITIONS.fetch(status, []).include?(new_status)

    transaction do
      update!({ status: new_status }.merge(status_timestamps(new_status)))
      record_transition(new_status, metadata)
    end
    true
  end

  # 支払い失敗を記録する（past_due）。`past_due_since` は初回だけ入れる。
  def mark_past_due!(at: Time.current)
    return false if status == "canceled"
    return false if status == "past_due" && past_due_since.present?

    update!(past_due_since: past_due_since || at)
    sync_status!("past_due", reason: "invoice_payment_failed")
  end

  # 解約を記録する。期間末解約待ち（cancel_at_period_end）と即時解約の両方を
  # このメソッドで表す。
  #
  # @param reason [String] user / dunning / stripe
  def mark_canceled!(reason:, at: Time.current)
    return false if status == "canceled"

    update!(canceled_at: canceled_at || at, cancel_reason: reason)
    sync_status!("canceled", reason: reason)
  end

  private

  def listing_or_monthly_plan
    has_listing = listing_id.present? || listing.present?
    has_plan = monthly_plan_id.present? || monthly_plan.present?

    if has_listing && has_plan
      errors.add(:base, "出品と月額プランの両方には紐付けられません")
    elsif !has_listing && !has_plan
      errors.add(:base, "出品か月額プランのどちらかが必要です")
    end
  end

  def status_timestamps(new_status)
    case new_status
    when "past_due" then { past_due_since: past_due_since || Time.current }
    when "canceled" then { canceled_at: canceled_at || Time.current }
    when "active" then { past_due_since: nil }
    else {}
    end
  end

  # Statesman の遷移記録を残す（監査用）。状態の正は `status` カラム。
  def record_transition(new_status, metadata)
    transition_to!(new_status, metadata)
  rescue Statesman::TransitionFailedError, Statesman::GuardFailedError => e
    Rails.logger.warn(
      "[UserPlanSubscription] transition record failed #{status} -> " \
      "#{new_status} id=#{id}: #{e.class}: #{e.message}"
    )
  end

  def state_machine
    UserPlanSubscriptionStateMachine.new(
      self,
      transition_class: UserPlanSubscriptionTransition,
      association_name: :user_plan_subscription_transitions
    )
  end
end
