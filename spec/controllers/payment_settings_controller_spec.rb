# frozen_string_literal: true

require 'spec_helper'

# Express のオンボーディング遷移（Issue #173）
describe PaymentSettingsController, type: :controller do
  let(:community) { FactoryBot.create(:community, country: 'JP', currency: 'JPY') }
  let(:person) { FactoryBot.create(:person, member_of: community) }

  before do
    @request.host = "#{community.ident}.lvh.me"
    @request.env[:current_marketplace] = community
    private_key = TransactionService::Store::PaymentSettings.encrypt_value('sk_test_123456789012345678901234', false)
    FactoryBot.create(:payment_settings,
                      community_id: community.id,
                      payment_gateway: 'stripe',
                      api_verified: true,
                      commission_from_seller: 10,
                      api_private_key: private_key,
                      api_publishable_key: 'pk_test_123456789012345678901234')
    sign_in_for_spec(person)
  end

  describe 'POST #create' do
    it '事業者区分だけで Express アカウントを作り、Stripe へのリダイレクトへ送る' do
      captured = nil
      allow(Stripe::Account).to receive(:create) do |params|
        captured = params
        double(id: 'acct_express_1')
      end

      post :create, params: { person_id: person.username, stripe_account_form_onboarding: { business_type: 'company' } }

      expect(response).to redirect_to(person_payment_settings_redirect_to_stripe_path(person.username))
      expect(captured).to include(type: 'express', country: 'JP', business_type: 'company')
      expect(StripeAccount.find_by(person_id: person.id).stripe_seller_id).to eq 'acct_express_1'
    end

    it '事業者区分がないときは Stripe を呼ばずに設定画面へ戻す' do
      expect(Stripe::Account).not_to receive(:create)

      post :create, params: { person_id: person.username, stripe_account_form_onboarding: { business_type: '' } }

      expect(response).to have_http_status(:ok)
      expect(flash[:error]).to be_present
      expect(StripeAccount.find_by(person_id: person.id)).to be_nil
    end

    it 'Stripe がエラーを返したら設定画面にエラーを出し、アカウントを作らない' do
      allow(Stripe::Account).to receive(:create)
        .and_raise(Stripe::InvalidRequestError.new('Country not supported', nil))

      post :create, params: { person_id: person.username, stripe_account_form_onboarding: { business_type: 'individual' } }

      expect(response).to have_http_status(:ok)
      expect(flash[:error]).to include('Country not supported')
      expect(StripeAccount.find_by(person_id: person.id)).to be_nil
    end

    it 'アカウント済みなら新しく作らずに既存のアカウントを使う' do
      FactoryBot.create(:stripe_account, community_id: community.id, person_id: person.id,
                                         stripe_seller_id: 'acct_existing')
      expect(Stripe::Account).not_to receive(:create)

      post :create, params: { person_id: person.username, stripe_account_form_onboarding: { business_type: 'individual' } }

      expect(response).to redirect_to(person_payment_settings_redirect_to_stripe_path(person.username))
    end
  end

  describe 'GET #redirect_to_stripe' do
    it 'アカウントがなければ設定画面へ戻してエラーを出す' do
      get :redirect_to_stripe, params: { person_id: person.username }

      expect(response).to redirect_to(action: :index)
      expect(flash[:error]).to eq I18n.t('stripe_accounts.seller_account_not_connected')
    end

    it 'Account Link を作って Stripe のホスト画面へリダイレクトする' do
      FactoryBot.create(:stripe_account, community_id: community.id, person_id: person.id,
                                         stripe_seller_id: 'acct_express_1',
                                         details_submitted: true,
                                         charges_enabled: true,
                                         payouts_enabled: true)
      captured = nil
      allow(Stripe::AccountLink).to receive(:create) do |params|
        captured = params
        { url: 'https://connect.stripe.com/setup/express/abc' }
      end

      get :redirect_to_stripe, params: { person_id: person.username }

      expect(response.location).to eq 'https://connect.stripe.com/setup/express/abc'
      expect(captured[:type]).to eq 'account_update'
      expect(captured[:refresh_url]).to eq person_payment_settings_redirect_to_stripe_url(person.username)
      expect(captured[:return_url]).to eq person_payment_settings_stripe_callback_url(person.username)
      expect(captured[:refresh_url]).not_to eq captured[:return_url]
    end
  end

  describe 'GET #stripe_dashboard' do
    it 'オンボーディング済みなら Express ダッシュボードへリダイレクトする' do
      FactoryBot.create(:stripe_account, community_id: community.id, person_id: person.id,
                                         stripe_seller_id: 'acct_express_1',
                                         details_submitted: true,
                                         charges_enabled: true,
                                         payouts_enabled: true)
      allow(Stripe::Account).to receive(:create_login_link)
        .and_return(Stripe::LoginLink.construct_from(url: 'https://connect.stripe.com/express/abc'))

      get :stripe_dashboard, params: { person_id: person.username }

      expect(response.location).to eq 'https://connect.stripe.com/express/abc'
    end

    it 'オンボーディング未完了なら設定画面へ戻す' do
      FactoryBot.create(:stripe_account, community_id: community.id, person_id: person.id,
                                         stripe_seller_id: 'acct_express_1',
                                         details_submitted: true,
                                         charges_enabled: true,
                                         payouts_enabled: false)
      expect(Stripe::Account).not_to receive(:create_login_link)

      get :stripe_dashboard, params: { person_id: person.username }

      expect(response).to redirect_to(action: :index)
    end

    it 'Stripe がエラーを返したら設定画面へ戻す' do
      FactoryBot.create(:stripe_account, community_id: community.id, person_id: person.id,
                                         stripe_seller_id: 'acct_express_1',
                                         details_submitted: true,
                                         charges_enabled: true,
                                         payouts_enabled: true)
      allow(Stripe::Account).to receive(:create_login_link)
        .and_raise(Stripe::InvalidRequestError.new('No dashboard access', nil))

      get :stripe_dashboard, params: { person_id: person.username }

      expect(response).to redirect_to(person_payment_settings_path(person.username))
      expect(flash[:error]).to eq 'No dashboard access'
    end
  end

  describe 'GET #stripe_callback' do
    it 'Stripe の最新状態を保存して設定画面へ戻す' do
      FactoryBot.create(:stripe_account, community_id: community.id, person_id: person.id,
                                         stripe_seller_id: 'acct_express_1')
      account = double(charges_enabled: true,
                       payouts_enabled: true,
                       details_submitted: true,
                       requirements: double(currently_due: [], disabled_reason: nil))
      allow(Stripe::Account).to receive(:retrieve).and_return(account)

      get :stripe_callback, params: { person_id: person.username }

      expect(response).to redirect_to(person_payment_settings_path(person.username))
      expect(StripeAccount.find_by(person_id: person.id).payouts_enabled).to be true
    end

    it 'Stripe の取得に失敗しても設定画面へ戻す（Webhook が追いつく）' do
      FactoryBot.create(:stripe_account, community_id: community.id, person_id: person.id,
                                         stripe_seller_id: 'acct_express_1')
      allow(Stripe::Account).to receive(:retrieve).and_raise(Stripe::APIConnectionError.new('network down'))

      get :stripe_callback, params: { person_id: person.username }

      expect(response).to redirect_to(person_payment_settings_path(person.username))
    end
  end
end
