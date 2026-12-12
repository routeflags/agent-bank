# frozen_string_literal: true

module StripeService
  # 月額プランの解約（期間末解約）と解約取消（Issue #179）。
  #
  # 即時解約・日割り返金はしない（特定商取引法の表記と一致させる）。Stripe に
  # `cancel_at_period_end` を立て、状態の確定は Webhook
  # （customer.subscription.updated）に任せる。ここでローカルにも反映するのは
  # 画面の即時フィードバック用（Webhook 到着前に表示を合わせる）。
  class MonthlyPlanCancel
    class Error < StandardError; end
    # 管理画面で Stripe が未設定
    class NotConfigured < Error; end
    # 解約できない契約（Stripe と紐付いていない・既に解約済み）
    class NotManageable < Error; end
    # Stripe API 呼び出しの失敗
    class UpdateFailed < Error; end

    # @param subscription [UserPlanSubscription]
    # @param community [Community] 決済設定を引くコミュニティ
    def initialize(subscription:, community:)
      @subscription = subscription
      @community = community
    end

    # 期間末解約を予約する（現在の期間は使える）。
    def cancel_at_period_end!
      update_stripe!(true)
    end

    # 期間末解約の予約を取り消す。
    def resume!
      update_stripe!(false)
    end

    private

    def update_stripe!(flag)
      ensure_manageable!
      StripeService::API::StripeAPIWrapper.update_subscription(
        community: @community,
        subscription_id: @subscription.stripe_subscription_id,
        params: { cancel_at_period_end: flag }
      )
      @subscription.update!(cancel_at_period_end: flag)
      @subscription
    rescue NotConfigured, NotManageable
      raise
    rescue Stripe::StripeError => e
      Rails.logger.error(
        "[MonthlyPlanCancel] Stripe error #{e.class}: #{e.message}"
      )
      raise UpdateFailed, e.message
    end

    def ensure_manageable!
      unless MonthlyPlanCheckout.configured?(@community)
        raise NotConfigured, "決済が未設定のため、現在操作できません"
      end
      return if @subscription.stripe_subscription_id.present?

      raise NotManageable, "この契約は Stripe と紐付いていません"
    end
  end
end
