# frozen_string_literal: true

module Admin2
  module PaymentSystem
    # 月額プランの管理（Issue #179）。
    #
    # プランの金額・付与率の正はアプリ側（monthly_plans）。Stripe の
    # Product / Price は作成ボタンで作れるが、制限キー（rk_live_）で権限が
    # 足りない場合はエラーを表示して一覧に戻り、Price ID の**手入力**で
    # 運用を継続する（プラン行は保存済みなので定義は失われない）。
    class MonthlyPlansController < Admin2::AdminBaseController
      before_action :find_plan,
                    only: %i[edit update toggle_active create_on_stripe]

      def index
        @plans = MonthlyPlan.catalog_for(@current_community.id)
        @plan = new_plan
        @stripe_configured = stripe_configured?
      end

      def create
        @plan = MonthlyPlan.new(plan_params)
        @plan.community_id = @current_community.id

        if @plan.save
          redirect_to plans_path, notice: t("admin2.monthly_plans.created")
        else
          @plans = MonthlyPlan.catalog_for(@current_community.id)
          @stripe_configured = stripe_configured?
          render :index, status: :unprocessable_entity
        end
      end

      def edit; end

      def update
        if @plan.update(plan_params)
          redirect_to plans_path, notice: t("admin2.monthly_plans.updated")
        else
          render :edit, status: :unprocessable_entity
        end
      end

      # 有効 / 停止の切り替え。停止しても既存契約は継続する（新規受付のみ停止）。
      def toggle_active
        @plan.update!(active: !@plan.active?)
        redirect_to plans_path,
                    notice: t("admin2.monthly_plans.toggled", name: @plan.name)
      end

      # Stripe に Product / Price を作る。
      def create_on_stripe
        StripeService::MonthlyPlanCatalog.create_on_stripe!(@plan)
        redirect_to plans_path,
                    notice: t("admin2.monthly_plans.stripe_created")
      rescue StripeService::MonthlyPlanCatalog::NotConfigured => e
        redirect_to plans_path, flash: { error: e.message }
      rescue StripeService::MonthlyPlanCatalog::CreateFailed => e
        redirect_to plans_path,
                    flash: {
                      error: t("admin2.monthly_plans.stripe_failed",
                               message: e.message)
                    }
      end

      private

      def plans_path
        admin2_payment_system_monthly_plans_path
      end

      def find_plan
        @plan = MonthlyPlan.catalog_for(@current_community.id)
                           .find(params[:id])
      end

      def new_plan
        MonthlyPlan.new(
          community_id: @current_community.id,
          credit_rate_percent: 110,
          position: next_position,
          active: true
        )
      end

      def next_position
        current = MonthlyPlan.catalog_for(@current_community.id)
                             .maximum(:position)
        (current || 0) + 1
      end

      def plan_params
        params.require(:monthly_plan).permit(
          :name, :description, :price_cents, :credit_rate_percent,
          :stripe_product_id, :stripe_price_id, :active, :position
        )
      end

      def stripe_configured?
        StripeService::MonthlyPlanCheckout.configured?(@current_community)
      end
    end
  end
end
