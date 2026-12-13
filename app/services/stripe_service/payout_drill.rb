# frozen_string_literal: true

# 送金の差し止め・再開を本番データで 1 回だけ確認するドリル（Issue #177）。
#
# 本番（live モード）の Stripe には dispute を人工的に作る手段がない
# （テスト用の dispute は test mode 専用で、ダッシュボードにも API にも
# 起票する機能がない）。そのため、専用の少額取引に対して
# charge.dispute.created / charge.dispute.closed と同じ形のイベントを
# WebhookHandler に直接渡し、本番と同じ処理経路を通す。
#
# 署名検証（HTTP）は経由しないが、以降の処理は Stripe からの受信時と同じ。
# 実際の送金は通常の StripePayoutJob が行う。
#
# 使い方（rake lamprey:stripe:payout:drill）:
#   STEP=status  ... 読み取りのみ
#   STEP=block   ... 差し止めを確認する（送金は起きない）
#   STEP=resume  ... 勝訴で再開ジョブを積む（RUN_NOW=1 で送金まで実行）
# 書き込みを伴う STEP は CONFIRM=1 が必要。
module StripeService
  class PayoutDrill
    STEPS = %w[status block resume].freeze

    # 差し止め条件が成立していない・前提が崩れているときに投げる。
    # 送金（実際の資金移動）を伴う処理はこの例外で中断する。
    class UnsafeState < StandardError; end

    DISPUTE_REASON = "fraudulent"

    Summary = Struct.new(:step, :dry_run, :event_id, :run_at, :payout_run, keyword_init: true)

    def self.run!(payment, step:, dry_run: false, run_now: false, now: Time.current)
      new(payment, step: step, dry_run: dry_run, run_now: run_now, now: now).run!
    end

    def initialize(payment, step:, dry_run: false, run_now: false, now: Time.current)
      @payment = payment
      @step = step.to_s
      # status は読み取り専用（呼び出し側の指定にかかわらず書き込まない）。
      @dry_run = dry_run || @step == "status"
      @run_now = run_now
      @now = now
    end

    def run!
      raise ArgumentError, "STEP は #{STEPS.join(' / ')} のいずれかです" unless STEPS.include?(@step)

      summary = Summary.new(step: @step, dry_run: @dry_run, payout_run: false)
      case @step
      when "block" then block_step(summary)
      when "resume" then resume_step(summary)
      end
      summary
    end

    private

    # 差し止めを確認する。
    # dispute.created を流したあと、必ず「送金してはいけない」判定が
    # 成立していることを確かめてからジョブを実行する（誤操作で送金しない）。
    def block_step(summary)
      ensure_not_finished!
      event = dispute_event("charge.dispute.created", "needs_response")
      summary.event_id = event[:id]
      return summary if @dry_run

      StripeService::WebhookHandler.handle(construct(event))
      @payment.reload

      payments_api = StripeService::API::API.payments
      reason = payments_api.payout_blocked_reason(@payment)
      if reason.nil?
        raise UnsafeState,
              "差し止め条件が成立しませんでした（dispute_status=#{@payment.dispute_status.inspect}）。" \
              "送金ジョブは実行していません"
      end

      # 送金予定日を迎えたときにワーカーが実行するのと同じ処理。
      # 差し止められるので、ここで資金は動かない。
      StripePayoutJob.new(@payment.transaction_id, @payment.community_id).perform
      @payment.reload
      summary
    end

    # 勝訴（won）で再開する。
    # 積まれた StripePayoutJob は初回送金と同じ予定時刻に走る。RUN_NOW=1 の
    # ときだけ、その場で同じ処理を実行して実際に送金する。
    def resume_step(summary)
      ensure_not_finished!
      if @payment.payout_blocked_at.blank?
        raise UnsafeState,
              "payout_blocked_at がありません。先に STEP=block で差し止めを確認してください"
      end

      event = dispute_event("charge.dispute.closed", "won")
      summary.event_id = event[:id]
      return summary if @dry_run

      before = pending_payout_job_ids
      StripeService::WebhookHandler.handle(construct(event))
      @payment.reload

      new_jobs = Delayed::Job.where(id: pending_payout_job_ids - before).order(:id)
      summary.run_at = new_jobs.last&.run_at

      return summary unless @run_now

      StripePayoutJob.new(@payment.transaction_id, @payment.community_id).perform
      @payment.reload
      summary.payout_run = true
      summary
    end

    def ensure_not_finished!
      return unless StripePayment::PAYOUT_FINISHED_STATUSES.include?(@payment.status.to_s)

      raise UnsafeState,
            "送金済み・キャンセル済みの支払いです（status=#{@payment.status}）。ドリルは実行できません"
    end

    def pending_payout_job_ids
      Delayed::Job.where(failed_at: nil).where("handler LIKE ?", "%StripePayoutJob%")
        .filter_map do |job|
          payload = job.payload_object
          job.id if payload.is_a?(StripePayoutJob) &&
                    payload.transaction_id == @payment.transaction_id &&
                    payload.community_id == @payment.community_id
        rescue StandardError
          nil
        end
    end

    # Stripe が送るイベントと同じ形のハッシュ。
    def dispute_event(type, status)
      {
        id: "evt_drill_177_#{@step}_#{@now.utc.strftime('%Y%m%d%H%M%S')}",
        object: "event",
        api_version: "2019-12-03",
        created: @now.to_i,
        type: type,
        data: {
          object: {
            id: "dp_drill_177",
            object: "dispute",
            charge: @payment.stripe_charge_id,
            amount: @payment.sum_cents,
            reason: DISPUTE_REASON,
            status: status,
            created: @now.to_i
          }
        }
      }
    end

    # Stripe::Webhook.construct_event と同じ組み立て（署名検証の分だけ省く）。
    def construct(event)
      Stripe::Event.construct_from(event)
    end
  end
end
