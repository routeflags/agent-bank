class AddRefundedAmountToStripePayments < ActiveRecord::Migration[8.1]
  def change
    change_table :stripe_payments, bulk: true do |t|
      # 累計返金額（部分返金を合算）。送金の可否と残額の判定に使う。
      # 既存行は 0 のままだが、refunded_at があれば全額返金とみなす
      # （StripePayment#refunded_cents を参照）。
      t.integer :refunded_amount_cents, default: 0
    end
  end
end
