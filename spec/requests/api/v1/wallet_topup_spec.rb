# frozen_string_literal: true

require 'rails_helper'

# Issue #178: 任意額チャージを Stripe Checkout に置き換えた後の API 契約。
# Stripe の本番 API は絶対に叩かない（`Stripe::Checkout::Session.create` をスタブ）。
RSpec.describe "Api::V1::WalletTopup", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }

  # ── Helpers ────────────────────────────────────────────────────────
  def sign_in_as(user)
    sign_in(user)
  end

  def enable_stripe(target_community = community)
    enable_stripe_for(target_community)
  end

  # ===================================================================
  # GET /api/v1/wallet_topup/balance
  # ===================================================================
  describe "GET /api/v1/wallet_topup/balance" do
    context "認証済みユーザーが残高を取得" do
      before { sign_in_as(person) }

      context "Wallet が既にある場合" do
        before do
          FactoryBot.create(:wallet, person: person, community: community, balance_cents: 2500)
        end

        it "returns 200 with balance" do
          get "/api/v1/wallet_topup/balance"
          expect(response).to have_http_status(200)
          json = JSON.parse(response.body)
          expect(json["balance_cents"]).to eq(2500)
          expect(json["currency"]).to eq("JPY")
        end
      end

      context "Wallet がない場合" do
        it "returns 200 with zero balance" do
          get "/api/v1/wallet_topup/balance"
          expect(response).to have_http_status(200)
          json = JSON.parse(response.body)
          expect(json["balance_cents"]).to eq(0)
          expect(json["currency"]).to eq("JPY")
        end

        it "creates a new wallet" do
          expect { get "/api/v1/wallet_topup/balance" }.to change(Wallet, :count).by(1)
        end
      end
    end

    context "未認証で残高を取得" do
      it "returns 401" do
        get "/api/v1/wallet_topup/balance"
        expect(response).to have_http_status(401)
      end
    end
  end

  # ===================================================================
  # POST /api/v1/wallet_topup（Stripe Checkout）
  # ===================================================================
  describe "POST /api/v1/wallet_topup" do
    before do
      enable_stripe
      stub_stripe_checkout_session
      sign_in_as(person)
    end

    it "500円で Stripe Checkout の URL を返す" do
      post "/api/v1/wallet_topup", params: { amount_cents: 500 }

      expect(response).to have_http_status(200)
      json = JSON.parse(response.body)
      expect(json["checkout_url"]).to include("checkout.stripe.com")
      expect(json["session_id"]).to eq("cs_test_123")
      expect(json["amount_cents"]).to eq(500)
      expect(json["currency"]).to eq("JPY")
      expect(json["provider"]).to eq("stripe")
      expect(json["cancel_url"]).to include("/stripe/checkout/cancel")
    end

    it "Checkout Session は JPY・mode payment・メタデータ付きで作られる" do
      post "/api/v1/wallet_topup", params: { amount_cents: 500 }

      expect(Stripe::Checkout::Session).to have_received(:create).once do |params, opts|
        expect(params[:mode]).to eq("payment")
        expect(params[:payment_method_types]).to eq(["card"])
        line_item = params[:line_items].first
        expect(line_item[:price_data][:currency]).to eq("jpy")
        expect(line_item[:price_data][:unit_amount]).to eq(500)
        expect(line_item[:quantity]).to eq(1)
        expect(params[:success_url]).to include("/stripe/checkout/success")
        expect(params[:success_url]).to include("{CHECKOUT_SESSION_ID}")
        expect(params[:cancel_url]).to include("/stripe/checkout/cancel")
        expect(params[:metadata][:source]).to eq("wallet_topup")
        expect(params[:metadata][:amount_cents]).to eq("500")
        expect(params[:metadata][:person_id]).to eq(person.id)
        expect(opts[:stripe_version]).to be_present
        expect(opts[:idempotency_key]).to be_present
      end
    end

    it "試行記録（wallet_topup_attempts）を 1 行作る" do
      expect { post "/api/v1/wallet_topup", params: { amount_cents: 1000 } }
        .to change(WalletTopupAttempt, :count).by(1)

      attempt = WalletTopupAttempt.last
      expect(attempt.status).to eq("pending")
      expect(attempt.amount_cents).to eq(1000)
      expect(attempt.currency).to eq("JPY")
      expect(attempt.stripe_checkout_session_id).to eq("cs_test_123")
      expect(attempt.person_id).to eq(person.id)
    end

    it "成功時点ではまだ残高を加算しない（加算は Webhook）" do
      expect { post "/api/v1/wallet_topup", params: { amount_cents: 1000 } }
        .not_to(change { person.reload.wallet&.balance_cents.to_f })
    end

    context "金額の境界値" do
      [100, 10_000].each do |amount|
        it "#{amount}円は受け付ける" do
          post "/api/v1/wallet_topup", params: { amount_cents: amount }
          expect(response).to have_http_status(200)
          expect(JSON.parse(response.body)["amount_cents"]).to eq(amount)
        end
      end
    end

    context "金額が範囲外・不正" do
      [99, 0, 10_001].each do |amount|
        it "#{amount}円は 422 amount_out_of_range" do
          post "/api/v1/wallet_topup", params: { amount_cents: amount }

          expect(response).to have_http_status(422)
          expect(JSON.parse(response.body)["error_type"]).to eq("amount_out_of_range")
          expect(Stripe::Checkout::Session).not_to have_received(:create)
        end
      end

      it "負の値は 422 invalid_amount" do
        post "/api/v1/wallet_topup", params: { amount_cents: -100 }

        expect(response).to have_http_status(422)
        expect(JSON.parse(response.body)["error_type"]).to eq("invalid_amount")
        expect(Stripe::Checkout::Session).not_to have_received(:create)
      end

      it "小数は 422 invalid_amount" do
        post "/api/v1/wallet_topup", params: { amount_cents: "500.5" }

        expect(response).to have_http_status(422)
        expect(JSON.parse(response.body)["error_type"]).to eq("invalid_amount")
        expect(Stripe::Checkout::Session).not_to have_received(:create)
      end

      it "未指定は 422 invalid_amount" do
        post "/api/v1/wallet_topup", params: {}

        expect(response).to have_http_status(422)
        expect(JSON.parse(response.body)["error_type"]).to eq("invalid_amount")
      end

      it "範囲外のときは試行記録を作らない" do
        expect { post "/api/v1/wallet_topup", params: { amount_cents: 50 } }
          .not_to change(WalletTopupAttempt, :count)
      end
    end

    it "Freemius の固定額 plan_id は受け付けない（経路停止）" do
      post "/api/v1/wallet_topup", params: { plan_id: "5678" }

      expect(response).to have_http_status(422)
      expect(JSON.parse(response.body)["error_type"]).to eq("plan_id_removed")
      expect(Stripe::Checkout::Session).not_to have_received(:create)
    end

    it "plan_id と amount_cents が両方あれば金額を優先する" do
      post "/api/v1/wallet_topup", params: { plan_id: "5678", amount_cents: 1000 }
      expect(response).to have_http_status(200)
    end

    it "余計なパラメータが付いても 500 にならない" do
      post "/api/v1/wallet_topup", params: { amount_cents: 1000, foo: "bar" }
      expect(response).to have_http_status(200)
    end

    it "配列で送られても 422 invalid_amount（例外にしない）" do
      post "/api/v1/wallet_topup", params: { amount_cents: %w[1000 2000] }

      expect(response).to have_http_status(422)
      expect(JSON.parse(response.body)["error_type"]).to eq("invalid_amount")
    end

    it "ハッシュで送られても 422 invalid_amount" do
      post "/api/v1/wallet_topup", params: { amount_cents: { value: 1000 } }

      expect(response).to have_http_status(422)
      expect(JSON.parse(response.body)["error_type"]).to eq("invalid_amount")
    end

    it "全角数字は 422 invalid_amount（円単位の半角整数のみ）" do
      post "/api/v1/wallet_topup", params: { amount_cents: "５００" }

      expect(response).to have_http_status(422)
      expect(JSON.parse(response.body)["error_type"]).to eq("invalid_amount")
    end

    context "Stripe が未設定" do
      let(:community) { FactoryBot.create(:community) }

      before do
        PaymentSettings.where(community_id: community.id).delete_all
        sign_in_as(person)
      end

      it "503 payment_unconfigured を返す" do
        post "/api/v1/wallet_topup", params: { amount_cents: 1000 }

        expect(response).to have_http_status(503)
        json = JSON.parse(response.body)
        expect(json["error_type"]).to eq("payment_unconfigured")
        expect(json["reason"]).to eq("stripe_not_configured")
        expect(Stripe::Checkout::Session).not_to have_received(:create)
      end
    end

    context "Stripe API が失敗" do
      before do
        allow(Stripe::Checkout::Session).to receive(:create)
          .and_raise(Stripe::APIError.new("boom"))
      end

      it "502 checkout_failed を返す" do
        post "/api/v1/wallet_topup", params: { amount_cents: 1000 }

        expect(response).to have_http_status(502)
        expect(JSON.parse(response.body)["error_type"]).to eq("checkout_failed")
      end

      it "試行記録を failed にする" do
        post "/api/v1/wallet_topup", params: { amount_cents: 1000 }
        expect(WalletTopupAttempt.last.status).to eq("failed")
      end
    end

    context "未認証" do
      it "returns 401" do
        sign_out(person)
        post "/api/v1/wallet_topup", params: { amount_cents: 1000 }
        expect(response).to have_http_status(401)
      end
    end
  end

  # ===================================================================
  # POST /api/v1/wallet_topup/confirm
  # ===================================================================
  describe "POST /api/v1/wallet_topup/confirm" do
    let!(:wallet) { FactoryBot.create(:wallet, person: person, community: community, balance_cents: 0) }

    # Stripe の確定は Webhook が行う。クライアントからは確定できない。
    context "Stripe の payment_intent では確定できない" do
      before { sign_in_as(person) }

      it "returns 422 with confirm_unsupported" do
        post "/api/v1/wallet_topup/confirm", params: { payment_intent_id: "pi_test_success" }

        expect(response).to have_http_status(422)
        expect(JSON.parse(response.body)["error_type"]).to eq("confirm_unsupported")
      end

      it "does not credit the wallet" do
        expect {
          post "/api/v1/wallet_topup/confirm", params: { payment_intent_id: "pi_test_success" }
        }.not_to(change { wallet.reload.balance_cents })
      end
    end

    context "payment_intent_id が未指定の場合" do
      before { sign_in_as(person) }

      it "returns 400" do
        post "/api/v1/wallet_topup/confirm", params: {}
        expect(response).to have_http_status(400)
      end
    end

    context "未認証で確認リクエスト" do
      it "returns 401" do
        post "/api/v1/wallet_topup/confirm", params: { payment_intent_id: "pi_test" }
        expect(response).to have_http_status(401)
      end
    end

    context "擬似 intent の拒否（環境・所有者・金額）" do
      before { sign_in_as(person) }

      def dev_intent_for(uid:, wid:, amt:)
        payload = { "uid" => uid, "wid" => wid, "amt" => amt, "rnd" => "abcdef" }
        "dev_pi_#{Base64.urlsafe_encode64(payload.to_json, padding: false)}"
      end

      it "test 環境では擬似 intent を確定できない（環境で塞ぐ）" do
        intent = dev_intent_for(uid: person.id, wid: wallet.id, amt: 500)

        expect {
          post "/api/v1/wallet_topup/confirm", params: { payment_intent_id: intent }
        }.not_to(change { wallet.reload.balance_cents })

        expect(response).to have_http_status(422)
        expect(JSON.parse(response.body)["error_type"]).to eq("confirm_unsupported")
      end

      it "開発環境でも他人のウォレットは加算できない" do
        allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("development"))
        other_wallet = FactoryBot.create(:wallet, balance_cents: 0)
        intent = dev_intent_for(uid: person.id, wid: other_wallet.id, amt: 500)

        expect {
          post "/api/v1/wallet_topup/confirm", params: { payment_intent_id: intent }
        }.not_to(change { other_wallet.reload.balance_cents })

        expect(response).to have_http_status(403)
      end

      it "開発環境でも範囲外の金額は加算できない" do
        allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("development"))
        intent = dev_intent_for(uid: person.id, wid: wallet.id, amt: 999_999)

        expect {
          post "/api/v1/wallet_topup/confirm", params: { payment_intent_id: intent }
        }.not_to(change { wallet.reload.balance_cents })

        expect(response).to have_http_status(422)
      end
    end
  end

  # ===================================================================
  # 開発環境の擬似決済（Stripe 未設定の development のみ）
  # ===================================================================
  describe "開発環境の擬似決済" do
    before do
      sign_in_as(person)
      allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("development"))
    end

    it "Stripe 未設定なら dev_pi_* の擬似 PaymentIntent を返す" do
      post "/api/v1/wallet_topup", params: { amount_cents: 3000 }

      expect(response).to have_http_status(200)
      json = JSON.parse(response.body)
      expect(json["payment_intent_id"]).to start_with("dev_pi_")
      expect(json["dev_mode"]).to eq(true)
    end

    it "POST confirm でウォレットにチャージされ二重確定は冪等" do
      post "/api/v1/wallet_topup", params: { amount_cents: 3000 }
      intent_id = JSON.parse(response.body)["payment_intent_id"]
      wallet = person.reload.wallet
      expect(wallet).to be_present

      expect { post "/api/v1/wallet_topup/confirm", params: { payment_intent_id: intent_id } }
        .to change { wallet.reload.balance_cents }.by(3000)
      expect(JSON.parse(response.body)["dev_mode"]).to eq(true)

      expect { post "/api/v1/wallet_topup/confirm", params: { payment_intent_id: intent_id } }
        .not_to(change { wallet.reload.balance_cents })
      expect(JSON.parse(response.body)["amount_credited"]).to eq(0)
    end

    it "Stripe が設定済みなら開発環境でも本物の Checkout を使う" do
      enable_stripe
      stub_stripe_checkout_session

      post "/api/v1/wallet_topup", params: { amount_cents: 1000 }

      json = JSON.parse(response.body)
      expect(json["provider"]).to eq("stripe")
      expect(json["checkout_url"]).to be_present
    end

    it "他人 uid の擬似 intent は 403" do
      wallet = FactoryBot.create(:wallet, person: person, community: community, balance_cents: 0)
      payload = { "uid" => "someone_else", "wid" => wallet.id, "amt" => 1000, "rnd" => "abcdef" }
      intent_id = "dev_pi_#{Base64.urlsafe_encode64(payload.to_json, padding: false)}"
      post "/api/v1/wallet_topup/confirm", params: { payment_intent_id: intent_id }
      expect(response).to have_http_status(403)
    end

    it "不正な擬似 intent は 422" do
      post "/api/v1/wallet_topup/confirm", params: { payment_intent_id: "dev_pi_not-base64!!!" }
      expect(response).to have_http_status(422)
    end

    it "配列の amount_cents は 500 にせず 422" do
      post "/api/v1/wallet_topup", params: { amount_cents: %w[1000 2000] }

      expect(response).to have_http_status(422)
      expect(JSON.parse(response.body)["error_type"]).to eq("amount_out_of_range")
    end

    it "数字以外を含む amount_cents は 422" do
      post "/api/v1/wallet_topup", params: { amount_cents: "100abc" }
      expect(response).to have_http_status(422)
    end
  end

  # ===================================================================
  # GET /api/v1/wallet_topup/status
  # ===================================================================
  describe "GET /api/v1/wallet_topup/status" do
    context "未認証の場合" do
      it "returns 401" do
        get "/api/v1/wallet_topup/status"
        expect(response).to have_http_status(401)
      end
    end

    context "認証済みの場合" do
      before { sign_in_as(person) }

      context "Stripe が設定済み" do
        before { enable_stripe }

        it "任意額モードの情報を返す（固定額プラン一覧は返さない）" do
          get "/api/v1/wallet_topup/status"

          expect(response).to have_http_status(200)
          json = JSON.parse(response.body)
          expect(json["topup_enabled"]).to eq(true)
          expect(json["provider"]).to eq("stripe")
          expect(json["reason"]).to be_nil
          expect(json["denominations"]).to eq([])
          expect(json["fixed_prepaid_available"]).to eq(false)
          expect(json["min_amount_cents"]).to eq(100)
          expect(json["max_amount_cents"]).to eq(10_000)
          expect(json["currency"]).to eq("JPY")
          expect(json).not_to have_key("fx_rate")
        end
      end

      context "Stripe が未設定" do
        it "topup_enabled false と理由を返す" do
          get "/api/v1/wallet_topup/status"

          expect(response).to have_http_status(200)
          json = JSON.parse(response.body)
          expect(json["topup_enabled"]).to eq(false)
          expect(json["provider"]).to be_nil
          expect(json["reason"]).to eq("payment_unconfigured")
        end
      end

      context "Freemius だけが設定済み（Issue #178 で経路廃止）" do
        before do
          allow(FreemiusClient).to receive(:configured?).and_return(true)
        end

        it "Stripe が無ければ topup_enabled false のまま" do
          get "/api/v1/wallet_topup/status"

          json = JSON.parse(response.body)
          expect(json["topup_enabled"]).to eq(false)
          expect(json["reason"]).to eq("payment_unconfigured")
        end
      end

      context "管理画面で Stripe が停止されている（active=false）" do
        before do
          enable_stripe
          PaymentSettings.where(community_id: community.id).update_all(active: false)
        end

        it "キーが残っていても topup_enabled false" do
          get "/api/v1/wallet_topup/status"

          json = JSON.parse(response.body)
          expect(json["topup_enabled"]).to eq(false)
          expect(json["reason"]).to eq("payment_unconfigured")
        end
      end

      context "開発環境の擬似決済が有効な場合" do
        before do
          allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("development"))
        end

        it "topup_enabled true / dev_mode true" do
          get "/api/v1/wallet_topup/status"

          json = JSON.parse(response.body)
          expect(json["topup_enabled"]).to eq(true)
          expect(json["dev_mode"]).to eq(true)
          expect(json["provider"]).to eq("dev")
        end
      end
    end
  end
end
