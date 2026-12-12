require "spec_helper"

# Issue #167: 管理画面の取引一覧も `?per_page=` を上限付きで受ける。
#
# `params[:per_page]` をそのまま `paginate` に渡していたため、利用者が任意の
# 件数を要求できた。丸めの規則は `ParamUtils.per_page`（管理画面・HTML の一覧
# で共通）。
describe Admin::TransactionsService do
  let(:community) { double("community", id: 1) }
  let(:current_user) { double("person", id: 2) }
  let(:scope) { double("scope") }
  let(:paginate_args) { [] }

  before do
    allow(Transaction).to receive(:exist).and_return(scope)
    allow(scope).to receive(:initialized).and_return(scope)
    allow(scope).to receive(:by_community).and_return(scope)
    allow(scope).to receive(:with_payment_conversation_latest).and_return(scope)
    allow(scope).to receive(:for_csv_export).and_return(scope)
    allow(scope).to receive(:paginate) do |args|
      paginate_args << args
      scope
    end
  end

  # 実際に `paginate` へ渡された per_page を返す。
  def per_page_for(params, default_per_page = Admin::TransactionsService::PER_PAGE)
    described_class.new(community, params, :html, current_user, false, default_per_page).transactions
    paginate_args.last[:per_page]
  end

  it "未指定は既定件数" do
    expect(per_page_for({})).to eq(Admin::TransactionsService::PER_PAGE)
  end

  it "既定件数を呼び出し側が指定できる（管理画面 v2 は 100）" do
    expect(per_page_for({}, 100)).to eq(100)
  end

  it "上限を超える指定は上限に丸める" do
    expect(per_page_for(per_page: "100000")).to eq(ParamUtils::MAX_PER_PAGE)
    expect(per_page_for({ per_page: "100000" }, 100)).to eq(ParamUtils::MAX_PER_PAGE)
  end

  it "0 以下は 1 件に丸める" do
    expect(per_page_for(per_page: "0")).to eq(1)
  end

  it "数値でない値は既定件数" do
    expect(per_page_for(per_page: "all")).to eq(Admin::TransactionsService::PER_PAGE)
  end
end
