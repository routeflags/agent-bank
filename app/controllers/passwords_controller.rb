# Devise signs the person in as part of a successful password reset. That would
# hand out a signed-in session without the second factor, so the sign-in is
# turned off for persons who have one: they finish on the login page and go
# through the normal two-step login. Everyone else keeps Devise's behaviour.
class PasswordsController < Devise::PasswordsController

  def update
    super

    # A failed reset re-renders the form instead of redirecting.
    return unless response.redirect?
    return unless resource.present? && resource.errors.empty? && resource.two_factor_enabled?

    # Devise's "your account is not active" notice does not describe what
    # happened: the password was changed, the second factor is what is missing.
    flash[:notice] = t("passwords.updated_with_two_factor")
  end

  protected

  # Devise's hook for "sign the person in after the reset?".
  def sign_in_after_reset_password?
    super && !resource.two_factor_enabled?
  end

  # Devise's default target here is `new_session_path`, which resolves to
  # /person/sessions/new in this app and does not route (there is a
  # `new_session` route from `resources :sessions`, but the login page lives at
  # /login). Send the person to the login page the app actually uses.
  def after_resetting_password_path_for(resource)
    return super unless resource.two_factor_enabled?

    login_path
  end
end
