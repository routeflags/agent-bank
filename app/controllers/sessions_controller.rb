require 'rest_client'

class SessionsController < ApplicationController

  include TwoFactorLogin

  skip_before_action :cannot_access_if_banned, :only => [:destroy, :confirmation_pending]
  skip_before_action :cannot_access_without_confirmation, :only => [:destroy, :confirmation_pending]
  skip_before_action :ensure_consent_given, only: [:destroy, :confirmation_pending]
  skip_before_action :ensure_user_belongs_to_community, :only => [:destroy, :confirmation_pending]

  # For security purposes, Devise just authenticates an user
  # from the params hash if we explicitly allow it to. That's
  # why we need to call the before filter below.
  before_action :allow_params_authentication!, :only => :create

  def new
    redirect_to search_path if logged_in?
    
    if params[:return_to].present?
      session[:return_to] = params[:return_to]
    end

    @selected_tribe_navi_tab = "members"
  end

  def create
    session[:form_login] = params.dig(:person, :login)

    # Start a session with Devise

    # In case of failure, set the message already here and
    # clear it afterwards, if authentication worked.
    flash.now[:error] = t("layouts.notifications.login_failed")

    # Since the authentication happens in the rack layer,
    # we need to tell Devise to call the action "sessions#new"
    # in case something goes bad.
    person = authenticate_person_for_login!

    flash[:error] = nil

    # A password alone does not sign in a person who has a second factor. The
    # session stays unauthenticated until #verify_two_factor has checked the
    # code.
    if person.two_factor_enabled?
      session[:form_login] = nil
      start_two_factor_login(person)
      return
    end

    @current_user = person
    sign_in @current_user
    complete_login
  end

  # Shows the form for the second factor of a login whose password has already
  # been accepted.
  def two_factor
    if logged_in?
      clear_two_factor_login
      redirect_to search_path and return
    end

    @pending_person = pending_two_factor_person
    unless @pending_person&.two_factor_enabled?
      clear_two_factor_login
      flash[:error] = t("sessions.two_factor.expired")
      redirect_to login_path and return
    end

    render :two_factor
  end

  # Verifies the one-time code of a login whose password has already been
  # accepted, and only then signs the person in.
  def verify_two_factor
    if logged_in?
      clear_two_factor_login
      redirect_to search_path and return
    end

    person = pending_two_factor_person
    unless person&.two_factor_enabled? && person.active_for_authentication?
      clear_two_factor_login
      flash[:error] = t("sessions.two_factor.expired")
      redirect_to login_path and return
    end

    unless person.verify_two_factor_code(params[:otp_attempt])
      two_factor_attempt_failed!
      flash[:error] = t("sessions.two_factor.invalid_code")
      redirect_to login_two_factor_path and return
    end

    clear_two_factor_login
    session[:form_login] = nil
    @current_user = person
    sign_in @current_user
    complete_login
  end

  def destroy
    logged_out_user = @current_user
    sign_out

    # A half-finished login must not outlive the session it started in.
    clear_two_factor_login

    # Admin Intercom shutdown
    IntercomHelper::ShutdownHelper.intercom_shutdown(session, cookies, request.host_with_port)

    flash[:notice] = t("layouts.notifications.logout_successful")
    mark_logged_out(flash, logged_out_user)
    redirect_to landing_page_path
  end

  def index
    redirect_to login_path
  end

  def request_new_password
    person =
      Person
      .joins("LEFT OUTER JOIN emails ON emails.person_id = people.id")
      .where("emails.address = :email AND (people.is_admin = '1' OR people.community_id = :cid)", email: params[:email], cid: @current_community.id)
      .first
    if person
      token = person.reset_password_token_if_needed
      MailCarrier.deliver_later(PersonMailer.reset_password_instructions(person, params[:email], token, @current_community))
      flash[:notice] = t("layouts.notifications.password_recovery_sent")
    else
      flash[:error] = t("layouts.notifications.email_not_found")
    end

    redirect_to login_path
  end

  def passthru
    render status: :not_found, plain: "Not found. Authentication passthru."
  end
  private

  # Devise's `authenticate_person!` stores the person in the session as part of
  # the authentication, which is exactly what a login with a second factor must
  # not do before the code is checked. For those persons the password is checked
  # without storing anything, and the sign-in happens in #verify_two_factor.
  # Everyone else keeps the plain Devise flow.
  def authenticate_person_for_login!
    return authenticate_person!(:recall => "sessions#new") unless two_factor_login_candidate?

    # The sign-in is recorded once, when the second factor has been verified.
    request.env["devise.skip_trackable"] = true
    begin
      warden.authenticate!(scope: :person, store: false, recall: "sessions#new")
    ensure
      request.env.delete("devise.skip_trackable")
    end
  end

  # Whether the credentials belong to a person whose second factor has to be
  # checked. The lookup is the same community-scoped one that the Devise strategy
  # uses, so this answers for the person that would be authenticated; the password
  # itself is still verified by the strategy.
  def two_factor_login_candidate?
    login = params.dig(:person, :login).to_s
    password = params.dig(:person, :password).to_s
    return false if login.blank? || password.blank?

    person = DatabaseAuthenticatableHelpers.resolve_person(login, password, request.env[:community_id])
    person.present? && person.two_factor_enabled?
  end

  # Everything that happens after a person has been signed in, for both the
  # password step (persons without a second factor) and the code step.
  def complete_login
    setup_intercom_user

    # 記録と通知は sign_in の後（Devise の trackable が IP を更新した後）に
    # 行う。二段階認証を使う人も、コードを検証してここに来たときに 1 回だけ
    # 記録される。
    SignInAlert.record_and_notify(
      person: @current_user,
      request: request,
      community: @current_community
    )

    session[:form_login] = nil

    unless @current_user.is_admin? || terms_accepted?(@current_user, @current_community)
      sign_out @current_user
      session[:temp_cookie] = "pending acceptance of new terms"
      session[:temp_person_id] =  @current_user.id
      session[:temp_community_id] = @current_community.id
      session[:consent_changed] = true if @current_user
      redirect_to terms_path and return
    end

    login_successful = t("layouts.notifications.login_successful", person_name: view_context.link_to(PersonViewUtils.person_display_name_for_type(@current_user, "first_name_only"), person_path(@current_user)))
    visit_admin = t('layouts.notifications.visit_admin', link: view_context.link_to(t('layouts.notifications.visit_admin_link'), admin2_path))
    controller_hash = Rails.application.routes.recognize_path(session[:return_to] || session[:return_to_content])
    going_to_admin = controller_hash.try(:[], :controller).to_s.start_with?('admin2')

    flash[:notice] = "#{login_successful}#{@current_user.has_admin_rights?(@current_community) && !going_to_admin ? " #{visit_admin}" : ''}".html_safe

    if session[:return_to]
      redirect_to session[:return_to]
      session[:return_to] = nil
    elsif session[:return_to_content]
      redirect_to session[:return_to_content]
      session[:return_to_content] = nil
    else
      redirect_to search_path
    end
  end

  def terms_accepted?(user, community)
    user && community.consent.eql?(user.consent)
  end
end
