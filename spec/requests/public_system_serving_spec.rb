# frozen_string_literal: true

require 'rails_helper'

# public/system の配信制限が実際のリクエストで効いていること（Issue #158）。
#
# ミドルウェア単体の振る舞いは spec/middleware/public_upload_guard_spec.rb。
# ここでは ActionDispatch::Static より先に止まること（= 画像以外は配信されない）
# を確かめる。test 環境は public_file_server.enabled = true。
RSpec.describe "public/system の配信制限", type: :request do
  let(:root) { Rails.root.join('public/system/public_upload_guard_request_spec') }

  before do
    FileUtils.mkdir_p(root)
    File.binwrite(root.join('photo.png'), "\x89PNG\r\n\x1a\n")
    File.write(root.join('backup.sql'), 'select 1')
    File.write(root.join('evil.html'), '<script>alert(1)</script>')
  end

  after { FileUtils.rm_rf(root) }

  it '画像は配信される' do
    get '/system/public_upload_guard_request_spec/photo.png'

    expect(response).to have_http_status(:ok)
  end

  it '拡張子が画像でないファイルは 404 になる' do
    get '/system/public_upload_guard_request_spec/backup.sql'

    expect(response).to have_http_status(:not_found)
  end

  it 'HTML は 404 になる' do
    get '/system/public_upload_guard_request_spec/evil.html'

    expect(response).to have_http_status(:not_found)
  end
end
