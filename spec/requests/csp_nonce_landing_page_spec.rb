# frozen_string_literal: true

require 'spec_helper'

# Issue #202（第 2 段階）: ランディングページはキャッシュされる HTML なので
# nonce を焼き込まない、という例外を固定する。
#
# この画面の HTML は CLP::Caching でキャッシュされ、次のリクエストに使い回される。
# リクエストごとに変わる nonce を焼き込むと、キャッシュから返した HTML の nonce と
# そのレスポンスのヘッダの nonce が食い違い、強制化後はそのページのインライン
# script がブロックされる。そこでこのコントローラのレスポンスには nonce を入れない
# （nonce が無ければブラウザは unsafe-inline を尊重する）。
#
# なお、第 1 段階で `analytics/_google_analytics_script.haml` を
# `javascript_tag(nonce: true)` に変えたことで、この画面は ActionController::Metal
# 配下で `content_security_policy_nonce` を解決できず 500 になっていた。
# この spec はその回帰も見る。
describe "CSP nonce: ランディングページ（Issue #202）", type: :request do
  before(:all) do
    DatabaseCleaner.start

    @domain = "csp-nonce-lp.custom.org"
    @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                               settings: { "locales" => ["ja"] })
    @community.reload

    10.times { FactoryBot.create(:category, community_id: @community.id) }
    10.times { FactoryBot.create(:listing, community_id: @community.id) }

    structure = JSON.parse(CustomLandingPage::ExampleData::TEMPLATE_STR)
    structure["sections"].each do |section|
      case section["kind"]
      when "categories"
        section["categories"].each_with_index do |c, i|
          c["category"]["id"] = @community.categories.map(&:id)[i]
        end
      when "listings"
        section["listings"].each_with_index do |l, i|
          l["listing"]["id"] = @community.listings.map(&:id)[i]
        end
      end
    end

    CustomLandingPage::LandingPageStore.create_version!(@community.id, 1, JSON.generate(structure))
    CustomLandingPage::LandingPageStore.create_landing_page!(@community.id)
    CustomLandingPage::LandingPageStore.release_version!(@community.id, 1)
  end

  after(:all) do
    DatabaseCleaner.clean
  end

  # 実行されるインライン script の開始タグだけを返す（src 付きと JSON /
  # テンプレート型は除く）。
  def inline_script_tags(body)
    body.scan(/<script\b([^>]*)>/).flatten.reject do |attrs|
      attrs.include?("src=") || attrs =~ /type="(application\/json|text\/template|text\/plain)"/
    end
  end

  it "描画できて（500 にならない）、ヘッダにも HTML にも nonce を入れない" do
    get "http://#{@domain}/"
    expect(response).to have_http_status(:ok)
    expect(controller.controller_name).to eq("landing_page")

    header = response.headers["Content-Security-Policy-Report-Only"]
    expect(header).to be_present
    expect(header).not_to include("nonce-")

    # インライン script は残っている（バンドルへ出すのは別 Issue）。
    inline = inline_script_tags(response.body)
    expect(inline).not_to be_empty
    expect(inline).to all(satisfy { |attrs| !attrs.include?("nonce=") })
  end
end
