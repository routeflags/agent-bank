class AddDisputeTrackingToStripePayments < ActiveRecord::Migration[8.1]
  def change
    change_table :stripe_payments, bulk: true do |t|
      # Stripe の charge.dispute.status（needs_response / under_review / won / lost など）
      t.string :dispute_status
      t.datetime :disputed_at
      t.integer :dispute_amount_cents
      t.string :dispute_reason
      # charge.refunded を受けた日時。返金済みの取引は送金しない。
      t.datetime :refunded_at
    end
  end
end
