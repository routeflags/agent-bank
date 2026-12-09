class AddConnectStatusToStripeAccounts < ActiveRecord::Migration[8.1]
  def change
    change_table :stripe_accounts, bulk: true do |t|
      # account.updated で受け取る出品者アカウントの状態。
      # Express では本人確認の進捗をここで追う。
      t.boolean :charges_enabled
      t.boolean :payouts_enabled
      t.boolean :details_submitted
      t.text :requirements_currently_due
      t.string :requirements_disabled_reason
      t.datetime :connect_updated_at
    end
  end
end
