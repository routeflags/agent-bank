require "spec_helper"

# Issue #167: 管理画面（v2）の会話一覧も `?per_page=` を上限付きで受ける。
describe Admin2::ConversationsService do
  let(:community) { double("community", id: 1) }
  let(:scope) { double("scope") }
  let(:paginate_args) { [] }

  before do
    allow(Conversation).to receive(:non_payment_or_free).and_return(scope)
    allow(scope).to receive(:order).and_return(scope)
    allow(scope).to receive(:paginate) do |args|
      paginate_args << args
      scope
    end
  end

  def per_page_for(params)
    described_class.new(community: community, params: params).conversations
    paginate_args.last[:per_page]
  end

  it "未指定は既定件数" do
    expect(per_page_for({})).to eq(Admin2::ConversationsService::PER_PAGE)
  end

  it "上限を超える指定は上限に丸める" do
    expect(per_page_for(per_page: "100000")).to eq(ParamUtils::MAX_PER_PAGE)
  end

  it "0 以下は 1 件に丸める" do
    expect(per_page_for(per_page: "0")).to eq(1)
  end

  it "数値でない値は既定件数" do
    expect(per_page_for(per_page: "all")).to eq(Admin2::ConversationsService::PER_PAGE)
  end
end
