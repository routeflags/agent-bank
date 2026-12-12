# frozen_string_literal: true

module StripeService
  # 管理画面からの操作で Stripe の Product / Price を作る（Issue #179）。
  #
  # 制限キー（`rk_live_`）では Products / Prices の書き込み権限が足りない
  # ことがある。その場合は `CreateFailed` を投げ、管理画面がエラーを表示して
  # Price ID の**手入力**に切り替えられるようにする（プラン行は保存済みの
  # ままなので、定義自体は失われない）。
  class MonthlyPlanCatalog
    class Error < StandardError; end
    # 管理画面で Stripe が未設定
    class NotConfigured < Error; end
    # Stripe API 呼び出しの失敗（権限不足を含む）
    class CreateFailed < Error; end

    # Product と Price を作成し、プランに保存する。
    #
    # @param plan [MonthlyPlan]
    # @return [MonthlyPlan] stripe_*_id が入ったプラン
    def self.create_on_stripe!(plan)
      new(plan).create!
    end

    def initialize(plan)
      @plan = plan
      @community = plan.community
    end

    def create!
      ensure_configured!

      product = existing_product || create_product
      price = create_price(product)
      @plan.update!(
        stripe_product_id: product.id,
        stripe_price_id: price.id
      )
      @plan
    rescue NotConfigured
      raise
    rescue Stripe::StripeError => e
      # 権限不足（Stripe::PermissionError）もここに含まれる。
      Rails.logger.warn(
        "[MonthlyPlanCatalog] Stripe error #{e.class} for plan=#{@plan.id}: " \
        "#{e.message}"
      )
      raise CreateFailed, e.message
    end

    private

    def ensure_configured!
      return if MonthlyPlanCheckout.configured?(@community)

      raise NotConfigured, "Stripe が未設定のため、Stripe 側を作成できません"
    end

    # 既に Product があるならそれを再利用する（Price だけ作る）。
    def existing_product
      return nil if @plan.stripe_product_id.blank?

      Stripe::Product.retrieve(
        @plan.stripe_product_id,
        { stripe_version: StripeService::API::StripeAPIWrapper::CHECKOUT_API_VERSION }
      )
    end

    def create_product
      StripeService::API::StripeAPIWrapper.create_product(
        community: @community,
        name: product_name,
        description: @plan.description.presence,
        metadata: metadata
      )
    end

    def create_price(product)
      StripeService::API::StripeAPIWrapper.create_recurring_price(
        community: @community,
        product_id: product.id,
        unit_amount: @plan.price_cents.to_i,
        currency: MonthlyPlanCheckout::CURRENCY,
        metadata: metadata
      )
    end

    def product_name
      "#{@plan.name}（月額）"
    end

    # Webhook が「月額プラン由来」と判定できるように目印を入れる。
    def metadata
      { source: MonthlyPlanCheckout::SOURCE, plan_id: @plan.id.to_s }
    end
  end
end
