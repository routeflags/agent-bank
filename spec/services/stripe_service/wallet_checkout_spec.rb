# frozen_string_literal: true

require 'rails_helper'

RSpec.describe StripeService::WalletCheckout do
  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }
  let(:success_url) { "https://example.com/stripe/checkout/success?session_id={CHECKOUT_SESSION_ID}" }
  let(:cancel_url) { "https://example.com/stripe/checkout/cancel" }

  def checkout(amount_cents)
    described_class.new(
      person: person,
      community: community,
      amount_cents: amount_cents,
      success_url: success_url,
      cancel_url: cancel_url
    )
  end

  describe ".configured?" do
    it "Stripe のキーが未投入なら false" do
      expect(described_class.configured?(community)).to be(false)
    end

    it "api_private_key があれば true" do
      enable_stripe_for(community)
      expect(described_class.configured?(community)).to be(true)
    end
  end

  describe "#create!" do
    context "Stripe が設定済み" do
      before { enable_stripe_for(community) }

      it "500円の Checkout Session を作り、URL と session id を返す" do
        stub_stripe_checkout_session(id: "cs_500", url: "https://checkout.stripe.com/c/pay/cs_500")

        result = checkout(500).create!

        expect(result.session_id).to eq("cs_500")
        expect(result.checkout_url).to eq("https://checkout.stripe.com/c/pay/cs_500")
        expect(result.attempt).to be_persisted
        expect(result.attempt.status).to eq("pending")
        expect(result.attempt.amount_cents).to eq(500)
        expect(result.attempt.stripe_checkout_session_id).to eq("cs_500")
      end

      it "Stripe には JPY・円単位・メタデータ入りで渡す" do
        stub_stripe_checkout_session

        checkout(1000).create!

        expect(Stripe::Checkout::Session).to have_received(:create) do |params, opts|
          expect(params[:line_items].first[:price_data][:currency]).to eq("jpy")
          expect(params[:line_items].first[:price_data][:unit_amount]).to eq(1000)
          expect(params[:metadata][:person_id]).to eq(person.id)
          expect(params[:metadata][:community_id]).to eq(community.id.to_s)
          expect(params[:metadata][:amount_cents]).to eq("1000")
          expect(params[:metadata][:source]).to eq("wallet_topup")
          expect(params[:payment_intent_data][:metadata][:source]).to eq("wallet_topup")
          expect(opts[:stripe_version]).to eq(StripeService::API::StripeAPIWrapper::CHECKOUT_API_VERSION)
        end
      end

      it "ウォレットが無ければ JPY で作る" do
        stub_stripe_checkout_session

        expect { checkout(500).create! }.to change(Wallet, :count).by(1)
        expect(person.reload.wallet.currency).to eq("JPY")
      end

      it "既存ウォレットが JPY ならそのまま使う" do
        wallet = FactoryBot.create(:wallet, person: person, community: community, balance_cents: 0)
        stub_stripe_checkout_session

        result = checkout(500).create!
        expect(result.attempt.wallet_id).to eq(wallet.id)
      end

      it "既存ウォレットが USD なら InvalidCurrency（黙って直さない）" do
        wallet = FactoryBot.create(:wallet, person: person, community: community, balance_cents: 100)
        wallet.update_columns(currency: "USD")
        stub_stripe_checkout_session

        expect { checkout(500).create! }
          .to raise_error(described_class::InvalidCurrency)
      end

      it "Stripe がエラーを返したら CreateFailed とし、試行記録は failed" do
        allow(Stripe::Checkout::Session).to receive(:create).and_raise(Stripe::APIError.new("boom"))

        expect { checkout(500).create! }.to raise_error(described_class::CreateFailed)
        expect(WalletTopupAttempt.last.status).to eq("failed")
      end
    end

    context "Stripe が未設定" do
      before { allow(Stripe::Checkout::Session).to receive(:create) }

      it "NotConfigured を送出し、Session も試行記録も作らない" do
        expect {
          expect { checkout(500).create! }.to raise_error(described_class::NotConfigured)
        }.not_to change(WalletTopupAttempt, :count)
        expect(Stripe::Checkout::Session).not_to have_received(:create)
      end
    end

    context "管理画面で Stripe が停止されている（active=false）" do
      before do
        enable_stripe_for(community)
        PaymentSettings.where(community_id: community.id).update_all(active: false)
        allow(Stripe::Checkout::Session).to receive(:create)
      end

      it "キーが残っていても NotConfigured（停止スイッチを尊重する）" do
        expect(described_class.configured?(community)).to be(false)
        expect { checkout(500).create! }.to raise_error(described_class::NotConfigured)
        expect(Stripe::Checkout::Session).not_to have_received(:create)
      end
    end

    context "金額の検証" do
      before { enable_stripe_for(community) }

      [100, 10_000].each do |amount|
        it "境界値 #{amount}円は受け付ける" do
          stub_stripe_checkout_session
          expect { checkout(amount).create! }.not_to raise_error
        end
      end

      [99, 10_001, 0].each do |amount|
        it "#{amount}円は AmountOutOfRange" do
          expect { checkout(amount).create! }
            .to raise_error(described_class::AmountOutOfRange)
        end
      end

      it "負の値は InvalidAmount（整数として不正）" do
        expect { checkout(-1).create! }
          .to raise_error(described_class::InvalidAmount)
      end

      [nil, "", "500.5", "abc", "1,000"].each do |value|
        it "#{value.inspect} は InvalidAmount" do
          expect { checkout(value).create! }
            .to raise_error(described_class::InvalidAmount)
        end
      end

      it "文字列の数値は受け付ける" do
        stub_stripe_checkout_session
        expect { checkout("1500").create! }.not_to raise_error
        expect(WalletTopupAttempt.last.amount_cents).to eq(1500)
      end
    end
  end
end
