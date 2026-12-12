# frozen_string_literal: true

require "rails_helper"

# 廃止された WYSIWYG（Mercury）は管理画面の静的ページ編集にだけ使う（Issue #197）。
#
# `Mercury::Engine` は `/` にマウントされており、未認証でも vendored gem の
# コントローラ（`render action: "/#{params[:type]}/#{params[:resource]}"`）に
# 到達できていた。マウントに制約を付けて、管理者以外は 404 にする。
RSpec.describe "Mercury エンジンへの到達", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:community) { FactoryBot.create(:community) }

  it "未認証では 404（ルートに一致しない）" do
    get "/mercury/infos/about"

    expect(response).to have_http_status(:not_found)
  end

  it "管理者でないログイン済みの人にも 404" do
    person = FactoryBot.create(:person, community_id: community.id)
    sign_in person

    get "/mercury/infos/about"

    expect(response).to have_http_status(:not_found)
  end
end
