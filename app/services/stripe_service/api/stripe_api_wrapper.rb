module StripeService
  module API
    class StripeAPIWrapper
      DEFAULT_MCC = 5734 # Computer Software Stores
      API_2019_12_03 = '2019-12-03'.freeze
      API_2019_02_19 = '2019-02-19'.freeze

      # Checkout Session だけはリクエスト単位で新しい API バージョンを使う
      # （Issue #178）。グローバルの `Stripe.api_version` は 2019-12-03 に固定
      # されており、そのバージョンでは `line_items[].price_data`
      # （2020-03-02 以降のパラメータ）が使えない。ウォレットチャージの
      # Checkout だけ現行形式で作り、他の API（destination charge / 返金 /
      # 送金）の挙動は変えない。
      CHECKOUT_API_VERSION = '2024-06-20'.freeze

      # Lamprey は日本市場向けなので、出品者アカウントの国は日本に固定する。
      # 国はアカウント作成後に変更できないため、画面で選ばせない。
      EXPRESS_ACCOUNT_COUNTRY = 'JP'.freeze

      # EMV 3-D セキュア（3DS2）の要求方針（Issue #153）。
      #
      # カード会社・アクワイアラの 3DS 義務（J-Credit 附属文書20 別紙a
      # 「EMV 3-Dセキュア」No.1 = 導入必須）に対して、Stripe 側で 3DS2 を
      # どう要求するかを 1 箇所で決める。
      #
      #   automatic : SCA エンジン（イシュアのリスク判定・規制要件）が
      #               認証を要求したときだけチャレンジする（Stripe の既定）
      #   any       : すべての決済でチャレンジを要求する
      #
      # 採用: `automatic`。
      #   - 日本の発行会社はリスクベース認証（RBA）で「普段の利用」を
      #     無認証で通す運用が主流で、`any` はその判断を打ち消して全件
      #     チャレンジになり、購入・チャージの離脱を増やす。
      #   - 月額の更新課金（オフセッション）ではチャレンジできないため、
      #     `any` を指定すると認証要求 = 失敗（`authentication_required`）に
      #     なりやすい。オフセッションでも安全な `automatic` に揃える。
      #   - 既定値と同じ値だが、暗黙の既定に依存せず決済経路ごとに明示する
      #     （Stripe 側の既定が変わっても挙動が変わらない）。
      # 不正利用が多い場合は Radar ルールで個別に強め、必要ならこの値を
      # `any` に変える（documents/guides/emv_3d_secure_stripe.md）。
      REQUEST_THREE_D_SECURE = 'automatic'.freeze

      class << self

        @@mutex ||= Mutex.new # rubocop:disable ClassVars

        def payment_settings_for(community)
          PaymentSettings.where(community_id: community, payment_gateway: :stripe, payment_process: :preauthorize).first
        end

        # このコミュニティで Stripe 決済が使えるか（キーがあり、停止されていない）。
        #
        # ウォレットチャージ・月額プランなど「お金を動かす機能」の入口は
        # すべてこの 1 箇所で判定する（判定が散らばると停止スイッチが漏れる）。
        def payment_enabled?(community)
          settings = payment_settings_for(community)
          settings.present? && settings.active? && settings.api_private_key.present?
        end

        def configure_payment_for(settings)
          Stripe.api_version = API_2019_12_03
          # 未設定（キー空）の設定行では復号せずに空キーで扱い、ページ描画を壊さない
          Stripe.api_key = if settings.api_private_key.blank?
                             ""
                           else
                             TransactionService::Store::PaymentSettings.decrypt_value(settings.api_private_key, settings.key_encryption_padding)
                           end
        end

        def reset_configurations
          Stripe.api_key = ""
        end

        # This method should be used for all actions that require setting correct
        # Merchant details for the Stripe gem
        #
        # Issue #178: 例外時にグローバルの `Stripe.api_key` を復号済みのまま
        # 残さないよう、必ず ensure で戻す（Checkout 作成の失敗は正常な分岐
        # として発生しうる）。決済設定の行が無い場合は何もしない。
        def with_stripe_payment_config(community, &block)
          @@mutex.synchronize {
            payment_settings = payment_settings_for(community)
            return nil if payment_settings.nil?

            configure_payment_for(payment_settings)

            begin
              block.call(payment_settings)
            ensure
              reset_configurations
            end
          }
        end

        def register_customer(community:, email:, card_token:, metadata: {})
          with_stripe_payment_config(community) do |payment_settings|
            Stripe::Customer.create({
                email: email,
                card: card_token
              }.merge(metadata: metadata))
          end
        end

        def update_customer(community:, customer_id:, token:)
          with_stripe_payment_config(community) do |payment_settings|
            customer = Stripe::Customer.retrieve(customer_id)
            customer.source = token
            customer.save
            customer
          end
        end

        def publishable_key(community)
          with_stripe_payment_config(community) do |payment_settings|
            payment_settings.api_publishable_key
          end
        end

        def create_token(community:, customer_id:, account_id:)
          with_stripe_payment_config(community) do |payment_settings|
            Stripe::Token.create({customer: customer_id}, {stripe_account: account_id})
          end
        end

        # 出品者のコネクテッドアカウントを作る（Express）。
        #
        # Express は本人確認も銀行口座の登録も Stripe のホスト画面で行う。
        # そのためここでは事業者区分だけを渡し、account_token（Custom 専用）は
        # 使わない。作成後は Account Link でオンボーディングへ送る。
        def create_express_account(community:, account_info:, metadata: {})
          with_stripe_payment_config(community) do
            data = {
              type: 'express',
              country: EXPRESS_ACCOUNT_COUNTRY,
              email: account_info[:email],
              business_type: account_info[:business_type],
              requested_capabilities: %w[card_payments transfers],
              business_profile: {
                mcc: DEFAULT_MCC,
                url: account_info[:url]
              }
            }
            # destination charges ではプラットフォームが取引完了時に Payouts API で
            # 手動送金する（StripePayoutJob）。Express でもこの設定は受け付けられる。
            if charges_mode(community) == :destination
              data[:settings] = { payouts: { schedule: { interval: 'manual' } } }
            end
            Stripe::Account.create(data.merge(metadata: metadata))
          end
        end

        def create_account_link(community:, account_link_params:)
          with_stripe_payment_config(community) do
            Stripe::AccountLink.create(account_link_params)
          end
        end

        def check_balance(community:)
          with_stripe_payment_config(community) do |payment_settings|
            Stripe::Balance.retrieve
          end
        rescue StandardError
          nil
        end

        def get_account_balance(community:, account_id:)
          with_stripe_payment_config(community) do |payment_settings|
            Stripe::Balance.retrieve({stripe_account: account_id})
          end
        end

        # 二重送金を防ぐため、呼び出し側は取引単位の idempotency key を渡せる。
        # 同じ key での再実行は Stripe 側で同一の Payout を返す（新規作成しない）。
        def perform_payout(community:, account_id:, amount_cents:, currency:, metadata: {}, idempotency_key: nil)
          with_stripe_payment_config(community) do |payment_settings|
            options = { stripe_account: account_id }
            options[:idempotency_key] = idempotency_key if idempotency_key.present?
            Stripe::Payout.create({amount: amount_cents, currency: currency}.merge(metadata: metadata), options)
          end
        end

        # Transfer も同じく idempotency key で再実行を吸収する。
        def perform_transfer(community:, account_id:, amount_cents:, amount_currency:, initial_amount:, charge_id:, metadata: {}, idempotency_key: nil)
          with_stripe_payment_config(community) do |payment_settings|
            charge = Stripe::Charge.retrieve(charge_id)
            balance_txn = Stripe::BalanceTransaction.retrieve(charge.balance_transaction)
            balance_currency = balance_txn.currency.upcase
            # when platform balance is, say in EUR, but prices are in USD, recalc amount
            fixed_amount = balance_currency == amount_currency ? amount_cents : (amount_cents * 1.0 / initial_amount * balance_txn.amount).to_i
            options = {}
            options[:idempotency_key] = idempotency_key if idempotency_key.present?
            Stripe::Transfer.create({
                amount: fixed_amount,
                currency: balance_currency,
                destination: account_id,
                source_transaction: charge_id
              }.merge(metadata: metadata), options)
          end
        end

        def get_card_info(customer:)
          default_id = customer.default_source
          customer.sources.data.each do |source|
            if source.id == default_id && source.object == 'card'
              masked_card =  [source.brand, "****#{source.last4}", "Exp.#{source.exp_month}/#{source.exp_year}"].join(" ")
              return [masked_card, source.country]
            end
          end
          return nil
        end

        DESTINATION_TYPES = [:separate, :destination]
        # System supports different payment modes, see https://stripe.com/docs/connect/charges for details
        #
        # :separate    - Separate charges and transfers, payment goes to admin account, with delayed transfer to seller
        # :destination - Destination charges, payment goes to admin account, with instant partial transfer to seller
        #
        # By default :destination mode is used
        def charges_mode(community)
          APP_CONFIG.stripe_charges_mode.to_sym
        end

        # `payment_method_options` に載せる 3DS 要求設定（カードのみ扱う）。
        # Checkout Session / PaymentIntent の双方で同じ形を使う。
        def three_d_secure_payment_method_options
          { card: { request_three_d_secure: REQUEST_THREE_D_SECURE } }
        end

        def get_seller_account(community:, account_id:)
          with_stripe_payment_config(community) do |payment_settings|
            Stripe::Account.retrieve(account_id)
          end
        end

        def get_customer_account(community:, customer_id:)
          with_stripe_payment_config(community) do |payment_settings|
            Stripe::Customer.retrieve(customer_id)
          end
        end

        def get_balance_txn(community:, balance_txn_id:, account_id:)
          with_stripe_payment_config(community) do |payment_settings|
            case charges_mode(community)
            when :separate, :destination
              Stripe::BalanceTransaction.retrieve(balance_txn_id)
            end
          end
        end

        def update_account_capabilities(community:, account_id:)
          with_stripe_payment_config(community) do |payment_settings|
            account = Stripe::Account.retrieve(account_id)
            capabilities = account.capabilities
            unless capabilities['card_payments'] == 'active' && capabilities['platform_payments'] == 'active'
              account.requested_capabilities = ['card_payments', 'transfers', 'legacy_payments']
              account.save
            end
          end
          true
        rescue StandardError
          nil
        end

        def empty_string_as_nil(value)
          value.presence
        end

        def get_charge(community:, charge_id:)
          with_stripe_payment_config(community) do |payment_settings|
            Stripe::Charge.retrieve charge_id
          end
        end

        def get_transfer(community:, transfer_id:)
          with_stripe_payment_config(community) do |payment_settings|
            Stripe::Transfer.retrieve transfer_id
          end
        end

        # 返金を作る（Issue #172）。
        #
        # destination charges の場合、返金はプラットフォーム残高から引き落とされる。
        # reverse_transfer: true で出品者への送金済み分を回収する（部分返金では
        # 返金額の割合に応じて Stripe が自動按分する）。
        #
        # refund_application_fee は使わない。本実装は application_fee_amount を
        # 使わず transfer_data.amount の差額で手数料を確保しており、
        # ApplicationFee オブジェクトが存在しないため true を送ると Stripe が
        # "it has no application fee" でエラーになる。
        #
        # 二重返金を防ぐため、呼び出し側は取引単位の idempotency key を渡せる。
        def create_refund(community:, charge_id:, amount_cents: nil, reverse_transfer: true, refund_application_fee: false, metadata: {}, idempotency_key: nil)
          with_stripe_payment_config(community) do |payment_settings|
            params = {
              charge: charge_id,
              reverse_transfer: !!reverse_transfer,
              refund_application_fee: !!refund_application_fee
            }
            params[:amount] = amount_cents if amount_cents.present?
            params[:metadata] = metadata if metadata.present?

            options = {}
            options[:idempotency_key] = idempotency_key if idempotency_key.present?

            Stripe::Refund.create(params, options)
          end
        end

        def test_mode?(community)
          with_stripe_payment_config(community) do |payment_settings|
            Stripe.api_key =~ /^sk_test/
          end
        end

        def delete_account(community:, account_id:)
          with_stripe_payment_config(community) do |payment_settings|
            account = Stripe::Account.retrieve(account_id)
            account.delete
          end
        end

        def create_payment_intent(community:, seller_account_id:, payment_method_id:, amount:, currency:, fee:, description:, metadata:)
          with_stripe_payment_config(community) do |payment_settings|
            Stripe::PaymentIntent.create(
              capture_method: 'manual',
              payment_method: payment_method_id,
              amount: amount,
              currency: currency,
              confirmation_method: 'manual',
              confirm: true,
              # 出品の購入はオーソリのみ（capture は後日）。3DS が必要なら
              # `requires_action` が返り、ブラウザで認証してから再 confirm する。
              payment_method_options: three_d_secure_payment_method_options,
              on_behalf_of: seller_account_id,
              transfer_data: {
                destination: seller_account_id,
                amount: amount - fee
              },
              description: description,
              metadata: metadata
            )
          end
        end

        # Stripe Checkout Session を作る（Issue #178）。
        #
        # ウォレットの任意額チャージは Checkout のホスト画面（カード・3DS 対応）
        # で決済し、確定は Webhook (`checkout.session.completed`) で受ける。
        # 金額は JPY の「円」単位（ゼロ小数通貨）で、`amount_cents` と Stripe の
        # `amount` は 1:1 で対応する。
        #
        # @param amount_cents [Integer] 円単位の金額（Stripe の amount）
        # @param metadata [Hash] session と payment_intent の両方に載せるメタデータ
        # @param idempotency_key [String, nil] 二重セッション作成を防ぐキー
        def create_checkout_session(community:, amount_cents:, currency:, success_url:,
                                    cancel_url:, metadata: {}, description: nil,
                                    client_reference_id: nil, idempotency_key: nil)
          with_stripe_payment_config(community) do |_payment_settings|
            params = {
              mode: 'payment',
              # ウォレットチャージはカードのみ。3DS は Checkout 上で処理される
              # （チャレンジの要否は下の payment_method_options で決める）。
              payment_method_types: ['card'],
              payment_method_options: three_d_secure_payment_method_options,
              line_items: [{
                quantity: 1,
                price_data: {
                  currency: currency.to_s.downcase,
                  unit_amount: amount_cents,
                  product_data: { name: description.presence || 'Wallet top-up' }
                }
              }],
              success_url: success_url,
              cancel_url: cancel_url,
              client_reference_id: client_reference_id,
              metadata: metadata
            }
            # PaymentIntent 側にも同じ metadata を載せ、将来
            # `payment_intent.succeeded` を購読しても突き合わせられるようにする。
            params[:payment_intent_data] = { metadata: metadata } if metadata.present?

            options = { stripe_version: CHECKOUT_API_VERSION }
            options[:idempotency_key] = idempotency_key if idempotency_key.present?

            Stripe::Checkout::Session.create(params.compact, options)
          end
        end

        # 月額プランの契約用 Checkout Session（Issue #179）。
        #
        # `mode: 'subscription'` は既存 Price（price_...）を参照する。金額を
        # リクエストで決めない（価格の正は Stripe の Price）ため、`price_data`
        # は使わない。`subscription_data.metadata` に契約者・プランを埋め込み、
        # Webhook（customer.subscription.created）がローカル行を作れるようにする。
        def create_subscription_checkout_session(community:, price_id:, success_url:,
                                                 cancel_url:, metadata: {},
                                                 customer: nil, customer_email: nil,
                                                 client_reference_id: nil,
                                                 idempotency_key: nil)
          with_stripe_payment_config(community) do |_payment_settings|
            params = {
              mode: 'subscription',
              payment_method_types: ['card'],
              # 初回請求の PaymentIntent に効く。2 回目以降の請求は
              # Subscription の payment_settings 側の設定になるが、ここでは
              # 指定できない（Checkout の subscription_data に無い）。
              # 更新課金は Stripe の既定 = `automatic` のまま運用し、認証が
              # 要求されたら invoice.payment_action_required で案内する。
              payment_method_options: three_d_secure_payment_method_options,
              line_items: [{ price: price_id, quantity: 1 }],
              success_url: success_url,
              cancel_url: cancel_url,
              client_reference_id: client_reference_id,
              metadata: metadata,
              subscription_data: { metadata: metadata }
            }
            if customer.present?
              params[:customer] = customer
            elsif customer_email.present?
              params[:customer_email] = customer_email
            end

            options = { stripe_version: CHECKOUT_API_VERSION }
            options[:idempotency_key] = idempotency_key if idempotency_key.present?

            Stripe::Checkout::Session.create(params.compact, options)
          end
        end

        # サブスクリプションの更新（期間末解約の設定・取消）。
        def update_subscription(community:, subscription_id:, params: {})
          with_stripe_payment_config(community) do |_payment_settings|
            Stripe::Subscription.update(subscription_id, params,
                                        { stripe_version: CHECKOUT_API_VERSION })
          end
        end

        # サブスクリプションを即時解約する（ダニングの停止で使う）。
        def cancel_subscription(community:, subscription_id:)
          with_stripe_payment_config(community) do |_payment_settings|
            Stripe::Subscription.cancel(subscription_id, {},
                                        { stripe_version: CHECKOUT_API_VERSION })
          end
        end

        # 月額プランの Product を作る。
        #
        # 制限キー（rk_live_）では Products の書き込み権限が無いことがあり、
        # `Stripe::PermissionError` で落ちる。呼び出し側（管理画面）はこれを
        # 捕捉してエラー表示し、Price ID の手入力で運用を継続する。
        def create_product(community:, name:, description: nil, metadata: {})
          with_stripe_payment_config(community) do |_payment_settings|
            params = { name: name, description: description, metadata: metadata }
            Stripe::Product.create(params.compact,
                                   { stripe_version: CHECKOUT_API_VERSION })
          end
        end

        # 月額（毎月更新）の Price を作る。JPY はゼロ小数通貨なので
        # `unit_amount` は「円」そのもの。
        def create_recurring_price(community:, product_id:, unit_amount:, currency:,
                                   metadata: {})
          with_stripe_payment_config(community) do |_payment_settings|
            params = {
              product: product_id,
              unit_amount: unit_amount,
              currency: currency.to_s.downcase,
              recurring: { interval: 'month' },
              metadata: metadata
            }
            Stripe::Price.create(params,
                                { stripe_version: CHECKOUT_API_VERSION })
          end
        end

        def confirm_payment_intent(community:, payment_intent_id:)
          with_stripe_payment_config(community) do |payment_settings|
            Stripe::PaymentIntent.new(payment_intent_id).confirm
          end
        end

        def capture_payment_intent(community:, payment_intent_id:)
          with_stripe_payment_config(community) do |payment_settings|
            Stripe::PaymentIntent.new(payment_intent_id).capture
          end
        end

        def cancel_payment_intent(community:, payment_intent_id:)
          with_stripe_payment_config(community) do |payment_settings|
            Stripe::PaymentIntent.new(payment_intent_id).cancel
          end
        end
      end
    end
  end
end
