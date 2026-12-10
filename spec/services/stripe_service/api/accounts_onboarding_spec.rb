# frozen_string_literal: true

require 'spec_helper'

# Express のコネクテッドアカウント作成と Account Link
# （Issue #173）
describe StripeService::API::Accounts do
  let(:community) { FactoryBot.create(:community, country: 'JP', currency: 'JPY') }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }
  let(:accounts_api) { StripeService::API::Accounts.new }

  before do
    private_key = TransactionService::Store::PaymentSettings.encrypt_value('sk_test_123456789012345678901234', false)
    FactoryBot.create(:payment_settings,
                      community_id: community.id,
                      payment_gateway: 'stripe',
                      api_private_key: private_key,
                      api_publishable_key: 'pk_test_123456789012345678901234')
  end

  describe '#create_onboarding' do
    def create_account(business_type:, email: 'seller@example.com')
      captured = nil
      allow(Stripe::Account).to receive(:create) do |params|
        captured = params
        double(id: 'acct_express_1')
      end

      result = accounts_api.create_onboarding(
        community_id: community.id,
        person_id: person.id,
        body: { business_type: business_type, email: email, url: 'https://example.com/u/seller' }
      )

      [result, captured]
    end

    it '事業者区分と日本固定の国で Express アカウントを作る' do
      result, payload = create_account(business_type: 'company')

      expect(result[:success]).to eq true
      expect(payload).to include(
        type: 'express',
        country: 'JP',
        business_type: 'company',
        email: 'seller@example.com',
        requested_capabilities: %w[card_payments transfers]
      )
      expect(payload[:business_profile]).to include(mcc: StripeService::API::StripeAPIWrapper::DEFAULT_MCC)
      expect(StripeAccount.find_by(person_id: person.id).stripe_seller_id).to eq 'acct_express_1'
    end

    it 'Custom 専用の account_token は送らない' do
      _result, payload = create_account(business_type: 'individual')

      expect(payload).not_to have_key(:account_token)
    end

    it 'destination charges では手動送金スケジュールを設定する' do
      _result, payload = create_account(business_type: 'individual')

      expect(payload[:settings]).to eq(payouts: { schedule: { interval: 'manual' } })
    end

    it 'Stripe がエラーを返したら失敗として返す' do
      allow(Stripe::Account).to receive(:create).and_raise(Stripe::InvalidRequestError.new('Invalid country', nil))

      result = accounts_api.create_onboarding(
        community_id: community.id,
        person_id: person.id,
        body: { business_type: 'individual', email: 'seller@example.com' }
      )

      expect(result[:success]).to eq false
      expect(result[:error_msg]).to eq 'Invalid country'
      expect(StripeAccount.find_by(person_id: person.id)).to be_nil
    end
  end

  describe '#create_account_link' do
    it 'refresh_url と return_url を別々に渡し、種別どおりのリンクを作る' do
      captured = nil
      allow(Stripe::AccountLink).to receive(:create) do |params|
        captured = params
        { url: 'https://connect.stripe.com/setup/express/abc' }
      end

      url = accounts_api.create_account_link(
        community_id: community.id,
        account_id: 'acct_express_1',
        return_url: 'https://example.com/return',
        refresh_url: 'https://example.com/refresh',
        type: 'account_onboarding'
      )

      expect(captured).to eq(account: 'acct_express_1',
                             refresh_url: 'https://example.com/refresh',
                             return_url: 'https://example.com/return',
                             type: 'account_onboarding')
      expect(url).to eq 'https://connect.stripe.com/setup/express/abc'
    end
  end

  describe '#create_dashboard_link' do
    it '出品者を Express ダッシュボードへ送る一時リンクを作る' do
      expect(Stripe::Account).to receive(:create_login_link)
        .with('acct_express_1')
        .and_return(Stripe::LoginLink.construct_from(url: 'https://connect.stripe.com/express/abc'))

      url = accounts_api.create_dashboard_link(community_id: community.id, account_id: 'acct_express_1')

      expect(url).to eq 'https://connect.stripe.com/express/abc'
    end
  end

  describe '#refresh_status' do
    let!(:stripe_account) do
      FactoryBot.create(:stripe_account, community_id: community.id, person_id: person.id,
                                         stripe_seller_id: 'acct_express_1')
    end

    it 'Stripe から取得した Connect の状態を DB に反映する' do
      account = double(charges_enabled: true,
                       payouts_enabled: false,
                       details_submitted: true,
                       requirements: double(currently_due: ['external_account'],
                                            disabled_reason: 'requirements.past_due'))
      allow(Stripe::Account).to receive(:retrieve).and_return(account)

      result = accounts_api.refresh_status(community_id: community.id, person_id: person.id)

      expect(result[:success]).to eq true
      stripe_account.reload
      expect(stripe_account.charges_enabled).to be true
      expect(stripe_account.payouts_enabled).to be false
      expect(stripe_account.details_submitted).to be true
      expect(stripe_account.requirements_disabled_reason).to eq 'requirements.past_due'
      expect(JSON.parse(stripe_account.requirements_currently_due)).to eq ['external_account']
      expect(stripe_account.connect_updated_at).to be_present
    end

    it 'アカウントがなければ Stripe を呼ばない' do
      StripeAccount.delete_all
      expect(Stripe::Account).not_to receive(:retrieve)

      result = accounts_api.refresh_status(community_id: community.id, person_id: person.id)

      expect(result[:success]).to eq true
    end

    it 'Stripe がエラーを返したら失敗として返す' do
      allow(Stripe::Account).to receive(:retrieve).and_raise(Stripe::APIConnectionError.new('network down'))

      result = accounts_api.refresh_status(community_id: community.id, person_id: person.id)

      expect(result[:success]).to eq false
    end
  end
end
