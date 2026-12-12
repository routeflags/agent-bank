# frozen_string_literal: true

# Wallet top-up API controller (Issue #34, #46, #178).
#
# チャージの経路（Issue #178 で Freemius 固定額から Stripe Checkout へ置換）:
#   1. 任意額（Stripe）: POST with `amount_cents` (100円〜10,000円) →
#      Stripe Checkout のホスト画面 URL を返す。確定は Webhook
#      (`checkout.session.completed`) が行い、`Wallet#topup!` で冪等に加算する。
#   2. Dev pseudo（development のみ、かつ Stripe 未設定のとき）:
#      POST with `amount_cents` → dev_pi_* の擬似 PaymentIntent、
#      続く POST /confirm で加算する。Stripe キーなしでローカル検証するため。
#
# Freemius の固定額プラン経路（plan_id）は廃止した（Issue #178）。
# Freemius Webhook 自体の撤去は #180 の範囲。
#
# 金額は JPY の「円」単位（ゼロ小数通貨）で、Stripe の `amount` と 1:1。
#
module API
  module V1
    class WalletTopupController < ApplicationController
      include APIAuthenticatable

      api_requires_scope :read

      Checkout = StripeService::WalletCheckout

      MIN_TOPUP_CENTS = Checkout::MIN_AMOUNT_CENTS
      MAX_TOPUP_CENTS = Checkout::MAX_AMOUNT_CENTS

      # GET /api/v1/wallet_topup/balance
      #
      # Returns the current wallet balance for the authenticated user.
      # Creates a wallet with zero balance if none exists.
      def balance
        wallet = find_or_create_wallet!

        render json: {
          balance_cents: wallet.balance_cents.to_f,
          currency: wallet.currency
        }
      end

      # GET /api/v1/wallet_topup/status
      #
      # チャージが可能かどうかと、その理由を返す（ボタンの活性に使う）。
      # Issue #178 で Stripe 前提に変更し、Freemius の固定プラン一覧は
      # 返さない（`denominations` は常に空配列、クライアントは任意額モード）。
      def status
        render json: topup_status_payload
      end

      # POST /api/v1/wallet_topup
      #
      # 任意額の Stripe Checkout を作る。応答はホスト画面の URL。
      # 旧クライアントが plan_id だけを送ってきた場合は廃止を明示する
      # （黙って金額 0 で処理しない）。
      def create
        return render_plan_removed if legacy_plan_request?
        return create_dev_pseudo if dev_mode_topup?

        result = Checkout.new(
          person: current_user,
          community: current_user.community,
          amount_cents: params[:amount_cents],
          success_url: success_return_url,
          cancel_url: cancel_return_url
        ).create!

        render json: {
          checkout_url: result.checkout_url,
          session_id: result.session_id,
          cancel_url: cancel_return_url,
          amount_cents: result.attempt.amount_cents.to_i,
          currency: Checkout::CURRENCY,
          provider: "stripe"
        }
      rescue Checkout::InvalidAmount => e
        render json: { error: e.message, error_type: "invalid_amount" },
               status: :unprocessable_entity
      rescue Checkout::AmountOutOfRange => e
        render json: { error: e.message, error_type: "amount_out_of_range" },
               status: :unprocessable_entity
      rescue Checkout::NotConfigured => e
        render json: {
          error: e.message,
          error_type: "payment_unconfigured",
          reason: "stripe_not_configured"
        }, status: :service_unavailable
      rescue Checkout::InvalidCurrency => e
        # 移行漏れ（USD ウォレットが残っている）。クライアントの問題ではない。
        Rails.logger.error("[WalletTopup] currency mismatch: #{e.message}")
        render json: {
          error: "このウォレットではチャージできません。サポートにお問い合わせください",
          error_type: "wallet_currency_mismatch"
        }, status: :service_unavailable
      rescue Checkout::CreateFailed
        render json: {
          error: "決済ページの作成に失敗しました。時間をおいて再度お試しください",
          error_type: "checkout_failed"
        }, status: :bad_gateway
      end

      # POST /api/v1/wallet_topup/confirm
      #
      # Credits the wallet for dev-mode pseudo intents only.
      # Includes idempotency protection to prevent double-crediting on retries.
      def confirm
        intent_id = params[:payment_intent_id]

        unless intent_id.present?
          return render json: { error: "payment_intent_id は必須です" }, status: :bad_request
        end

        if dev_intent?(intent_id)
          # 擬似決済は development のみ。テスト・本番では一切受け付けない。
          # base64 の擬似 ID はクライアント側で作れるため、環境で塞ぐ。
          return confirm_dev_topup(intent_id) if Rails.env.development?

          return render json: {
            error: "この環境では擬似決済を利用できません",
            error_type: "confirm_unsupported"
          }, status: :unprocessable_entity
        end

        # Stripe の確定は Webhook が行う。クライアントからは確定できない。
        render json: {
          error: "この環境では決済の確定は利用できません",
          error_type: "confirm_unsupported"
        }, status: :unprocessable_entity
      end

      private

      # Freemius の固定額プラン（plan_id）だけを送っている旧クライアント。
      def legacy_plan_request?
        params[:plan_id].present? && params[:amount_cents].blank?
      end

      def render_plan_removed
        render json: {
          error: "固定額プランは廃止されました。金額（100円〜10,000円）を指定してください",
          error_type: "plan_id_removed"
        }, status: :unprocessable_entity
      end

      # Validates the topup amount is within the allowed range.
      #
      # @param amount_cents [Integer]
      # @return [Boolean]
      def valid_topup_amount?(amount_cents)
        amount_cents >= MIN_TOPUP_CENTS && amount_cents <= MAX_TOPUP_CENTS
      end

      # Finds or creates a wallet for the current user.
      # Delegates to Person#find_or_create_wallet! for consistent wallet creation.
      #
      # @return [Wallet]
      def find_or_create_wallet!
        current_user.find_or_create_wallet!(community: current_user.community)
      end

      # チャージ可否のペイロード。
      #
      # `denominations` は常に空配列（固定額プラン廃止）。クライアントはこの
      # 空配列を見て任意額モードになる。
      def topup_status_payload
        configured = stripe_configured?
        dev = dev_mode_topup?
        enabled = dev || configured

        {
          topup_enabled: enabled,
          dev_mode: dev,
          provider: provider_for(dev: dev, configured: configured),
          reason: enabled ? nil : "payment_unconfigured",
          min_amount_cents: MIN_TOPUP_CENTS,
          max_amount_cents: MAX_TOPUP_CENTS,
          currency: Checkout::CURRENCY,
          denominations: [],
          fixed_prepaid_available: false
        }
      end

      def provider_for(dev:, configured:)
        return "dev" if dev

        configured ? "stripe" : nil
      end

      # 管理画面の Stripe 設定（キー）が投入されているか。
      def stripe_configured?
        Checkout.configured?(current_user.community)
      rescue StandardError => e
        Rails.logger.warn("[WalletTopup] stripe_configured? failed: #{e.class}: #{e.message}")
        false
      end

      # Checkout からの戻り先。locale は `lang` で指定（既定は ja）。
      # Sharetribe の locale リダイレクトと衝突しないよう `lang` を使う。
      # `{CHECKOUT_SESSION_ID}` は Stripe が置換するリテラルなので、URL エンコード
      # せずに文字列連結で組み立てる（
      # https://stripe.com/docs/payments/checkout/custom-success-page ）。
      #
      # @return [String] absolute URL
      def success_return_url
        "#{request.base_url}/stripe/checkout/success" \
          "?session_id={CHECKOUT_SESSION_ID}&lang=#{return_lang}"
      end

      # キャンセル（Checkout の戻るボタン・離脱）時の戻り先。
      #
      # @return [String] absolute URL
      def cancel_return_url
        "#{request.base_url}/stripe/checkout/cancel?lang=#{return_lang}"
      end

      def return_lang
        lang = params[:lang].to_s
        %w[ja en].include?(lang) ? lang : "ja"
      end

      # ── デバッグ用擬似決済（開発環境のローカル動作。Issue #43 で追加） ──
      #
      # 開発環境で Stripe キーが未投入のときだけ、Base64 エンコードした擬似
      # PaymentIntent を発行し、confirm 時に `Wallet#topup!` で直接チャージする。
      # これにより決済アカウントなしでもチャージ動作を検証できる。
      # Stripe が設定済みなら開発環境でも本物の Checkout を使う。
      # テスト環境では常に false（spec が明示的に stub した場合のみ本物の経路を
      # 検証できる）。
      def dev_mode_topup?
        return false unless Rails.env.development?
        return false if stripe_configured?

        true
      end

      # 擬似 PaymentIntent ID を生成（金額・ウォレット・ランダムトークンを埋め込む）
      # ランダムトークンを含めることで、同一金額の再チャージでも一意な ID になる
      def dev_intent_id_for(amount_cents, wallet)
        payload = {
          "uid" => current_user.id,
          "wid" => wallet.id,
          "amt" => amount_cents,
          "rnd" => SecureRandom.hex(6)
        }
        "dev_pi_#{Base64.urlsafe_encode64(payload.to_json, padding: false)}"
      end

      def dev_secret_for(amount_cents, wallet)
        "#{dev_intent_id_for(amount_cents, wallet)}_secret"
      end

      # 擬似 PaymentIntent ID かどうか
      def dev_intent?(intent_id)
        intent_id.to_s.start_with?("dev_pi_")
      end

      # 擬似意図を発行する（開発環境限定）。
      def create_dev_pseudo
        raw = params[:amount_cents].to_s.strip

        unless raw.match?(/\A\d+\z/) && valid_topup_amount?(raw.to_i)
          return render json: {
            error: "金額は#{MIN_TOPUP_CENTS}円〜#{MAX_TOPUP_CENTS}円の間で指定してください",
            error_type: "amount_out_of_range"
          }, status: :unprocessable_entity
        end

        amount_cents = raw.to_i
        wallet = find_or_create_wallet!

        render json: {
          client_secret: dev_secret_for(amount_cents, wallet),
          payment_intent_id: dev_intent_id_for(amount_cents, wallet),
          amount_cents: amount_cents,
          dev_mode: true
        }
      end

      # 擬似決済を確定し、ウォレットをチャージする。
      #
      # development 限定（呼び出し側で担保）。他人のウォレットや範囲外の金額を
      # 含む改ざんされた擬似 ID はここで拒否する。
      def confirm_dev_topup(intent_id)
        encoded = intent_id.delete_prefix("dev_pi_")
        payload = JSON.parse(Base64.urlsafe_decode64(encoded))

        unless payload["uid"] == current_user.id
          return render json: { error: "認証されていません" }, status: :forbidden
        end

        wallet = Wallet.find_by(id: payload["wid"])
        unless wallet
          return render json: { error: "ウォレットが見つかりません" }, status: :not_found
        end

        # 擬似 ID はクライアントで組み立てられるため、所有者を確認する。
        unless wallet.person_id == current_user.id
          return render json: { error: "認証されていません" }, status: :forbidden
        end

        amount = payload["amt"].to_i
        unless valid_topup_amount?(amount)
          return render json: {
            error: "金額は#{MIN_TOPUP_CENTS}円〜#{MAX_TOPUP_CENTS}円の間で指定してください",
            error_type: "amount_out_of_range"
          }, status: :unprocessable_entity
        end

        # Idempotent credit with row lock (see Wallet#topup!).
        credited = wallet.topup!(amount, stripe_payment_id: intent_id)

        if credited.nil?
          return render json: {
            status: "ok",
            balance_cents: wallet.reload.balance_cents.to_f,
            amount_credited: 0,
            message: "既に処理済みです"
          }
        end

        render json: {
          status: "ok",
          balance_cents: wallet.reload.balance_cents.to_f,
          amount_credited: amount,
          dev_mode: true
        }
      rescue ArgumentError, JSON::ParserError => e
        Rails.logger.error("[WalletTopup] Invalid dev intent: #{e.message}")
        render json: { error: "決済情報が不正です" }, status: :unprocessable_entity
      end
    end
  end
end
