require 'spec_helper'

describe TwoFactorSettingsController, type: :controller do

  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, member_of: community) }

  before(:each) do
    @request.host = "#{community.ident}.lvh.me"
    @request.env[:current_marketplace] = community
    sign_in_for_spec(person)
    allow(controller).to receive(:person_signed_in?).and_return(true)
  end

  def enable_two_factor(person)
    person.start_two_factor_setup!
    person.confirm_two_factor!(ROTP::TOTP.new(person.two_factor_otp_secret).now)
  end

  def current_totp_code(person)
    ROTP::TOTP.new(person.reload.two_factor_otp_secret).now
  end

  describe "GET #show" do
    it "shows the setup page for a started setup" do
      person.start_two_factor_setup!

      get :show, params: {person_id: person.username}

      expect(response).to have_http_status(:ok)
    end

    it "returns to the account settings when no setup is in progress" do
      get :show, params: {person_id: person.username}

      expect(response).to redirect_to(account_person_settings_path(person))
      expect(flash[:error]).to be_present
    end

    it "returns to the account settings when the second factor is already on" do
      enable_two_factor(person)

      get :show, params: {person_id: person.username}

      expect(response).to redirect_to(account_person_settings_path(person))
    end
  end

  describe "POST #create" do
    it "starts the setup and shows it" do
      post :create, params: {person_id: person.username}

      expect(person.reload.two_factor_setup_in_progress?).to eq true
      expect(person.two_factor_enabled?).to eq false
      expect(response).to redirect_to(person_two_factor_settings_path(person))
    end

    it "replaces a secret that has not been confirmed" do
      person.start_two_factor_setup!
      first_secret = person.two_factor_otp_secret

      post :create, params: {person_id: person.username}

      expect(person.reload.two_factor_otp_secret).not_to eq first_secret
    end

    it "does not touch an enabled second factor" do
      enable_two_factor(person)
      secret = person.reload.two_factor_otp_secret

      post :create, params: {person_id: person.username}

      expect(person.reload.two_factor_otp_secret).to eq secret
      expect(person.two_factor_enabled?).to eq true
      expect(response).to redirect_to(account_person_settings_path(person))
    end
  end

  describe "POST #confirm" do
    before { person.start_two_factor_setup! }

    it "turns the second factor on and shows the recovery codes once" do
      post :confirm, params: {person_id: person.username, otp_attempt: current_totp_code(person)}

      expect(person.reload.two_factor_enabled?).to eq true
      expect(person.unused_recovery_code_count).to eq TwoFactorAuthentication::RECOVERY_CODE_COUNT
      expect(response).to have_http_status(:ok)
    end

    it "does not turn the second factor on with a wrong code" do
      post :confirm, params: {person_id: person.username, otp_attempt: "000000"}

      expect(person.reload.two_factor_enabled?).to eq false
      expect(response).to redirect_to(person_two_factor_settings_path(person))
      expect(flash[:error]).to be_present
    end

    it "does not turn an enabled second factor on again" do
      enable_two_factor(person)

      post :confirm, params: {person_id: person.username, otp_attempt: current_totp_code(person)}

      expect(response).to redirect_to(account_person_settings_path(person))
      expect(person.reload.two_factor_enabled?).to eq true
    end
  end

  describe "POST #destroy" do
    before { enable_two_factor(person) }

    it "turns the second factor off with the current password" do
      post :destroy, params: {person_id: person.username, current_password: "testi"}

      expect(person.reload.two_factor_enabled?).to eq false
      expect(response).to redirect_to(account_person_settings_path(person))
      expect(flash[:notice]).to be_present
    end

    it "keeps the second factor on with a wrong password" do
      post :destroy, params: {person_id: person.username, current_password: "wrongpassword"}

      expect(person.reload.two_factor_enabled?).to eq true
      expect(response).to redirect_to(account_person_settings_path(person))
      expect(flash[:error]).to be_present
    end

    it "keeps the second factor on without a password" do
      post :destroy, params: {person_id: person.username}

      expect(person.reload.two_factor_enabled?).to eq true
    end

    it "does not let an admin remove someone else's second factor" do
      other_person = FactoryBot.create(:person, member_of: community)
      other_person.start_two_factor_setup!
      other_person.confirm_two_factor!(ROTP::TOTP.new(other_person.two_factor_otp_secret).now)
      allow(controller).to receive(:current_person).and_return(person)

      post :destroy, params: {person_id: other_person.username, current_password: "testi"}

      expect(other_person.reload.two_factor_enabled?).to eq true
      expect(response).to redirect_to("http://#{@request.host}/")
    end
  end

  # 管理者の必須化（Issue #190）: 管理画面から送られてくる入口
  describe "GET #setup" do
    it "starts the setup and shows the QR page" do
      get :setup, params: {person_id: person.username}

      expect(person.reload.two_factor_setup_in_progress?).to eq true
      expect(response).to redirect_to(person_two_factor_settings_path(person))
    end

    it "keeps the secret when the setup is already in progress" do
      person.start_two_factor_setup!
      secret = person.two_factor_otp_secret

      get :setup, params: {person_id: person.username}

      expect(person.reload.two_factor_otp_secret).to eq secret
    end

    it "returns to the account settings when the second factor is already on" do
      enable_two_factor(person)

      get :setup, params: {person_id: person.username}

      expect(response).to redirect_to(account_person_settings_path(person))
    end
  end

  # リカバリーコードの再発行（Issue #190）
  describe "recovery codes" do
    let!(:recovery_codes) { enable_two_factor(person) }

    it "shows the renewal form" do
      get :recovery_codes, params: {person_id: person.username}

      expect(response).to have_http_status(:ok)
    end

    it "shows the renewal form only when the second factor is on" do
      other = FactoryBot.create(:person, member_of: community)
      allow(controller).to receive(:current_person).and_return(other)
      allow(controller).to receive(:person_signed_in?).and_return(true)

      get :recovery_codes, params: {person_id: other.username}

      expect(response).to redirect_to(account_person_settings_path(other))
    end

    it "reissues the codes with a valid TOTP code" do
      post :regenerate_recovery_codes,
           params: {person_id: person.username, otp_attempt: current_totp_code(person)}

      expect(response).to have_http_status(:ok)
      expect(person.reload.unused_recovery_code_count)
        .to eq TwoFactorAuthentication::RECOVERY_CODE_COUNT
    end

    it "reissues the codes with an unused recovery code" do
      post :regenerate_recovery_codes,
           params: {person_id: person.username, otp_attempt: recovery_codes.first}

      expect(response).to have_http_status(:ok)
      # 使った 1 個は消費され、その後 10 個が新しく発行される
      expect(person.reload.unused_recovery_code_count)
        .to eq TwoFactorAuthentication::RECOVERY_CODE_COUNT
      # 古いコードは（使っていないものも）すべて無効になる
      expect(person.verify_two_factor_code(recovery_codes.last)).to eq false
    end

    it "keeps the old codes with a wrong code" do
      post :regenerate_recovery_codes,
           params: {person_id: person.username, otp_attempt: "000000"}

      expect(response).to redirect_to(person_two_factor_recovery_codes_path(person))
      expect(flash[:error]).to be_present
      expect(person.reload.unused_recovery_code_count).to eq recovery_codes.size
    end
  end
end
