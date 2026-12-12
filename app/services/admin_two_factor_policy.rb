# frozen_string_literal: true

# 管理者の二段階認証（TOTP）必須化の方針（Issue #190）。
#
# 方針:
# - 対象は「管理画面を使える人」= `Person#is_admin?` または現在のコミュニティの
#   管理者（`Person#has_admin_rights?`）。通常ユーザーは任意設定のまま。
# - 強制は **管理画面の直前（ログイン後）のリダイレクト** で行い、
#   `active_for_authentication?` は変えない。ログイン自体を拒むと未設定の
#   管理者が設定画面へも入れず、外部からの復旧しかなくなる。また管理画面以外の
#   画面までブロックすると、メール確認待ちなど既存のガードと両立しない。
#   判断の記録は `documents/guides/security_hardening.md` の「10.」。
# - `ADMIN_TWO_FACTOR_ENFORCEMENT=off`（0/false/no も可）で丸ごと無効にできる。
#   端末を失った・TOTP を用意できない場合の復旧に使う。
class AdminTwoFactorPolicy
  ENV_KEY = "ADMIN_TWO_FACTOR_ENFORCEMENT"
  DISABLED_VALUES = %w[0 false no off].freeze

  class << self
    # 強制が有効か。未設定なら有効（= 管理者は TOTP を設定するまで管理画面を
    # 使えない）。
    def enforced?(raw = ENV[ENV_KEY])
      !DISABLED_VALUES.include?(raw.to_s.strip.downcase)
    end

    # この人に二段階認証の設定を求めるか。
    #
    # @param person [Person, nil]
    # @param community [Community, nil] 現在のコミュニティ
    def required?(person, community = nil)
      return false unless enforced?
      return false if person.nil? || person.two_factor_enabled?
      return true if person.is_admin?

      community.present? && person.has_admin_rights?(community)
    end
  end
end
