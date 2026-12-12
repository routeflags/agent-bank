require 'spec_helper'

describe Person, "two-factor authentication" do

  let(:person) { FactoryBot.create(:person) }

  def totp_code(secret, at: Time.now)
    ROTP::TOTP.new(secret).at(at)
  end

  def enable_two_factor(person)
    person.start_two_factor_setup!
    person.confirm_two_factor!(totp_code(person.two_factor_otp_secret))
  end

  describe "#start_two_factor_setup!" do
    it "does not treat the default OTP secret as an unfinished setup" do
      expect(person.otp_secret).to be_present
      expect(person.two_factor_setup_in_progress?).to eq false
    end

    it "stores the secret encrypted and does not enable the second factor yet" do
      person.start_two_factor_setup!
      secret = person.two_factor_otp_secret

      expect(secret).to be_present
      expect(person.two_factor_enabled?).to eq false
      expect(person.two_factor_setup_in_progress?).to eq true

      stored = person.reload[:otp_secret]
      expect(stored).to be_present
      expect(stored).not_to eq secret
      expect(stored).not_to include secret
      expect(person.two_factor_otp_secret).to eq secret
    end

    it "generates a new secret on every call" do
      person.start_two_factor_setup!
      first = person.two_factor_otp_secret
      person.start_two_factor_setup!

      expect(person.reload.two_factor_otp_secret).not_to eq first
    end
  end

  describe "#confirm_two_factor!" do
    before { person.start_two_factor_setup! }

    it "enables the second factor and returns recovery codes that are not stored in clear text" do
      secret = person.two_factor_otp_secret
      recovery_codes = person.confirm_two_factor!(totp_code(secret))

      expect(recovery_codes.size).to eq TwoFactorAuthentication::RECOVERY_CODE_COUNT
      expect(recovery_codes.uniq.size).to eq recovery_codes.size
      expect(person.reload.two_factor_enabled?).to eq true
      expect(person.two_factor_setup_in_progress?).to eq false
      expect(person.unused_recovery_code_count).to eq recovery_codes.size

      stored = person[:otp_recovery_code_digests]
      recovery_codes.each { |code| expect(stored).not_to include code }
    end

    it "does not enable the second factor with a wrong code" do
      expect(person.confirm_two_factor!("000000")).to eq false
      expect(person.reload.two_factor_enabled?).to eq false
      expect(person.unused_recovery_code_count).to eq 0
    end

    it "does not enable the second factor when no setup has been started" do
      person.update!(otp_secret: nil)

      expect(person.confirm_two_factor!(totp_code(ROTP::Base32.random))).to eq false
      expect(person.reload.two_factor_enabled?).to eq false
    end
  end

  describe "#verify_two_factor_code" do
    before { enable_two_factor(person) }

    it "accepts the current TOTP code" do
      expect(person.verify_two_factor_code(totp_code(person.two_factor_otp_secret))).to eq true
    end

    it "accepts a TOTP code within the allowed drift" do
      code = totp_code(person.two_factor_otp_secret, at: 20.seconds.ago)

      expect(person.verify_two_factor_code(code)).to eq true
    end

    it "rejects a wrong TOTP code" do
      expect(person.verify_two_factor_code("000000")).to eq false
    end

    it "rejects a blank code" do
      expect(person.verify_two_factor_code(nil)).to eq false
      expect(person.verify_two_factor_code("  ")).to eq false
    end

    it "rejects a TOTP code that has already been used in the same timestep" do
      code = totp_code(person.two_factor_otp_secret)

      expect(person.verify_two_factor_code(code)).to eq true
      expect(person.reload.verify_two_factor_code(code)).to eq false
    end
  end

  describe "recovery codes" do
    let!(:recovery_codes) { enable_two_factor(person) }

    it "accepts a recovery code and then rejects it" do
      code = recovery_codes.first

      expect(person.verify_two_factor_code(code)).to eq true
      expect(person.reload.unused_recovery_code_count).to eq recovery_codes.size - 1
      expect(person.verify_two_factor_code(code)).to eq false
    end

    it "accepts a recovery code typed without the grouping dashes and in upper case" do
      code = recovery_codes.first
      typed = code.scan(/.{1,4}/).join("-").upcase

      expect(person.verify_two_factor_code(typed)).to eq true
    end

    it "rejects an unknown recovery code" do
      expect(person.verify_two_factor_code("0000-0000-0000-0000")).to eq false
      expect(person.reload.unused_recovery_code_count).to eq recovery_codes.size
    end
  end

  describe "#regenerate_two_factor_recovery_codes!" do
    let!(:recovery_codes) { enable_two_factor(person) }

    it "issues a new set of codes with a working TOTP code and invalidates the old ones" do
      # 直前の confirm で使ったタイムステップは再利用できないので、次のステップのコードを使う
      new_codes = person.regenerate_two_factor_recovery_codes!(
        totp_code(person.two_factor_otp_secret, at: 30.seconds.from_now)
      )

      expect(new_codes.size).to eq TwoFactorAuthentication::RECOVERY_CODE_COUNT
      expect(person.reload.unused_recovery_code_count).to eq new_codes.size
      expect(person.verify_two_factor_code(recovery_codes.first)).to eq false
      expect(person.verify_two_factor_code(new_codes.first)).to eq true
    end

    it "issues a new set of codes from an unused recovery code, which is consumed" do
      new_codes = person.regenerate_two_factor_recovery_codes!(recovery_codes.first)

      expect(new_codes.size).to eq TwoFactorAuthentication::RECOVERY_CODE_COUNT
      # 古いコードは全て無効（使用したものを含む）
      recovery_codes.each do |code|
        expect(person.verify_two_factor_code(code)).to eq false
      end
      expect(person.verify_two_factor_code(new_codes.first)).to eq true
    end

    it "does not replace the codes with a wrong code" do
      expect(person.regenerate_two_factor_recovery_codes!("000000")).to eq false
      expect(person.reload.unused_recovery_code_count).to eq recovery_codes.size
      expect(person.verify_two_factor_code(recovery_codes.first)).to eq true
    end

    it "does nothing when the second factor is off" do
      other = FactoryBot.create(:person)

      expect(other.regenerate_two_factor_recovery_codes!("000000")).to eq false
      expect(other.unused_recovery_code_count).to eq 0
    end
  end

  describe "#disable_two_factor!" do
    before { enable_two_factor(person) }

    it "removes the secret and the recovery codes" do
      person.disable_two_factor!

      expect(person.reload.two_factor_enabled?).to eq false
      expect(person.otp_setup_in_progress?).to eq false
      expect(person.two_factor_otp_secret).to be_nil
      expect(person[:otp_recovery_code_digests]).to be_nil
      expect(person.unused_recovery_code_count).to eq 0
    end

    it "makes a previously valid TOTP code useless" do
      person.disable_two_factor!

      expect(person.verify_two_factor_code("000000")).to eq false
    end
  end

  describe "#otp_provisioning_uri" do
    before { person.start_two_factor_setup! }

    it "encodes the secret and the username for authenticator apps" do
      uri = person.otp_provisioning_uri

      expect(uri).to start_with("otpauth://totp/")
      expect(uri).to include("secret=#{person.two_factor_otp_secret}")
      expect(uri).to include(CGI.escape(person.username))
    end
  end
end
