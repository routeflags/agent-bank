# frozen_string_literal: true

require 'spec_helper'

# Issue #206: `/transactions/new`（出品ページの取引開始ボタンが開く画面）が 500 に
# なるのを直したときの回帰 spec。
#
# 原因はコントローラが「出品に紐づく取引プロセス」を前提にしていたこと。
# `TransactionProcess` を持たない出品（`transaction_process_id` が NULL）では、
# `TransactionService::API::Process#get` が「コミュニティの全プロセス」の Array を
# 返すため、`process.process` が Array に対して呼ばれて 500 になっていた。
describe "取引の開始（/transactions/new。Issue #206）", type: :request do
  around do |example|
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = false
    example.run
    ActionController::Base.allow_forgery_protection = original
  end

  before(:all) do
    DatabaseCleaner.start

    @domain = "transactions-new.custom.org"
    @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                               settings: { "locales" => ["ja"] })
    @author = FactoryBot.create(:person, username: "txnewauthor",
                                         community_id: @community.id, member_of: @community)
    @buyer = FactoryBot.create(:person, username: "txnewbuyer",
                                        community_id: @community.id, member_of: @community)
    @free_process = FactoryBot.create(:transaction_process,
                                      community_id: @community.id,
                                      process: "none",
                                      author_is_seller: false)
  end

  after(:all) do
    DatabaseCleaner.clean
  end

  def sign_in(person)
    token = UserService::API::AuthTokens.create_login_token(person.id)[:token]
    get "http://#{@domain}/ja?auth=#{token}"
  end

  describe "決済なし（process: none）の出品" do
    it "取引開始フォームを描画する" do
      listing = FactoryBot.create(:listing, community_id: @community.id,
                                            author: @author,
                                            transaction_process_id: @free_process.id)
      sign_in(@buyer)

      get "http://#{@domain}/ja/transactions/new?listing_id=#{listing.id}"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(listing.title)
    end

    it "フォームから取引を作れる" do
      listing = FactoryBot.create(:listing, community_id: @community.id,
                                            author: @author,
                                            transaction_process_id: @free_process.id)
      sign_in(@buyer)

      expect {
        post "http://#{@domain}#{person_transactions_path(@buyer, listing_id: listing.id)}",
             params: { message: "この出品について相談したいです" }
      }.to change(Transaction, :count).by(1)

      expect(response).to have_http_status(:redirect)
      expect(Transaction.last.starter_id).to eq(@buyer.id)
      expect(Transaction.last.listing_id).to eq(listing.id)
    end
  end

  # `listing_presenter.rb` も nil を許容している（= そういう出品は実在しうる）。
  # 取引を開始できないだけで、500 にする理由はない。
  describe "取引プロセスが無い（transaction_process_id が NULL）出品" do
    it "500 にせずメッセージを出して戻す" do
      listing = FactoryBot.create(:listing, community_id: @community.id,
                                            author: @author,
                                            transaction_process_id: nil)
      sign_in(@buyer)

      expect {
        get "http://#{@domain}/ja/transactions/new?listing_id=#{listing.id}"
      }.not_to change(Transaction, :count)

      expect(response).to have_http_status(:redirect)
      expect(flash[:error]).to be_present
    end
  end
end
