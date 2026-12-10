# frozen_string_literal: true

require 'spec_helper'

# Express の出品者ステータス表示（Issue #173）
# 判定は account.updated Webhook が保存する stripe_accounts の列だけで行う。
describe Person::PaymentSettingsPresenter do
  let(:community) { FactoryBot.create(:community, country: 'JP', currency: 'JPY') }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }
  let(:service) do
    Persons::PaymentSettingsService.new(community: community,
                                        params: {},
                                        person: person,
                                        person_url: 'https://example.com/u/seller')
  end
  let(:presenter) { described_class.new(service: service) }

  def connect_account(**attrs)
    FactoryBot.create(:stripe_account,
                      { community_id: community.id, person_id: person.id, stripe_seller_id: 'acct_express_1' }.merge(attrs))
  end

  describe '#stripe_account_verification' do
    it 'アカウントがなければ :need_more_information' do
      expect(presenter.stripe_account_verification).to eq :need_more_information
    end

    it '本人確認が未完了なら :need_more_information' do
      connect_account(details_submitted: false, charges_enabled: false, payouts_enabled: false)

      expect(presenter.stripe_account_verification).to eq :need_more_information
    end

    it 'charges / payouts が有効なら :verified' do
      connect_account(details_submitted: true, charges_enabled: true, payouts_enabled: true)

      expect(presenter.stripe_account_verification).to eq :verified
    end

    it 'Stripe の審査待ちなら :pending_verification' do
      connect_account(details_submitted: true,
                      charges_enabled: true,
                      payouts_enabled: false,
                      requirements_disabled_reason: 'requirements.pending_verification')

      expect(presenter.stripe_account_verification).to eq :pending_verification
    end

    it 'その他の disabled_reason は :restricted' do
      connect_account(details_submitted: true,
                      charges_enabled: false,
                      payouts_enabled: false,
                      requirements_disabled_reason: 'requirements.past_due')

      expect(presenter.stripe_account_verification).to eq :restricted
    end

    it '未提出の項目があれば :restricted_soon' do
      connect_account(details_submitted: true,
                      charges_enabled: true,
                      payouts_enabled: false,
                      requirements_currently_due: ['external_account'].to_json)

      expect(presenter.stripe_account_verification).to eq :restricted_soon
    end

    it '理由も未提出項目もなければ :pending_verification' do
      connect_account(details_submitted: true,
                      charges_enabled: true,
                      payouts_enabled: false,
                      requirements_currently_due: [].to_json)

      expect(presenter.stripe_account_verification).to eq :pending_verification
    end
  end

  describe '#account_link' do
    let(:account_link_params) { [] }

    before do
      private_key = TransactionService::Store::PaymentSettings.encrypt_value('sk_test_123456789012345678901234', false)
      FactoryBot.create(:payment_settings,
                        community_id: community.id,
                        payment_gateway: 'stripe',
                        api_private_key: private_key,
                        api_publishable_key: 'pk_test_123456789012345678901234')
    end

    def create_link
      captured = nil
      allow(Stripe::AccountLink).to receive(:create) do |params|
        captured = params
        { url: 'https://connect.stripe.com/setup/express/abc' }
      end

      presenter.account_link(return_url: 'https://example.com/return',
                             refresh_url: 'https://example.com/refresh')
      captured
    end

    it 'オンボーディング未完了なら account_onboarding のリンクを作る' do
      connect_account(details_submitted: false)

      expect(create_link).to include(type: 'account_onboarding', account: 'acct_express_1')
    end

    it 'オンボーディング済みなら account_update のリンクを作る' do
      connect_account(details_submitted: true, charges_enabled: true, payouts_enabled: true)

      expect(create_link).to include(type: 'account_update', account: 'acct_express_1')
    end

    it 'refresh_url と return_url は別の URL を渡す' do
      connect_account(details_submitted: false)

      expect(create_link).to include(refresh_url: 'https://example.com/refresh',
                                     return_url: 'https://example.com/return')
    end
  end
end
