# frozen_string_literal: true

# Issue #152: ログインしてきた端末（User-Agent）の記録。
#
# Devise の :trackable は IP しか残さない（current_sign_in_ip / last_sign_in_ip）
# ため、同じ規則で User-Agent を持つ。不審なログインのメール通知は
# 「直前のログインと IP か User-Agent が違う」ことを条件にする（SignInAlert）。
#
# 列は 1 つ。`last_sign_in_user_agent` は「直近のログインの User-Agent」で、
# 判定（ログイン処理）の時点ではまだ書き換えていないため、そこには *前回* の
# ログインの値が入っている。Devise の `last_sign_in_ip` と同じ読み方をする。
#
# 既存行は NULL のまま。記録が無い（＝比較対象が無い）ことは通知の理由にしない
# ので、デプロイ直後のログインで一斉にメールが飛ぶことはない。
class AddSignInDeviceToPeople < ActiveRecord::Migration[8.1]
  def change
    change_table :people, bulk: true do |t|
      t.string :last_sign_in_user_agent
    end
  end
end
