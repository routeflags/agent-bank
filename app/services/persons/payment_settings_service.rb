class Persons::PaymentSettingsService
  include Persons::PaymentSettingsCommon
  attr_reader :community, :params, :person, :stripe_error, :stripe_error_message
  attr_accessor :presenter

  def initialize(community:, params:, person:, person_url: nil)
    @community = community
    @params = params
    @person = person
    @stripe_error = nil
    @stripe_error_message = nil
    @person_url = person_url
  end

  delegate :stripe_account_ready, to: :presenter, prefix: false

  # Express のコネクテッドアカウントを作る。
  #
  # 本人確認と銀行口座の登録は Stripe のホスト画面で行うため、ここでは事業者区分
  # （individual / company）だけを受け取る。作成後の Account Link 発行は
  # PaymentSettingsController#redirect_to_stripe が行う。
  def create_onboarding
    return if stripe_account_ready

    stripe_account_form = StripeAccountFormOnboarding.new(params[:stripe_account_form_onboarding] || {})
    presenter.stripe_account_form_onboarding = stripe_account_form

    unless stripe_account_form.valid?
      @stripe_error = true
      @stripe_error_message = stripe_account_form.errors.full_messages.join(" ")
      return
    end

    account_attrs = stripe_account_form.to_hash
    account_attrs[:email] = person.valid_email
    account_attrs[:url] = @person_url
    result = stripe_accounts_api.create_onboarding(community_id: community.id, person_id: person.id, body: account_attrs)
    unless result[:success]
      @stripe_error = true
      @stripe_error_message = result[:error_msg]
    end
  end

  # オンボーディングから戻ったときに Stripe の最新状態を DB へ反映する。
  # 失敗しても Webhook（account.updated）が追いつくため、画面は止めない。
  def refresh_connect_status
    result = stripe_accounts_api.refresh_status(community_id: community.id, person_id: person.id)
    return if result[:success]

    Rails.logger.warn("Stripe connect status refresh failed: #{result[:error_msg]}")
  end

  private

  def stripe_accounts_api
    StripeService::API::API.accounts
  end
end
