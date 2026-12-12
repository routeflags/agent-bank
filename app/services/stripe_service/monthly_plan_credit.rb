# frozen_string_literal: true

module StripeService
  # `invoice.paid` / `invoice.payment_succeeded` でウォレットにクレジットを付与
  # する（Issue #179）。
  #
  # 付与額 = 請求額 × 付与率（契約時のスナップショット）。請求額は
  # `amount_paid`（実際に入金された額）を正とする。プラン定額ではなく実請求額を
  # 使うことで、日割り・値引き・値上げでも「支払った額に見合うクレジット」になる。
  #
  # 冪等化: `Wallet#topup!` に `stripe_payment_id: invoice.id` を渡す（台帳
  # レベル）。同じ請求の再送・`invoice.paid` と `invoice.payment_succeeded` の
  # 二重受信でも 1 回しか加算しない。
  class MonthlyPlanCredit
    Result = Struct.new(:status, :amount_cents, :credit_cents, :transaction,
                        keyword_init: true)

    class << self
      # @param invoice [Hash, Stripe::Invoice]
      # @return [Result]
      def call(invoice)
        return ignored(:missing_invoice) if invoice.nil?

        subscription = MonthlyPlanSync.from_invoice(invoice)
        return ignored(:unknown_subscription, invoice) if subscription.nil?

        MonthlyPlanSync.apply_invoice_period!(subscription, invoice)

        currency = value(invoice, "currency").to_s
        unless currency.casecmp?("jpy")
          Rails.logger.error(
            "[MonthlyPlanCredit] non-JPY invoice #{invoice_id(invoice)} " \
            "currency=#{currency.inspect}; not credited"
          )
          return result(:currency_mismatch, 0, 0)
        end

        amount_cents = value(invoice, "amount_paid").to_i
        if amount_cents <= 0
          # 0 円の請求（クーポン等）では付与しない。期間だけは更新済み。
          mark_recovered(subscription)
          return ignored(:no_amount, invoice, amount_cents)
        end

        credit(subscription, invoice, amount_cents)
      end

      private

      def credit(subscription, invoice, amount_cents)
        credit_cents = subscription.credit_cents_for(amount_cents)
        transaction = find_wallet(subscription).topup!(
          credit_cents,
          stripe_payment_id: invoice_id(invoice),
          metadata: ledger_metadata(subscription, invoice, amount_cents)
        )

        Rails.logger.info(
          "[MonthlyPlanCredit] invoice=#{invoice_id(invoice)} " \
          "subscription=#{subscription.id} credit=#{credit_cents} " \
          "duplicate=#{transaction.nil?}"
        )

        mark_recovered(subscription)
        status = transaction ? :credited : :duplicate
        result(status, amount_cents, credit_cents, transaction)
      end

      def find_wallet(subscription)
        community_id = subscription.monthly_plan&.community_id ||
                       subscription.person.community_id
        subscription.person.find_or_create_wallet!(community: community_id)
      end

      # 支払いが通ったので past_due から active に戻す（#179 の状態遷移）。
      # 二重受信で `duplicate` になっても状態は戻す（状態と台帳は別の話）。
      def mark_recovered(subscription)
        return unless subscription.status == "past_due"

        subscription.sync_status!("active", reason: "invoice_paid")
      end

      def ledger_metadata(subscription, invoice, amount_cents)
        {
          source: MonthlyPlanSync::SOURCE,
          monthly_plan_id: subscription.monthly_plan_id,
          user_plan_subscription_id: subscription.id,
          stripe_subscription_id: subscription.stripe_subscription_id,
          invoice_id: invoice_id(invoice),
          amount_paid_cents: amount_cents,
          credit_rate_percent: subscription.credit_rate_percent
        }.compact
      end

      def result(status, amount_cents, credit_cents, transaction = nil)
        Result.new(status: status, amount_cents: amount_cents,
                   credit_cents: credit_cents, transaction: transaction)
      end

      def ignored(status, invoice = nil, amount_cents = 0)
        Rails.logger.warn(
          "[MonthlyPlanCredit] #{status} invoice=#{invoice_id(invoice)}"
        )
        result(status, amount_cents, 0)
      end

      def invoice_id(invoice)
        value(invoice, "id")
      end

      def value(object, key)
        return nil unless object.respond_to?(:[])

        raw = object[key]
        return raw unless raw.nil?

        object[key.to_sym]
      rescue StandardError
        nil
      end
    end
  end
end
