class CreateStripeWebhookEvents < ActiveRecord::Migration[8.1]
  def change
    create_table :stripe_webhook_events do |t|
      # Stripe のイベントID（evt_...）。同じイベントの再送を弾くため一意にする。
      t.string :event_id, null: false
      t.string :event_type, null: false
      # pending / processed / ignored / failed
      t.string :status, null: false, default: "pending"
      t.integer :attempts, null: false, default: 0
      t.string :error_message
      t.datetime :processed_at
      t.timestamps

      t.index :event_id, unique: true
      t.index %i[event_type created_at]
    end
  end
end
