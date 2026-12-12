# frozen_string_literal: true

require 'spec_helper'

# 管理者の二段階認証（TOTP）必須化（Issue #190）。
#
# 方針: 未設定の管理者はログインはできるが、管理画面（/admin）を開くと
# `/settings/two_factor/setup` へ送られる。設定を終えるまで管理画面は使えない。
# 一般画面はブロックしない（副作用を管理画面の入口だけに閉じる。判断の記録は
# documents/guides/security_hardening.md）。
describe '管理者の二段階認証の必須化', type: :request do
  # 画面の描画（200）を確かめる例は、webpack のビルド成果物が無い環境では
  # アセット解決で 500 になるためスキップする（spec/support/webpack_assets.rb）。
  # 強制の判定そのものは spec/services/admin_two_factor_policy_spec.rb が見る。
  def self.needs_webpack_assets
    before do
      skip 'webpack ビルド成果物（app/assets/webpack）が無いため' unless webpack_assets_available?
    end
  end

  around do |example|
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = false
    # request spec の既定は「強制しない」（spec/support/admin_two_factor_enforcement.rb）。
    # この spec は本番の既定（有効）で確かめる。
    with_env(AdminTwoFactorPolicy::ENV_KEY => 'on') { example.run }
    ActionController::Base.allow_forgery_protection = original
  end

  before do
    @domain = 'admin-two-factor.custom.org'
    @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                               settings: { 'locales' => ['ja'] })
  end

  def admin_path
    "http://#{@domain}/ja/admin/general/privacy"
  end

  def sign_in(person)
    token = UserService::API::AuthTokens.create_login_token(person.id)[:token]
    get "http://#{@domain}/ja?auth=#{token}"
  end

  def create_admin(**attrs)
    FactoryBot.create(:person, community_id: @community.id, member_of: @community,
                               locale: 'ja', is_admin: 1, **attrs)
  end

  def enable_two_factor(person)
    person.start_two_factor_setup!
    person.confirm_two_factor!(ROTP::TOTP.new(person.two_factor_otp_secret).now)
  end

  def setup_path_for(person)
    "http://#{@domain}/ja/#{person.username}/settings/two_factor/setup"
  end

  context '管理者が二段階認証を未設定のとき' do
    before { @admin = create_admin }

    it '管理画面を開くと設定画面へ送られる' do
      sign_in(@admin)

      get admin_path

      expect(response).to have_http_status(:found)
      expect(response.location).to eq setup_path_for(@admin)
      expect(flash[:notice]).to be_present
    end

    context '一般画面' do
      needs_webpack_assets

      it 'ブロックされない' do
        sign_in(@admin)

        get "http://#{@domain}/ja"

        expect(response).to have_http_status(:ok)
      end
    end

    it '設定を始めると QR の画面が出る（設定を続けられる）' do
      sign_in(@admin)

      get setup_path_for(@admin)
      expect(response).to have_http_status(:found)
      expect(@admin.reload.two_factor_setup_in_progress?).to eq true
    end

    it '設定を完了すると二段階認証が有効になり、管理画面を開けるようになる' do
      sign_in(@admin)
      get setup_path_for(@admin)

      code = ROTP::TOTP.new(@admin.reload.two_factor_otp_secret).now
      post "http://#{@domain}/ja/#{@admin.username}/settings/two_factor/confirm",
           params: { otp_attempt: code }
      expect(@admin.reload.two_factor_enabled?).to eq true

      skip 'webpack ビルド成果物（app/assets/webpack）が無いため' unless webpack_assets_available?
      get admin_path
      expect(response).to have_http_status(:ok)
    end

    context 'ADMIN_TWO_FACTOR_ENFORCEMENT=off のとき' do
      needs_webpack_assets

      it '強制しない（復旧用のバイパス）' do
        with_env('ADMIN_TWO_FACTOR_ENFORCEMENT' => 'off') do
          sign_in(@admin)

          get admin_path

          expect(response).to have_http_status(:ok)
        end
      end
    end
  end

  context '管理者が二段階認証を設定済みのとき' do
    before do
      @admin = create_admin
      enable_two_factor(@admin)
    end

    it '設定画面へは送られない' do
      sign_in(@admin)

      get admin_path

      expect(response.location).not_to eq setup_path_for(@admin)
    end

    context '管理画面' do
      needs_webpack_assets

      it '開ける' do
        sign_in(@admin)

        get admin_path

        expect(response).to have_http_status(:ok)
      end
    end
  end

  context '通常ユーザーのとき' do
    before do
      @person = FactoryBot.create(:person, community_id: @community.id,
                                           member_of: @community, locale: 'ja')
    end

    it '二段階認証を未設定でも設定画面へは送らない（従来どおり管理者権限で拒否）' do
      sign_in(@person)

      get admin_path

      expect(response).to have_http_status(:found)
      expect(response.location).not_to eq setup_path_for(@person)
    end

    context '一般画面' do
      needs_webpack_assets

      it 'そのまま見られる' do
        sign_in(@person)

        get "http://#{@domain}/ja"

        expect(response).to have_http_status(:ok)
      end
    end
  end
end
