# frozen_string_literal: true

require 'rails_helper'

# 月額プランの Stripe 操作（Checkout / 解約 / Product・Price 作成）。
# Issue #179。本番 Stripe API は叩かず、すべてスタブする。
RSpec.describe "Monthly plan Stripe operations" do
  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }
  let(:plan) do
    FactoryBot.create(:monthly_plan, community: community,
                                     price_cents: 1_000,
                                     credit_rate_percent: 110,
                                     stripe_product_id: "prod_1",
                                     stripe_price_id: "price_1")
  end

  def stub_session(id: "cs_sub_1")
    session = double("session", id: id,
                                url: "https://checkout.stripe.com/c/pay/#{id}")
    allow(Stripe::Checkout::Session).to receive(:create).and_return(session)
    session
  end

  describe StripeService::MonthlyPlanCheckout do
    def checkout(plan_arg = plan)
      described_class.new(
        person: person,
        plan: plan_arg,
        community: community,
        success_url: "https://example.com/monthly-plans?checkout=success",
        cancel_url: "https://example.com/monthly-plans?checkout=cancel"
      )
    end

    it "Stripe 未設定なら NotConfigured" do
      expect { checkout.create! }
        .to raise_error(described_class::NotConfigured)
    end

    context "Stripe が設定済み" do
      before { enable_stripe_for(community) }

      it "subscription モードの Checkout を作り URL を返す" do
        stub_session
        result = checkout.create!

        expect(result.session_id).to eq("cs_sub_1")
        expect(result.checkout_url).to include("cs_sub_1")
      end

      it "Price 参照・metadata・subscription_data を渡す" do
        stub_session
        checkout.create!

        expect(Stripe::Checkout::Session).to have_received(:create) do |params, opts|
          expect(params[:mode]).to eq("subscription")
          expect(params[:line_items]).to eq([{ price: "price_1", quantity: 1 }])
          expect(params[:customer_email]).to eq(person.email)
          expect(params[:metadata][:source]).to eq("monthly_plan")
          expect(params[:metadata][:person_id]).to eq(person.id)
          expect(params[:metadata][:plan_id]).to eq(plan.id.to_s)
          expect(params[:subscription_data][:metadata][:source])
            .to eq("monthly_plan")
          expect(opts[:stripe_version])
            .to eq(StripeService::API::StripeAPIWrapper::CHECKOUT_API_VERSION)
          expect(opts[:idempotency_key]).to be_present
        end
      end

      it "停止中のプランは PlanUnavailable" do
        plan.update!(active: false)
        expect { checkout.create! }
          .to raise_error(described_class::PlanUnavailable)
      end

      it "Price ID が無ければ PlanUnavailable" do
        plan.update!(stripe_price_id: nil)
        expect { checkout.create! }
          .to raise_error(described_class::PlanUnavailable)
      end

      it "継続中の契約があれば二重契約にしない" do
        FactoryBot.create(:monthly_plan_subscription, person: person,
                                                      monthly_plan: plan)
        expect { checkout.create! }
          .to raise_error(described_class::AlreadySubscribed)
      end

      it "過去の契約に Customer があれば再利用する" do
        FactoryBot.create(:monthly_plan_subscription,
                          person: person, monthly_plan: plan,
                          status: "canceled",
                          stripe_customer_id: "cus_old")
        stub_session
        checkout.create!

        expect(Stripe::Checkout::Session).to have_received(:create) do |params, _|
          expect(params[:customer]).to eq("cus_old")
          expect(params).not_to have_key(:customer_email)
        end
      end
    end
  end

  describe StripeService::MonthlyPlanCancel do
    let(:subscription) do
      FactoryBot.create(:monthly_plan_subscription, person: person,
                                                    monthly_plan: plan)
    end

    it "Stripe 未設定なら NotConfigured" do
      expect do
        described_class.new(subscription: subscription, community: community)
                       .cancel_at_period_end!
      end.to raise_error(described_class::NotConfigured)
    end

    context "Stripe が設定済み" do
      before do
        enable_stripe_for(community)
        allow(Stripe::Subscription).to receive(:update)
      end

      it "cancel_at_period_end を立て、ローカルにも反映する" do
        described_class.new(subscription: subscription, community: community)
                       .cancel_at_period_end!

        expect(Stripe::Subscription).to have_received(:update)
          .with(subscription.stripe_subscription_id,
                { cancel_at_period_end: true }, anything)
        expect(subscription.reload.cancel_at_period_end).to be(true)
      end

      it "resume! で解約予約を取り消す" do
        subscription.update!(cancel_at_period_end: true)
        described_class.new(subscription: subscription, community: community)
                       .resume!

        expect(subscription.reload.cancel_at_period_end).to be(false)
      end

      it "Stripe の失敗は UpdateFailed にする" do
        allow(Stripe::Subscription).to receive(:update)
          .and_raise(Stripe::APIConnectionError.new("boom"))

        expect do
          described_class.new(subscription: subscription, community: community)
                         .cancel_at_period_end!
        end.to raise_error(described_class::UpdateFailed)
        expect(subscription.reload.cancel_at_period_end).to be(false)
      end
    end
  end

  describe StripeService::MonthlyPlanCatalog do
    it "Stripe 未設定なら NotConfigured" do
      expect { described_class.create_on_stripe!(plan) }
        .to raise_error(described_class::NotConfigured)
    end

    context "Stripe が設定済み" do
      before { enable_stripe_for(community) }

      it "Product / Price を作りプランに保存する" do
        fresh = FactoryBot.create(:monthly_plan, community: community,
                                                 name: "新品",
                                                 stripe_product_id: nil,
                                                 stripe_price_id: nil)
        allow(Stripe::Product).to receive(:create)
          .and_return(double("product", id: "prod_new"))
        allow(Stripe::Price).to receive(:create)
          .and_return(double("price", id: "price_new"))

        described_class.create_on_stripe!(fresh)

        expect(fresh.reload.stripe_product_id).to eq("prod_new")
        expect(fresh.stripe_price_id).to eq("price_new")
        expect(Stripe::Price).to have_received(:create) do |params, _|
          expect(params[:unit_amount]).to eq(1_000)
          expect(params[:currency]).to eq("jpy")
          expect(params[:recurring]).to eq({ interval: "month" })
        end
      end

      it "既に Product があればそれを再利用する" do
        allow(Stripe::Product).to receive(:retrieve)
          .and_return(double("product", id: "prod_1"))
        allow(Stripe::Product).to receive(:create)
        allow(Stripe::Price).to receive(:create)
          .and_return(double("price", id: "price_new"))

        described_class.create_on_stripe!(plan)

        expect(Stripe::Product).not_to have_received(:create)
      end

      it "権限不足（制限キー）でもプラン行は壊れない" do
        allow(Stripe::Product).to receive(:retrieve)
          .and_raise(Stripe::PermissionError.new("restricted key"))

        expect { described_class.create_on_stripe!(plan) }
          .to raise_error(described_class::CreateFailed, /restricted key/)
        expect(plan.reload.stripe_price_id).to eq("price_1")
      end
    end
  end
end
