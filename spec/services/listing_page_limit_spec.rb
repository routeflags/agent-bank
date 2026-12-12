# frozen_string_literal: true

require "spec_helper"

# Issue #187: 一覧系の `?page=` は 1〜`ParamUtils::MAX_PAGE` に丸める。
#
# ここでは実際の ActiveRecord のクエリを流し、上限超過のページがエラーに
# ならず空のページになること、未知の `?sort=` で ORDER BY が壊れないことを
# 確認する（丸めの規則そのものは `ParamUtils` の単体テスト）。
describe "一覧の page 上限と sort フォールバック" do
  let(:community) { FactoryBot.create(:community) }

  # 上限を超えるページは空。404 にせず、ページ番号は上限に丸める。
  def expect_capped_page(collection)
    expect(collection.to_a).to be_empty
    expect(collection.current_page).to eq(ParamUtils::MAX_PAGE)
  end

  describe Listing::ListPresenter do
    let(:seller) do
      FactoryBot.create(:person, community_id: community.id, member_of: community)
    end
    let(:category) { FactoryBot.create(:category, community: community) }

    before do
      3.times do |i|
        FactoryBot.create(:listing, community_id: community.id,
                                    category: category,
                                    author: seller,
                                    title: "Presenter listing #{i}")
      end
    end

    def listings_for(params)
      described_class.new(community, seller, params, false).listings
    end

    it "上限内のページは出品を返す" do
      expect(listings_for({}).size).to eq(3)
    end

    it "page=100000 は空のページ（上限に丸める）" do
      expect_capped_page(listings_for(page: "100000"))
    end

    it "未知の sort でも一覧を返す" do
      expect(listings_for(sort: "bogus").size).to eq(3)
    end
  end

  shared_examples "招待一覧" do
    let(:inviter) do
      FactoryBot.create(:person, community_id: community.id, member_of: community,
                                 member_is_admin: true)
    end

    before do
      3.times do |i|
        FactoryBot.create(:invitation, community: community, inviter: inviter,
                                       email: "invite-#{i}@example.com")
      end
    end

    def invitations_for(params)
      described_class.new(community: community, params: params).invitations
    end

    it "未知の sort でも一覧を返す（ORDER BY が壊れない）" do
      expect(invitations_for(sort: "bogus").size).to eq(3)
    end

    it "whitelist の sort はそのカラムで並べる" do
      emails = invitations_for(sort: "sent_to", direction: "asc").map(&:email)
      expect(emails).to eq(emails.sort)
    end

    it "page=100000 は空のページ（上限に丸める）" do
      expect_capped_page(invitations_for(page: "100000"))
    end
  end

  describe Admin::InvitationsService do
    it_behaves_like "招待一覧"
  end

  describe Admin2::InvitationsService do
    it_behaves_like "招待一覧"
  end

  describe Admin::TransactionsService do
    let(:current_user) do
      FactoryBot.create(:person, community_id: community.id, member_of: community)
    end

    def transactions_for(params)
      described_class.new(community, params, :html, current_user).transactions
    end

    it "未知の sort でも一覧を返す（ORDER BY が壊れない）" do
      expect(transactions_for(sort: "bogus").to_a).to be_empty
    end

    it "page=100000 は空のページ（上限に丸める）" do
      expect_capped_page(transactions_for(page: "100000"))
    end
  end

  shared_examples "レビュー一覧（取引の一覧）" do
    def transactions_for(params)
      described_class.new(community: community, params: params).transactions
    end

    it "未知の sort でも一覧を返す（ORDER BY が壊れない）" do
      expect(transactions_for(sort: "bogus").to_a).to be_empty
    end

    it "page=100000 は空のページ（上限に丸める）" do
      expect_capped_page(transactions_for(page: "100000"))
    end
  end

  describe Admin::TestimonialsService do
    it_behaves_like "レビュー一覧（取引の一覧）"
  end

  describe Admin2::TestimonialsService do
    it_behaves_like "レビュー一覧（取引の一覧）"
  end

  shared_examples "会話一覧" do
    def conversations_for(params)
      described_class.new(community: community, params: params).conversations
    end

    it "page=100000 は空のページ（上限に丸める）" do
      expect_capped_page(conversations_for(page: "100000"))
    end

    it "未知の sort でも一覧を返す" do
      expect(conversations_for(sort: "bogus").to_a).to be_empty
    end
  end

  describe Admin::ConversationsService do
    it_behaves_like "会話一覧"
  end

  describe Admin2::ConversationsService do
    it_behaves_like "会話一覧"
  end

  shared_examples "会員一覧" do
    let(:current_user) do
      FactoryBot.create(:person, community_id: community.id, member_of: community,
                                 member_is_admin: true)
    end

    def memberships_for(params)
      described_class.new(community: community, params: params, current_user: current_user).memberships
    end

    it "page=100000 は空のページ（上限に丸める）" do
      expect_capped_page(memberships_for(page: "100000"))
    end

    it "未知の sort でも一覧を返す" do
      expect(memberships_for(sort: "bogus").to_a.size).to eq(1)
    end
  end

  describe Admin::Communities::MembershipService do
    it_behaves_like "会員一覧"
  end

  describe Admin2::MembershipService do
    it_behaves_like "会員一覧"
  end
end
