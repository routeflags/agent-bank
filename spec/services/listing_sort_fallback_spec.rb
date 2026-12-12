# frozen_string_literal: true

require "spec_helper"

# Issue #187: `?sort=` が whitelist に無い値のとき `sort_column` が nil を返し、
# `ORDER BY  desc` のような壊れた SQL になって 500 になっていた。
# 未知の値は既定の並び順に落とす（同じ規則を一覧の全箇所で使う）。
describe "一覧の並び順フォールバック" do
  # `order` / `paginate` を受けて自分自身を返す scope。`order` に渡された並び順を
  # 記録する（`Arel.sql(...)` は String のサブクラスなので `to_s` で SQL 文字列に
  # なる）。
  def recording_scope(orders)
    double("scope").tap do |scope|
      allow(scope).to receive(:order) do |arg|
        orders << arg.to_s
        scope
      end
      allow(scope).to receive(:paginate).and_return(scope)
    end
  end

  def unknown_sort
    "bogus"
  end

  describe Listing::ListPresenter do
    let(:orders) { [] }
    let(:scope) { recording_scope(orders) }
    let(:community) { double("community", id: 1, listings: scope) }
    let(:author) { double("person", username: "seller", id: 2) }

    before do
      allow(scope).to receive(:exist).and_return(scope)
      allow(scope).to receive(:includes).and_return(scope)
    end

    def order_for(params)
      described_class.new(community, author, params, true).listings
      orders.last
    end

    it "未知の sort は既定（更新日時）に落とす" do
      expect(order_for(sort: unknown_sort)).to eq("listings.updated_at desc")
    end

    it "whitelist の sort はそのカラムで並べる" do
      expect(order_for(sort: "started")).to eq("listings.created_at desc")
      expect(order_for(sort: "updated")).to eq("listings.updated_at desc")
    end

    it "未指定は既定（更新日時）" do
      expect(order_for({})).to eq("listings.updated_at desc")
    end
  end

  describe Admin::TransactionsService do
    let(:orders) { [] }
    let(:scope) { recording_scope(orders) }
    let(:community) { double("community", id: 1) }
    let(:current_user) { double("person", id: 2) }

    before do
      allow(Transaction).to receive(:exist).and_return(scope)
      allow(scope).to receive(:initialized).and_return(scope)
      allow(scope).to receive(:by_community).and_return(scope)
      allow(scope).to receive(:with_payment_conversation).and_return(scope)
      allow(scope).to receive(:includes).and_return(scope)
      allow(scope).to receive(:with_payment_conversation_latest).and_return(scope)
    end

    def service(params)
      described_class.new(community, params, :html, current_user)
    end

    it "未知の sort は既定（最終メッセージ順）に落とす" do
      expect(scope).to receive(:with_payment_conversation_latest).with("desc").and_return(scope)

      service(sort: unknown_sort).transactions

      expect(orders).to be_empty
    end

    it "whitelist の sort はカラムで並べる" do
      service(sort: "listing").transactions
      expect(orders).to eq(["listings.title desc"])

      service(sort: "started").transactions
      expect(orders.last).to eq("transactions.created_at desc")
    end
  end

  shared_examples "未知の sort を既定の並び順に落とす" do
    it "未知の sort は既定の並び順" do
      expect(order_for(sort: unknown_sort)).to eq(expected_default_order)
    end

    it "未指定も既定の並び順" do
      expect(order_for({})).to eq(expected_default_order)
    end
  end

  describe Admin::TestimonialsService do
    let(:orders) { [] }
    let(:scope) { recording_scope(orders) }
    let(:expected_default_order) { "transactions.created_at desc" }

    def order_for(params)
      service = described_class.new(community: double("community", id: 1), params: params)
      allow(service).to receive(:filtered_scope).and_return(scope)
      service.transactions
      orders.last
    end

    it_behaves_like "未知の sort を既定の並び順に落とす"

    it "whitelist の sort（started）も同じ並び" do
      expect(order_for(sort: "started")).to eq("transactions.created_at desc")
    end
  end

  describe Admin2::TestimonialsService do
    let(:orders) { [] }
    let(:scope) { recording_scope(orders) }
    let(:expected_default_order) { "transactions.created_at desc" }

    def order_for(params)
      service = described_class.new(community: double("community", id: 1), params: params)
      allow(service).to receive(:filtered_scope).and_return(scope)
      service.transactions
      orders.last
    end

    it_behaves_like "未知の sort を既定の並び順に落とす"

    it "whitelist の sort（started）も同じ並び" do
      expect(order_for(sort: "started")).to eq("transactions.created_at desc")
    end
  end

  shared_examples "招待一覧の並び順" do
    it "未知の sort は既定（送信日時）に落とす" do
      expect(order_for(sort: unknown_sort)).to eq("invitations.created_at desc")
    end

    it "whitelist の sort はそのカラムで並べる" do
      expect(order_for(sort: "sent_by")).to start_with("CONCAT(people.given_name, people.family_name) desc")
      expect(order_for(sort: "sent_to")).to start_with("invitations.email desc")
      expect(order_for(sort: "used")).to start_with("invitations.usages_left desc")
    end
  end

  describe Admin::InvitationsService do
    let(:orders) { [] }
    let(:scope) { recording_scope(orders) }

    def order_for(params)
      service = described_class.new(community: double("community", id: 1), params: params)
      allow(service).to receive(:resource_scope).and_return(scope)
      service.invitations
      orders.last
    end

    it_behaves_like "招待一覧の並び順"
  end

  describe Admin2::InvitationsService do
    let(:orders) { [] }
    let(:scope) { recording_scope(orders) }

    def order_for(params)
      service = described_class.new(community: double("community", id: 1), params: params)
      allow(service).to receive(:resource_scope).and_return(scope)
      service.invitations
      orders.last
    end

    it_behaves_like "招待一覧の並び順"
  end
end
