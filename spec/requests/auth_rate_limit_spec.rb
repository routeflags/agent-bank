# frozen_string_literal: true

require 'spec_helper'

# 会員登録・パスワード再設定・二段階認証コードの入力に対するレート制限
# （config/initializers/rack_attack.rb、Issue #152）の実効性テスト。
#
# テスト環境では `Rack::Attack.enabled = false` が既定なので、この describe の
# 中だけで明示的に有効化し、終了時に元に戻す
# （spec/requests/admin_rate_limit_spec.rb と同じやり方）。
describe '資格情報を扱う入口のレート制限（rack-attack）', type: :request do
  around do |example|
    previous = Rack::Attack.enabled
    Rack::Attack.enabled = true
    clear_rack_attack_cache
    example.run
  ensure
    clear_rack_attack_cache
    Rack::Attack.enabled = previous
  end

  before do
    @domain = 'auth-throttle.custom.org'
    FactoryBot.create(:community, domain: @domain, use_domain: true,
                                  settings: { 'locales' => ['ja'] })
  end

  def clear_rack_attack_cache
    Rack::Attack.cache.store.delete_matched(/rack::attack/)
  end

  # 上限回まではアプリまで届き、上限 + 1 回目で 429 になることを確かめる。
  def expect_throttled(limit, &request)
    Array.new(limit) { request.call }
    expect(response.status).not_to eq 429

    request.call
    expect(response.status).to eq 429
  end

  describe '会員登録（POST /ja/people）' do
    def signup
      # ハニーポット（input_again）を踏ませて、アカウントを作らずに入口だけ叩く
      post "http://#{@domain}/ja/people",
           params: { person: { input_again: '1' } }
    end

    it '上限を超えると 429 になる' do
      expect_throttled(Rack::Attack::SIGNUP_LIMIT) { signup }
    end

    it 'ログイン試行の制限（session/ip）とは独立している' do
      Rack::Attack::SIGNUP_LIMIT.times { signup }
      post "http://#{@domain}/ja/people", params: { person: { input_again: '1' } }
      expect(response.status).to eq 429

      post "http://#{@domain}/ja/sessions",
           params: { person: { login: 'nobody', password: 'wrong' } }
      expect(response.status).not_to eq 429
    end
  end

  describe 'パスワード再設定の要求' do
    it 'ログイン画面の「パスワードをお忘れですか」（/sessions/request_new_password）' do
      expect_throttled(Rack::Attack::PASSWORD_RESET_LIMIT) do
        post "http://#{@domain}/ja/sessions/request_new_password",
             params: { email: 'nobody@example.com' }
      end
    end

    it 'Devise の再設定経路（/people/password）も同じ枠で数える' do
      Rack::Attack::PASSWORD_RESET_LIMIT.times do
        post "http://#{@domain}/ja/people/password",
             params: { person: { email: 'nobody@example.com' } }
      end

      post "http://#{@domain}/ja/people/password",
           params: { person: { email: 'nobody@example.com' } }
      expect(response.status).to eq 429
    end
  end

  describe '二段階認証のコード入力（POST /ja/login/two_factor）' do
    it '上限を超えると 429 になる' do
      expect_throttled(Rack::Attack::TWO_FACTOR_LIMIT) do
        post "http://#{@domain}/ja/login/two_factor", params: { otp_attempt: '000000' }
      end
    end
  end
end
