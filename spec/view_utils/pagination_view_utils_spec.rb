require "spec_helper"

# Issue #161: インボックスなどが使うページネーション値の組み立て。
# 利用者指定の per_page は上限付き、page は 1 以上に丸める。
describe PaginationViewUtils do
  it "未指定は既定件数・1 ページ目" do
    expect(described_class.parse_pagination_opts({})).to eq(
      per_page: 30, page: 1, limit: 30, offset: 0
    )
  end

  it "既定件数を呼び出し側が指定できる" do
    expect(described_class.parse_pagination_opts({}, 15)).to include(per_page: 15, limit: 15)
  end

  it "per_page は上限に丸め、limit / offset も丸めた値から計算する" do
    opts = described_class.parse_pagination_opts(per_page: "100000", page: "2")

    expect(opts[:per_page]).to eq(ParamUtils::MAX_PER_PAGE)
    expect(opts[:limit]).to eq(ParamUtils::MAX_PER_PAGE)
    expect(opts[:offset]).to eq(ParamUtils::MAX_PER_PAGE)
  end

  it "page は 1 以上に丸める" do
    expect(described_class.parse_pagination_opts(page: "0")[:page]).to eq(1)
    expect(described_class.parse_pagination_opts(page: "-5")[:page]).to eq(1)
    expect(described_class.parse_pagination_opts(page: "abc")[:page]).to eq(1)
  end
end
