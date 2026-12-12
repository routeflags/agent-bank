# frozen_string_literal: true

require "rails_helper"

# API トークンの権限（Issue #197）。
#
# - `read` トークンで `run` トークンを発行できない（権限昇格の防止）
# - 書き込み系のエンドポイントは `run` を要求する
RSpec.describe "API トークンのスコープ", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }

  def issue_token(scopes: ["read"])
    APIToken.issue!(person: person, name: "MCP", scopes: scopes)
  end

  def bearer(raw_token)
    { "Authorization" => "Bearer #{raw_token}" }
  end

  describe "POST /api/v1/tokens（トークンの発行）" do
    it "read トークンでは run トークンを発行できない" do
      _token, raw_token = issue_token(scopes: ["read"])

      post "/api/v1/tokens", params: { name: "escalated", scopes: ["run"] },
                            headers: bearer(raw_token)

      expect(response).to have_http_status(:forbidden)
      expect(JSON.parse(response.body)).to eq("error" => "insufficient_scope")
      expect(APIToken.where(name: "escalated")).to be_empty
    end

    it "read トークンでも read トークンなら発行できる" do
      _token, raw_token = issue_token(scopes: ["read"])

      post "/api/v1/tokens", params: { name: "same-scope", scopes: ["read"] },
                            headers: bearer(raw_token)

      expect(response).to have_http_status(:created)
    end

    it "run トークンは run トークンを発行できる" do
      _token, raw_token = issue_token(scopes: ["run"])

      post "/api/v1/tokens", params: { name: "run-to-run", scopes: ["run"] },
                            headers: bearer(raw_token)

      expect(response).to have_http_status(:created)
    end

    it "Cookie（本人のセッション）での発行は制限しない" do
      sign_in person

      post "/api/v1/tokens", params: { name: "from-web", scopes: ["run"] }

      expect(response).to have_http_status(:created)
      expect(APIToken.find_by(name: "from-web").scope_list).to eq(["run"])
    end
  end

  describe "書き込み系エンドポイントのスコープ" do
    it "read トークンではチャットセッションを作れない" do
      _token, raw_token = issue_token(scopes: ["read"])

      post "/api/v1/chat_sessions", params: { listing_id: 1 },
                                    headers: bearer(raw_token)

      expect(response).to have_http_status(:forbidden)
    end

    it "read トークンでもチャットセッションの一覧は読める" do
      _token, raw_token = issue_token(scopes: ["read"])

      get "/api/v1/chat_sessions", headers: bearer(raw_token)

      expect(response).to have_http_status(:ok)
    end
  end
end
