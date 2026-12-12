# frozen_string_literal: true

require 'spec_helper'

# OmniAuth が返す画像 URL の検証（Issue #157）。
#
# ここで見るのは「どの URL を通し、どの URL を拒むか」だけ。実際の取得は行わない
# ので HTTP はスタブ不要（`validate` は名前解決しか行わない）。
describe RemoteImageFetcher do
  def unsafe?(url)
    described_class.validate(url)
    false
  rescue RemoteImageFetcher::UnsafeUrlError
    true
  end

  describe '.validate' do
    it '公開アドレスの http(s) URL は通す' do
      uri = described_class.validate('https://8.8.8.8/avatar.jpg')
      expect(uri).to be_a(URI::HTTPS)
      expect(uri.host).to eq('8.8.8.8')
    end

    it 'http も通す' do
      expect { described_class.validate('http://8.8.8.8/avatar.jpg') }.not_to raise_error
    end

    it 'file / ftp / javascript スキームは弾く' do
      expect(unsafe?('file:///etc/passwd')).to eq true
      expect(unsafe?('ftp://example.com/a.jpg')).to eq true
      expect(unsafe?('javascript:alert(1)')).to eq true
    end

    it 'ループバック・プライベート・リンクローカルのアドレスは弾く' do
      # クラウドのメタデータ（169.254.169.254）もここで止まる
      %w[
        http://127.0.0.1/a.jpg
        http://[::1]/a.jpg
        http://10.1.2.3/a.jpg
        http://172.16.0.1/a.jpg
        http://192.168.1.1/a.jpg
        http://169.254.169.254/latest/meta-data/
        http://0.0.0.0/a.jpg
      ].each do |url|
        expect(unsafe?(url)).to eq(true), "expected #{url} to be rejected"
      end
    end

    it 'localhost のようなループバックに解決するホスト名も弾く' do
      expect(unsafe?('http://localhost/a.jpg')).to eq true
    end

    it '空文字や壊れた URL は弾く' do
      expect(unsafe?('')).to eq true
      expect(unsafe?(nil)).to eq true
      expect(unsafe?('http://')).to eq true
    end

    it '資格情報付きの URL は弾く' do
      expect(unsafe?('https://user:pass@8.8.8.8/a.jpg')).to eq true
    end
  end

  describe 'Person#picture_from_url' do
    it '空の URL では取得せず false を返す' do
      person = Person.new
      expect(person.picture_from_url(nil)).to eq false
      expect(person.picture_from_url('')).to eq false
    end

    it '検証を通らない URL では UnsafeUrlError を投げる（画像は保存しない）' do
      person = Person.new
      expect { person.picture_from_url('file:///etc/passwd') }
        .to raise_error(RemoteImageFetcher::UnsafeUrlError)
      expect(person.image_file_name).to be_nil
    end
  end
end
