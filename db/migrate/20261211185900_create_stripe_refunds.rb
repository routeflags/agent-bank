class CreateStripeRefunds < ActiveRecord::Migration[8.1]
  def change
    # 1 回の返金要求 = 1 行。部分返金を複数回実行しても履歴が残る。
    # Stripe 呼び出し前は pending で作り、成功後に succeeded へ更新する。
    # キャンセル等で戻せない操作の証跡（実施者・金額・理由）を保持する。
    create_table :stripe_refunds do |t|
      t.integer :stripe_payment_id, null: false
      t.integer :community_id
      t.integer :transaction_id
      t.string :stripe_charge_id
      # Stripe 側の返金 ID（re_xxx）。アプリ起票でない返金は NULL のまま。
      t.string :stripe_refund_id
      t.integer :amount_cents
      t.string :currency, limit: 8
      # pending / succeeded / failed
      t.string :status, null: false, default: "pending"
      # destination charges で出品者の送金済み分を回収したか
      t.boolean :reverse_transfer, null: false, default: true
      # ApplicationFee を返したか（本実装は ApplicationFee を作らないため常に false）
      t.boolean :refund_application_fee, null: false, default: false
      # 管理者が入力した返金理由
      t.string :reason
      # 実施者（Person#id）と実行経路（admin / rake）
      t.string :executed_by_id
      t.string :executed_from
      t.string :error_code
      t.string :error_message
      t.datetime :succeeded_at

      t.timestamps

      t.index :stripe_payment_id
      # 同じ Stripe 返金を二重に記録しない
      t.index :stripe_refund_id, unique: true
      t.index :status
    end
  end
end
