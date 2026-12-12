# frozen_string_literal: true

require 'rails_helper'

# public/system の配信制限（Issue #158）。
#
# アップロード経路の制限（ImageAttachmentValidation）とは別に、public/system に
# 置かれたファイルを拡張子で絞る。ミドルウェア単体の振る舞いと、
# 実際のリクエストで ActionDispatch::Static より先に止まることを確かめる。
RSpec.describe PublicUploadGuard do
  let(:app) { ->(_env) { [200, { 'Content-Type' => 'text/plain' }, ['app']] } }
  let(:guard) { described_class.new(app) }

  describe '#blocked?' do
    it '画像は配信する' do
      expect(guard.blocked?('/system/images/1/original/photo.jpg')).to be(false)
      expect(guard.blocked?('/system/images/1/original/photo.PNG')).to be(false)
      expect(guard.blocked?('/system/images/1/original/photo.webp')).to be(false)
    end

    it '拡張子を持たないファイル（既存の data など）は配信する' do
      expect(guard.blocked?('/system/images/abc123/original/data')).to be(false)
      expect(guard.blocked?('/system/images/1/original/photo')).to be(false)
    end

    it 'ドットで始まる隠しファイルは配信しない' do
      expect(guard.blocked?('/system/images/1/original/.env')).to be(true)
    end

    it '画像以外の拡張子は配信しない' do
      expect(guard.blocked?('/system/images/1/original/backup.sql')).to be(true)
      expect(guard.blocked?('/system/images/1/original/evil.html')).to be(true)
      expect(guard.blocked?('/system/images/1/original/evil.svg')).to be(true)
      expect(guard.blocked?('/system/paperclip_attachments.yml')).to be(true)
    end

    it '拡張子の大小文字を区別しない' do
      expect(guard.blocked?('/system/images/1/original/BACKUP.SQL')).to be(true)
    end

    it 'パーセントエンコードで拡張子を隠しても配信しない' do
      expect(guard.blocked?('/system/images/1/original/backup%2Esql')).to be(true)
    end

    it 'public/system の外は対象外' do
      expect(guard.blocked?('/assets/application.css')).to be(false)
      expect(guard.blocked?('/landing_page/default_hero_background.jpg')).to be(false)
      expect(guard.blocked?('/')).to be(false)
    end
  end

  describe 'ミドルウェアとしての応答' do
    it '拒否したパスには 404 を返し、アプリに渡さない' do
      status, _headers, body = guard.call('PATH_INFO' => '/system/x/evil.sql')

      expect(status).to eq(404)
      expect(body).to eq(['Not Found'])
    end

    it '許可したパスは次のミドルウェアに渡す' do
      status, _headers, body = guard.call('PATH_INFO' => '/system/x/photo.jpg')

      expect(status).to eq(200)
      expect(body).to eq(['app'])
    end
  end
end
