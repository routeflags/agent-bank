class StripePayoutJob < Struct.new(:transaction_id, :community_id)

  include DelayedAirbrakeNotification

  # This before hook should be included in all Jobs to make sure that the service_name is
  # correct as it's stored in the thread and the same thread handles many different communities
  # if the job doesn't have host parameter, should call the method with nil, to set the default service_name
  def before(job)
    # Set the correct service name to thread for I18n to pick it
    ApplicationHelper.store_community_service_name_to_thread_from_community_id(community_id)
  end

  def perform
    tx = Transaction.find(transaction_id)
    result = StripeService::API::API.payments.payout(tx)
    # wrap_in_report は Stripe エラーを Result::Error で返す（例外にしない）ため、
    # 失敗を管理者が追えるようここで記録する。
    record_payout_failure(tx, result.error_msg) if result.is_a?(Result::Error)
    result
  rescue StandardError => exception
    # 差し止め（PayoutBlocked）は異常ではなく、dispute 決着待ちの正常な状態。
    # 再実行は webhook が行うため失敗として記録しない。
    if tx && !exception.is_a?(StripeService::API::Payments::PayoutBlocked)
      record_payout_failure(tx, exception.message)
    end

    params_to_airbrake = StripeService::Report.new(tx: tx, exception: exception).create_payout_failed
    error(self, exception, {stripe: params_to_airbrake})
    raise
  end

  def max_attempts
    1
  end

  private

  def record_payout_failure(tx, message)
    StripePayment.where(community_id: tx.community_id, transaction_id: tx.id).update_all(
      payout_failed_at: Time.current,
      payout_error: message.to_s.truncate(255),
      updated_at: Time.current
    )
  end
end
