# Stripe から届く Webhook イベントを処理する。
#
# - 受信したイベントは stripe_webhook_events に記録する
# - 同じ event_id の再送は処理しない（冪等）
# - 処理に失敗したら failed を記録して例外を投げ、呼び出し側が 500 を返して
#   Stripe に再送させる
module StripeService
  class WebhookHandler
    SUPPORTED_EVENTS = %w[
      account.updated
      charge.dispute.created
      charge.dispute.closed
      charge.refunded
    ].freeze

    class << self
      # @return [Symbol] :processed / :ignored / :duplicate
      def handle(event)
        record = claim(event)
        return :duplicate if record.nil?

        unless SUPPORTED_EVENTS.include?(event.type)
          record.update!(status: "ignored", processed_at: Time.current)
          return :ignored
        end

        dispatch(event)
        record.update!(status: "processed", processed_at: Time.current, error_message: nil)
        :processed
      rescue StandardError => e
        record&.update_columns(status: "failed", error_message: e.message.truncate(255), updated_at: Time.current)
        raise
      end

      private

      # 受信記録を作る。既に処理済みなら nil を返す。
      def claim(event)
        record = StripeWebhookEvent.find_or_create_by!(event_id: event.id) do |r|
          r.event_type = event.type
        end
        return nil if record.status == "processed"

        record.update!(attempts: record.attempts + 1, status: "pending")
        record
      rescue ActiveRecord::RecordNotUnique
        # 同時受信（同じイベントが並行して届いた）は重複として扱う
        nil
      end

      def dispatch(event)
        object = event.data.object

        case event.type
        when "account.updated"
          handle_account_updated(object)
        when "charge.dispute.created", "charge.dispute.closed"
          handle_dispute(object)
        when "charge.refunded"
          handle_charge_refunded(object)
        end
      end

      # 出品者アカウントの本人確認進捗を保存する。
      def handle_account_updated(account)
        record = StripeAccount.find_by(stripe_seller_id: account.id)
        return if record.nil?

        requirements = account.requirements
        record.update!(
          charges_enabled: account.charges_enabled,
          payouts_enabled: account.payouts_enabled,
          details_submitted: account.details_submitted,
          requirements_currently_due: requirements&.currently_due.to_a.to_json,
          requirements_disabled_reason: requirements&.disabled_reason,
          connect_updated_at: Time.current
        )
      end

      # チャージバックの発生・決着を支払いに記録する。
      # 送金してよいかの判定は StripeService::API::Payments が行う。
      #
      # Issue #175: StripePayoutJob は max_attempts=1 のため、dispute が
      # under_review の間に一度失敗すると、won になっても送金が再開されない。
      # won / warning_closed で確定したときだけ、未送金の取引を1回だけ再投入する。
      # 二重送金防止は Payments#payout 側（transfered 済みは早期return）でも行う。
      def handle_dispute(dispute)
        payment = StripePayment.find_by(stripe_charge_id: dispute.charge)
        return if payment.nil?

        payment.with_lock do
          payment.update!(
            dispute_status: dispute.status,
            disputed_at: payment.disputed_at || Time.zone.at(dispute.created),
            dispute_amount_cents: dispute.amount,
            dispute_reason: dispute.reason
          )

          resume_payout_if_resolved(payment, dispute.status)
        end
      end

      # dispute が送金可能な状態で確定した取引だけ、送金を再開する。
      # - won / warning_closed 以外（lost 等）では再開しない
      # - 返金済み・送金済み・キャンセル済みでは再開しない
      # - Webhook の再送や並行処理でも二重に送金しない（with_lock + status チェック）
      def resume_payout_if_resolved(payment, dispute_status)
        return unless StripePayment::RESOLVED_DISPUTE_STATUSES.include?(dispute_status.to_s)
        return if payment.refunded_at.present?
        return if payment.status == "transfered"
        return if payment.status == "canceled"
        return if payment.transaction_id.blank? || payment.community_id.blank?

        StripePayoutJob.new(payment.transaction_id, payment.community_id).delay.perform
      end

      # 返金された支払いを記録する。
      # 一部返金でも送金するとプラットフォームが差額を負担するため、金額を問わず
      # 記録して送金を止める。分配の再計算は返金処理（#172）で行う。
      def handle_charge_refunded(charge)
        payment = StripePayment.find_by(stripe_charge_id: charge.id)
        return if payment.nil?
        return if charge.amount_refunded.to_i <= 0

        payment.update!(refunded_at: payment.refunded_at || Time.current)
      end
    end
  end
end
