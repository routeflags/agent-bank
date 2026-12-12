# frozen_string_literal: true

require 'spec_helper'

# /admin 配下の Basic 認証の振る舞いテスト（Issue #120）
#
# `ADMIN_BASIC_AUTH_USER` と `ADMIN_BASIC_AUTH_PASSWORD` の両方が設定されて
# いるときだけ、管理画面は 401 + `WWW-Authenticate` を返す。
# IP 許可リスト（`ADMIN_ALLOWED_IPS`）と併用でき、IP 制限を外れた場合は
# 403（IP）が 401（Basic 認証）より先に返る。
#
# 期待するステータス:
# - 302 … 認証を通過し、未ログインのため ensure_is_admin がログインへ送った
# - 401 … Basic 認証が無い / 間違っている
# - 403 … IP 許可リストで拒否
describe "管理画面の Basic 認証（/admin）", type: :request do
  let(:admin_path) { "/ja/admin/general/privacy" }
  let(:basic_user) { "ops" }
  let(:basic_password) { "secret-value" }

  before do
    @domain = "admin-basic.custom.org"
    FactoryBot.create(:community, domain: @domain, use_domain: true,
                                  settings: { "locales" => ["ja"] })
  end

  def basic_authorization(user, password)
    ActionController::HttpAuthentication::Basic.encode_credentials(user, password)
  end

  def get_admin(headers = {})
    get "http://#{@domain}#{admin_path}", headers: headers
  end

  def basic_auth_env(values = {})
    {
      "ADMIN_BASIC_AUTH_USER" => basic_user,
      "ADMIN_BASIC_AUTH_PASSWORD" => basic_password
    }.merge(values)
  end

  context "Basic 認証の ENV が未設定・片方だけのとき" do
    it "未設定なら認証を要求せず、従来どおりログインへリダイレクトする" do
      with_admin_env({}) do
        get_admin
        expect(response.status).to eq 302
        expect(response.headers["WWW-Authenticate"]).to be_nil
      end
    end

    it "ユーザー名だけの設定では認証を要求しない（空パスワードで開けない）" do
      with_admin_env("ADMIN_BASIC_AUTH_USER" => basic_user) do
        get_admin
        expect(response.status).to eq 302

        get_admin("Authorization" => basic_authorization(basic_user, ""))
        expect(response.status).to eq 302
      end
    end

    it "一般画面は Basic 認証の対象外" do
      with_admin_env(basic_auth_env) do
        get "http://#{@domain}/ja"
        expect(response.status).not_to eq 401
        expect(response.headers["WWW-Authenticate"]).to be_nil
      end
    end
  end

  context "Basic 認証の ENV が両方設定されているとき" do
    it "資格情報が無ければ 401 と WWW-Authenticate を返す" do
      with_admin_env(basic_auth_env) do
        get_admin
        expect(response.status).to eq 401
        expect(response.headers["WWW-Authenticate"])
          .to eq %(Basic realm="#{AdminAccessControl::BASIC_AUTH_REALM}")
      end
    end

    it "ユーザー名が違えば 401" do
      with_admin_env(basic_auth_env) do
        get_admin("Authorization" => basic_authorization("other", basic_password))
        expect(response.status).to eq 401
      end
    end

    it "パスワードが違えば 401" do
      with_admin_env(basic_auth_env) do
        get_admin("Authorization" => basic_authorization(basic_user, "wrong"))
        expect(response.status).to eq 401
      end
    end

    it "資格情報が正しければ通過し、未ログインならログインへリダイレクトする" do
      with_admin_env(basic_auth_env) do
        get_admin("Authorization" => basic_authorization(basic_user, basic_password))
        expect(response.status).to eq 302
        expect(response.location).to include("/login")
      end
    end

    it "資格情報の検証は管理画面の全ページで行われる" do
      with_admin_env(basic_auth_env) do
        get "http://#{@domain}/ja/admin"
        expect(response.status).to eq 401
      end
    end

    it "管理画面以外のパスは 401 にならない" do
      with_admin_env(basic_auth_env) do
        get "http://#{@domain}/ja"
        expect(response.status).not_to eq 401
      end
    end
  end

  context "IP 許可リストと併用したとき" do
    it "IP 制限で拒否される場合は 403（Basic 認証を問わない）" do
      with_admin_env(
        basic_auth_env("ADMIN_ALLOWED_IPS" => "203.0.113.0/24")
      ) do
        get_admin(
          "X-Forwarded-For" => "198.51.100.7",
          "Authorization" => basic_authorization(basic_user, basic_password)
        )
        expect(response.status).to eq 403
      end
    end

    it "許可 IP でも Basic 認証が無ければ 401" do
      with_admin_env(basic_auth_env("ADMIN_ALLOWED_IPS" => "203.0.113.0/24")) do
        get_admin("X-Forwarded-For" => "203.0.113.42")
        expect(response.status).to eq 401
      end
    end

    it "許可 IP と正しい資格情報がそろえば通過する" do
      with_admin_env(basic_auth_env("ADMIN_ALLOWED_IPS" => "203.0.113.0/24")) do
        get_admin(
          "X-Forwarded-For" => "203.0.113.42",
          "Authorization" => basic_authorization(basic_user, basic_password)
        )
        expect(response.status).to eq 302
      end
    end
  end

  it "Basic 認証に失敗したログは値を含めない" do
    with_admin_env(basic_auth_env) do
      allow(Rails.logger).to receive(:warn).and_call_original
      get_admin("Authorization" => basic_authorization(basic_user, "wrong"))

      expect(Rails.logger).to have_received(:warn)
        .with(/Basic 認証に失敗/).at_least(:once)
      expect(Rails.logger).not_to have_received(:warn).with(/#{basic_password}/)
    end
  end
end
