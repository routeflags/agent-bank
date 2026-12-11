# frozen_string_literal: true

# Issue #175 デプロイ前に dispute で差し止められた送金を拾い直す。
#
# #171 の時点では差し止めを DB に記録しなかったため、痕跡は失敗した
# StripePayoutJob だけになる。このクラスは失敗ジョブを走査し、
# - dispute を持つ支払い: payout_blocked_at を復元し、決着済みなら再開ジョブを積む
# - dispute を持たない支払い: 差し止め以外の失敗として payout_failed_at に記録する
# デプロイ後に一度だけ実行する想定（rake lamprey:stripe:payout:backfill）。
module StripeService
  class PayoutBackfill
    Summary = Struct.new(:scanned, :blocked, :resumed, :failed, :targets, keyword_init: true)

    BLOCKED_REASON = "差し止め（#175 デプロイ前のバックフィル）"
    FAILED_REASON = "送金失敗（#175 デプロイ前のバックフィル）"

    def self.run!(dry_run: false)
      new(dry_run: dry_run).run!
    end

    def initialize(dry_run: false)
      @dry_run = dry_run
      @dry_run_keys = Set.new
    end

    def run!
      summary = Summary.new(scanned: 0, blocked: 0, resumed: 0, failed: 0, targets: [])
      @pending_payout_keys = pending_payout_keys

      failed_payout_jobs.find_each do |job|
        payload = deserialize(job)
        next if payload.nil?

        summary.scanned += 1
        payment = find_payment(payload)
        next if payment.nil? || payout_already_handled?(payment)

        if @dry_run
          key = [payment.transaction_id, payment.community_id]
          next if @dry_run_keys.include?(key)

          @dry_run_keys << key
        end

        summary.targets << target_description(payment)
        if payment.dispute_status.present?
          summary.blocked += 1
          resume = resume_eligible?(payment)
          summary.resumed += 1 if resume
          next if @dry_run

          mark_blocked(payment, job)
          enqueue_resume(payment) if resume
        else
          summary.failed += 1
          mark_failed(payment, job) unless @dry_run
        end
      end

      summary
    end

    private

    # StripePayoutJob の候補だけに絞ってから YAML を復元する。
    def failed_payout_jobs
      Delayed::Job.where.not(failed_at: nil)
        .where("handler LIKE ?", "%StripePayoutJob%")
    end

    # 古いジョブやクラス変更で復元できないものは対象外。
    def deserialize(job)
      payload = job.payload_object
      payload.is_a?(StripePayoutJob) ? payload : nil
    rescue StandardError
      nil
    end

    def find_payment(payload)
      StripePayment.find_by(
        transaction_id: payload.transaction_id,
        community_id: payload.community_id
      )
    end

    # 再実行しても二重に記録・enqueue しない。
    def payout_already_handled?(payment)
      StripePayment::PAYOUT_FINISHED_STATUSES.include?(payment.status.to_s) ||
        # 部分返金（#172）は残額を送金できるのでスキップしない。
        payment.fully_refunded? ||
        payment.payout_blocked_at.present? ||
        payment.payout_failed_at.present? ||
        pending_payout_job?(payment)
    end

    # 再開ジョブがまだ実行されていなければ、バックフィルを再実行しても積まない。
    def pending_payout_job?(payment)
      @pending_payout_keys.include?([payment.transaction_id, payment.community_id])
    end

    # 待機中の送金ジョブを一度だけ列挙する（失敗ジョブごとに全件走査しない）。
    def pending_payout_keys
      Delayed::Job.where(failed_at: nil)
        .where("handler LIKE ?", "%StripePayoutJob%")
        .each_with_object(Set.new) do |job, keys|
          payload = job.payload_object
          keys << [payload.transaction_id, payload.community_id] if payload.is_a?(StripePayoutJob)
        rescue StandardError
          next
        end
    end

    def target_description(payment)
      "transaction_id=#{payment.transaction_id} community_id=#{payment.community_id} " \
        "status=#{payment.status} dispute_status=#{payment.dispute_status.inspect}"
    end

    def mark_blocked(payment, job)
      payment.update_columns(
        payout_blocked_at: job.failed_at || Time.current,
        payout_blocked_reason: BLOCKED_REASON,
        updated_at: Time.current
      )
    end

    def mark_failed(payment, job)
      payment.update_columns(
        payout_failed_at: job.failed_at || Time.current,
        payout_error: FAILED_REASON,
        updated_at: Time.current
      )
    end

    def resume_eligible?(payment)
      StripePayment::RESOLVED_DISPUTE_STATUSES.include?(payment.dispute_status.to_s)
    end

    # 初回送金と同じスケジュールで再開する。
    def enqueue_resume(payment)
      options = { priority: 9 }
      run_at = StripeService::API::API.payments.payout_run_at(payment)
      options[:run_at] = run_at if run_at.present?

      Delayed::Job.enqueue(
        StripePayoutJob.new(payment.transaction_id, payment.community_id),
        options
      )
      # 同じ支払いに失敗ジョブが複数あっても、1回の実行で二重に積まない。
      @pending_payout_keys << [payment.transaction_id, payment.community_id]
      payment.update_columns(
        payout_blocked_at: nil,
        payout_blocked_reason: nil,
        updated_at: Time.current
      )
    end
  end
end
