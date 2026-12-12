require 'rotp'

# TOTP (RFC 6238) two-factor authentication for the password login.
#
# The shared secret reuses Person's existing encrypted otp_secret column
# (EncryptionService); recovery codes are stored only as digests, so a database
# dump does not hand out a second
# factor.
#
# Enrolment is a two-step process, because a secret nothing has ever proved is
# not worth enforcing:
#
#   start_two_factor_setup!   stores a new secret, not enforced yet
#   confirm_two_factor!(code) enables the second factor once the person has
#                             proved the secret works, and returns the recovery
#                             codes to show them once
#
module TwoFactorAuthentication
  extend ActiveSupport::Concern

  # Seconds of clock drift accepted on both sides of the current timestep.
  OTP_DRIFT = 30

  RECOVERY_CODE_COUNT = 10
  # 8 random bytes as hex: 16 characters, 64 bits of entropy.
  RECOVERY_CODE_BYTES = 8

  def two_factor_enabled?
    otp_required_for_login? && otp_secret.present?
  end

  def two_factor_setup_in_progress?
    otp_setup_in_progress? && otp_secret.present? && !otp_required_for_login?
  end

  # Clear-text TOTP seed for setup and verification. The database attribute
  # `otp_secret` remains encrypted by OtpAuthenticatable/EncryptionService.
  def two_factor_otp_secret
    decrypted_otp_secret
  end

  # Generates a fresh secret and forgets any earlier one. The second factor is
  # not enforced until the code from the new secret is confirmed.
  def start_two_factor_setup!
    update!(
      otp_secret: EncryptionService.encrypt(self.class.generate_otp_secret),
      otp_required_for_login: false,
      otp_setup_in_progress: true,
      otp_recovery_code_digests: nil,
      otp_consumed_timestep: nil
    )
  end

  # Turns the second factor on when the code proves that the stored secret
  # works. Returns the recovery codes, which are not stored in clear text and
  # can be shown only this once, or false when the code does not match.
  def confirm_two_factor!(code)
    return false unless two_factor_setup_in_progress?
    return false unless verify_otp(code)

    recovery_codes = new_recovery_codes
    update!(
      otp_required_for_login: true,
      otp_setup_in_progress: false,
      otp_recovery_code_digests: encode_recovery_codes(recovery_codes),
      otp_consumed_timestep: nil
    )
    recovery_codes
  end

  # Issues a new set of recovery codes and invalidates the old ones.
  #
  # Requires a working second factor (a TOTP code or one of the unused recovery
  # codes), so the list can only be replaced by somebody who can already sign
  # in. The secret is not touched: a lost authenticator is handled by disabling
  # and enabling the second factor again, which generates a new secret.
  def regenerate_two_factor_recovery_codes!(code)
    return false unless two_factor_enabled?
    return false unless verify_two_factor_code(code)

    recovery_codes = new_recovery_codes
    update!(otp_recovery_code_digests: encode_recovery_codes(recovery_codes))
    recovery_codes
  end

  def disable_two_factor!
    update!(
      otp_required_for_login: false,
      otp_setup_in_progress: false,
      otp_secret: nil,
      otp_recovery_code_digests: nil,
      otp_consumed_timestep: nil
    )
  end

  # Accepts a TOTP code or one of the unused recovery codes. A recovery code can
  # be used once, a TOTP code cannot be reused within its timestep.
  def verify_two_factor_code(code)
    code = code.to_s.strip
    return false if code.empty?

    verify_otp(code) || consume_recovery_code!(code)
  end

  def unused_recovery_code_count
    recovery_code_digests.size
  end

  def otp_provisioning_uri(issuer: APP_CONFIG.global_service_name || "Lamprey")
    ROTP::TOTP.new(two_factor_otp_secret, issuer: issuer).provisioning_uri(username)
  end

  private

  def verify_otp(code)
    secret = two_factor_otp_secret
    return false if secret.blank?

    totp = ROTP::TOTP.new(secret)
    timestamp = totp.verify(
      code.gsub(/\s+/, ''),
      drift_behind: OTP_DRIFT,
      drift_ahead: OTP_DRIFT,
      after: otp_consumed_timestep && otp_consumed_timestep * totp.interval
    )
    return false unless timestamp

    timestep = timestamp / totp.interval
    return false if otp_consumed_timestep.present? && timestep <= otp_consumed_timestep

    update_column(:otp_consumed_timestep, timestep)
    true
  end

  def consume_recovery_code!(code)
    digests = recovery_code_digests
    return false if digests.empty?

    digest = self.class.digest_recovery_code(code)
    index = digests.index { |stored| ActiveSupport::SecurityUtils.secure_compare(stored, digest) }
    return false unless index

    digests.delete_at(index)
    update_column(:otp_recovery_code_digests, digests.to_json)
    true
  end

  def recovery_code_digests
    raw = self[:otp_recovery_code_digests]
    raw.present? ? JSON.parse(raw) : []
  end

  def new_recovery_codes
    Array.new(RECOVERY_CODE_COUNT) { self.class.generate_recovery_code }
  end

  def encode_recovery_codes(recovery_codes)
    recovery_codes.map { |code| self.class.digest_recovery_code(code) }.to_json
  end

  module ClassMethods
    def generate_otp_secret
      ROTP::Base32.random
    end

    def generate_recovery_code
      SecureRandom.hex(RECOVERY_CODE_BYTES)
    end

    # Recovery codes are compared and stored case- and punctuation-insensitively
    # so that the codes can be shown as e.g. "a1b2-c3d4-e5f6-7890".
    def digest_recovery_code(code)
      Digest::SHA256.hexdigest(code.to_s.downcase.gsub(/[^a-z0-9]/, ''))
    end
  end
end
