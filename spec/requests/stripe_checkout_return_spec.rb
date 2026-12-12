# frozen_string_literal: true

require 'rails_helper'

# Issue #178: Stripe Checkout の戻り先ページ（表示専用）。
RSpec.describe "StripeCheckoutReturn", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }
  let(:wallet) do
    FactoryBot.create(:wallet, person: person, community: community, balance_cents: 0)
  end

  def attempt_with(status:, session_id: "cs_test_1", amount_cents: 500, amount_total: nil)
    FactoryBot.create(:wallet_topup_attempt,
                      wallet: wallet,
                      amount_cents: amount_cents,
                      amount_total_cents: amount_total,
                      status: status,
                      stripe_checkout_session_id: session_id)
  end

  describe "GET /stripe/checkout/success" do
    it "加算済み（paid）なら完了と反映済みを伝える（本人）" do
      attempt_with(status: "paid", amount_total: 500)
      sign_in(person)

      get "/stripe/checkout/success", params: { session_id: "cs_test_1", lang: "ja" }

      expect(response).to have_http_status(200)
      expect(response.body).to include(I18n.t("lamprey.stripe_checkout_return.success_title", locale: :ja))
      expect(response.body).to include(I18n.t("lamprey.stripe_checkout_return.paid_note", locale: :ja))
      expect(response.body).to include("500")
    end

    it "未加算（pending）なら反映待ちを伝える（本人）" do
      attempt_with(status: "pending")
      sign_in(person)

      get "/stripe/checkout/success", params: { session_id: "cs_test_1", lang: "ja" }

      expect(response).to have_http_status(200)
      expect(response.body).to include(I18n.t("lamprey.stripe_checkout_return.pending_note", locale: :ja))
      expect(response.body).not_to include(I18n.t("lamprey.stripe_checkout_return.paid_note", locale: :ja))
    end

    it "session_id 未指定でも 200 で案内を出す（500 にしない）" do
      get "/stripe/checkout/success", params: { lang: "ja" }

      expect(response).to have_http_status(200)
      expect(response.body).to include(I18n.t("lamprey.stripe_checkout_return.success_title", locale: :ja))
      expect(response.body).to include(I18n.t("lamprey.stripe_checkout_return.pending_note", locale: :ja))
    end

    it "未知の session_id でも 200" do
      get "/stripe/checkout/success", params: { session_id: "cs_unknown", lang: "ja" }
      expect(response).to have_http_status(200)
    end

    it "未ログインでも金額は表示せず、「反映済み」とも断言しない" do
      attempt_with(status: "paid", amount_total: 500)

      get "/stripe/checkout/success", params: { session_id: "cs_test_1", lang: "ja" }

      expect(response.body).not_to include(I18n.t("lamprey.stripe_checkout_return.paid_note",
                                                 locale: :ja))
      expect(response.body).not_to include(I18n.t("lamprey.stripe_checkout_return.amount_label",
                                                 amount: "500", locale: :ja))
      expect(response.body).to include(I18n.t("lamprey.stripe_checkout_return.pending_note",
                                             locale: :ja))
    end

    it "他人のセッションでも「反映済み」とは表示しない" do
      other = FactoryBot.create(:person, community_id: community.id)
      other_wallet = FactoryBot.create(:wallet, person: other, community: community)
      FactoryBot.create(:wallet_topup_attempt,
                        wallet: other_wallet,
                        amount_cents: 500,
                        amount_total_cents: 500,
                        status: "paid",
                        stripe_checkout_session_id: "cs_other")

      sign_in(person)
      get "/stripe/checkout/success", params: { session_id: "cs_other", lang: "ja" }

      expect(response).to have_http_status(200)
      expect(response.body).not_to include(I18n.t("lamprey.stripe_checkout_return.paid_note",
                                                 locale: :ja))
    end

    it "lang=en で英語表示" do
      get "/stripe/checkout/success", params: { lang: "en" }

      expect(response.body).to include(I18n.t("lamprey.stripe_checkout_return.success_title", locale: :en))
    end
  end

  describe "GET /stripe/checkout/cancel" do
    it "キャンセル案内を 200 で返す" do
      get "/stripe/checkout/cancel", params: { lang: "ja" }

      expect(response).to have_http_status(200)
      expect(response.body).to include(I18n.t("lamprey.stripe_checkout_return.cancel_title", locale: :ja))
      expect(response.body).to include(I18n.t("lamprey.stripe_checkout_return.cancel_body", locale: :ja))
    end

    it "未ログインでも 200" do
      get "/stripe/checkout/cancel"
      expect(response).to have_http_status(200)
    end
  end
end
