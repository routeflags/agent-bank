# frozen_string_literal: true

# Issue #120: ログイン失敗によるアカウントロック（Devise :lockable）に必要な列。
#
# - failed_attempts: 連続失敗回数（成功すると 0 に戻る。config.maximum_attempts = 10）
# - locked_at: ロックした時刻（config.unlock_in = 30.minutes の起点）
# - unlock_token: ロック解除メール用。現在は unlock_strategy = :time なので未使用。
#   将来 :email / :both に切り替えるときに列の追加マイグレーションを挟まないため
#   Devise 標準の 3 列をそろえておく。
#
# 既存行は MySQL が DEFAULT 0 で埋めるため、NULL のまま残る行はない。
class AddLockableToPeople < ActiveRecord::Migration[8.1]
  def change
    change_table :people, bulk: true do |t|
      t.integer :failed_attempts, default: 0, null: false
      # people の他の日時列（datetime 精度 0）に合わせる
      t.datetime :locked_at, precision: nil
      t.string :unlock_token
    end

    # Devise は unlock_token でユーザーを引く。NULL は複数許容されるので、
    # ロック解除を使わない現状でも既存行と衝突しない。
    add_index :people, :unlock_token, unique: true
  end
end
