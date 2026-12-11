class AddPayoutRecoveryToStripePayments < ActiveRecord::Migration[8.1]
  def change
    change_table :stripe_payments, bulk: true do |t|
      # 送金がチャージバック・返金で差し止められた時刻。
      # 「再開待ち」のフラグを兼ね、dispute 決着時にこの列がある場合だけ送金を再開する。
      t.datetime :payout_blocked_at
      t.string :payout_blocked_reason
      # 送金処理が Stripe エラー等で失敗した時刻とメッセージ（管理者の再実行用）。
      t.datetime :payout_failed_at
      t.string :payout_error
    end
  end
end
