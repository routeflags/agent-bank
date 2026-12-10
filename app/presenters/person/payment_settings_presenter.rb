class Person::PaymentSettingsPresenter
  include Persons::PaymentSettingsCommon

  attr_reader :service

  attr_writer :stripe_account_form_onboarding

  def initialize(service:)
    @service = service
    @service.presenter = self
  end

  delegate :community, :params, :person, :stripe_error, to: :service, prefix: false

  def payments_enabled?
    paypal_enabled || stripe_enabled
  end

  def commission_from_seller
    I18n.t("stripe_accounts.commission", commission: payment_settings[:commission_from_seller])
  end

  def minimum_commission
    Money.new(payment_settings[:minimum_transaction_fee_cents], currency)
  end

  def commission_type
    payment_settings[:commission_type]
  end

  def currency
    @currency ||= community.currency
  end

  def stripe_enabled
    @stripe_enabled ||= StripeHelper.community_ready_for_payments?(community.id)
  end

  # Stripe のホスト画面へ送るための Account Link。
  # onboarding 済みなら account_update、未完了なら account_onboarding を使う。
  # refresh_url はリンク失効時に新しいリンクを作り直すエンドポイントを指す。
  def account_link(return_url:, refresh_url:)
    StripeService::API::API.accounts.create_account_link(
      community_id: community.id,
      account_id: stripe_account[:stripe_seller_id],
      return_url: return_url,
      refresh_url: refresh_url,
      type: stripe_account[:details_submitted] ? 'account_update' : 'account_onboarding'
    )
  end

  # オンボーディング済みの出品者を Express ダッシュボードへ送る URL。
  def dashboard_link
    StripeService::API::API.accounts.create_dashboard_link(community_id: community.id,
                                                           account_id: stripe_account[:stripe_seller_id])
  end

  def stripe_account
    @stripe_account ||= stripe_accounts_api.get(community_id: community.id, person_id: person.id).data || {}
  end

  def stripe_account_ready
    return @stripe_account_ready if defined?(@stripe_account_ready)

    @stripe_account_ready = stripe_account[:stripe_seller_id].present?
  end

  # Connect の状態。account.updated Webhook（または Stripe からの再取得）が
  # 更新する DB の列だけを見て判定する。
  def stripe_account_verification
    return @stripe_account_verification if defined?(@stripe_account_verification)

    @stripe_account_verification = calculate_stripe_account_verification
  end

  def stripe_account_pending_verification?
    stripe_account_verification == :pending_verification
  end

  def stripe_account_restricted?
    stripe_account_verification == :restricted
  end

  def stripe_account_restricted_soon?
    stripe_account_verification == :restricted_soon
  end

  def stripe_account_verified?
    stripe_account_verification == :verified
  end

  def stripe_need_more_information?
    stripe_account_verification == :need_more_information
  end

  def stripe_account_form_onboarding
    @stripe_account_form_onboarding ||= StripeAccountFormOnboarding.new(business_type: 'individual')
  end

  def paypal_enabled
    @paypal_enabled ||= PaypalHelper.community_ready_for_payments?(community.id)
  end

  def paypal_commission
    paypal_tx_settings[:commission_from_seller]
  end

  def paypal_account
    @paypal_account ||= paypal_accounts_api.get(community_id: community.id, person_id: person.id).data || {}
  end

  def next_action
    paypal_account_state = paypal_account[:state] || ""
    if paypal_account_state == :verified
      :none
    elsif paypal_account_state == :connected
      :ask_billing_agreement
    else
      :ask_order_permission
    end
  end

  def order_permission_action
    Rails.application.routes.url_helpers.ask_order_permission_person_paypal_account_path(person, locale: I18n.locale)
  end

  def billing_agreement_action
    Rails.application.routes.url_helpers.ask_billing_agreement_person_paypal_account_path(person, locale: I18n.locale)
  end

  def paypal_fees_url
    PaypalCountryHelper.fee_link(community_country_code)
  end

  def create_url
    PaypalCountryHelper.create_paypal_account_url(community_country_code)
  end

  def upgrade_url
    PaypalCountryHelper.upgrade_paypal_account_url(community_country_code)
  end

  def receive_funds_info_label_tr_key
    PaypalCountryHelper.receive_funds_info_label_tr_key(community_country_code)
  end

  def receive_funds_info_tr_key
    PaypalCountryHelper.receive_funds_info_tr_key(community_country_code)
  end

  private

  # Express のステータスを DB に保存された Connect の状態から決める。
  # - details_submitted が false: 本人確認・口座登録が未完了
  # - 全 capability 有効: 支払いを受け取れる（verified）
  # - disabled_reason あり: 制限中（restricted）
  # - 未提出の項目あり: 対応が必要（restricted_soon）
  # - それ以外: Stripe の審査待ち（pending_verification）
  def calculate_stripe_account_verification
    return :need_more_information unless stripe_account_ready && stripe_account[:details_submitted]
    return :verified if stripe_account[:charges_enabled] && stripe_account[:payouts_enabled]

    disabled_reason = stripe_account[:requirements_disabled_reason]
    if disabled_reason == 'requirements.pending_verification'
      :pending_verification
    elsif disabled_reason.present?
      :restricted
    elsif requirements_currently_due.any?
      :restricted_soon
    else
      :pending_verification
    end
  end

  def requirements_currently_due
    @requirements_currently_due ||= JSON.parse(stripe_account[:requirements_currently_due].presence || '[]')
  rescue JSON::ParserError
    @requirements_currently_due = []
  end

  def payment_settings
    paypal_enabled ? paypal_tx_settings : stripe_tx_settings
  end

  def paypal_tx_settings
    Maybe(settings_api.get(community_id: community.id, payment_gateway: :paypal, payment_process: :preauthorize))
    .select { |result| result[:success] }
    .map { |result| result[:data] }
    .or_else({})
  end

  def stripe_tx_settings
    Maybe(settings_api.get(community_id: community.id, payment_gateway: :stripe, payment_process: :preauthorize))
    .select { |result| result[:success] }
    .map { |result| result[:data] }
    .or_else({})
  end

  def settings_api
    TransactionService::API::API.settings
  end

  def stripe_accounts_api
    StripeService::API::API.accounts
  end

  def paypal_accounts_api
    PaypalService::API::API.accounts
  end

  def community_country_code
    @community_country_code ||= LocalizationUtils.valid_country_code(community.country)
  end
end
