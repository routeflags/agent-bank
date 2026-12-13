# frozen_string_literal: true

# チャージバック・返金・Stripe エラーで止まった送金の確認と再実行（Issue #175）。
#
# 自動再開は dispute が won / warning_closed で決着したときだけ行う。
# それ以外（lost、Stripe エラー等）はこのタスクで状況を見て再実行する。
#
# 使い方:
#   bin/rails lamprey:stripe:payout:status
#   bin/rails lamprey:stripe:payout:backfill              # 既定は dry-run
#   CONFIRM=1 bin/rails lamprey:stripe:payout:backfill    # 実行
#   bin/rails 'lamprey:stripe:payout:retry[42,1]'        # 既定は確認のみ
#   CONFIRM=1 bin/rails 'lamprey:stripe:payout:retry[42,1]'
namespace :lamprey do
  namespace :stripe do
    namespace :payout do
      desc "送金が差し止め・失敗したままの支払いを一覧する（読み取りのみ）"
      task status: :environment do
        payments = StripePayment.payout_attention.order(:id)

        if payments.empty?
          puts "差し止め・失敗中の送金はありません"
          next
        end

        payments.each do |payment|
          puts [
            "transaction_id=#{payment.transaction_id}",
            "community_id=#{payment.community_id}",
            "status=#{payment.status}",
            "dispute_status=#{payment.dispute_status.inspect}",
            "payout_blocked_at=#{payment.payout_blocked_at}",
            "payout_blocked_reason=#{payment.payout_blocked_reason.inspect}",
            "payout_failed_at=#{payment.payout_failed_at}",
            "payout_error=#{payment.payout_error.inspect}"
          ].join(" ")
        end
      end

      desc "#175 デプロイ前に差し止められた送金を失敗ジョブから復元する（既定 dry-run）"
      task backfill: :environment do
        confirmed = ENV["CONFIRM"] == "1"
        dry_run = ENV["DRY_RUN"] == "1" || !confirmed
        summary = StripeService::PayoutBackfill.run!(dry_run: dry_run)

        if summary.targets.empty?
          puts "バックフィル対象はありません"
          next
        end

        puts(dry_run ? "[DRY RUN] 対象一覧" : "対象一覧")
        summary.targets.each { |target| puts "  #{target}" }
        puts "走査した失敗 StripePayoutJob: #{summary.scanned}"
        puts "差し止めを復元: #{summary.blocked}"
        puts "決着済みのため再開ジョブを投入: #{summary.resumed}"
        puts "差し止め以外の失敗として記録: #{summary.failed}"

        if dry_run
          puts "上記は予定です（書き込み・enqueue は行っていません）"
          puts "実行するには CONFIRM=1 を付けて再実行してください（DRY_RUN=1 でいつでも確認可）"
        elsif summary.resumed.positive?
          puts "再開ジョブの結果は lamprey:stripe:payout:status で確認してください"
        end
      end

      desc "指定取引の送金を再実行する（送金可否は payout 側で再判定。TRANSACTION_ID COMMUNITY_ID）"
      task :retry, %i[transaction_id community_id] => :environment do |_task, args|
        transaction_id = args[:transaction_id].to_s.strip
        community_id = args[:community_id].to_s.strip

        if transaction_id.empty? || community_id.empty?
          abort "[lamprey:stripe:payout:retry] transaction_id と community_id を指定してください"
        end

        payment = StripePayment.find_by(transaction_id: transaction_id, community_id: community_id)
        if payment.nil?
          abort "[lamprey:stripe:payout:retry] 支払いが見つかりません（transaction_id=#{transaction_id} community_id=#{community_id}）"
        end

        if StripePayment::PAYOUT_FINISHED_STATUSES.include?(payment.status.to_s)
          puts "送金済み・キャンセル済みのため何もしません（transaction_id=#{transaction_id}）"
          next
        end

        puts [
          "対象: transaction_id=#{payment.transaction_id}",
          "community_id=#{payment.community_id}",
          "status=#{payment.status}",
          "dispute_status=#{payment.dispute_status.inspect}",
          "refunded_at=#{payment.refunded_at}",
          "payout_blocked_at=#{payment.payout_blocked_at}"
        ].join(" ")

        run_at = StripeService::API::API.payments.payout_run_at(payment)
        puts "送金予定: #{run_at || '即時'}"

        if ENV["CONFIRM"] != "1"
          abort "実行するには CONFIRM=1 を付けて再実行してください（実際の送金を伴います）"
        end

        options = { priority: 9 }
        options[:run_at] = run_at if run_at.present?
        Delayed::Job.enqueue(
          StripePayoutJob.new(payment.transaction_id, payment.community_id),
          options
        )
        puts "StripePayoutJob を再投入しました（transaction_id=#{transaction_id} community_id=#{community_id}）"
        puts "チャージバック・返金が続いている場合は payout 側で再び差し止められます"
      end
      desc "送金の差し止めと再開を本番データで一度だけ確認するドリル（STEP=status|block|resume、既定 dry-run）"
      task :drill, %i[transaction_id community_id] => :environment do |_task, args|
        transaction_id = args[:transaction_id].to_s.strip
        community_id = args[:community_id].to_s.strip
        step = ENV["STEP"].to_s.strip

        if transaction_id.empty? || community_id.empty? || step.empty?
          abort "[lamprey:stripe:payout:drill] transaction_id community_id STEP を指定してください" \
                "（STEP=status / block / resume）"
        end

        unless StripeService::PayoutDrill::STEPS.include?(step)
          abort "[lamprey:stripe:payout:drill] STEP=#{step} は未対応です（STEP=status / block / resume）"
        end

        payment = StripePayment.find_by(transaction_id: transaction_id, community_id: community_id)
        if payment.nil?
          abort "[lamprey:stripe:payout:drill] 支払いが見つかりません" \
                "（transaction_id=#{transaction_id} community_id=#{community_id}）"
        end

        writable_step = step != "status"
        dry_run = !writable_step || ENV["CONFIRM"] != "1"

        puts "対象: transaction_id=#{payment.transaction_id} community_id=#{payment.community_id}"
        puts "status=#{payment.status} dispute_status=#{payment.dispute_status.inspect} " \
             "payout_blocked_at=#{payment.payout_blocked_at} payout_failed_at=#{payment.payout_failed_at}"
        puts "stripe_charge_id=#{payment.stripe_charge_id} stripe_transfer_id=#{payment.stripe_transfer_id}"
        puts "送金予定: #{StripeService::API::API.payments.payout_run_at(payment) || '即時'}"

        begin
          summary = StripeService::PayoutDrill.run!(
            payment,
            step: step,
            dry_run: dry_run,
            run_now: ENV["RUN_NOW"] == "1"
          )
        rescue StripeService::PayoutDrill::UnsafeState => e
          abort "[lamprey:stripe:payout:drill] 中止: #{e.message}"
        end

        if summary.dry_run
          puts "[DRY RUN] 合成するイベント: #{summary.step}（event_id=#{summary.event_id || '—'}）"
          if writable_step
            puts "実行するには CONFIRM=1 を付けて再実行してください"
            puts "STEP=resume で実際に送金するには RUN_NOW=1 も付けてください"
          end
          next
        end

        payment.reload
        puts "合成したイベント: #{summary.event_id}"

        case step
        when "block"
          puts "差し止め: payout_blocked_at=#{payment.payout_blocked_at} " \
               "reason=#{payment.payout_blocked_reason.inspect}"
          puts "支払い状態: status=#{payment.status} stripe_transfer_id=#{payment.stripe_transfer_id.inspect}"
          puts "次は STEP=resume CONFIRM=1 で再開を確認してください"
        when "resume"
          puts "再開ジョブの予定: #{summary.run_at || '即時'}"
          if summary.payout_run
            puts "送金: status=#{payment.status} stripe_transfer_id=#{payment.stripe_transfer_id.inspect} " \
                 "transfered_at=#{payment.transfered_at}"
            if payment.payout_failed_at.present?
              puts "送金失敗: payout_error=#{payment.payout_error.inspect}"
              puts "原因を直したあと lamprey:stripe:payout:retry で再実行してください"
            end
          else
            puts "RUN_NOW=1 を付けると、この場で送金まで実行します（実際の資金移動）"
          end
        end

        puts "差し止め・失敗中の一覧は lamprey:stripe:payout:status で確認できます"
      end
    end
  end
end
