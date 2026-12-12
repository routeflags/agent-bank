require "spec_helper"

# Issue #161: フィード（一覧の代替表示）も利用者指定の `?per_page=` を
# 上限付きで受ける。
describe ListingsFeedPresenter do
  let(:categories) { double("categories", find_by_id: nil) }
  let(:community) do
    double("community",
           id: 1,
           private: false,
           categories: categories,
           name_with_separator: "Marketplace")
  end
  let(:search_api) { double("search_api") }
  let(:search_calls) { [] }

  before do
    allow(FeatureFlagHelper).to receive(:search_engine).and_return(:database)
    allow(ListingIndexService::API::API).to receive(:listings).and_return(search_api)
    allow(search_api).to receive(:search) do |args|
      search_calls << args
      Result::Success.new({ count: 0, listings: [] })
    end
  end

  def per_page_for(params)
    described_class.new(community, [], [], params)
    search_calls.last[:search][:per_page]
  end

  it "未指定は既定件数" do
    expect(per_page_for({})).to eq(50)
  end

  it "上限を超える指定は上限に丸める" do
    expect(per_page_for(per_page: "100000")).to eq(ParamUtils::MAX_PER_PAGE)
  end

  it "数値でない値は既定件数" do
    expect(per_page_for(per_page: "all")).to eq(50)
  end
end
