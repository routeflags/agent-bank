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
        when "charge.dispute.created"
          handle_dispute(object, resume_payout: false)
        when "charge.dispute.closed"
          handle_dispute(object, resume_payout: true)
        when "charge.refunded"
          handle_charge_refunded(object)
        end
      end

      # 出品者アカウントの本人確認進捗を保存する。
      def handle_account_updated(account)
        StripeService::Store::StripeAccount.update_connect_status(stripe_seller_id: account.id, account: account)
      end

      # チャージバックの発生・決着を支払いに記録する。
      # 送金してよいかの判定は StripeService::API::Payments が行う。
      #
      # Issue #175: 決着が won / warning_closed で、実際に送金を止めていた場合は
      # 未送金分のジョブを1度だけ積み直す。
      def handle_dispute(dispute, resume_payout:)
        payment = StripePayment.find_by(stripe_charge_id: dispute.charge)
        return if payment.nil?

        payment.with_lock do
          payment.update!(
            dispute_status: dispute.status,
            disputed_at: payment.disputed_at || Time.zone.at(dispute.created),
            dispute_amount_cents: dispute.amount,
            dispute_reason: dispute.reason
          )

          resume_payout_after_dispute(payment) if resume_payout
        end
      end

      # 送金を止めていた決着が送金可能（won / warning_closed）になったときだけ再開する。
      # - lost などでは再開しない
      # - 全額返金済み・送金済み・キャンセル済みは対象外
      # - 部分返金は残額を送金できるので再開する（#172。送金額は
      #   execute_payout が Transfer 残額から計算する）
      # - payout_blocked_at を同じトランザクションで消すことで、イベント再送や
      #   別イベントで二重にジョブを積まない（ジョブ側も冪等）
      def resume_payout_after_dispute(payment)
        return unless StripePayment::RESOLVED_DISPUTE_STATUSES.include?(payment.dispute_status.to_s)
        return if payment.payout_blocked_at.blank?
        return if payment.fully_refunded?
        return if StripePayment::PAYOUT_FINISHED_STATUSES.include?(payment.status.to_s)

        Delayed::Job.enqueue(
          StripePayoutJob.new(payment.transaction_id, payment.community_id),
          payout_resume_options(payment)
        )
        payment.update!(payout_blocked_at: nil, payout_blocked_reason: nil)
      end

      # 初回送金と同じスケジュールで再開する（早期送金・残高不足を避ける）。
      def payout_resume_options(payment)
        options = { priority: 9 }
        run_at = StripeService::API::API.payments.payout_run_at(payment)
        options[:run_at] = run_at if run_at.present?
        options
      end

      # 返金された支払いを記録する（Issue #172）。
      #
      # アプリ起票の返金（管理画面・rake）だけでなく、Stripe ダッシュボードでの
      # 返金もここで拾う。累計返金額は Stripe の amount_refunded を正とする。
      # 送金可否の判定は StripeService::API::Payments が行う。
      def handle_charge_refunded(charge)
        payment = StripePayment.find_by(stripe_charge_id: charge.id)
        return if payment.nil?
        return if charge.amount_refunded.to_i <= 0

        payment.with_lock do
          payment.update!(
            refunded_at: payment.refunded_at || Time.current,
            refunded_amount_cents: [payment.refunded_amount_cents.to_i, charge.amount_refunded.to_i].max
          )
        end
      end
    end
  end
end
