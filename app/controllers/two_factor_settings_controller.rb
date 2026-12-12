# Enrolment and removal of the TOTP second factor, from the account settings.
#
# Only the person themselves can manage their second factor: EnsureCanAccessPerson
# is used without `allow_admin`, so an admin acting on another account is refused
# as well.
class TwoFactorSettingsController < ApplicationController

  before_action -> { ensure_logged_in(t("layouts.notifications.you_must_log_in_to_view_your_settings")) }
  before_action EnsureCanAccessPerson.new(:person_id, error_message_key: "layouts.notifications.you_are_not_authorized_to_view_this_content")

  # Setup page: QR code and secret of the not yet confirmed secret, plus the form
  # that confirms it.
  def show
    if target_person.two_factor_enabled?
      redirect_to account_person_settings_path(target_person) and return
    end

    unless target_person.two_factor_setup_in_progress?
      flash[:error] = t("two_factor_settings.messages.setup_not_started")
      redirect_to account_person_settings_path(target_person) and return
    end

    @selected_left_navi_link = "account"
    render locals: {
      person: target_person,
      provisioning_uri: target_person.otp_provisioning_uri,
      secret: target_person.two_factor_otp_secret
    }
  end

  # Starts (or restarts) the enrolment. The generated secret is not enforced
  # before it has been confirmed.
  def create
    if target_person.two_factor_enabled?
      flash[:notice] = t("two_factor_settings.messages.already_enabled")
      redirect_to account_person_settings_path(target_person) and return
    end

    target_person.start_two_factor_setup!
    redirect_to person_two_factor_settings_path(target_person)
  end

  # 管理者の二段階認証必須化（Issue #190）の入口。
  #
  # 管理画面から送られてきた未設定の管理者がここで設定を始め、`show` で QR を
  # 表示する。開始済みなら同じシークレットのまま `show` へ進むので、再読み込みで
  # QR が変わることはない。
  def setup
    if target_person.two_factor_enabled?
      redirect_to account_person_settings_path(target_person) and return
    end

    target_person.start_two_factor_setup! unless target_person.two_factor_setup_in_progress?
    redirect_to person_two_factor_settings_path(target_person)
  end

  # Enables the second factor once the code proves the secret works, and shows
  # the recovery codes. They are not stored in clear text, so this is the only
  # time they can be shown.
  def confirm
    if target_person.two_factor_enabled?
      flash[:notice] = t("two_factor_settings.messages.already_enabled")
      redirect_to account_person_settings_path(target_person) and return
    end

    recovery_codes = target_person.confirm_two_factor!(params[:otp_attempt])
    if recovery_codes
      @selected_left_navi_link = "account"
      render :confirm, locals: { person: target_person, recovery_codes: recovery_codes }
    else
      flash[:error] = t("two_factor_settings.messages.invalid_code")
      redirect_to person_two_factor_settings_path(target_person)
    end
  end

  # Removes the second factor. The current password is required so that someone
  # who only got hold of a signed-in session cannot remove it.
  def destroy
    unless target_person.valid_password?(params[:current_password].to_s)
      flash[:error] = t("two_factor_settings.messages.wrong_password")
      redirect_to account_person_settings_path(target_person) and return
    end

    target_person.disable_two_factor!
    flash[:notice] = t("two_factor_settings.messages.disabled")
    redirect_to account_person_settings_path(target_person)
  end

  # リカバリーコードの再発行フォーム（Issue #190）。
  def recovery_codes
    unless target_person.two_factor_enabled?
      redirect_to account_person_settings_path(target_person) and return
    end

    @selected_left_navi_link = "account"
    render :recovery_codes,
           locals: { person: target_person, unused_count: target_person.unused_recovery_code_count }
  end

  # リカバリーコードを再発行する（Issue #190）。
  #
  # 現在のコード（認証アプリのコード、または未使用のリカバリーコード）を 1 つ
  # 確認してから新しい 10 個を発行し、古いコードをすべて無効にする。古いコードは
  # ダイジェストしか保存していないため、発行直後のこの画面でしか表示できない。
  def regenerate_recovery_codes
    unless target_person.two_factor_enabled?
      redirect_to account_person_settings_path(target_person) and return
    end

    new_codes = target_person.regenerate_two_factor_recovery_codes!(params[:otp_attempt])
    if new_codes
      @selected_left_navi_link = "account"
      render :confirm, locals: { person: target_person, recovery_codes: new_codes }
    else
      flash[:error] = t("two_factor_settings.messages.invalid_code")
      redirect_to person_two_factor_recovery_codes_path(target_person)
    end
  end

  private

  def target_person
    @target_person ||= Person.find_by!(username: params[:person_id], community_id: @current_community.id)
  end
end
