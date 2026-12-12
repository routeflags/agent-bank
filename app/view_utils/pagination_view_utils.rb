module PaginationViewUtils

  module_function

  def parse_pagination_opts(pagination_opts = {}, default_per_page = 30)
    # 利用者指定の per_page は上限付きで受ける（Issue #161）
    per_page = ParamUtils.per_page(pagination_opts[:per_page], default: default_per_page)
    page = ParamUtils.page_number(pagination_opts[:page])

    {
      per_page: per_page,
      page: page,
      limit: per_page,
      offset: per_page * (page - 1)
    }
  end

end
