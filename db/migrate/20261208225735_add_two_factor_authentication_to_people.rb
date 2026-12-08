class AddTwoFactorAuthenticationToPeople < ActiveRecord::Migration[8.1]
  def change
    change_table :people, bulk: true do |t|
      # The second factor is enforced only when this is true. It is set once the
      # person has proved that the stored secret is in their authenticator app.
      t.boolean :otp_required_for_login, default: false, null: false

      # Distinguishes deliberate enrollment from the unused OTP seed that older
      # accounts already receive at creation.
      t.boolean :otp_setup_in_progress, default: false, null: false

      # JSON array of SHA-256 digests of the unused recovery codes. The codes
      # themselves are shown once and never stored.
      t.text :otp_recovery_code_digests

      # Timestep of the last accepted TOTP code, so that a code cannot be
      # replayed within its validity window.
      t.integer :otp_consumed_timestep
    end
  end
end
