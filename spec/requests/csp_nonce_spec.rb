# frozen_string_literal: true

require 'spec_helper'

# Issue #202: CSP の nonce 化（第 1 段階）の検証。
#
# `config.content_security_policy_nonce_generator` を入れて、変換済みのページが
# (1) 今も描画できること、(2) ヘッダの nonce とインライン script の nonce が
# 一致すること、(3) ポリシーは Report-Only（強制へ未切替）であることを確かめる。
#
# 対象は変換済みの 4 ページ（トップ、一覧、出品詳細、ログイン）。
# この 4 ページでは、実行されるインライン `<script>` はすべて nonce を持つ。
describe "CSP の nonce（Issue #202）", type: :request do
  before(:all) do
    DatabaseCleaner.start

    @domain = "csp-nonce.custom.org"
    @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                               settings: { "locales" => ["ja"] })
    @community.reload
    @person = FactoryBot.create(:person, username: "cspnonce", community_id: @community.id)
    FactoryBot.create(:community_membership, person: @person, community: @community)
    @listing = FactoryBot.create(:listing, community_id: @community.id)
  end

  after(:all) do
    DatabaseCleaner.clean
  end

  def path_for(name)
    case name
    when :home then "/ja/"
    when :browse then "/ja/browse"
    when :listing then "/ja/listings/#{@listing.id}"
    when :login then "/ja/login"
    end
  end

  # 実行されるインライン script の開始タグだけを返す（JSON / テンプレートは除く）。
  def inline_script_tags(body)
    body.scan(/<script\b([^>]*)>/).flatten.reject do |attrs|
      attrs.include?("src=") || attrs =~ /type="(application\/json|text\/template|text\/plain)"/
    end
  end

  def nonces_in(tags)
    tags.map { |attrs| attrs[/\bnonce="([^"]+)"/, 1] }
  end

  [:home, :browse, :listing, :login].each do |name|
    it "#{name} ページでヘッダの nonce とインライン script の nonce が一致する" do
      get "http://#{@domain}#{path_for(name)}"
      expect(response).to have_http_status(:ok)

      header = response.headers["Content-Security-Policy-Report-Only"]
      expect(header).to be_present
      header_nonce = header[/'nonce-([^']+)'/, 1]
      expect(header_nonce).to be_present

      tags = inline_script_tags(response.body)
      expect(tags).not_to be_empty
      expect(nonces_in(tags)).to all(eq(header_nonce))
    end
  end

  it "nonce はリクエストごとに変わる" do
    get "http://#{@domain}/ja/"
    first = response.headers["Content-Security-Policy-Report-Only"][/'nonce-([^']+)'/, 1]

    get "http://#{@domain}/ja/"
    second = response.headers["Content-Security-Policy-Report-Only"][/'nonce-([^']+)'/, 1]

    expect(first).to be_present
    expect(second).to be_present
    expect(first).not_to eq(second)
  end

  it "ポリシーは Report-Only のままで、unsafe-eval を外している（#202 最終段階）" do
    get "http://#{@domain}/ja/"

    # 強制ヘッダは出さない（強制化は 1 週間の違反観測の後）。
    expect(response.headers["Content-Security-Policy"]).to be_nil

    header = response.headers["Content-Security-Policy-Report-Only"]
    # `unsafe-eval` は外した。`unsafe-inline` はランディングページ（nonce なし）
    # と管理画面のカスタムスクリプトのために残す。
    expect(header).to include("script-src 'self' 'unsafe-inline'")
    expect(header).not_to include("unsafe-eval")
    expect(header).to include("style-src 'self' 'unsafe-inline'")
    expect(header).to include("form-action 'self'")
    expect(header).to include("report-uri /csp-report")
  end
end
