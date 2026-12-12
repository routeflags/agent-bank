# frozen_string_literal: true

require 'spec_helper'

# 不審なログイン（新しい IP / 端末）のメール通知（Issue #152）。
#
# 判定と記録は `SignInAlert`、記録先は people.last_sign_in_user_agent。
# ここでは実際のログイン導線（POST /ja/sessions と二段階認証のコード検証）から
# 通知が 1 通だけ依頼されることを確かめる。
#
# メールの描画は `PersonMailer` の spec が見る。ここで描画まで行わないのは、
# email-v2 レイアウトが webpack の成果物を要求し、ビルドの無い環境では描画
# できないため（spec/support/webpack_assets.rb と同じ理由）。
describe '不審なログインのメール通知', type: :request do
  # ログインの POST を素直に投げるため、CSRF 検証だけ外す（本番の 2FA の
  # フォームは `form_tag` がトークンを入れる）。
  around do |example|
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = false
    example.run
    ActionController::Base.allow_forgery_protection = original
  end

  let(:domain) { 'signin-alert.custom.org' }

  before do
    @community = FactoryBot.create(:community, domain: domain, use_domain: true,
                                               settings: { 'locales' => ['ja'] })
    # `member_of` を渡してコミュニティ所属を作る。所属が無いと
    # `Person#consent`（＝ membership.consent）が例外になり、ログインが 500 に
    # なるため（規約同意の判定で使う）。
    @person = FactoryBot.create(:person, community_id: @community.id,
                                         member_of: @community,
                                         locale: 'ja',
                                         password: 'correct-password')

    # 描画はしない（Mailer の spec の担当）。依頼の有無と中身だけを見る。
    allow(MailCarrier).to receive(:deliver_later)
    allow(PersonMailer).to receive(:new_sign_in_notification).and_call_original
  end

  # ログイン 1 回分のリクエスト。送信元 IP と User-Agent を明示する。
  #
  # ログイン済みのままだと Devise が認証をやり直さない（trackable も更新されない）
  # ので、2 回目のログインの前には `logout` を呼んでセッションを切る。
  def login(ip: '203.0.113.10', user_agent: 'UA-known', password: 'correct-password')
    post "http://#{domain}/ja/sessions",
         params: { person: { login: @person.username, password: password } },
         headers: { 'REMOTE_ADDR' => ip, 'HTTP_USER_AGENT' => user_agent }
  end

  def logout
    get "http://#{domain}/ja/logout"
  end

  it '初回のログインでは通知しない（比べる相手がない）' do
    login

    # ログインが実際に成立していること（500 で終わっていないこと）も見る
    expect(response).to have_http_status(:found)
    expect(@person.reload.sign_in_count).to eq 1
    expect(@person.last_sign_in_user_agent).to eq 'UA-known'
    expect(MailCarrier).not_to have_received(:deliver_later)
  end

  it '同じ IP・同じ端末からの 2 回目は通知しない' do
    login
    logout
    login

    expect(@person.reload.sign_in_count).to eq 2
    expect(MailCarrier).not_to have_received(:deliver_later)
  end

  it '別の IP からのログインを 1 通だけ通知する' do
    login
    logout
    login(ip: '198.51.100.20')

    expect(MailCarrier).to have_received(:deliver_later).once
    expect(PersonMailer).to have_received(:new_sign_in_notification).with(
      @person,
      @community,
      hash_including(ip: '198.51.100.20', user_agent: 'UA-known')
    )
    expect(@person.reload.last_sign_in_user_agent).to eq 'UA-known'
  end

  it '同じ IP でも端末（User-Agent）が変われば通知する' do
    login
    logout
    login(user_agent: 'UA-other')

    expect(MailCarrier).to have_received(:deliver_later).once
    expect(PersonMailer).to have_received(:new_sign_in_notification).with(
      @person,
      @community,
      hash_including(user_agent: 'UA-other')
    )
  end

  it 'ログインに失敗したときは記録も通知もしない' do
    login
    logout
    login(ip: '198.51.100.20', password: 'wrong-password')

    expect(@person.reload.sign_in_count).to eq 1
    expect(@person.last_sign_in_user_agent).to eq 'UA-known'
    expect(MailCarrier).not_to have_received(:deliver_later)
  end

  context '二段階認証を使う人のとき' do
    before do
      @person.start_two_factor_setup!
      @recovery_codes = @person.confirm_two_factor!(ROTP::TOTP.new(@person.two_factor_otp_secret).now)
    end

    def verify(ip:, user_agent:, code:)
      post "http://#{domain}/ja/login/two_factor",
           params: { otp_attempt: code },
           headers: { 'REMOTE_ADDR' => ip, 'HTTP_USER_AGENT' => user_agent }
    end

    it 'パスワードの段階では通知せず、コードを検証したときに 1 通だけ通知する' do
      # 1 回目（同じ端末）: パスワードとコードで完了させる
      login
      expect(response).to have_http_status(:found)
      verify(ip: '203.0.113.10', user_agent: 'UA-known',
             code: ROTP::TOTP.new(@person.reload.two_factor_otp_secret).now)
      expect(@person.reload.sign_in_count).to eq 1
      expect(MailCarrier).not_to have_received(:deliver_later)

      # 2 回目（別の IP・端末）: パスワードだけではまた通知しない
      logout
      login(ip: '198.51.100.20', user_agent: 'UA-other')
      expect(MailCarrier).not_to have_received(:deliver_later)

      # TOTP は同じタイムステップで使い回せないので、2 回目はリカバリーコードで完了する
      verify(ip: '198.51.100.20', user_agent: 'UA-other', code: @recovery_codes.first)

      expect(MailCarrier).to have_received(:deliver_later).once
      expect(@person.reload.last_sign_in_user_agent).to eq 'UA-other'
    end
  end
end
