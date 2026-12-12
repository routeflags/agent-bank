require "spec_helper"

# Issue #161: プロフィールの「すべてのレビューを表示」（/people/:id/testimonials
# を XHR で叩く）も、利用者指定の `?per_page=` を上限付きで受ける。
describe TestimonialsController, type: :controller do
  before do
    @community = FactoryBot.create(:community)
    @request.host = "#{@community.ident}.lvh.me"
    @request.env[:current_marketplace] = @community
    @person = FactoryBot.create(:person, username: "reviewed", community_id: @community.id)
    FactoryBot.create(:community_membership, person: @person, community: @community)
  end

  def get_index(params)
    get :index, params: { person_id: @person.username }.merge(params), xhr: true
  end

  it "未指定は既定件数" do
    get_index({})

    expect(response.status).to eq(200)
    expect(assigns(:testimonials).per_page).to eq(TestimonialsController::PER_PAGE)
  end

  it "上限を超える指定は上限に丸める" do
    get_index(per_page: "100000")

    expect(response.status).to eq(200)
    expect(assigns(:testimonials).per_page).to eq(ParamUtils::MAX_PER_PAGE)
  end

  it "画面の「すべて表示」が送る 200 件はそのまま使う" do
    get_index(per_page: "200")

    expect(assigns(:testimonials).per_page).to eq(200)
  end

  # Issue #187: ページ番号も上限付きで受ける（上限超過は 404 にせず、上限の
  # ページに丸める）。
  it "page=100000 でも 200 を返し、上限のページに丸める" do
    get_index(page: "100000")

    expect(response.status).to eq(200)
    expect(assigns(:testimonials).current_page).to eq(ParamUtils::MAX_PAGE)
  end

  it "page が 0 以下・数値でないときは 1 ページ目" do
    get_index(page: "0")
    expect(assigns(:testimonials).current_page).to eq(1)

    get_index(page: "-2")
    expect(assigns(:testimonials).current_page).to eq(1)

    get_index(page: "abc")
    expect(assigns(:testimonials).current_page).to eq(1)
  end
end
