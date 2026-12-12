# frozen_string_literal: true

module StripeService
  # ウォレットの任意額チャージ（Stripe Checkout）を作る（Issue #178）。
  #
  # Freemius の固定額プランに代わり、100円〜10,000円の任意額を Stripe の
  # ホスト画面（カード・3DS 対応）で決済する。このクラスは Checkout Session の
  # 作成と試行記録（WalletTopupAttempt）だけを担う。残高の加算は
  # Webhook（StripeService::WebhookHandler）が `checkout.session.completed` で
  # 行う（ページ表示やリダイレクトで加算しない）。
  #
  # JPY はゼロ小数通貨なので、`amount_cents` は「円」をそのまま表す
  # （Stripe の `amount` と 1:1）。
  class WalletCheckout
    MIN_AMOUNT_CENTS = 100
    MAX_AMOUNT_CENTS = 10_000
    CURRENCY = "JPY"
    # Webhook が「ウォレットチャージ由来」と判定するための目印。
    # 他の Checkout 用途（将来のペルソナ購入など）と取り違えない。
    SOURCE = "wallet_topup"
    DESCRIPTION = "ウォレットへのクレジット追加"

    # @!attribute attempt [WalletTopupAttempt]
    # @!attribute session_id [String] Stripe Checkout Session ID（cs_...）
    # @!attribute checkout_url [String] ホスト画面の URL
    Result = Struct.new(:attempt, :session_id, :checkout_url, keyword_init: true)

    class Error < StandardError; end
    # 金額が未指定・非整数（クライアント入力の問題）
    class InvalidAmount < Error; end
    # 金額が 100円〜10,000円の外（クライアント入力の問題）
    class AmountOutOfRange < Error; end
    # ウォレットの通貨が JPY でない（移行漏れ。混在を避けるため失敗させる）
    class InvalidCurrency < Error; end
    # 管理画面で Stripe が未設定
    class NotConfigured < Error; end
    # Stripe API 呼び出しの失敗
    class CreateFailed < Error; end

    class << self
      # このコミュニティで Stripe が使える設定になっているか。
      #
      # ウォレットチャージはプラットフォームのキー（管理画面の
      # payment_settings）で決済するため、キーが未投入なら 503 にする。
      # 管理画面で Stripe を「停止」した場合（active=false）は、キーが残って
      # いてもチャージを止める（停止スイッチを尊重する）。
      #
      # @return [Boolean]
      def configured?(community)
        settings = StripeService::API::StripeAPIWrapper.payment_settings_for(community)
        settings.present? && settings.active? && settings.api_private_key.present?
      end
    end

    # @param person [Person] チャージする本人
    # @param community [Community] 決済設定を引くコミュニティ
    # @param amount_cents [Integer, String] 円単位の金額
    # @param success_url [String] 決済完了時の遷移先
    # @param cancel_url [String] キャンセル時の遷移先
    def initialize(person:, community:, amount_cents:, success_url:, cancel_url:)
      @person = person
      @community = community
      @amount_cents = amount_cents
      @success_url = success_url
      @cancel_url = cancel_url
    end

    # Checkout Session を作り、試行記録を残す。
    #
    # @return [Result]
    # @raise [InvalidAmount, AmountOutOfRange, InvalidCurrency, NotConfigured, CreateFailed]
    def create!
      amount = normalize_amount!(@amount_cents)
      ensure_configured!
      wallet = find_or_create_jpy_wallet!
      attempt = create_attempt!(wallet, amount)

      session = create_stripe_session!(attempt, amount)
      attempt.update!(stripe_checkout_session_id: session.id)

      Result.new(attempt: attempt, session_id: session.id, checkout_url: session.url)
    rescue InvalidAmount, AmountOutOfRange, InvalidCurrency, NotConfigured
      raise
    rescue Stripe::StripeError => e
      attempt&.mark_failed!(e.message)
      Rails.logger.error("[WalletCheckout] Stripe error: #{e.class}: #{e.message}")
      raise CreateFailed, e.message
    rescue StandardError => e
      attempt&.mark_failed!(e.message)
      Rails.logger.error("[WalletCheckout] Unexpected error: #{e.class}: #{e.message}")
      raise CreateFailed, e.message
    end

    private

    # 金額を検証して整数にする。小数・空・文字列ゴミは受け付けない
    # （円単位の整数のみ）。
    def normalize_amount!(value)
      raw = value.to_s.strip
      raise InvalidAmount, "金額を指定してください" if raw.empty?

      unless raw.match?(/\A\d+\z/)
        raise InvalidAmount, "金額は円単位の整数で指定してください"
      end

      amount = raw.to_i
      if amount < MIN_AMOUNT_CENTS || amount > MAX_AMOUNT_CENTS
        raise AmountOutOfRange,
              "金額は#{MIN_AMOUNT_CENTS}円〜#{MAX_AMOUNT_CENTS}円の間で指定してください"
      end

      amount
    end

    def ensure_configured!
      return if self.class.configured?(@community)

      Rails.logger.warn("[WalletCheckout] Stripe is not configured for community=#{@community&.id}")
      raise NotConfigured, "決済が未設定のため、現在チャージできません"
    end

    # ウォレットを取得（無ければ JPY で作る）。
    #
    # 既存行が USD のままなら黙って直さず失敗させる。残高の通貨を勝手に
    # 付け替えると台帳とツケが合わなくなるため。
    def find_or_create_jpy_wallet!
      wallet = @person.find_or_create_wallet!(community: @community, currency: CURRENCY)
      return wallet if wallet.currency == CURRENCY

      Rails.logger.error(
        "[WalletCheckout] wallet #{wallet.id} currency=#{wallet.currency} (expected #{CURRENCY})"
      )
      raise InvalidCurrency, "ウォレットの通貨が #{CURRENCY} ではありません"
    end

    def create_attempt!(wallet, amount)
      WalletTopupAttempt.create!(
        wallet: wallet,
        person_id: @person.id,
        community_id: @community.id,
        amount_cents: amount,
        currency: CURRENCY,
        status: "pending"
      )
    end

    def create_stripe_session!(attempt, amount)
      StripeService::API::StripeAPIWrapper.create_checkout_session(
        community: @community,
        amount_cents: amount,
        currency: CURRENCY,
        success_url: @success_url,
        cancel_url: @cancel_url,
        description: DESCRIPTION,
        client_reference_id: attempt.id.to_s,
        metadata: metadata_for(attempt, amount),
        # 同じ試行から二重にセッションを作らない（リクエスト再試行対策）
        idempotency_key: "wallet_topup_attempt_#{attempt.id}"
      )
    end

    def metadata_for(attempt, amount)
      {
        source: SOURCE,
        attempt_id: attempt.id.to_s,
        person_id: @person.id,
        community_id: @community.id.to_s,
        amount_cents: amount.to_s
      }
    end
  end
end
