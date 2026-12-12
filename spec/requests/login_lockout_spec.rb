# frozen_string_literal: true

require 'spec_helper'

# ログイン導線（POST /ja/sessions）でのロックアウトを確かめる（Issue #120）。
#
# モデル単位の振る舞いは spec/models/person_lockable_spec.rb が見る。
# ここでは「ログインを 10 回失敗すると、正しいパスワードでもログインできない」
# ことと、「成功すると失敗回数がリセットされる」ことをログインの入口から確認する。
#
# ロック中も画面には従来と同じ「ログインに失敗しました」が返るので、応答の
# ステータスではなくセッション・DB の状態で判定する。
describe 'ログインのロックアウト', type: :request do
  before do
    @domain = 'lockout.custom.org'
    @community = FactoryBot.create(:community,
                                   domain: @domain,
                                   use_domain: true,
                                   settings: { 'locales' => ['ja'] })
    @person = FactoryBot.create(:person, community_id: @community.id,
                                         password: 'correct-password')
  end

  def login(password)
    post "http://#{@domain}/ja/sessions",
         params: { person: { login: @person.username, password: password } }
  end

  it '10 回失敗するとロックされ、正しいパスワードでもログインできない' do
    9.times { login('wrong-password') }
    expect(@person.reload.access_locked?).to eq false
    expect(@person.failed_attempts).to eq 9

    login('wrong-password')
    expect(@person.reload.access_locked?).to eq true

    login('correct-password')
    expect(@person.reload.sign_in_count).to eq 0
    expect(@person.last_sign_in_at).to be_nil
  end

  it 'ログインに成功すると失敗回数が 0 に戻る' do
    3.times { login('wrong-password') }
    expect(@person.reload.failed_attempts).to eq 3

    login('correct-password')
    @person.reload
    expect(@person.failed_attempts).to eq 0
    expect(@person.sign_in_count).to eq 1
  end
end
