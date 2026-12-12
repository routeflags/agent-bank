# frozen_string_literal: true

require 'rails_helper'

# セッション Cookie のシリアライザを :marshal から :json へ切り替えたことの検証
# （Issue #163）。
#
# レイアウトを描画しない /api/v1 の JSON 経路で検証する。webpack のビルド成果物が
# 無い環境ではレイアウト描画が 500 になるため（既知の制約）、Cookie の
# 復号・デシリアライズとログイン状態の復元だけを対象にしている。
#
# そのため「旧 Cookie でも 200」ではなく「旧 Cookie でも 500 にならず、未ログイン
# として扱われる（API の未認証レスポンス = 401）」を確認している。
describe "セッション Cookie のシリアライザ", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }
  let(:session_key) { APP_CONFIG.cookie_session_key }

  # Rails が実際に使う Cookie 環境のうち、暗号・デシリアライズに必要なものだけを
  # 取り出す。シリアライザだけを差し替えると、旧設定の Cookie を再現できる。
  #
  # `Rails.application.env_config` を丸ごと使うと、リクエスト固有のキーまで
  # 引き継いでしまうため、必要なキーを列挙する。
  let(:cookie_env_keys) do
    %w[
      action_dispatch.key_generator
      action_dispatch.secret_key_base
      action_dispatch.signed_cookie_salt
      action_dispatch.encrypted_cookie_salt
      action_dispatch.encrypted_signed_cookie_salt
      action_dispatch.authenticated_encrypted_cookie_salt
      action_dispatch.use_authenticated_cookie_encryption
      action_dispatch.encrypted_cookie_cipher
      action_dispatch.signed_cookie_digest
      action_dispatch.cookies_digest
      action_dispatch.cookies_rotations
      action_dispatch.use_cookies_with_metadata
      action_dispatch.cookies_same_site_protection
    ]
  end

  def cookie_env(serializer)
    Rack::MockRequest.env_for("http://www.example.com/")
                     .merge(Rails.application.env_config.slice(*cookie_env_keys))
                     .merge("action_dispatch.cookies_serializer" => serializer)
  end

  # Cookie 値から中身を取り出す。復号・デシリアライズに失敗した場合は nil
  # （= 未ログイン扱い）。
  #
  # value は Cookie の論理値（Rack::Test の cookie jar が返す、URL エスケープ
  # されていない値）。HTTP_COOKIE に入れるときにエスケープする。
  def read_cookie(value, serializer:, name: session_key, jar_kind: :encrypted)
    env = cookie_env(serializer)
    env["HTTP_COOKIE"] = "#{name}=#{Rack::Utils.escape(value)}"
    jar = ActionDispatch::Request.new(env).cookie_jar
    (jar_kind == :signed ? jar.signed : jar.encrypted)[name]
  end

  # 中身を、指定したシリアライザで署名（または暗号化）した Cookie 値（論理値）に
  # 変換する。
  #
  # Cookie ジャーの `[]=` は Hash を「Cookie オプション」として解釈するため、
  # 値を Hash にするときは `{ value: ... }` で包んで渡す。
  def build_cookie(value, serializer:, name: session_key, jar_kind: :encrypted)
    writer = lambda do |env|
      jar = ActionDispatch::Request.new(env).cookie_jar
      (jar_kind == :signed ? jar.signed : jar.encrypted)[name] = { value: value }
      [200, {}, []]
    end
    _, headers, = ActionDispatch::Cookies.new(writer).call(cookie_env(serializer))

    set_cookie = headers["set-cookie"].to_s.split("\n")
                                  .find { |line| line.start_with?("#{name}=") }
    raise "#{name} が Set-Cookie に含まれていない" if set_cookie.nil?

    Rack::Utils.unescape(set_cookie.split(";").first.split("=", 2).last)
  end

  # ログインした状態で API を叩き、アプリが発行したセッション Cookie を返す。
  def sign_in_and_capture_session_cookie
    sign_in(person)
    get "/api/v1/chat_sessions"
    expect(response).to have_http_status(200)
    cookies[session_key]
  end

  it "アプリの Cookie シリアライザは :json" do
    expect(Rails.application.config.action_dispatch.cookies_serializer).to eq(:json)
  end

  describe "アプリが発行するセッション Cookie" do
    it "は :json として復号でき、セッションの中身が入っている" do
      payload = read_cookie(sign_in_and_capture_session_cookie, serializer: :json)

      expect(payload).to be_a(Hash)
      expect(payload).to include("session_id")
      expect(payload.keys).to include("warden.user.person.key")
    end

    it "を新しいリクエストに送り直すとログイン状態が復元される（ラウンドトリップ）" do
      issued = sign_in_and_capture_session_cookie

      reset!
      cookies[session_key] = issued
      get "/api/v1/chat_sessions"

      expect(response).to have_http_status(200)
    end
  end

  describe "旧 :marshal 形式のセッション Cookie" do
    it "は 500 にならず、セッションが捨てられて未ログイン扱いになる" do
      payload = read_cookie(sign_in_and_capture_session_cookie,
                                    serializer: :json)
      # 認証情報の入ったセッションが取れていないと、Cookie を送っても未ログイン
      # なのは当然なので、旧形式の判定にならない。
      expect(payload).to include("warden.user.person.key")

      # 対照実験: 同じセッション内容を現行の :json で作り直した Cookie なら認証
      # される。この後の 401 がペイロードの違いではなくシリアライザの違いに
      # よるものだと確かめる。
      reset!
      cookies[session_key] = build_cookie(payload, serializer: :json)
      get "/api/v1/chat_sessions"
      expect(response).to have_http_status(200)

      # 本題: 同じセッション内容・同じ暗号鍵で、シリアライザだけが旧形式なら
      # 復号後のデシリアライズに失敗し、セッションが捨てられる。
      reset!
      cookies[session_key] = build_cookie(payload, serializer: :marshal)
      get "/api/v1/chat_sessions"

      expect(response).not_to have_http_status(:internal_server_error)
      expect(response).to have_http_status(401)
      expect(JSON.parse(response.body)["error"]).to eq("ログインが必要です")
    end
  end

  describe "復号できないセッション Cookie" do
    it "は 500 にならず未ログイン扱いになる" do
      reset!
      cookies[session_key] = "this-is-not-a-valid-encrypted-cookie"
      get "/api/v1/chat_sessions"

      expect(response).not_to have_http_status(:internal_server_error)
      expect(response).to have_http_status(401)
    end
  end

  # ロールバック（:marshal に戻す）のしやすさは Rails 8.1 の
  # SerializerWithFallback の挙動に依存する。Rails 側の仕様が変わったら
  # documents/guides/security_hardening.md のロールバック手順も見直すこと。
  describe "ロールバック先（:marshal）の Cookie ジャー" do
    it "は切替後に発行された :json 形式のセッション Cookie を読める" do
      issued = sign_in_and_capture_session_cookie

      payload = read_cookie(issued, serializer: :marshal)

      expect(payload).to include("warden.user.person.key")
    end
  end

  # 実際のログイン導線を通した回帰確認（Issue #163 の完了条件）。
  # ログインは 302、ログアウトも 302 で、レイアウトを描画しない。
  describe "ログイン・ログアウト導線" do
    # test 環境は allow_forgery_protection=true のため、CSRF トークンなしの
    # POST は `:null_session` で処理され、セッションが Cookie に書き込まれない。
    # このファイルの example のみ無効化する
    # （spec/requests/testimonial_likes_spec.rb と同じやり方）。
    around do |example|
      original = ActionController::Base.allow_forgery_protection
      ActionController::Base.allow_forgery_protection = false
      example.run
      ActionController::Base.allow_forgery_protection = original
    end

    before do
      @domain = "cookie-json.custom.org"
      # complete_login は community.consent と person.consent（= 会員資格の同意）を
      # 比べ、一致しなければログインを取り消す。
      @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                                 consent: "test_consent0.1",
                                                 settings: { "locales" => ["ja"] })
      @person = FactoryBot.create(:person, community_id: @community.id,
                                           password: "correct-password")
      FactoryBot.create(:community_membership, person: @person, community: @community,
                                               status: "accepted", consent: "test_consent0.1")
    end

    it "ログインでセッション Cookie が発行され、ログアウトで未ログインに戻る" do
      post "http://#{@domain}/ja/sessions",
           params: { person: { login: @person.username, password: "correct-password" } }
      expect(@person.reload.sign_in_count).to eq 1
      expect(cookies[session_key]).to be_present

      get "http://#{@domain}/api/v1/chat_sessions"
      expect(response).to have_http_status(200)

      get "http://#{@domain}/ja/logout"

      get "http://#{@domain}/api/v1/chat_sessions"
      expect(response).to have_http_status(401)
    end
  end

  # このアプリのログイン（sessions#create）は remember_me を渡していないため、
  # 現状 Remember Me の Cookie は発行されない（devise の :rememberable は有効）。
  # 将来使うときに型が崩れないよう、Devise が Cookie に入れる値の :json 往復だけ
  # を確認する。
  describe "Remember Me の Cookie 値" do
    it "は :json の署名 Cookie で型が崩れずに往復する" do
      person.remember_me!
      values = Person.serialize_into_cookie(person)

      cookie = build_cookie(values, serializer: :json,
                                    name: "remember_person_token", jar_kind: :signed)
      restored = read_cookie(cookie, serializer: :json,
                                     name: "remember_person_token", jar_kind: :signed)

      expect(restored).to eq(values)
      expect(Person.serialize_from_cookie(*restored)).to eq(person)
    end
  end
end
