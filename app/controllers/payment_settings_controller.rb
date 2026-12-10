class PaymentSettingsController < ApplicationController
  before_action do |controller|
    controller.ensure_logged_in t("layouts.notifications.you_must_log_in_to_view_your_settings")
  end

  before_action :set_service
  before_action :ensure_payments_enabled
  skip_before_action :warn_about_missing_payment_info, only: :stripe_callback

  def index; end

  # Express のコネクテッドアカウントを作り（既にあれば再利用し）、Stripe の
  # ホスト型オンボーディングへリダイレクトする。本人確認と銀行口座の登録は
  # Stripe 側で行う。
  def create
    return redirect_to(action: :index) unless @presenter.stripe_enabled

    @service.create_onboarding

    if @service.stripe_error_message.present?
      flash.now[:error] = @service.stripe_error_message
      return render 'index'
    end

    redirect_to person_payment_settings_redirect_to_stripe_path(@current_user.username)
  end

  # Stripe のオンボーディングから戻ってきたときの受け口。
  # 戻った時点の状態を DB に反映してから設定画面に戻す。
  def stripe_callback
    @service.refresh_connect_status
    redirect_to person_payment_settings_path(@current_user.username)
  end

  # Account Link を作り直して Stripe のホスト画面へ送る。
  # - オンボーディング開始時（create からのリダイレクト）
  # - Stripe 上でリンクの有効期限が切れたとき（Account Link の refresh_url）
  # - 登録済みの出品者が詳細を編集するとき
  def redirect_to_stripe
    unless @presenter.stripe_account_ready
      flash[:error] = t('stripe_accounts.seller_account_not_connected')
      return redirect_to(action: :index)
    end

    link = @presenter.account_link(
      return_url: person_payment_settings_stripe_callback_url,
      refresh_url: person_payment_settings_redirect_to_stripe_url
    )

    redirect_to link, allow_other_host: true
  rescue StandardError => e
    flash[:error] = e.message
    redirect_to person_payment_settings_path(@current_user.username)
  end

  # 登録済みの出品者を Express ダッシュボード（残高・送金の確認）へ送る。
  def stripe_dashboard
    unless @presenter.stripe_account_verified?
      flash[:error] = t('stripe_accounts.seller_account_not_connected')
      return redirect_to(action: :index)
    end

    redirect_to @presenter.dashboard_link, allow_other_host: true
  rescue StandardError => e
    flash[:error] = e.message
    redirect_to person_payment_settings_path(@current_user.username)
  end

  private

  def set_service
    @selected_left_navi_link = "payments"
    @service = Persons::PaymentSettingsService.new(community: @current_community,
                                                   params: params,
                                                   person: @current_user,
                                                   person_url: person_url(@current_user.username))
    @presenter = Person::PaymentSettingsPresenter.new(service: @service)
  end

  def ensure_payments_enabled
    unless @presenter.payments_enabled?
      flash[:warning] = t("stripe_accounts.admin_account_not_connected",
                            contact_admin_link: view_context.link_to(
                              t("stripe_accounts.contact_admin_link_text"),
                                new_user_feedback_path)).html_safe
      redirect_to person_settings_path
    end
  end
end
