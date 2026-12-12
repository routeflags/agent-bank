# frozen_string_literal: true

module StripeService
  # 月額プランの契約開始（Stripe Checkout `mode: subscription`）を作る
  # （Issue #179）。
  #
  # このクラスは Checkout Session の作成だけを担当する。契約行
  # （UserPlanSubscription）の作成は Webhook
  # （`customer.subscription.created`）が行う。Checkout の成功リダイレクトで
  # 契約を作らないのは、決済が確定していないセッションで契約を立てないため
  # （#178 と同じ方針: 加算・状態確定は Webhook だけ）。
  #
  # 二重契約の防止:
  #   - すでに継続中の月額契約（active / past_due）があれば Checkout を作らない
  #   - 同じ person の Customer が分からないように、分かっていれば `customer` を
  #     渡し、無ければ `customer_email` で作らせる
  class MonthlyPlanCheckout
    # Webhook が「月額プラン由来」と判定するための目印。
    SOURCE = "monthly_plan"
    CURRENCY = "JPY"

    # @!attribute session_id [String] Checkout Session ID（cs_...）
    # @!attribute checkout_url [String] ホスト画面の URL
    Result = Struct.new(:session_id, :checkout_url, keyword_init: true)

    class Error < StandardError; end
    # 管理画面で Stripe が未設定
    class NotConfigured < Error; end
    # プランが停止中・Price ID 未設定
    class PlanUnavailable < Error; end
    # すでに継続中の月額契約がある
    class AlreadySubscribed < Error; end
    # Stripe API 呼び出しの失敗
    class CreateFailed < Error; end

    class << self
      # このコミュニティで Stripe が使える設定になっているか。
      #
      # ウォレットチャージ（StripeService::WalletCheckout）と同じ判定を使う。
      # 判定ロジックは 1 箇所（StripeAPIWrapper.payment_enabled?）に集約する。
      #
      # @return [Boolean]
      def configured?(community)
        StripeService::API::StripeAPIWrapper.payment_enabled?(community)
      end
    end

    # @param person [Person] 契約する本人
    # @param plan [MonthlyPlan] 契約するプラン
    # @param community [Community] 決済設定を引くコミュニティ
    # @param success_url [String] 決済完了時の遷移先
    # @param cancel_url [String] キャンセル時の遷移先
    def initialize(person:, plan:, community:, success_url:, cancel_url:)
      @person = person
      @plan = plan
      @community = community
      @success_url = success_url
      @cancel_url = cancel_url
    end

    # Checkout Session を作る。
    #
    # @return [Result]
    # @raise [NotConfigured, PlanUnavailable, AlreadySubscribed, CreateFailed]
    def create!
      ensure_configured!
      ensure_plan_available!
      ensure_not_subscribed!

      session = create_stripe_session!
      Result.new(session_id: session.id, checkout_url: session.url)
    rescue NotConfigured, PlanUnavailable, AlreadySubscribed
      raise
    rescue Stripe::StripeError => e
      Rails.logger.error("[MonthlyPlanCheckout] Stripe error #{e.class}: #{e.message}")
      raise CreateFailed, e.message
    rescue StandardError => e
      Rails.logger.error(
        "[MonthlyPlanCheckout] Unexpected error #{e.class}: #{e.message}"
      )
      raise CreateFailed, e.message
    end

    private

    def ensure_configured!
      return if self.class.configured?(@community)

      Rails.logger.warn(
        "[MonthlyPlanCheckout] Stripe is not configured " \
        "for community=#{@community&.id}"
      )
      raise NotConfigured, "決済が未設定のため、現在お申し込みいただけません"
    end

    def ensure_plan_available!
      raise PlanUnavailable, "このプランは受付を停止しました" unless @plan.active?
      return if @plan.stripe_price_id.present?

      raise PlanUnavailable, "このプランは準備中です（Price ID 未設定）"
    end

    # 継続中の月額契約があれば二重契約させない。
    #
    # 別のプランへの乗り換えは本イシューの対象外（まずは二重課金を防ぐ）。
    def ensure_not_subscribed!
      return unless live_plan_subscription_exists?

      raise AlreadySubscribed,
            "すでに月額プランを契約中です。変更する場合は先に解約してください"
    end

    def live_plan_subscription_exists?
      plan_ids = MonthlyPlan.where(community_id: @community.id).select(:id)
      UserPlanSubscription
        .plan_subscriptions
        .where(person_id: @person.id, status: %w[active past_due])
        .where(monthly_plan_id: plan_ids)
        .exists?
    end

    def create_stripe_session!
      StripeService::API::StripeAPIWrapper.create_subscription_checkout_session(
        community: @community,
        price_id: @plan.stripe_price_id,
        success_url: @success_url,
        cancel_url: @cancel_url,
        customer: known_customer_id,
        customer_email: @person.email,
        client_reference_id: @person.id,
        metadata: metadata_for,
        # 同じ契約操作から二重にセッションを作らない（リクエスト再試行対策）
        idempotency_key: idempotency_key
      )
    end

    # 以前の契約で作った Stripe Customer があれば再利用する（Customer を増やさな
    # いため）。無ければ `customer_email` で作らせる。
    #
    # `person.stripe_customer_id`（StripeAccount）は既存の正であり、既に
    # Customer がある人には新しい Customer を作らない（レビュー指摘 🟡8）。
    def known_customer_id
      person_customer_id = @person.stripe_customer_id
      return person_customer_id if person_customer_id.present?

      UserPlanSubscription
        .where(person_id: @person.id)
        .where.not(stripe_customer_id: nil)
        .order(updated_at: :desc)
        .pick(:stripe_customer_id)
    end

    def metadata_for
      {
        source: SOURCE,
        person_id: @person.id,
        plan_id: @plan.id.to_s,
        community_id: @community.id.to_s
      }
    end

    # 1 分単位で丸める。同じ操作の二重送信（ダブルクリック）を 1 回にまとめつ
    # つ、後日の再申し込みは別セッションにする。
    def idempotency_key
      window = Time.current.to_i / 60
      "monthly_plan_checkout_#{@person.id}_#{@plan.id}_#{window}"
    end
  end
end
