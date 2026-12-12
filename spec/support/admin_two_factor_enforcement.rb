# frozen_string_literal: true

# 管理者の二段階認証（TOTP）必須化は、本番では既定で有効（Issue #190）。
#
# 一方、管理画面を使う既存の request spec は「2FA を設定済みの管理者」を用意
# していない。そこで request spec の既定だけ無効にし、従来どおり管理画面を開ける
# 状態にしておく。必須化そのものの振る舞いは、明示的に有効化している次の spec が
# 見る。
#   - spec/requests/admin_two_factor_enforcement_spec.rb
#   - spec/services/admin_two_factor_policy_spec.rb
RSpec.configure do |config|
  config.around(:each, type: :request) do |example|
    key = AdminTwoFactorPolicy::ENV_KEY
    previous = ENV[key]
    ENV[key] = "off"
    example.run
  ensure
    previous.nil? ? ENV.delete(key) : ENV[key] = previous
  end
end
