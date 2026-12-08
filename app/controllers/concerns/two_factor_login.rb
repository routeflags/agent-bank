# Carries the state between the two steps of the login: the first step proves the
# password, the second one proves the TOTP or recovery code.
#
# The pending person lives in the Rails session and nothing is signed in before
# the code has been verified, so `current_user` (and every `ensure_logged_in`
# guard) stays empty in between. The pending state expires and is dropped after a
# few wrong codes, so the code step cannot be used to try codes indefinitely.
module TwoFactorLogin
  extend ActiveSupport::Concern

  PENDING_SESSION_KEY = :two_factor_login
  PENDING_TTL = 10.minutes
  MAX_FAILED_ATTEMPTS = 5

  private

  def start_two_factor_login(person)
    session[PENDING_SESSION_KEY] = {
      "person_id" => person.id,
      "requested_at" => Time.current.to_i,
      "failed_attempts" => 0
    }
    redirect_to login_two_factor_path
  end

  # The person waiting for their second factor, or nil when the pending state is
  # missing, expired or used up.
  def pending_two_factor_person
    pending = session[PENDING_SESSION_KEY]
    return nil if pending.blank?
    return nil if Time.current.to_i - pending["requested_at"].to_i > PENDING_TTL.to_i
    return nil if pending["failed_attempts"].to_i >= MAX_FAILED_ATTEMPTS

    Person.find_by(id: pending["person_id"])
  end

  def two_factor_attempt_failed!
    pending = session[PENDING_SESSION_KEY]
    return if pending.blank?

    pending["failed_attempts"] = pending["failed_attempts"].to_i + 1
    session[PENDING_SESSION_KEY] = pending
  end

  def clear_two_factor_login
    session.delete(PENDING_SESSION_KEY)
  end
end
