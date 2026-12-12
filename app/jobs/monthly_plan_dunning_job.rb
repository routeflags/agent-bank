# frozen_string_literal: true

# 月額プランのダニング（Issue #179）。
#
# 支払い失敗（`invoice.payment_failed`）で `past_due` になった契約を、
# GRACE_DAYS 日後に停止する。Stripe の再試行に任せきりにせず、
# 「いつまで使えて、いつ止まるか」をアプリ側で決める。
#
# 停止 = Stripe のサブスクリプションを即時解約し、ローカルを `canceled`
# （`cancel_reason=dunning`）にしてメールで通知する。
#
# 定期実行基盤（cron 等）はこのリポジトリに無いため、実行は運用設定。
#   bin/rails 'lamprey:plans:dunning[1]'
#
# 異常時（Stripe 呼び出しの失敗等）は状態を変えずにログだけ残す。
# 次回実行で再試行される。
class MonthlyPlanDunningJob
  GRACE_DAYS = 3

  attr_reader :community_id, :now

  # @param community_id [Integer, nil] nil なら全コミュニティ
  # @param now [Time] 判定基準時刻（テストで固定するため）
  def initialize(community_id = nil, now: Time.current)
    @community_id = community_id
    @now = now
  end

  # @return [Hash] { suspended: Integer, failed: Integer }
  def perform
    result = { suspended: 0, failed: 0 }
    targets.find_each do |subscription|
      if suspend(subscription)
        result[:suspended] += 1
      else
        result[:failed] += 1
      end
    end
    result
  end

  private

  def targets
    scope = UserPlanSubscription.dunning_due(days: GRACE_DAYS, now: @now)
    return scope if community_id.nil?

    plan_ids = MonthlyPlan.where(community_id: community_id).select(:id)
    scope.where(monthly_plan_id: plan_ids)
  end

  def suspend(subscription)
    cancel_on_stripe(subscription)
    subscription.mark_canceled!(reason: "dunning", at: @now)
    notify(subscription)
    Rails.logger.warn(
      "[MonthlyPlanDunning] suspended subscription=#{subscription.id} " \
      "person=#{subscription.person_id}"
    )
    true
  rescue StandardError => e
    Rails.logger.error(
      "[MonthlyPlanDunning] failed subscription=#{subscription.id}: " \
      "#{e.class}: #{e.message}"
    )
    false
  end

  def cancel_on_stripe(subscription)
    community = community_for(subscription)
    unless StripeService::MonthlyPlanCheckout.configured?(community)
      raise "Stripe is not configured for community=#{community&.id}"
    end

    StripeService::API::StripeAPIWrapper.cancel_subscription(
      community: community,
      subscription_id: subscription.stripe_subscription_id
    )
  end

  def notify(subscription)
    person = subscription.person
    MonthlyPlanMailer
      .canceled_after_failed_payment(person, community_for(subscription),
                                     subscription)
      .deliver_now
  rescue StandardError => e
    # メール送信の失敗で停止処理を巻き戻さない（状態は既に canceled）。
    Rails.logger.error(
      "[MonthlyPlanDunning] mail failed subscription=#{subscription.id}: " \
      "#{e.class}: #{e.message}"
    )
  end

  def community_for(subscription)
    subscription.monthly_plan&.community || subscription.person.community
  end
end
