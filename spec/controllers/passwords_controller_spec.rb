require 'spec_helper'

describe PasswordsController, type: :controller do

  let(:community) do
    FactoryBot.create(:community,
                      consent: "test_consent0.1",
                      settings: {"locales" => ["en"]})
  end

  let(:person) do
    FactoryBot.create(:person,
                      username: "passwordreset",
                      community_id: community.id,
                      locale: "en",
                      password: "testi").tap do |p|
      FactoryBot.create(:community_membership,
                        person: p,
                        community: community,
                        admin: 0,
                        consent: "test_consent0.1",
                        last_page_load_date: DateTime.now,
                        status: "accepted")
    end
  end

  before(:each) do
    @request.env["devise.mapping"] = Devise.mappings[:person]
    @request.host = "#{community.ident}.lvh.me"
    @request.env[:current_marketplace] = community
  end

  def two_factor
    person.start_two_factor_setup!
    person.confirm_two_factor!(ROTP::TOTP.new(person.two_factor_otp_secret).now)
  end

  def reset_password(password: "newpassword", confirmation: password, token: nil)
    token ||= person.reset_password_token_if_needed
    put :update, params: {
      person: {
        reset_password_token: token,
        password: password,
        password_confirmation: confirmation
      }
    }
  end

  def signed_in?
    session["warden.user.person.key"].present?
  end

  context "when the person has no second factor" do
    it "changes the password and signs the person in, as before" do
      reset_password

      expect(person.reload.valid_password?("newpassword")).to eq true
      expect(signed_in?).to eq true
      expect(response).to redirect_to("http://#{@request.host}/en/")
    end

    it "changes nothing and does not sign in when the confirmation does not match" do
      reset_password(confirmation: "otherpassword")

      expect(person.reload.valid_password?("testi")).to eq true
      expect(signed_in?).to eq false
    end
  end

  context "when the person has a second factor" do
    before { two_factor }

    it "changes the password without signing the person in" do
      reset_password

      expect(person.reload.valid_password?("newpassword")).to eq true
      expect(signed_in?).to eq false
    end

    it "sends the person to the login page with an explanation" do
      reset_password

      expect(response).to redirect_to("/en/login")
      expect(flash[:notice]).to eq I18n.t("passwords.updated_with_two_factor")
    end

    it "keeps the second factor, so the authenticator still works" do
      reset_password

      expect(person.reload.two_factor_enabled?).to eq true
    end

    it "does not change the password when the confirmation does not match" do
      reset_password(confirmation: "otherpassword")

      expect(person.reload.valid_password?("testi")).to eq true
      expect(assigns(:person).errors[:password_confirmation]).to be_present
      expect(signed_in?).to eq false
      expect(response).not_to redirect_to("/en/login")
    end

    it "does not change the password when the reset is rejected" do
      reset_password(password: "", confirmation: "")

      expect(person.reload.valid_password?("testi")).to eq true
      expect(signed_in?).to eq false
      expect(response).not_to redirect_to("/en/login")
    end

    it "does not sign the person in with an invalid token" do
      reset_password(token: "not-a-real-token")

      expect(person.reload.valid_password?("testi")).to eq true
      expect(signed_in?).to eq false
    end
  end
end
