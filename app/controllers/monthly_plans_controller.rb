# frozen_string_literal: true

# 月額プランの会員向け画面（Issue #179）。
#
# 契約開始は Stripe Checkout（`mode: subscription`）を使う。契約行の作成と
# クレジットの付与は Webhook が行い、このコントローラは決済状態を確定しない
# （#178 の任意額チャージと同じ方針）。
#
# 解約は「期間末解約」のみ。日割り返金はしない（特商法の表記と一致）。
class MonthlyPlansController < ApplicationController
  Checkout = StripeService::MonthlyPlanCheckout
  Cancel = StripeService::MonthlyPlanCancel

  before_action do |controller|
    controller.ensure_logged_in(
      t("layouts.notifications.you_must_log_in_to_view_this_page")
    )
  end

  # GET /monthly-plans
  def index
    @plans = MonthlyPlan.available_for(@current_community.id)
    @subscription = current_plan_subscription
    @checkout_result = params[:checkout]
    @checkout_enabled = Checkout.configured?(@current_community)
  end

  # POST /monthly-plans/:id/subscribe
  def subscribe
    plan = MonthlyPlan.available_for(@current_community.id).find(params[:id])
    result = Checkout.new(
      person: @current_user,
      plan: plan,
      community: @current_community,
      success_url: monthly_plans_url(checkout: "success"),
      cancel_url: monthly_plans_url(checkout: "cancel")
    ).create!

    redirect_to result.checkout_url, allow_other_host: true
  rescue ActiveRecord::RecordNotFound
    redirect_to monthly_plans_path, alert: unavailable_message
  rescue Checkout::NotConfigured, Checkout::PlanUnavailable,
         Checkout::AlreadySubscribed => e
    redirect_to monthly_plans_path, alert: e.message
  rescue Checkout::CreateFailed
    Rails.logger.error("[MonthlyPlans] checkout failed person=#{@current_user&.id}")
    redirect_to monthly_plans_path, alert: t("monthly_plans.checkout_failed")
  end

  # POST /monthly-plans/subscription/cancel
  def cancel
    return cancel_or_resume(:cancel_at_period_end!)
  end

  # POST /monthly-plans/subscription/resume
  def resume
    return cancel_or_resume(:resume!)
  end

  private

  def cancel_or_resume(method_name)
    subscription = current_plan_subscription
    if subscription.nil?
      return redirect_to(monthly_plans_path,
                         alert: t("monthly_plans.no_subscription"))
    end

    Cancel.new(subscription: subscription, community: @current_community)
          .public_send(method_name)
    redirect_to monthly_plans_path, notice: manage_message(method_name)
  rescue Cancel::NotConfigured, Cancel::NotManageable => e
    redirect_to monthly_plans_path, alert: e.message
  rescue Cancel::UpdateFailed
    Rails.logger.error("[MonthlyPlans] Stripe update failed sub=#{subscription&.id}")
    redirect_to monthly_plans_path, alert: t("monthly_plans.update_failed")
  end

  def current_plan_subscription
    UserPlanSubscription.live_plan_for(
      person_id: @current_user.id,
      community_id: @current_community.id
    )
  end

  def manage_message(method_name)
    if method_name == :resume!
      t("monthly_plans.resumed")
    else
      t("monthly_plans.canceled_at_period_end")
    end
  end

  def unavailable_message
    t("monthly_plans.plan_unavailable")
  end
end
