require 'spec_helper'

describe SessionsController, "POST create", type: :controller do

  before(:each) do
    community1 = FactoryBot.create(:community,
                                    consent: "test_consent0.1",
                                    settings: {"locales" => ["en", "fi"]},
                                    real_name_required: true)

    person1 = FactoryBot.create(:person,
                                 username: "testpersonusername",
                                 is_admin: 0, "locale" => "en",
                                 encrypted_password: "$2a$10$WQHcobA3hrTdSDh1jfiMquuSZpM3rXlcMU71bhE1lejzBa3zN7yY2",
                                 given_name: "Kassi",
                                 family_name: "Testperson1",
                                 phone_number: "0000-123456",
                                 created_at: "2012-05-04 18:17:04",
                                 community_id: community1.id)

    FactoryBot.create(:community_membership,
                        person: person1,
                        community: community1,
                        admin: 1,
                        consent: "test_consent0.1",
                        last_page_load_date: DateTime.now,
                        status: "accepted" )

    @request.host = "#{community1.ident}.lvh.me"
    @request.env[:current_marketplace] = community1
  end

  it "redirects back to original community's domain" do
    RequestStore.store[:clp_enabled] = false
    post :create, params: {:person  => {:login => "testpersonusername", :password => "testi"}}
    expect(response).to redirect_to "http://#{@request.host}/"
  end
end

describe SessionsController, "two-step login", type: :controller do

  let(:community) do
    FactoryBot.create(:community,
                      consent: "test_consent0.1",
                      settings: {"locales" => ["en", "fi"]})
  end

  let(:person) do
    FactoryBot.create(:person,
                      username: "twosteplogin",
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
    @request.host = "#{community.ident}.lvh.me"
    @request.env[:current_marketplace] = community
  end

  let(:two_factor) do
    person.start_two_factor_setup!
    person.confirm_two_factor!(ROTP::TOTP.new(person.two_factor_otp_secret).now)
  end

  let(:recovery_codes) { two_factor }

  # A login with a second factor is two separate requests, but a controller spec
  # keeps one request env for both of them. Warden caches the winning strategy and
  # the authenticated user in that env, and Devise leaves its params-authentication
  # flag in it, so reset those after each step to get what a fresh request sees.
  def next_request!
    warden.clear_strategies_cache!(scope: :person)
    warden.instance_variable_get(:@users).clear
    request.env.delete('devise.allow_params_authentication')
  end

  def post_password(password = "testi")
    post :create, params: {person: {login: person.username, password: password}}
    next_request!
  end

  def post_code(code)
    post :verify_two_factor, params: {otp_attempt: code}
    next_request!
  end

  def current_totp_code(secret = person.two_factor_otp_secret)
    ROTP::TOTP.new(secret).now
  end

  def pending_login(attributes = {})
    session[TwoFactorLogin::PENDING_SESSION_KEY] = {
      "person_id" => person.id,
      "requested_at" => Time.current.to_i,
      "failed_attempts" => 0
    }.merge(attributes)
  end

  def signed_in?
    session["warden.user.person.key"].present?
  end

  context "when the person has no second factor" do
    it "signs in with the password only" do
      post_password

      expect(signed_in?).to eq true
      expect(response).to redirect_to "http://#{@request.host}/"
    end
  end

  context "when the person has a second factor" do
    before { two_factor }

    it "does not sign in with the password only" do
      post_password

      expect(response).to redirect_to login_two_factor_path
      expect(signed_in?).to eq false
      expect(session[TwoFactorLogin::PENDING_SESSION_KEY]).to include("person_id" => person.id)
    end

    it "shows the code form for a pending login" do
      pending_login

      get :two_factor

      expect(response).to have_http_status(:ok)
    end

    it "signs in with the password and a valid TOTP code" do
      post_password
      post_code(current_totp_code)

      expect(signed_in?).to eq true
      expect(session[TwoFactorLogin::PENDING_SESSION_KEY]).to be_nil
      expect(response).to redirect_to "http://#{@request.host}/"
    end

    it "signs in with a recovery code" do
      post_password
      post_code(recovery_codes.first)

      expect(signed_in?).to eq true
      expect(person.reload.unused_recovery_code_count).to eq recovery_codes.size - 1
    end

    it "does not sign in with a wrong code" do
      post_password
      post_code("000000")

      expect(signed_in?).to eq false
      expect(response).to redirect_to login_two_factor_path
      expect(flash[:error]).to be_present
      expect(session[TwoFactorLogin::PENDING_SESSION_KEY]["failed_attempts"]).to eq 1
    end

    it "does not sign in with a code for another person's secret" do
      post_password
      post_code(current_totp_code(ROTP::Base32.random))

      expect(signed_in?).to eq false
    end

    it "does not sign in with a TOTP code that was already used" do
      code = current_totp_code
      pending_login
      post_code(code)
      expect(signed_in?).to eq true

      # Same code, same person, new login in a new browser session.
      session.clear
      pending_login
      post_code(code)

      expect(signed_in?).to eq false
    end

    it "drops the pending login after a few wrong codes" do
      post_password
      TwoFactorLogin::MAX_FAILED_ATTEMPTS.times { post_code("000000") }
      post_code(current_totp_code)

      expect(signed_in?).to eq false
      expect(session[TwoFactorLogin::PENDING_SESSION_KEY]).to be_nil
      expect(response).to redirect_to login_path
    end

    it "drops a pending login that is too old" do
      post_password

      Timecop.freeze(Time.current + TwoFactorLogin::PENDING_TTL + 1.minute) do
        post_code(current_totp_code)
      end

      expect(signed_in?).to eq false
      expect(response).to redirect_to login_path
    end

    it "does not sign in when the second factor was removed between the steps" do
      post_password
      code = current_totp_code
      person.disable_two_factor!
      post_code(code)

      expect(signed_in?).to eq false
      expect(response).to redirect_to login_path
    end

    it "does not sign in without a pending login" do
      get :two_factor
      expect(response).to redirect_to login_path

      post_code(current_totp_code)

      expect(signed_in?).to eq false
      expect(response).to redirect_to login_path
    end

    it "does not sign in with an empty code" do
      post_password
      post_code("")

      expect(signed_in?).to eq false
    end
  end
end
