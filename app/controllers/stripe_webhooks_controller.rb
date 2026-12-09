# frozen_string_literal: true

# Stripe の Webhook を受け取る（Issue #171）。
#
# 認証は Stripe の署名検証で行うため、ログインも CSRF トークンも要求しない。
# 署名シークレットは環境変数 STRIPE_WEBHOOK_SECRET から読み、
# stripe_webhook_secret があればそちらを優先する（管理画面や config.yml からの運用を想定）。
#
# 署名シークレットはカンマ区切りで複数指定できる。Stripe では送信先
# （destination）ごとに異なるシークレットが発行されるため、「自分の
# アカウント」用と「コネクテッドアカウント」用の2つの送信先を同じ URL で
# 受けるときに使う。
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
    if webhook_secrets.empty?
      Rails.logger.error("[StripeWebhook] STRIPE_WEBHOOK_SECRET is not configured")
      return head :internal_server_error
    end

    event = verified_event
    StripeService::WebhookHandler.handle(event)
    head :ok
  rescue Stripe::SignatureVerificationError, JSON::ParserError => e
    Rails.logger.warn("[StripeWebhook] rejected: #{e.class}: #{e.message}")
    head :bad_request
  end

  private

  # どのシークレットで検証できるかは受信してみるまで分からないため、
  # 登録済みのシークレットを順に試す。
  def verified_event
    last_error = nil

    webhook_secrets.each do |secret|
      return Stripe::Webhook.construct_event(payload, signature_header, secret)
    rescue Stripe::SignatureVerificationError => e
      last_error = e
    end

    raise last_error
  end

  def payload
    @payload ||= request.body.read
  end

  def signature_header
    request.env["HTTP_STRIPE_SIGNATURE"]
  end

  def webhook_secrets
    @webhook_secrets ||= begin
      raw = ENV["STRIPE_WEBHOOK_SECRET"].presence || APP_CONFIG.stripe_webhook_secret.presence
      raw.to_s.split(",").map(&:strip).reject(&:empty?)
    end
  end
end
