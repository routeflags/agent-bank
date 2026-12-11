module StripeService::API
  class Payments
    # チャージバック対応中・返金済みの取引で送金を止めたときに投げる。
    class PayoutBlocked < StandardError; end

    # 支払い記録がないのに送金しようとしたときのエラー（データ不整合）。
    # 差し止め（PayoutBlocked）と区別し、監視に乗せる。
    class PayoutPaymentMissing < StandardError; end

    class << self
      PaymentStore = StripeService::Store::StripePayment

      TransactionStore = TransactionService::Store::Transaction

      def create_preauth_payment(tx, gateway_fields)
        seller_account = accounts_api.get(community_id: tx.community_id, person_id: tx.listing_author_id).data
        if !seller_account || !seller_account[:stripe_seller_id].present?
          return Result::Error.new("No Seller Account")
        end

        if gateway_fields[:stripe_payment_method_id].present?
          wrap_in_report(tx: tx, start: :create_intent_start, success: :create_intent_success, failed: :create_intent_failed) do
            do_create_preauth_payment(tx, gateway_fields, seller_account)
          end
        else
          Result::Error.new("No payment method present")
        end
      end

      def cancel_preauth(tx, reason)
        payment = PaymentStore.get(tx.community_id, tx.id)
        wrap_in_report(tx: tx, start: :cancel_intent_start, success: :cancel_intent_success, failed: :cancel_intent_failed) do
          do_cancel_preauth(tx, reason)
        end
      end

      def capture(tx)
        payment = PaymentStore.get(tx.community_id, tx.id)
        wrap_in_report(tx: tx, start: :capture_intent_start, success: :capture_intent_success, failed: :capture_intent_failed) do
          do_capture(tx)
        end
      end

      def payment_details(tx)
        payment = PaymentStore.get(tx.community_id, tx.id)
        unless payment
          total      = order_total(tx)
          commission = tx.commission
          buyer_commission = tx.buyer_commission
          fee        = Money.new(0, total.currency)
          payment = {
            sum: total,
            commission: commission,
            real_fee: fee,
            subtotal: total - fee,
            buyer_commission: buyer_commission
          }
        end

        # in case of :destination payments, gateway fee is always charged from admin account, we cannot know it upfront, as transfer to seller = total - commission, is immediate
        # in case of :separate payments, gateway fee is charged from admin account, but then deducted from seller on delayed transfer
        gateway_fee = if stripe_api.charges_mode(tx.community_id) == :destination
            Money.new(0, payment[:sum].currency)
          else
            payment[:real_fee]
          end
        {
          payment_total: payment[:sum],
          total_price: payment[:subtotal],
          charged_commission: payment[:commission],
          payment_gateway_fee: gateway_fee,
          buyer_commission: payment[:buyer_commission] || 0
        }
      end

      # 送金してよいかを判定し、中止すべき場合は理由を返す。
      #
      # チャージバック対応中や返金済みの取引で送金すると、あとでプラットフォームが
      # 損失を被る。決着（won / warning_closed）していれば送金する。
      def payout_blocked_reason(payment)
        return "支払い記録がないため送金を中止しました" if payment.nil?
        return "返金済みのため送金を中止しました" if payment[:refunded_at].present?

        status = payment[:dispute_status]
        return nil if status.blank?
        return nil if StripePayment::RESOLVED_DISPUTE_STATUSES.include?(status.to_s)

        "チャージバック対応中（#{status}）のため送金を中止しました"
      end

      # 送金予定時刻。初回送金（TransactionConfirmedJob）と再開
      # （WebhookHandler / PayoutBackfill）で同じ規則を使う。
      # :separate は即時（nil）、:destination は残高利用可能日 + 24 時間。
      def payout_run_at(payment)
        return nil unless stripe_api.charges_mode(payment[:community_id]) == :destination

        default_available = APP_CONFIG.stripe_payout_delay.to_f.days.from_now
        (payment[:available_on] || default_available) + 24.hours
      end

      # 出品者への送金を実行する。
      #
      # Issue #175: dispute 対応中に一度止まった送金を、勝訴後に一度だけ安全に
      # 再開できるよう、次の順で判定する。
      #   1. 送金済み・キャンセル済みなら何もしない（二重送金の防止）
      #   2. チャージバック・返金で止めるべきなら差し止めを記録して例外
      #   3. Stripe 呼び出しとステータス更新までを支払い行のロックで直列化
      # Stripe 側の idempotency key も併用し、DB 更新前に落ちても二重送金しない。
      def payout(tx)
        payment_record = find_payment_record(tx)
        raise PayoutPaymentMissing, payout_blocked_reason(nil) if payment_record.nil?

        blocked_reason = nil
        result = payment_record.with_lock do
          payment = PaymentStore.from_model(payment_record)
          next payment if payout_finished?(payment)

          blocked_reason = payout_blocked_reason(payment)
          if blocked_reason
            record_payout_blocked(payment_record, blocked_reason)
            next nil
          end

          execute_payout(tx, payment)
        end

        raise PayoutBlocked, blocked_reason if blocked_reason

        result
      end

      def stripe_api
        StripeService::API::API.wrapper
      end

      def accounts_api
        StripeService::API::API.accounts
      end

      def order_total(tx)
        shipping_total = Maybe(tx.shipping_price).or_else(0)
        tx.unit_price * tx.listing_quantity + shipping_total + tx.buyer_commission
      end

      private

      def find_payment_record(tx)
        StripePayment.where(community_id: tx.community_id, transaction_id: tx.id).first
      end

      def payout_finished?(payment)
        StripePayment::PAYOUT_FINISHED_STATUSES.include?(payment[:status].to_s)
      end

      # 差し止めを次回の再開判定で拾えるよう記録する。
      # 送金可能になったら webhook（WebhookHandler）が payout_blocked_at を消して
      # ジョブを積み直す。
      def record_payout_blocked(payment_record, reason)
        payment_record.update_columns(
          payout_blocked_at: Time.current,
          payout_blocked_reason: reason,
          updated_at: Time.current
        )
      end

      def execute_payout(tx, payment)
        wrap_in_report(tx: tx, start: :create_payout_start, success: :create_payout_success, failed: :create_payout_failed) do
          seller_account = accounts_api.get(community_id: tx.community_id, person_id: tx.listing_author_id).data

          seller_gets = payment[:subtotal] - payment[:commission]

          case stripe_api.charges_mode(tx.community_id)
          when :separate
            seller_gets -= payment[:real_fee] || 0
            if seller_gets > 0
              result = stripe_api.perform_transfer(
                community: tx.community_id,
                account_id: seller_account[:stripe_seller_id],
                amount_cents: multiply_100(seller_gets.cents, payment[:sum].currency),
                amount_currency: payment[:sum].currency,
                initial_amount: payment[:subtotal].cents,
                charge_id: payment[:stripe_charge_id],
                metadata: { sharetribe_transaction_id: tx.id },
                idempotency_key: transfer_idempotency_key(tx)
              )
            end
          when :destination
            if seller_gets > 0
              charge = stripe_api.get_charge(community: tx.community_id, charge_id: payment[:stripe_charge_id])
              transfer = stripe_api.get_transfer(community: tx.community_id, transfer_id: charge.transfer)
              result = stripe_api.perform_payout(
                community: tx.community_id,
                account_id: seller_account[:stripe_seller_id],
                amount_cents: transfer.amount,
                currency: transfer.currency,
                metadata: { shretribe_order_id: tx.id },
                idempotency_key: payout_idempotency_key(tx)
              )
            end
          end

          PaymentStore.update(transaction_id: tx.id, community_id: tx.community_id,
                              data: {
                                status: 'transfered',
                                stripe_transfer_id: seller_gets > 0 ? result.id : "ZERO",
                                transfered_at: Time.zone.now,
                                payout_blocked_at: nil,
                                payout_blocked_reason: nil,
                                payout_failed_at: nil,
                                payout_error: nil
                              })
        end
      end

      # Stripe の idempotency key はエンドポイントごとに別のものを使う。
      # 同じ key でも Transfer と Payout では意味が異なるため、接頭辞で分ける。
      def transfer_idempotency_key(tx)
        "lamprey-transfer-tx-#{tx.id}"
      end

      def payout_idempotency_key(tx)
        "lamprey-payout-tx-#{tx.id}"
      end

      # https://stripe.com/docs/currencies#special-cases
      def multiply_100(sum, currency)
        return sum unless currency == 'huf'

        sum * 100
      end

      def wrap_in_report(tx:, start:, success:, failed:)
        report = StripeService::Report.new(tx: tx)
        report.send(start)
        result = yield
        report.send(success)
        result
      rescue StandardError => exception
        params_to_airbrake = StripeService::Report.new(tx: tx, exception: exception).send(failed)
        if params_to_airbrake
          exception.extend ParamsToAirbrake
          exception.params_to_airbrake = {stripe: params_to_airbrake}
        end
        Airbrake.notify(exception)
        Result::Error.new(exception.message, exception)
      end

      def do_create_preauth_payment(tx, gateway_fields, seller_account)
        seller_id  = seller_account[:stripe_seller_id]
        payment_method_id = gateway_fields[:stripe_payment_method_id]

        subtotal   = order_total(tx)
        total      = subtotal
        commission = tx.commission
        buyer_commission = tx.buyer_commission
        fee        = Money.new(0, subtotal.currency)

        description = "Payment #{tx.id} for #{tx.listing_title} via #{gateway_fields[:service_name]} "
        metadata = {
          sharetribe_transaction_id: tx.id,
          sharetribe_seller_id: tx.listing_author_id,
          sharetribe_payer_id: tx.starter_id,
          sharetribe_mode: stripe_api.charges_mode(tx.community_id)
        }

        if payment_method_id.present?
          intent = stripe_api.create_payment_intent(
            community: tx.community_id,
            seller_account_id: seller_id,
            payment_method_id: payment_method_id,
            amount: multiply_100(total.cents, total.currency),
            currency: total.currency.iso_code,
            fee: multiply_100(commission.cents + buyer_commission.cents, total.currency),
            description: description,
            metadata: metadata)
        else
          return Result::Error.new("No payment method present")
        end

        payment_data = {
          payer_id: tx.starter_id,
          receiver_id: tx.listing_author_id,
          currency: tx.unit_price.currency.iso_code,
          sum_cents: total.cents,
          commission_cents: commission.cents,
          buyer_commission_cents: buyer_commission.cents,
          fee_cents: fee.cents,
          subtotal_cents: subtotal.cents
        }
        if intent
          payment_data[:stripe_payment_intent_id] = intent.id
          if intent.status == 'requires_action' &&
             intent.next_action.type == 'use_stripe_sdk'
            payment_data[:stripe_payment_intent_status] = StripePayment::PAYMENT_INTENT_REQUIRES_ACTION
            payment_data[:stripe_payment_intent_client_secret] = intent.client_secret
          elsif intent.status == 'requires_capture'
            stripe_charge = intent['charges']['data'].first
            payment_data[:stripe_charge_id] = stripe_charge.id
            payment_data[:stripe_payment_intent_status] = StripePayment::PAYMENT_INTENT_REQUIRES_CAPTURE
          elsif intent.status == 'succeeded'
            payment_data[:stripe_payment_intent_status] = StripePayment::PAYMENT_INTENT_SUCCESS
          else
            payment_data[:stripe_payment_intent_status] = StripePayment::PAYMENT_INTENT_INVALID
          end
        end
        payment = PaymentStore.create(tx.community_id, tx.id, payment_data)

        if gateway_fields[:shipping_address].present?
          TransactionStore.upsert_shipping_address(
            community_id: tx.community_id,
            transaction_id: tx.id,
            addr: gateway_fields[:shipping_address])
        end
        Result::Success.new(payment)
      end

      def do_cancel_preauth(tx, reason)
        payment = PaymentStore.get(tx.community_id, tx.id)
        payment_data = {status: 'canceled'}
        if payment[:stripe_payment_intent_id].present?
          stripe_api.cancel_payment_intent(community: tx.community,
                                           payment_intent_id: payment[:stripe_payment_intent_id])
          payment_data[:stripe_payment_intent_status] = StripePayment::PAYMENT_INTENT_CANCELED
        else
          return Result::Error.new("Cannot cancel preauth: no intent in payment data")
        end
        payment = PaymentStore.update(transaction_id: tx.id, community_id: tx.community_id, data: payment_data)
        Result::Success.new(payment)
      end

      def do_capture(tx)
        payment = PaymentStore.get(tx.community_id, tx.id)
        seller_account = accounts_api.get(community_id: tx.community_id, person_id: tx.listing_author_id).data
        payment_data = {status: 'paid'}
        if payment[:stripe_payment_intent_id].present?
          intent = stripe_api.capture_payment_intent(community: tx.community,
                                                     payment_intent_id: payment[:stripe_payment_intent_id])
          charge = intent['charges']['data'].first
          payment_data[:stripe_payment_intent_status] = StripePayment::PAYMENT_INTENT_SUCCESS
        else
          return Result::Error.new("Cannot capture: no intent in payment data")
        end
        balance_txn = stripe_api.get_balance_txn(community: tx.community_id, balance_txn_id: charge.balance_transaction, account_id: seller_account[:stripe_seller_id])
        payment = PaymentStore.update(transaction_id: tx.id, community_id: tx.community_id,
                                      data: payment_data.merge!({
                                        real_fee_cents: balance_txn.fee,
                                        available_on: Time.zone.at(balance_txn.available_on)
                                      }))
        Result::Success.new(payment)
      end
    end
  end
end
