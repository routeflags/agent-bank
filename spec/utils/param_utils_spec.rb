require 'spec_helper'

describe ParamUtils do
  it "#throw_if_any_empty" do
    expect{ ParamUtils.throw_if_any_empty({foo: nil}) }.to raise_error(ArgumentError)
    expect{ ParamUtils.throw_if_any_empty({foo: ""}) }.to raise_error(ArgumentError)
    expect{ ParamUtils.throw_if_any_empty({foo: 1 }) }.to_not raise_error
  end

  # Issue #161 / #167: 利用者指定の per_page / page を安全な範囲に丸める共通
  # 規則。管理画面・HTML の一覧はすべてこれを通す。
  describe ".per_page" do
    it "未指定・空・数値でない値は既定値" do
      expect(described_class.per_page(nil, default: 30)).to eq(30)
      expect(described_class.per_page("", default: 30)).to eq(30)
      expect(described_class.per_page("abc", default: 30)).to eq(30)
      expect(described_class.per_page("12abc", default: 30)).to eq(30)
      expect(described_class.per_page(["10"], default: 30)).to eq(30)
    end

    it "数値はそのまま使う" do
      expect(described_class.per_page("50", default: 30)).to eq(50)
      expect(described_class.per_page(50, default: 30)).to eq(50)
    end

    it "0 以下は 1 に丸める" do
      expect(described_class.per_page("0", default: 30)).to eq(1)
      expect(described_class.per_page("-100", default: 30)).to eq(1)
    end

    it "上限を超えたら上限に丸める" do
      expect(described_class.per_page("100000", default: 30)).to eq(described_class::MAX_PER_PAGE)
      expect(described_class.per_page((described_class::MAX_PER_PAGE + 1).to_s, default: 30))
        .to eq(described_class::MAX_PER_PAGE)
    end

    it "max を明示するとその範囲に収める（既定値も max を超えない）" do
      expect(described_class.per_page(nil, default: 10_000, max: 10_000)).to eq(10_000)
      expect(described_class.per_page("20000", default: 10_000, max: 10_000)).to eq(10_000)
      expect(described_class.per_page(nil, default: 10_000)).to eq(described_class::MAX_PER_PAGE)
    end
  end

  describe ".page_number" do
    it "未指定・0 以下・数値でない値は 1 ページ目" do
      expect(described_class.page_number(nil)).to eq(1)
      expect(described_class.page_number("")).to eq(1)
      expect(described_class.page_number("0")).to eq(1)
      expect(described_class.page_number("-3")).to eq(1)
      expect(described_class.page_number(0)).to eq(1)
      expect(described_class.page_number(-3)).to eq(1)
      expect(described_class.page_number("abc")).to eq(1)
      expect(described_class.page_number("12abc")).to eq(1)
      expect(described_class.page_number({"0" => "1"})).to eq(1)
      expect(described_class.page_number(["10"])).to eq(1)
    end

    it "正の数値はそのまま使う" do
      expect(described_class.page_number("3")).to eq(3)
      expect(described_class.page_number(3)).to eq(3)
      expect(described_class.page_number(described_class::MAX_PAGE.to_s)).to eq(described_class::MAX_PAGE)
    end

    # Issue #187: 上限が無いと、1 ページの件数を小さくして OFFSET を深く
    # 掘るリクエストを受け続ける。上限超過は 404 にせず上限へ丸める。
    it "上限を超えたら上限に丸める" do
      expect(described_class.page_number("100000")).to eq(described_class::MAX_PAGE)
      expect(described_class.page_number((described_class::MAX_PAGE + 1).to_s)).to eq(described_class::MAX_PAGE)
      expect(described_class.page_number(described_class::MAX_PAGE + 1000)).to eq(described_class::MAX_PAGE)
    end
  end
end
