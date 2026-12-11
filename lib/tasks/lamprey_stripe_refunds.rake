# 返金の確認と CLI 実行（Issue #172）。
#
# 通常は管理画面（取引詳細 > 返金する）から実行する。このタスクは管理画面が
# 使えないとき（残高不足で失敗した返金の再実行など）の運用経路。
#
# 使い方:
#   bin/rails lamprey:stripe:refund:status
#   bin/rails 'lamprey:stripe:refund:show[42,1]'
#   bin/rails 'lamprey:stripe:refund:run[42,1,500,購入者の申告]'          # 既定 dry-run
#   CONFIRM=1 bin/rails 'lamprey:stripe:refund:run[42,1,500,購入者の申告]'
#   REVERSE_TRANSFER=0 CONFIRM=1 bin/rails 'lamprey:stripe:refund:run[42,1,,]'
# rake タスク用のヘルパー
module LampreyStripeRefundTasks
  module_function

  def find_transaction!(transaction_id, community_id)
    if transaction_id.to_s.strip.empty? || community_id.to_s.strip.empty?
      abort "[lamprey:stripe:refund] transaction_id と community_id を指定してください"
    end

    tx = Transaction.find_by(id: transaction_id.to_s.strip, community_id: community_id.to_s.strip)
    abort "[lamprey:stripe:refund] 取引が見つかりません（transaction_id=#{transaction_id} community_id=#{community_id}）" if tx.nil?
    tx
  end

  def payment_for(tx)
    StripePayment.find_by(transaction_id: tx.id, community_id: tx.community_id)
  end

  def state_machine(tx)
    TransactionProcessStateMachine.new(tx, transition_class: TransactionTransition)
  end

  def refunded?(tx)
    state_machine(tx).can_transition_to?(:refunded)
  end

  # 状態遷移を 1 トランザクションに包む（current_state の先書きで復旧不能に
  # なるのを防ぐ）。失敗したら false を返す。
  def transition_refunded!(tx, metadata)
    ActiveRecord::Base.transaction { state_machine(tx).transition_to!(:refunded, metadata) }
    true
  rescue StandardError => e
    warn "[lamprey:stripe:refund] 取引状態の更新に失敗しました: #{e.message}"
    false
  end
end

namespace :lamprey do
  namespace :stripe do
    namespace :refund do
      desc "失敗・中断した返金を一覧する（読み取りのみ）"
      task status: :environment do
        refunds = StripeRefund.unsuccessful.order(:id)

        if refunds.empty?
          puts "失敗・中断した返金はありません"
          next
        end

        refunds.each do |refund|
          puts [
            "transaction_id=#{refund.transaction_id}",
            "community_id=#{refund.community_id}",
            "amount_cents=#{refund.amount_cents}",
            "currency=#{refund.currency}",
            "status=#{refund.status}",
            "reverse_transfer=#{refund.reverse_transfer}",
            "reason=#{refund.reason.inspect}",
            "executed_by_id=#{refund.executed_by_id.inspect}",
            "executed_from=#{refund.executed_from.inspect}",
            "error_code=#{refund.error_code.inspect}",
            "error_message=#{refund.error_message.inspect}"
          ].join(" ")
        end
      end

      desc "指定取引の返金状況を表示する（読み取りのみ。TRANSACTION_ID COMMUNITY_ID）"
      task :show, %i[transaction_id community_id] => :environment do |_task, args|
        tx = LampreyStripeRefundTasks.find_transaction!(args[:transaction_id], args[:community_id])
        payment = LampreyStripeRefundTasks.payment_for(tx)

        puts [
          "transaction_id=#{tx.id}",
          "current_state=#{tx.current_state}",
          "payment_gateway=#{tx.payment_gateway}"
        ].join(" ")

        if payment.nil?
          puts "Stripe の支払い記録がありません"
          next
        end

        puts [
          "status=#{payment.status}",
          "sum_cents=#{payment.sum_cents}",
          "commission_cents=#{payment.commission_cents}",
          "buyer_commission_cents=#{payment.buyer_commission_cents}",
          "refunded_amount_cents=#{payment.refunded_amount_cents}",
          "refunded_at=#{payment.refunded_at}",
          "remaining_refundable_cents=#{payment.remaining_refundable_cents}",
          "refundable=#{payment.refundable?}"
        ].join(" ")

        payment.stripe_refunds.order(:id).each do |refund|
          puts "  refund id=#{refund.id} status=#{refund.status} amount=#{refund.amount_cents} " \
               "stripe_refund_id=#{refund.stripe_refund_id.inspect} error=#{refund.error_message.inspect}"
        end
      end

      desc "取引を Stripe で返金する（既定 dry-run。TRANSACTION_ID COMMUNITY_ID AMOUNT REASON）"
      task :run, %i[transaction_id community_id amount reason] => :environment do |_task, args|
        confirmed = ENV["CONFIRM"] == "1"
        reverse_transfer = ENV["REVERSE_TRANSFER"].to_s != "0"
        tx = LampreyStripeRefundTasks.find_transaction!(args[:transaction_id], args[:community_id])
        payment = LampreyStripeRefundTasks.payment_for(tx)

        if payment.nil?
          abort "[lamprey:stripe:refund:run] Stripe の支払い記録がありません（transaction_id=#{tx.id}）"
        end

        amount_cents = args[:amount].to_s.strip.presence
        reason = args[:reason].to_s.strip

        puts [
          "対象: transaction_id=#{tx.id}",
          "current_state=#{tx.current_state}",
          "payment_status=#{payment.status}",
          "返金可能額=#{payment.remaining_refundable_cents}",
          "返金額=#{amount_cents || payment.remaining_refundable_cents}",
          "reverse_transfer=#{reverse_transfer}",
          "理由=#{reason.inspect}"
        ].join(" ")

        unless LampreyStripeRefundTasks.refunded?(tx)
          abort "[lamprey:stripe:refund:run] 取引状態（#{tx.current_state}）からは返金済みに遷移できません"
        end

        unless confirmed
          abort "実行するには CONFIRM=1 を付けて再実行してください（実際の返金を伴います）"
        end

        result = StripeService::API::API.payments.refund(
          tx,
          amount_cents: amount_cents,
          reason: reason.presence,
          executed_from: "rake",
          reverse_transfer: reverse_transfer
        )

        unless result.success
          abort "[lamprey:stripe:refund:run] 返金に失敗しました: #{result.error_msg}"
        end

        refund = result.data
        puts "Stripe 返金を作成しました: stripe_refund_id=#{refund.stripe_refund_id} amount_cents=#{refund.amount_cents}"

        unless LampreyStripeRefundTasks.transition_refunded!(
          tx,
          { executed_by_admin: true, executed_from: "rake", reason: reason.presence }
        )
          abort "[lamprey:stripe:refund:run] Stripe の返金は成功しましたが、取引状態の更新に失敗しました。状態を確認してください"
        end
        puts "取引状態を refunded に更新しました（transaction_id=#{tx.id}）"
        puts "部分返金の場合は、未送金分の送金可否を lamprey:stripe:payout:retry で確認してください"
      end
    end
  end
end
