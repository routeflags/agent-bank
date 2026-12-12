# frozen_string_literal: true

require 'spec_helper'

# Devise の :lockable によるアカウントロック（Issue #120）
#
# - 連続失敗 10 回でロック（config.maximum_attempts）
# - ロックは 30 分で自動解除（config.unlock_in）
# - 対象は管理者だけでなく全ユーザー（同じ people テーブルを使うため）
describe Person, 'ログインのロックアウト' do
  let(:person) { FactoryBot.create(:person, password: 'correct-password') }

  # Devise の DatabaseAuthenticatable ストラテジが行う検証と同じ呼び出し。
  # 戻り値が false ならログイン失敗として扱われる。
  def authenticate(candidate, password)
    candidate.valid_for_authentication? { candidate.valid_password?(password) }
  end

  def fail_login(person, times)
    times.times { expect(authenticate(person, 'wrong-password')).to eq false }
  end

  it '10 回目の失敗でロックされる（9 回まではロックされない）' do
    fail_login(person, 9)
    expect(person.reload.access_locked?).to eq false
    expect(person.failed_attempts).to eq 9

    expect(authenticate(person, 'wrong-password')).to eq false

    expect(person.reload.access_locked?).to eq true
    expect(person.failed_attempts).to eq 10
    expect(person.locked_at).to be_present
  end

  it '失敗回数は正しいパスワードでもリセットされない（ロック中は認証できない）' do
    fail_login(person, 10)
    expect(person.reload.access_locked?).to eq true

    expect(authenticate(person, 'correct-password')).to eq false
    expect(person.reload.access_locked?).to eq true
  end

  it 'ロック中の失敗はロック期限を延ばさない（試行し続けても 30 分で解除される）' do
    fail_login(person, 10)
    locked_at = person.reload.locked_at
    expect(locked_at).to be_present

    Timecop.travel(10.minutes) do
      expect(authenticate(person, 'wrong-password')).to eq false
      expect(person.reload.locked_at).to eq locked_at
    end
  end

  it 'ロックは 30 分の経過で自動解除される' do
    fail_login(person, 10)
    expect(person.reload.access_locked?).to eq true

    Timecop.travel(29.minutes) do
      expect(person.reload.access_locked?).to eq true
      expect(authenticate(person, 'correct-password')).to eq false
    end

    Timecop.travel(31.minutes) do
      expect(person.reload.access_locked?).to eq false
      expect(authenticate(person, 'correct-password')).to eq true
    end
  end

  it 'unlock_access! で即時解除できる（運用上の手動解除）' do
    fail_login(person, 10)
    expect(person.reload.access_locked?).to eq true

    person.unlock_access!

    expect(person.reload.access_locked?).to eq false
    expect(person.failed_attempts).to eq 0
    expect(authenticate(person, 'correct-password')).to eq true
  end

  it '管理者以外のユーザーも同じルールでロックされる' do
    member = FactoryBot.create(:person, password: 'member-password')
    expect(member.is_admin.to_i).to eq 0

    fail_login(member, 10)

    expect(member.reload.access_locked?).to eq true
    expect(authenticate(member, 'member-password')).to eq false
  end
end
