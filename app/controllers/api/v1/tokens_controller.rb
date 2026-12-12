# frozen_string_literal: true

# MCP（ローカル実行）用パーソナルアクセストークンの発行・一覧・失効 API（Issue #141）。
#
# 認証は Web UI の Devise セッション（Cookie）と、MCP クライアントの
# `Authorization: Bearer` の両方を受ける（#142）。どちらで認証しても
# 平文トークンは発行時に一度だけ返し、一覧には digest も含めない。
class API::V1::TokensController < ApplicationController
  include APIAuthenticatable

  # 参照系のみの API なので read を要求する。
  api_requires_scope :read

  # GET /api/v1/tokens
  #
  # 本人のトークンだけを返す。平文も digest も含めない。
  def index
    tokens = current_user.api_tokens.order(created_at: :desc)
    render json: { api_tokens: tokens.map { |token| serialize_token(token) } }
  end

  # POST /api/v1/tokens
  #
  # 平文トークンを返すのはこのレスポンスだけ。以降は再表示できない。
  #
  # @param name [String] 利用者が付ける識別名
  # @param scopes [Array<String>] read / run（未指定は read のみ）
  def create
    requested_scopes = requested_scopes_from_params

    # Bearer トークンで発行するときは、**自分が持っている scope を超えられない**
    # ようにする（Issue #197）。これが無いと `read` トークンから `run` トークンを
    # 作れてしまい、権限が昇格する。Cookie（Devise セッション）での発行は
    # 本人の操作なので制限しない。
    if current_api_token && (requested_scopes - current_api_token.scope_list).any?
      return render json: { error: "insufficient_scope" }, status: :forbidden
    end

    token, raw_token = APIToken.issue!(
      person: current_user,
      name: params[:name].to_s,
      scopes: requested_scopes
    )

    render json: {
      raw_token: raw_token,
      api_token: serialize_token(token)
    }, status: :created
  rescue ActiveRecord::RecordInvalid => e
    render json: { error: e.record.errors.full_messages }, status: :unprocessable_entity
  end

  # DELETE /api/v1/tokens/:id
  #
  # 失効（論理削除）。本人のトークン以外は 404 を返す。
  def destroy
    token = current_user.api_tokens.find_by(id: params[:id])

    unless token
      return render json: { error: "トークンが見つかりません" }, status: :not_found
    end

    token.revoke!
    render json: { api_token: serialize_token(token) }
  end

  private

  # 発行する scope（未指定は read のみ）。配列でもカンマ区切りでも受ける。
  def requested_scopes_from_params
    raw = params[:scopes]
    list = raw.is_a?(Array) ? raw : raw.to_s.split(",")
    list = list.map { |scope| scope.to_s.strip }.reject(&:blank?)
    list.presence || ["read"]
  end

  # 平文・digest は返さない。
  def serialize_token(token)
    {
      id: token.id,
      name: token.name,
      scopes: token.scope_list,
      last_used_at: token.last_used_at&.iso8601,
      expires_at: token.expires_at&.iso8601,
      revoked_at: token.revoked_at&.iso8601,
      daily_cost_limit_cents: token.daily_cost_limit_cents,
      created_at: token.created_at&.iso8601
    }
  end
end
