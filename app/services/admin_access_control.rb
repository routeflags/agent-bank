# frozen_string_literal: true

require "ipaddr"

# /admin 配下のアクセス制限（Issue #120）
#
# 次の 2 つの防御を、どちらも ENV だけで有効・無効が決まる形で提供する。
#
# 1. IP 許可リスト（`ADMIN_ALLOWED_IPS`）
#    設定されているときだけ、送信元 IP の許可リストを強制する。
#    未設定（空文字を含む）なら何もしない。
# 2. Basic 認証（`ADMIN_BASIC_AUTH_USER` / `ADMIN_BASIC_AUTH_PASSWORD`）
#    固定 IP が用意できない環境で、管理画面そのものに鍵をかける代替手段。
#    両方が設定されているときだけ有効。
#
# 両方を同時に設定してもよい（IP 制限で 403、通過したら Basic 認証で 401）。
# どちらも未設定なら、従来どおり「管理者ログイン必須」だけが残る。
class AdminAccessControl
  ALLOWED_IPS_KEY = "ADMIN_ALLOWED_IPS"
  BASIC_AUTH_USER_KEY = "ADMIN_BASIC_AUTH_USER"
  BASIC_AUTH_PASSWORD_KEY = "ADMIN_BASIC_AUTH_PASSWORD"

  # ブラウザの認証ダイアログに表示される名前。HTTP ヘッダに載るため ASCII のみ。
  BASIC_AUTH_REALM = "Lamprey Admin"

  class << self
    # 許可レンジ。nil（＝未設定）なら IP 制限を行わない。
    # 設定されているが一つも解釈できない場合は空配列（＝全拒否）。
    #
    # @return [Array<IPAddr>, nil]
    def allowed_ip_ranges(raw = ENV[ALLOWED_IPS_KEY])
      value = raw.to_s.strip
      return nil if value.empty?

      ranges = value.split(",").filter_map { |entry| parse_ip(entry) }

      if ranges.empty?
        Rails.logger.warn(
          "[AdminAccessControl] #{ALLOWED_IPS_KEY} を解釈できませんでした。" \
          "/admin はすべての IP を拒否します（設定値を確認してください）"
        )
      end

      ranges
    end

    def ip_restriction_enabled?(raw = ENV[ALLOWED_IPS_KEY])
      !allowed_ip_ranges(raw).nil?
    end

    # @param remote_ip [String, nil] request.remote_ip
    # @return [Boolean]
    def ip_allowed?(remote_ip, raw = ENV[ALLOWED_IPS_KEY])
      ranges = allowed_ip_ranges(raw)
      return true if ranges.nil?

      addr = parse_ip(remote_ip)
      return false if addr.nil?

      ranges.any? { |range| range.include?(addr) }
    end

    # Basic 認証を要求するか。ユーザー名とパスワードの「両方」が設定されて
    # いるときだけ有効にする。片方だけ（例: パスワードが空）の設定で有効に
    # してしまうと、空のパスワードを送るだけで管理画面を開けてしまうため。
    # 設定は必ず 2 つそろえる（そろっていなければ従来どおりログイン必須のみ）。
    def basic_auth_enabled?(user = ENV[BASIC_AUTH_USER_KEY],
                            password = ENV[BASIC_AUTH_PASSWORD_KEY])
      user.to_s.present? && password.to_s.present?
    end

    # 送信された Basic 認証の資格情報が設定と一致するか。
    # 比較は定数時間で行い、ユーザー名とパスワードのどちらが違うかも漏らさない
    # （`&` は短絡しないので、両方の比較が常に走る）。
    def basic_auth_valid?(given_user, given_password,
                          user = ENV[BASIC_AUTH_USER_KEY],
                          password = ENV[BASIC_AUTH_PASSWORD_KEY])
      return false unless basic_auth_enabled?(user, password)

      user_matches = secure_compare(given_user, user)
      password_matches = secure_compare(given_password, password)
      user_matches & password_matches
    end

    private

    # ActiveSupport の secure_compare は長さの違いも吸収する（ハッシュ化して比べる）。
    def secure_compare(given, expected)
      ActiveSupport::SecurityUtils.secure_compare(given.to_s, expected.to_s)
    end

    def parse_ip(value)
      addr = value.to_s.strip
      return nil if addr.empty?

      ip = IPAddr.new(addr)
      # ::ffff:127.0.0.1 のような IPv4 射影 IPv6 は IPv4 として扱う
      ip.respond_to?(:ipv4_mapped?) && ip.ipv4_mapped? ? ip.native : ip
    rescue IPAddr::Error
      nil
    end
  end
end
