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
      #
      # Issue #172: 返金がある場合は金額の大小ではなく「返金の性質」で判定する。
      # 部分返金は Stripe が Transfer を返金額に応じて按分逆転するため、残額を
      # 送金してよい（execute_payout が transfer.amount - amount_reversed を送る）。
      #
      # @param payment [StripePayment, nil] 支払いのモデル
      def payout_blocked_reason(payment)
        return "支払い記録がないため送金を中止しました" if payment.nil?

        refund_reason = refund_payout_block_reason(payment)
        return refund_reason if refund_reason

        status = payment.dispute_status
        return nil if status.blank?
        return nil if StripePayment::RESOLVED_DISPUTE_STATUSES.include?(status.to_s)

        "チャージバック対応中（#{status}）のため送金を中止しました"
      end

      # 返金を実行する（Issue #172）。
      #
      # destination charges のため、返金はプラットフォーム残高から引き落とされる。
      # reverse_transfer: true で出品者への送金済み分を回収する（部分返金は
      # 返金額の割合で Stripe が自動按分する）。
      #
      # 二重返金の防止:
      #   1. 支払い行のロック内で累計返金額を判定する（Stripe を呼ぶ前に弾く）
      #   2. Stripe の idempotency key に「実行前の累計返金額」を含める
      #      - クラッシュ後の再送: 累計が変わらないので同じ key → 同じ Refund が返る
      #      - 正当な 2 回目の部分返金: 累計が変わっているので別 key → 新規 Refund
      #
      # 累計返金額（refunded_amount_cents）はこのメソッドが支払い行のロックを
      # 保持したまま加算し、Webhook（WebhookHandler#handle_charge_refunded）は
      # 同じ行のロック内で Stripe の絶対値との max を取るため、二重計上しない。
      #
      # 失敗（残高不足・期限切れ・返金不可）は stripe_refunds に failed として
      # 残し、Result::Error を返す。返金日時などの状態は変更しない。
      #
      # @param amount_cents [Integer, String, nil] nil なら返金可能額を全額返金
      # @param reason [String, nil] 管理者が入力した返金理由
      # @param executed_by_id [String, nil] 実施者（Person#id）
      # @param executed_from [String] 実行経路（admin / rake）
      # @param reverse_transfer [Boolean] 出品者の送金済み分を取り戻すか
      def refund(tx, amount_cents: nil, reason: nil, executed_by_id: nil, executed_from: "admin", reverse_transfer: true)
        payment_record = find_payment_record(tx)
        return Result::Error.new("返金できる支払いがありません") if payment_record.nil?

        validation_error = nil
        result = payment_record.with_lock do
          payment = PaymentStore.from_model(payment_record)
          validation_error = refund_validation_error(payment_record, amount_cents)
          next nil if validation_error

          request_refund(
            tx,
            payment_record,
            payment,
            amount_cents: amount_cents,
            reason: reason,
            executed_by_id: executed_by_id,
            executed_from: executed_from,
            reverse_transfer: reverse_transfer
          )
        end

        return Result::Error.new(validation_error) if validation_error

        result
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

          blocked_reason = payout_blocked_reason(payment_record)
          if blocked_reason
            # 「全額返金」「取り戻しなし返金」は再開しない終端なので、差し止め
            # フラグを立てない（監視一覧に永久に残さない）。
            record_payout_blocked(payment_record, blocked_reason) unless payout_block_terminal?(payment_record)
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

      # 返金の受付可否。Stripe を呼ぶ前にここで弾く。
      # @param payment [StripePayment]
      def refund_validation_error(payment, amount_cents)
        return "返金できる支払いがありません" if payment.nil?

        if payment.stripe_charge_id.blank?
          return "返金できる支払いがありません（チャージが作成されていません）"
        end
        unless StripePayment::REFUNDABLE_STATUSES.include?(payment.status.to_s)
          return "支払い状態（#{payment.status}）のため返金できません"
        end

        # 紛争（チャージバック）が未決着のチャージは Stripe が返金を拒否する
        # （refund_disputed_payment）。紛争の決着は別フローで行う。
        dispute_status = payment.dispute_status.to_s
        if dispute_status.present? && !StripePayment::RESOLVED_DISPUTE_STATUSES.include?(dispute_status)
          return "チャージバック対応中（#{dispute_status}）のため返金できません。先に紛争を決着してください"
        end

        # 前回の返金が pending（Stripe 側で結果待ち）なら、まず結果を確認させる。
        # ※ 二重返金自体は idempotency key と charge 残額で防がれる。
        if pending_refund_exists?(payment)
          return "前回の返金が処理中です。Stripe ダッシュボードで結果を確認してください"
        end

        return "既に全額返金済みです" if payment.remaining_refundable_cents <= 0

        return nil if amount_cents.blank?

        # "1,200" や "1200円" を to_i で 1 と解釈しないよう厳密に検証する。
        return "返金金額は数字で入力してください" unless amount_cents.to_s.match?(/\A\d+\z/)
        return "返金金額が不正です" if amount_cents.to_i <= 0
        if amount_cents.to_i > payment.remaining_refundable_cents
          return "返金可能額（#{payment.remaining_refundable_cents}）を超えています"
        end

        nil
      end

      # 結果待ちの返金があるか（Stripe 残高不足時は pending で保留される）。
      # 二重返金は Stripe の idempotency key と charge 残額で防がれるため、
      # ここでは「前回が処理中」を管理者に伝えるだけに使う。
      def pending_refund_exists?(payment)
        return false unless payment.id

        StripeRefund.where(stripe_payment_id: payment.id, status: "pending").exists?
      end

      # 返金を1件作る。成否にかかわらず stripe_refunds に証跡を残す。
      def request_refund(tx, payment_record, payment, amount_cents:, reason:, executed_by_id:, executed_from:, reverse_transfer:)
        refunded_before = payment_record.refunded_cents
        amount = amount_cents.present? ? amount_cents.to_i : payment_record.remaining_refundable_cents

        refund_record = payment_record.stripe_refunds.create!(
          community_id: tx.community_id,
          transaction_id: tx.id,
          stripe_charge_id: payment[:stripe_charge_id],
          amount_cents: amount,
          currency: payment_record.currency,
          status: "pending",
          reverse_transfer: reverse_transfer,
          refund_application_fee: false,
          reason: reason.to_s.presence,
          executed_by_id: executed_by_id.to_s.presence,
          executed_from: executed_from.to_s.presence
        )

        result = wrap_in_report(tx: tx, start: :create_refund_start, success: :create_refund_success, failed: :create_refund_failed) do
          stripe_api.create_refund(
            community: tx.community_id,
            charge_id: payment[:stripe_charge_id],
            amount_cents: amount,
            reverse_transfer: reverse_transfer,
            refund_application_fee: false,
            metadata: {
              sharetribe_transaction_id: tx.id,
              lamprey_refund_reason: reason.to_s.truncate(250),
              lamprey_executed_by: executed_by_id.to_s
            }.compact,
            idempotency_key: refund_idempotency_key(tx, refunded_before, amount, reverse_transfer)
          )
        end

        # wrap_in_report は Stripe エラーを Result::Error にして返す（例外にしない）
        if result.is_a?(Result::Error)
          refund_record.update!(
            status: "failed",
            error_code: stripe_error_code(result.data),
            error_message: result.error_msg.to_s.truncate(255)
          )
          return result
        end

        record_refund_result(payment_record, refund_record, result, amount)
      end

      # Stripe の返却値を記録する。
      # Stripe の返金は残高不足等で pending になることがあり、後で失敗し得る。
      # 成功（succeeded）のときだけ累計返金額を加算し、pending は記録のみ残して
      # 次の返金を保留する（pending_refund_exists?）。
      def record_refund_result(payment_record, refund_record, stripe_refund, requested_amount)
        stripe_refund_id = stripe_refund.respond_to?(:id) ? stripe_refund.id : nil
        actual_amount = stripe_refund.respond_to?(:amount) ? stripe_refund.amount.to_i : requested_amount
        stripe_status = stripe_refund.respond_to?(:status) ? stripe_refund.status.to_s : "succeeded"
        succeeded = stripe_status == "succeeded"

        begin
          refund_record.update!(
            status: succeeded ? "succeeded" : "pending",
            stripe_refund_id: stripe_refund_id,
            amount_cents: actual_amount,
            succeeded_at: succeeded ? Time.current : nil,
            error_code: succeeded ? nil : stripe_status.presence
          )
        rescue ActiveRecord::RecordNotUnique
          # 同じ Stripe 返金が既に記録されている（idempotency key での再送）。
          # 重複行を残さず、既存の記録を返す。
          existing = StripeRefund.find_by(stripe_refund_id: stripe_refund_id)
          refund_record.destroy
          return Result::Success.new(existing)
        end

        if succeeded
          payment_record.update!(
            refunded_at: payment_record.refunded_at || Time.current,
            refunded_amount_cents: payment_record.refunded_amount_cents.to_i + actual_amount
          )
        end

        Result::Success.new(refund_record.reload)
      end

      # Stripe の idempotency key はエンドポイントごとに別のものを使う。
      # 同じ取引でも「実行前の累計返金額・金額・逆転方針」が違えば別の返金なので
      # key を分ける（同じ部分返金の再送だけが replay される）。
      def refund_idempotency_key(tx, refunded_before, amount_cents, reverse_transfer)
        "lamprey-refund-tx-#{tx.id}-#{refunded_before}-#{amount_cents}-rt#{reverse_transfer ? 1 : 0}"
      end

      def stripe_error_code(exception)
        return nil unless exception.respond_to?(:code)

        exception.code.to_s.presence
      end

      def payout_finished?(payment)
        StripePayment::PAYOUT_FINISHED_STATUSES.include?(payment[:status].to_s)
      end

      # 返金があったときに送金してよいかを決める（Issue #172）。
      #
      # 送金額は Stripe の Transfer 残額（amount - amount_reversed）で決まるため、
      # 部分返金は残額を送金すれば過不足がない。送金してはいけないのは次の 2 つ:
      #   * 全額返金（送る残額がない）
      #   * 出品者から取り戻さずに返金した（残額を送るとプラットフォームが二重負担）
      def refund_payout_block_reason(payment)
        return nil if payment.refunded_cents <= 0
        return "全額返金済みのため送金を中止しました" if payment.fully_refunded?
        if reverse_transfer_skipped?(payment)
          return "出品者から取り戻していない返金があるため送金を中止しました"
        end

        nil
      end

      # 差し止めが「再開しない終端」かどうか。
      # 終端でないもの（紛争対応中など）だけ payout_blocked_at を立てる。
      def payout_block_terminal?(payment)
        payment.fully_refunded? || reverse_transfer_skipped?(payment)
      end

      # 出品者から取り戻さずに返金した実績があるか
      # （プラットフォームが費用を負担している）。
      def reverse_transfer_skipped?(payment)
        return false unless payment.id

        StripeRefund.succeeded.where(stripe_payment_id: payment.id, reverse_transfer: false).exists?
      end

      # Transfer のうち返金で逆転済みの金額。
      # API バージョンによっては属性が無いので nil 安全に扱う。
      def reversed_amount(transfer)
        transfer.respond_to?(:amount_reversed) ? transfer.amount_reversed.to_i : 0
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
              # 返金で按分逆転された分を差し引いた残額だけを送金する（#172）。
              payable_cents = transfer.amount.to_i - reversed_amount(transfer)
              if payable_cents > 0
                result = stripe_api.perform_payout(
                  community: tx.community_id,
                  account_id: seller_account[:stripe_seller_id],
                  amount_cents: payable_cents,
                  currency: transfer.currency,
                  metadata: { shretribe_order_id: tx.id },
                  idempotency_key: payout_idempotency_key(tx)
                )
              end
            end
          end

          PaymentStore.update(transaction_id: tx.id, community_id: tx.community_id,
                              data: {
                                status: 'transfered',
                                stripe_transfer_id: result ? result.id : "ZERO",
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
