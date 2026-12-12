# frozen_string_literal: true

require 'spec_helper'

# 属性（メールアドレス・パスワード）変更時の再認証（Issue #152）。
#
# アカウント設定のフォーム（`app/views/settings/account.haml`）は
# `PeopleController#update` に送られる。メールアドレスかパスワードを変えるときは
# `person[current_password]` が必要で、無い・違う場合は何も変更しない。
#
# パスワードを必要としない項目（名前など）は従来どおり変更できる。
describe '属性情報の変更時の再認証', type: :request do
  around do |example|
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = false
    example.run
    ActionController::Base.allow_forgery_protection = original
  end

  let(:domain) { 'account-reauth.custom.org' }

  before do
    @community = FactoryBot.create(:community, domain: domain, use_domain: true,
                                               settings: { 'locales' => ['ja'] })
    # `member_of` を渡してコミュニティ所属を作る（所属が無いと規約同意の判定で
    # 例外になり、ログインが 500 になる）。
    @person = FactoryBot.create(:person, community_id: @community.id,
                                         member_of: @community,
                                         locale: 'ja',
                                         password: 'correct-password')
    login(@person)
    expect(response).to have_http_status(:found)
  end

  def login(person, password: 'correct-password')
    post "http://#{domain}/ja/sessions",
         params: { person: { login: person.username, password: password } }
  end

  def update_person(person, person_params, extra = {})
    patch "http://#{domain}/ja/people/#{person.username}",
          params: { person: person_params, referer_form: 'settings' }.merge(extra)
  end

  describe 'メールアドレスの追加' do
    let(:new_address) { 'added-by-owner@example.com' }
    let(:email_params) { { email_attributes: { address: new_address }, send_notifications: [] } }

    it '現在のパスワードが無ければ追加しない' do
      expect do
        update_person(@person, email_params)
      end.not_to(change { @person.reload.emails.count })

      expect(flash[:error]).to be_present
      expect(@person.emails.pluck(:address)).not_to include(new_address)
    end

    it '現在のパスワードが違えば追加しない' do
      expect do
        update_person(@person, email_params.merge(current_password: 'wrong-password'))
      end.not_to(change { @person.reload.emails.count })

      expect(flash[:error]).to be_present
    end

    it '現在のパスワードが正しければ追加する' do
      expect do
        update_person(@person, email_params.merge(current_password: 'correct-password'))
      end.to change { @person.reload.emails.count }.by(1)

      expect(@person.emails.pluck(:address)).to include(new_address)
    end
  end

  describe 'パスワードの変更' do
    let(:password_params) { { password: 'brand-new-password', password2: 'brand-new-password' } }

    it '現在のパスワードが無ければ変更しない' do
      update_person(@person, password_params)

      expect(@person.reload.valid_password?('correct-password')).to eq true
      expect(flash[:error]).to be_present
    end

    it '現在のパスワードが正しければ変更する' do
      update_person(@person, password_params.merge(current_password: 'correct-password'))

      expect(@person.reload.valid_password?('brand-new-password')).to eq true
    end

    it '現在のパスワードが違えば変更しない' do
      update_person(@person, password_params.merge(current_password: 'wrong-password'))

      expect(@person.reload.valid_password?('correct-password')).to eq true
      expect(@person.reload.valid_password?('brand-new-password')).to eq false
    end
  end

  it 'パスワードを必要としない項目（名前）は現在のパスワード無しで変更できる' do
    update_person(@person, { given_name: 'NewName' })

    expect(@person.reload.given_name).to eq 'NewName'
  end

  it '管理者が他人の属性を変更するときは現在のパスワードを要求しない' do
    admin = FactoryBot.create(:person, community_id: @community.id,
                                       member_of: @community, is_admin: 1,
                                       password: 'admin-password')
    get "http://#{domain}/ja/logout"
    login(admin, password: 'admin-password')

    update_person(@person, { given_name: 'ChangedByAdmin' })

    expect(@person.reload.given_name).to eq 'ChangedByAdmin'
  end
end
