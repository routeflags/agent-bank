# frozen_string_literal: true

# ログインしてきた端末（IP・User-Agent）の記録と、前回からの変化の判定
# （Issue #152）。
#
# IP は Devise の :trackable が持つ（current_sign_in_ip / last_sign_in_ip）。
# この concern は Devise が記録しない User-Agent を 1 列だけ足し、
# 「前回と違う場所・端末からのログインか」を答えられるようにする。
#
# 判定と記録は `SignInAlert` が正しい順序で呼ぶ（判定してから記録する）。
module LoginDevice
  extend ActiveSupport::Concern

  # people の文字列列に合わせる。長い User-Agent は先頭だけ残す。
  MAX_USER_AGENT_LENGTH = 255

  # 直前のログインと比べて IP か User-Agent が違うか。
  #
  # 次の 3 つは「違う」と言わない（通知しない）。
  # - 初回ログイン（sign_in_count が 1 以下）: 比べる相手がいない。
  # - 前回の User-Agent が未記録（NULL）: この列を足す前のログイン、または
  #   デプロイ後の初回ログイン。記録が無いことを不審の根拠にはしない。
  # - 同じ IP・同じ User-Agent。
  #
  # IP は `sign_in` の時点で Devise が更新済みなので、`last_sign_in_ip` には
  # 前回のログインの値が入っている。User-Agent の列はまだ今回の値に書き換えて
  # いないため、そちらにも前回の値が入っている。
  def sign_in_from_new_device?(user_agent)
    return false if sign_in_count.to_i <= 1
    return true if last_sign_in_ip.to_s != current_sign_in_ip.to_s

    last_sign_in_user_agent.present? &&
      last_sign_in_user_agent != self.class.normalize_user_agent(user_agent)
  end

  # 今回のログインの User-Agent を記録する。次回の判定はこの値と比べる。
  #
  # `update_columns` にしているのは、ログインのたびに validations と
  # `updated_at` を動かさないため（Devise の trackable と同じ扱い）。
  def record_sign_in_user_agent!(user_agent)
    update_columns(last_sign_in_user_agent: self.class.normalize_user_agent(user_agent))
  end

  module ClassMethods
    # 列の長さに収めた User-Agent。空なら nil（未記録と同じ扱い）。
    def normalize_user_agent(user_agent)
      value = user_agent.to_s
      return nil if value.empty?

      value[0, MAX_USER_AGENT_LENGTH]
    end
  end
end
