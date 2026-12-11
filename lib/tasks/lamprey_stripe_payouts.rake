# frozen_string_literal: true

# チャージバック・返金・Stripe エラーで止まった送金の確認と再実行（Issue #175）。
#
# 自動再開は dispute が won / warning_closed で決着したときだけ行う。
# それ以外（lost、Stripe エラー等）はこのタスクで状況を見て再実行する。
#
# 使い方:
#   bin/rails lamprey:stripe:payout:status
#   bin/rails 'lamprey:stripe:payout:retry[42,1]'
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

        if payment.status.to_s == "transfered"
          puts "送金済みのため何もしません（transaction_id=#{transaction_id}）"
          next
        end

        Delayed::Job.enqueue(
          StripePayoutJob.new(payment.transaction_id, payment.community_id),
          priority: 9
        )
        puts "StripePayoutJob を再投入しました（transaction_id=#{transaction_id} community_id=#{community_id}）"
        puts "チャージバック・返金が続いている場合は payout 側で再び差し止められます"
      end
    end
  end
end
