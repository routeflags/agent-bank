class ListingsPersonPresenter
  # プロフィールの出品一覧は「その人の出品を全部出す」のが仕様なので、既定値を
  # 大きく取る。利用者指定の `?per_page=` でこれを超えさせないよう、上限も同じ
  # 値を渡す。この値は検索レイヤーの上限（`ParamUtils::MAX_SEARCH_PER_PAGE`）
  # と揃えてあり、ここが検索レイヤーに渡せる最大件数になる。
  PER_PAGE = ParamUtils::MAX_SEARCH_PER_PAGE

  attr_accessor :listings, :person, :per_page
  def initialize(community, current_user, username, params)
    @person = Person.find_by!(username: username, community_id: community.id)
    # Returns the listings for one person formatted for profile page view
    @per_page = ParamUtils.per_page(params[:per_page], default: PER_PAGE, max: PER_PAGE)

    includes = [:author, :listing_images]
    include_closed = @person == current_user && params[:show_closed]
    search = {
      author_id: @person.id,
      include_closed: include_closed,
      page: 1,
      per_page: @per_page
    }

    @listings =
      ListingIndexService::API::API
      .listings
      .search(
        community_id: community.id,
        search: search,
        engine: FeatureFlagHelper.search_engine,
        raise_errors: Rails.env.development?,
        includes: includes
      ).and_then { |res|
      Result::Success.new(
        ListingIndexViewUtils.to_struct(
        result: res,
        includes: includes,
        page: search[:page],
        per_page: search[:per_page]
      ))
      }.data
  end
end
