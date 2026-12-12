# frozen_string_literal: true

# Stripe Checkout の戻り先（Issue #178）。
#
# - success: `success_url`（`?session_id={CHECKOUT_SESSION_ID}`）
# - cancel:  `cancel_url`
#
# **表示専用**。残高の加算は Webhook（checkout.session.completed）だけが行う。
# ここで Stripe API を呼んだり返高を書き換えたりしない（戻りページの表示で
# 金銭状態が変わらないことを保証する）。
#
# FreemiusReturnController と同じく layout false・認証フィルタスキップ・常時 200。
# 決済後にブラウザが戻ってくるため、未ログイン（別ブラウザ・セッション切れ）
# でも案内を出せる必要がある。
#
# Route: GET /stripe/checkout/success, GET /stripe/checkout/cancel
# （config/routes.rb の /freemius/return の隣）
class StripeCheckoutReturnController < ApplicationController
  skip_before_action :verify_authenticity_token,
                     :fetch_logged_in_user,
                     :fetch_community,
                     :perform_redirect,
                     :fetch_community_membership,
                     :check_http_auth,
                     :cannot_access_without_confirmation,
                     :ensure_consent_given,
                     :ensure_user_belongs_to_community

  layout false

  before_action :set_return_locale
  before_action :fetch_return_viewer

  # GET /stripe/checkout/success
  #
  # 決済完了の案内。`session_id` から試行記録を引き、加算済みかどうかで
  # 文言を変える（反映待ちの問い合わせを減らすため）。
  def success
    @attempt = find_attempt
    # 金額も paid かどうかも、本人にだけ見せる（session id を知っていても
    # 他人の決済状況を推測できないようにする）。
    @owns_attempt = owns_attempt?
    @settled = @owns_attempt && @attempt&.paid?
    @amount_cents = @attempt&.amount_total_cents if @owns_attempt
  end

  # GET /stripe/checkout/cancel
  #
  # キャンセル（Checkout の戻るボタン・離脱）の案内。
  # Checkout を離脱したセッションは未加算のまま期限切れになる。
  def cancel; end

  private

  # `lang` は Sharetribe の locale リダイレクト（`:locale` セグメント）と
  # 衝突しないように使っている。ja / en 以外は既定（ja）。
  def set_return_locale
    lang = params[:lang].to_s
    I18n.locale = lang.to_sym if %w[ja en].include?(lang)
  end

  def find_attempt
    session_id = params[:session_id].to_s.strip
    return nil if session_id.empty?

    WalletTopupAttempt.find_by(stripe_checkout_session_id: session_id)
  rescue StandardError => e
    Rails.logger.warn("[StripeCheckoutReturn] attempt lookup failed: #{e.class}: #{e.message}")
    nil
  end

  # 閲覧者がその試行の本人か（未ログインなら false）。
  def owns_attempt?
    return false if @attempt.nil? || @current_user.nil?

    @attempt.person_id == @current_user.id
  end

  # 戻りページはコミュニティ文脈をロードしないため、Devise セッションだけを
  # 読み取り専用で参照する（失敗しても 200 のまま）。
  def fetch_return_viewer
    @current_user = person_signed_in? ? current_person : nil
  rescue StandardError
    @current_user = nil
  end
end
