# frozen_string_literal: true

require 'spec_helper'

# 管理者の二段階認証必須化の方針（Issue #190）。
#
# 画面を描画せずに判定だけを確かめる（管理画面の入口での実際の振る舞いは
# spec/requests/admin_two_factor_enforcement_spec.rb）。
describe AdminTwoFactorPolicy do
  let(:community) { FactoryBot.create(:community) }

  def person(**attrs)
    FactoryBot.create(:person, community_id: community.id, member_of: community, **attrs)
  end

  describe '.enforced?' do
    it '未設定なら有効' do
      expect(described_class.enforced?(nil)).to eq true
      expect(described_class.enforced?('')).to eq true
    end

    it 'off / 0 / false / no（大文字小文字を問わない）で無効' do
      %w[off OFF 0 false FALSE no No].each do |value|
        expect(described_class.enforced?(value)).to eq false
      end
    end

    it 'on などそれ以外の値では有効のまま' do
      expect(described_class.enforced?('on')).to eq true
    end
  end

  describe '.required?' do
    it 'マーケットプレイス全体の管理者（is_admin）で未設定なら必要' do
      admin = person(is_admin: 1)

      expect(described_class.required?(admin, community)).to eq true
    end

    it 'コミュニティの管理者（membership.admin）で未設定なら必要' do
      admin = FactoryBot.create(:person, community_id: community.id,
                                         member_of: community, member_is_admin: true)

      expect(described_class.required?(admin, community)).to eq true
    end

    it 'すでに設定済みなら不要' do
      admin = person(is_admin: 1)
      admin.start_two_factor_setup!
      admin.confirm_two_factor!(ROTP::TOTP.new(admin.two_factor_otp_secret).now)

      expect(described_class.required?(admin, community)).to eq false
    end

    it '通常ユーザーには求めない' do
      expect(described_class.required?(person, community)).to eq false
    end

    it '未ログイン（nil）には求めない' do
      expect(described_class.required?(nil, community)).to eq false
    end

    it 'コミュニティが無い場合は is_admin だけを見る' do
      admin = person(is_admin: 1)
      user = person

      expect(described_class.required?(admin, nil)).to eq true
      expect(described_class.required?(user, nil)).to eq false
    end

    it 'ADMIN_TWO_FACTOR_ENFORCEMENT=off なら誰にも求めない' do
      admin = person(is_admin: 1)

      with_env('ADMIN_TWO_FACTOR_ENFORCEMENT' => 'off') do
        expect(described_class.required?(admin, community)).to eq false
      end
    end
  end
end
