require "spec_helper"

# Issue #161: プロフィールの出品一覧。
#
# 既定は「全部出す」（10000 件）だが、利用者指定の `?per_page=` でそれを
# 超えて検索サービスに渡せないことを固定する。
describe ListingsPersonPresenter do
  let(:community) { double("community", id: 1) }
  let(:current_user) { double("person", id: 9) }
  let(:person) { double("person", id: 2) }
  let(:search_api) { double("search_api") }
  let(:search_calls) { [] }

  before do
    allow(Person).to receive(:find_by!).and_return(person)
    allow(FeatureFlagHelper).to receive(:search_engine).and_return(:database)
    allow(ListingIndexViewUtils).to receive(:to_struct).and_return(double("struct"))
    allow(ListingIndexService::API::API).to receive(:listings).and_return(search_api)
    allow(search_api).to receive(:search) do |args|
      search_calls << args
      Result::Success.new({ count: 0, listings: [] })
    end
  end

  def per_page_for(params)
    described_class.new(community, current_user, "seller", params)
    search_calls.last[:search][:per_page]
  end

  it "未指定はプロフィールの既定件数（全部出す）" do
    expect(per_page_for({})).to eq(ListingsPersonPresenter::PER_PAGE)
  end

  it "既定件数を超える指定は既定件数に丸める" do
    expect(per_page_for(per_page: "1000000")).to eq(ListingsPersonPresenter::PER_PAGE)
  end

  it "既定件数よリ小さい指定はそのまま使う" do
    expect(per_page_for(per_page: "50")).to eq(50)
  end
end
