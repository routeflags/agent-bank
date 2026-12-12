module Admin2::Listings
  class CategoriesController < Admin2::AdminBaseController

    before_action :find_category, except: %i[index new order change_category]

    def index
      @categories = @current_community.top_level_categories
                      .includes(:translations, children: :translations)
    end

    def edit
      @shapes = @current_community.shapes
      @selected_shape_ids = CategoryListingShape.where(category_id: @category.id).map(&:listing_shape_id)
      render layout: false
    end

    def create
      @category = Category.new(category_params)
      @category.community = @current_community
      @category.parent_id = nil if params[:category][:parent_id].blank?
      @category.sort_priority = Admin::SortingService.next_sort_priority(@current_community.categories)
      selected_shape_ids = shape_ids_from_params(params)
      @category.save!
      update_category_listing_shapes(selected_shape_ids, @category)
    rescue StandardError=> e
      flash[:error] = e.message
    ensure
      redirect_to admin2_listings_categories_path
    end

    def update
      selected_shape_ids = shape_ids_from_params(params)
      @category.update!(category_params)
      update_category_listing_shapes(selected_shape_ids, @category)
    rescue StandardError=> e
      flash[:error] = e.message
    ensure
      redirect_to admin2_listings_categories_path
    end

    def destroy
      @category.destroy
      redirect_to admin2_listings_categories_path
    end

    def new
      @category = Category.new
      @shapes = @current_community.shapes
      @selected_shape_ids = @shapes.map { |s| s[:id] }
      render layout: false
    end

    def order
      new_sort_order = params[:order].map(&:to_i).each_with_index
      order_categories!(new_sort_order)
      render body: nil, status: :ok
    end

    def change_category
      category = @current_community.categories.find_by_url_or_id(params[:elem_id])
      category.update(parent_id: params[:parent_elem_id].presence)
      head :ok
    end

    def remove_popup
      @possible_merge_targets = Admin::CategoryService.merge_targets_for(@current_community.categories, @category)
      render layout: false
    end

    def destroy_and_move
      new_category = @current_community.categories.find_by_url_or_id(params[:new_category])
      if new_category
        @category.own_and_subcategory_listings.update_all(category_id: new_category.id)
        Admin::CategoryService.move_custom_fields!(@category, new_category)
      end
      @category.destroy
      redirect_to admin2_listings_categories_path
    end

    private

    def find_category
      @category = @current_community.categories.find_by_url_or_id(params[:id])
    end

    # 並び順（配列の index）を `sort_priority` に書き込む。
    #
    # CASE 式を値の文字列連結で組み立てていたが、SQL 文字列には値を 1 つも通さない
    # 形にする（整数化した値を ActiveRecord のバインドで渡す。Issue #192）。
    def order_categories!(sort_priorities)
      Category.transaction do
        sort_priorities.each do |cat_id, priority|
          id = Integer(cat_id, exception: false)
          sort_priority = Integer(priority, exception: false)
          next if id.nil? || sort_priority.nil?

          @current_community.categories.where(id: id).update_all(sort_priority: sort_priority)
        end
      end
    end

    def category_params
      params.require(:category)
        .slice(:parent_id, :translation_attributes, :sort_priority, :url, :basename)
        .permit!
    end

    def shape_ids_from_params(params)
      params[:category][:listing_shapes].map { |s_param| s_param[:listing_shape_id].to_i }
    end

    def update_category_listing_shapes(shape_ids, category)
      selected_shapes = @current_community.shapes.select { |s| shape_ids.include? s[:id] }
      if selected_shapes.empty?
        raise ArgumentError.new("No shapes selected for category #{category.id}, shape_ids: #{shape_ids}")
      end

      CategoryListingShape.where(category_id: category.id).delete_all
      selected_shapes.each { |s|
        CategoryListingShape.create!(category_id: category.id, listing_shape_id: s[:id])
      }
    end

  end
end
