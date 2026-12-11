module StripeService
  module API
    class StripeAPIWrapper
      DEFAULT_MCC = 5734 # Computer Software Stores
      API_2019_12_03 = '2019-12-03'.freeze
      API_2019_02_19 = '2019-02-19'.freeze

      # Lamprey は日本市場向けなので、出品者アカウントの国は日本に固定する。
      # 国はアカウント作成後に変更できないため、画面で選ばせない。
      EXPRESS_ACCOUNT_COUNTRY = 'JP'.freeze

      class << self

        @@mutex ||= Mutex.new # rubocop:disable ClassVars

        def payment_settings_for(community)
          PaymentSettings.where(community_id: community, payment_gateway: :stripe, payment_process: :preauthorize).first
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
        def with_stripe_payment_config(community, &block)
          @@mutex.synchronize {
            payment_settings = payment_settings_for(community)
            configure_payment_for(payment_settings)

            return_value = block.call(payment_settings)

            reset_configurations

            return return_value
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
