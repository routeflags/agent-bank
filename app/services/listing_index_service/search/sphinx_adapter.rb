module ListingIndexService::Search

  class SphinxAdapter < SearchEngineAdapter

    # http://pat.github.io/thinking-sphinx/advanced_config.html
    SPHINX_MAX_MATCHES = 1000

    INCLUDE_MAP = {
      listing_images: :listing_images,
      author: :author,
      num_of_reviews: {author: :received_testimonials},
      location: :location
    }

    def search(community_id:, search:, includes:)
      included_models = includes.map { |m| INCLUDE_MAP[m] }

      # Sphinx の接続先が設定されていない環境では Sphinx を呼ばず、DB 検索だけで
      # 返す（Issue #208）。接続を試みないので例外も警告ログも出ない。
      unless SphinxConfig.enabled?
        return DatabaseSearchHelper.fetch_from_db(community_id: community_id,
                                                  search: search,
                                                  included_models: included_models,
                                                  includes: includes)
      end

      if DatabaseSearchHelper.needs_db_query?(search) && DatabaseSearchHelper.needs_search?(search)
        return Result::Error.new(ArgumentError.new("Both DB query and search engine would be needed to fulfill the search"))
      end

      if DatabaseSearchHelper.needs_search?(search)
        if search_out_of_bounds?(search[:per_page], search[:page])
          DatabaseSearchHelper.success_result(0, [], includes)
        else
          search_with_sphinx(community_id: community_id,
                             search: search,
                             included_models: included_models,
                             includes: includes)
        end
      else
        DatabaseSearchHelper.fetch_from_db(community_id: community_id,
                                           search: search,
                                           included_models: included_models,
                                           includes: includes)
      end
    end

    private

    def search_with_sphinx(community_id:, search:, included_models:, includes:)
      # rename listing_shape_ids to singular so that Sphinx understands it
      sphinx_search = HashUtils.rename_keys({:listing_shape_ids => :listing_shape_id}, search)

      numeric_search_fields = sphinx_search[:fields].select { |f| f[:type] == :numeric_range }
      perform_numeric_search = numeric_search_fields.present?

      numeric_search_match_listing_ids =
        if numeric_search_fields.present?
          numeric_search_params = numeric_search_fields.map { |n|
            { custom_field_id: n[:id], numeric_value: n[:value] }
          }
          NumericFieldValue.search_many(numeric_search_params).collect(&:listing_id)
        else
          []
        end

      if perform_numeric_search && numeric_search_match_listing_ids.empty?
        # No matches found with the numeric search
        # Do a short circuit and return emtpy paginated collection of listings wrapped into a success result
        DatabaseSearchHelper.success_result(0, [], nil)
      else

        with = HashUtils.compact(
          {
            community_id: community_id,
            category_id: sphinx_search[:categories], # array of accepted ids
            listing_shape_id: sphinx_search[:listing_shape_id],
            price_cents: sphinx_search[:price_cents],
            listing_id: numeric_search_match_listing_ids
          })

        selection_groups = sphinx_search[:fields].select { |v| v[:type] == :selection_group }
        grouped_by_operator = selection_groups.group_by { |v| v[:operator] }

        with_all = {
          custom_dropdown_field_options: (grouped_by_operator[:or] || []).map { |v| v[:value] },
          custom_checkbox_field_options: (grouped_by_operator[:and] || []).flat_map { |v| v[:value] }
        }

        begin
          models = Listing.search(
            Riddle::Query.escape(sphinx_search[:keywords] || ""),
            sql: {
              include: included_models
            },
            page: sphinx_search[:page],
            per_page: sphinx_search[:per_page],
            star: true,
            with: with,
            with_all: with_all,
            order: 'sort_date DESC',
            max_query_time: 1000 # Timeout and fail after 1s
          )

          # Force evaluation of the lazy search result
          total = models.total_entries
          DatabaseSearchHelper.success_result(total, models, includes)
        rescue StandardError => e
          # Sphinx を使う設定なのに接続できない場合は異常なので、警告を残して
          # DB 検索にフォールバックする。ここではリネーム前の `search` を渡す
          # （DB 経路は `:listing_shape_ids` を見るため）。
          Rails.logger.warn("[SphinxAdapter] Sphinx unavailable (#{e.class}: #{e.message}), falling back to DB search")
          DatabaseSearchHelper.fetch_from_db(community_id: community_id,
                                             search: search,
                                             included_models: included_models,
                                             includes: includes)
        end
      end

    end

    def search_out_of_bounds?(per_page, page)
      pages = (SPHINX_MAX_MATCHES.to_f / per_page.to_f)
      page > pages.ceil
    end

    def selection_groups(groups)
      if groups[:search_type] == :and
        groups[:values].flatten
      else
        groups[:values]
      end
    end
  end
end
