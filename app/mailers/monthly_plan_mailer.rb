# frozen_string_literal: true

# 月額プランに関する通知メール（Issue #179）。
#
# `PersonMailer` はコミュニティの v2 テンプレートと layout に依存しており、
# 月額プランの 1 通だけを送るには重すぎる。このメーラーは独立した layout なしの
# シンプルなメールを送る（配信ロジック・文面はテンプレート側）。
# Lamprey は ApplicationMailer を用意しておらず、既存の PersonMailer も
# ActionMailer::Base を直接継承している。新規に基底クラスを作ると既存メーラー
# との整合が崩れるため、ここでも同じ形にする。
class MonthlyPlanMailer < ActionMailer::Base # rubocop:disable Rails/ApplicationMailer
  default from: APP_CONFIG.sharetribe_mail_from_address

  # 支払いが 3 日間確認できずに契約を停止したことを通知する。
  #
  # @param person [Person]
  # @param community [Community]
  # @param subscription [UserPlanSubscription]
  def canceled_after_failed_payment(person, community, subscription)
    @person = person
    @community = community
    @subscription = subscription
    @plan_name = subscription.monthly_plan&.name

    I18n.with_locale(mailer_locale(person, community)) do
      mail(
        to: person.confirmed_notification_emails_to,
        subject: I18n.t("monthly_plans.mailer.canceled_after_failed_payment.subject")
      )
    end
  end

  # 更新課金で 3DS（追加認証）が要求されたことを通知する（Issue #153）。
  #
  # 「支払えなかった」ではなく「本人の認証待ち」なので、認証用の URL
  # （Stripe の hosted invoice 画面）を案内する。認証が完了すれば
  # `invoice.paid` が届いてクレジットが付与される。
  #
  # @param person [Person]
  # @param community [Community]
  # @param subscription [UserPlanSubscription]
  # @param invoice [Hash, Stripe::Invoice] 認証が必要な請求書
  def payment_action_required(person, community, subscription, invoice)
    @person = person
    @community = community
    @subscription = subscription
    @plan_name = subscription.monthly_plan&.name
    @pay_url = invoice_value(invoice, "hosted_invoice_url")
    @amount_yen = invoice_value(invoice, "amount_due").to_i

    I18n.with_locale(mailer_locale(person, community)) do
      mail(
        to: person.confirmed_notification_emails_to,
        subject: I18n.t("monthly_plans.mailer.payment_action_required.subject")
      )
    end
  end

  private

  # Hash / Stripe::StripeObject の両方から値を取る（文字列キー優先）。
  def invoice_value(invoice, key)
    return nil unless invoice.respond_to?(:[])

    raw = invoice[key]
    return raw unless raw.nil?

    invoice[key.to_sym]
  rescue StandardError
    nil
  end

  # 会員の locale がコミュニティで使える場合だけその locale を使う。
  def mailer_locale(person, community)
    available = community.locales.map(&:to_s)
    candidate = person.locale.to_s
    return candidate if available.include?(candidate)

    community.default_locale.to_s
  end
end
