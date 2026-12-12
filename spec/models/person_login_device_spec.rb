# frozen_string_literal: true

require 'spec_helper'

# ログイン端末の記録と、前回からの変化の判定（Issue #152）。
#
# 判定は「前回のログインと IP か User-Agent が違うか」。IP は Devise の
# :trackable が持つ値を使い、User-Agent は people.last_sign_in_user_agent を使う。
#
# `app/models/person/concerns` は autoload のルートに追加されているため
# （config/application.rb）、concern は `LoginDevice` として解決される。
describe LoginDevice, type: :model do
  let(:person) { FactoryBot.create(:person) }

  # 前回のログインの記録を用意する（Devise が sign_in 時に書く値と同じ形）。
  def previous_login(sign_in_count: 2, ip: '203.0.113.10', user_agent: 'UA-previous')
    person.update_columns(
      sign_in_count: sign_in_count,
      current_sign_in_ip: ip,
      last_sign_in_ip: ip,
      last_sign_in_user_agent: user_agent
    )
  end

  describe '#sign_in_from_new_device?' do
    it '初回ログインでは新しい端末と判定しない（比べる相手がない）' do
      person.update_columns(sign_in_count: 1, current_sign_in_ip: '203.0.113.10',
                            last_sign_in_ip: '203.0.113.10', last_sign_in_user_agent: nil)

      expect(person.sign_in_from_new_device?('UA-any')).to eq false
    end

    it '同じ IP・同じ User-Agent なら新しい端末と判定しない' do
      previous_login

      expect(person.sign_in_from_new_device?('UA-previous')).to eq false
    end

    it 'IP が変われば新しい端末と判定する' do
      previous_login
      person.update_columns(current_sign_in_ip: '198.51.100.20', last_sign_in_ip: '203.0.113.10')

      expect(person.sign_in_from_new_device?('UA-previous')).to eq true
    end

    it 'User-Agent が変われば新しい端末と判定する' do
      previous_login

      expect(person.sign_in_from_new_device?('UA-new')).to eq true
    end

    it '前回の User-Agent が未記録なら判定しない（記録が無いことを根拠にしない）' do
      previous_login(user_agent: nil)

      expect(person.sign_in_from_new_device?('UA-any')).to eq false
    end

    it 'User-Agent が nil でも例外にしない' do
      previous_login

      expect { person.sign_in_from_new_device?(nil) }.not_to raise_error
    end
  end

  describe '#record_sign_in_user_agent!' do
    it '今回の User-Agent を記録する' do
      person.record_sign_in_user_agent!('UA-current')

      expect(person.reload.last_sign_in_user_agent).to eq 'UA-current'
    end

    it '列の長さ（255 字）に切り詰める' do
      person.record_sign_in_user_agent!('a' * 400)

      expect(person.reload.last_sign_in_user_agent.length).to eq described_class::MAX_USER_AGENT_LENGTH
    end

    it '空の User-Agent は nil として記録する' do
      person.record_sign_in_user_agent!('')

      expect(person.reload.last_sign_in_user_agent).to eq nil
    end

    it 'updated_at を動かさない（ログインだけで更新日時を変えない）' do
      original = person.updated_at

      person.record_sign_in_user_agent!('UA-current')

      expect(person.reload.updated_at).to eq original
    end
  end
end
