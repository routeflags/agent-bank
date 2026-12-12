# frozen_string_literal: true

# いつもと違う場所・端末からのログインをメールで知らせる（Issue #152）。
#
# 「いつもと違う」の判定は `LoginDevice#sign_in_from_new_device?`。
# 判定には前回のログインの IP・User-Agent が要るので、記録より先に行う。
# Devise の trackable が IP を書き換えるのは `sign_in` の時点なので、この
# クラスは `sign_in` が済んでから呼ぶ（SessionsController / OmniauthController）。
#
# 通知はセキュリティ通知なので、配信停止（settings#unsubscribe）の対象にしない。
# ログインのたびに記録し、前回のログインと IP または端末が違うときだけ送る。
class SignInAlert
  class << self
    # 今回のログインの端末を記録し、前回と違えばメールを送る。
    #
    # @param person [Person, nil] ログインした人
    # @param request [ActionDispatch::Request] 送信元 IP と User-Agent の取得元
    # @param community [Community, nil] メールの差出人・文言の元
    def record_and_notify(person:, request:, community:)
      return if person.nil? || community.nil?

      new_device = person.sign_in_from_new_device?(request.user_agent)
      person.record_sign_in_user_agent!(request.user_agent)

      return unless new_device
      return if person.confirmed_notification_emails_to.blank?

      deliver(person, community, request)
    end

    private

    # 通知は「できれば送る」ものとして扱う。
    #
    # メールの描画・送信で例外が出ても、ログイン自体は成立させる（ここで
    # 例外を上に流すと、通知の失敗がログインの 500 になる）。
    def deliver(person, community, request)
      MailCarrier.deliver_later(
        PersonMailer.new_sign_in_notification(
          person,
          community,
          ip: request.remote_ip,
          user_agent: request.user_agent,
          signed_in_at: Time.current
        )
      )
    rescue StandardError => e
      Rails.logger.error(
        "[SignInAlert] 通知の送信に失敗しました: person=#{person.id} " \
        "#{e.class}: #{e.message}"
      )
    end
  end
end
