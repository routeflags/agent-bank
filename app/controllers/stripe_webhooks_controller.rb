# frozen_string_literal: true

# Stripe の Webhook を受け取る（Issue #171）。
#
# 認証は Stripe の署名検証で行うため、ログインも CSRF トークンも要求しない。
# 署名シークレットは環境変数 STRIPE_WEBHOOK_SECRET から読み、stripe_webhook_secret
# があればそちらを優先する（管理画面や config.yml からの運用を想定）。
#
# 返すステータス:
#   200 処理済み・対象外・再送（処理済みイベントの重複）
#   400 署名不正（Stripe は再送しない）
#   500 処理失敗・設定不備（Stripe に再送させる）
#
# Route: POST /webhooks/stripe (see config/routes.rb)
class StripeWebhooksController < ApplicationController
  skip_before_action :verify_authenticity_token,
                     :fetch_logged_in_user,
                     :fetch_community,
                     :perform_redirect,
                     :fetch_community_membership,
                     :check_http_auth

  def create
    if webhook_secret.blank?
      Rails.logger.error("[StripeWebhook] STRIPE_WEBHOOK_SECRET is not configured")
      return head :internal_server_error
    end

    event = Stripe::Webhook.construct_event(payload, signature_header, webhook_secret)
    StripeService::WebhookHandler.handle(event)
    head :ok
  rescue Stripe::SignatureVerificationError, JSON::ParserError => e
    Rails.logger.warn("[StripeWebhook] rejected: #{e.class}: #{e.message}")
    head :bad_request
  end

  private

  def payload
    @payload ||= request.body.read
  end

  def signature_header
    request.env["HTTP_STRIPE_SIGNATURE"]
  end

  def webhook_secret
    @webhook_secret ||= ENV["STRIPE_WEBHOOK_SECRET"].presence || APP_CONFIG.stripe_webhook_secret.presence
  end
end
