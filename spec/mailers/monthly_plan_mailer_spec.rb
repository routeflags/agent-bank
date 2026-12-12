# frozen_string_literal: true

require 'rails_helper'

# 月額プランの通知メール（#179 / #153）。
#
# ここで見るのは文面そのものではなく「テンプレートが実際に描画されること」。
# #179 では HAML のまま `.html.erb` という名前で置いていたため、メール本文が
# `%p` や `= t(...)` のリテラルになっていた（描画されていないことに
# 気づきにくい）。テンプレートの命名を固定するための回帰テスト。
RSpec.describe MonthlyPlanMailer do
  let(:community) { FactoryBot.create(:community) }
  let(:person) do
    FactoryBot.create(:person, community_id: community.id, locale: "ja")
  end

  let(:plan) { FactoryBot.create(:monthly_plan, community: community) }
  let(:subscription) do
    FactoryBot.create(:monthly_plan_subscription, person: person,
                                                  monthly_plan: plan,
                                                  stripe_subscription_id: "sub_mail")
  end
  let(:pay_url) { "https://pay.stripe.com/invoice/acct_1/in_mail" }
  let(:invoice) do
    { "hosted_invoice_url" => pay_url, "amount_due" => 1_000 }
  end

  # 会員の locale（ja）を使わせる。community.locales に無いと既定 locale
  # （en）にフォールバックし、ja の文面を検証できなくなる。
  before do
    settings = (community.settings || {}).merge("locales" => %w[ja en])
    community.update!(settings: settings)
  end

  # 未描画のまま送られていないか（テンプレートの取り違えを検知する）。
  def expect_rendered(body)
    expect(body).not_to include("%p")
    expect(body).not_to include("= t(")
    expect(body).not_to include("Translation missing")
  end

  it "3DS の認証案内は本文に URL を載せて描画する（#153）" do
    mail = described_class.payment_action_required(person, community,
                                                   subscription, invoice)

    expect(mail.to).to eq([person.primary_email.address])
    expect(mail.subject).to include("認証")

    html = mail.html_part.body.to_s
    expect(html).to include("<p>")
    expect(html).to include(pay_url)
    expect(html).to include("様")
    expect_rendered(html)

    text = mail.text_part.body.to_s
    expect(text).to include(pay_url)
    expect(text).to include("--")
    expect_rendered(text)
  end

  it "認証 URL が無くても本文は壊れない（リンクを省く）" do
    mail = described_class.payment_action_required(person, community,
                                                   subscription, { "amount_due" => 1_000 })

    expect(mail.html_part.body.to_s).not_to include("pay.stripe.com")
    expect_rendered(mail.text_part.body.to_s)
  end

  it "停止通知も描画される（#179 のテンプレート命名修正）" do
    mail = described_class.canceled_after_failed_payment(person, community,
                                                         subscription)

    html = mail.html_part.body.to_s
    expect(html).to include("<p>")
    expect(html).to include("様")
    expect_rendered(html)
    expect_rendered(mail.text_part.body.to_s)
  end
end
