Rails.application.routes.draw do
  get '/favicon.ico', to: proc { [204, {}, []] }

  # CSP の違反レポートの受け口（Issue #191）。
  #
  # コントローラを通さない（認証・CSRF・コミュニティ解決・ロケール判定は
  # 不要で、通すと副作用の方が大きい）。1 行だけログに残して 204 を返す。
  #
  # 本文は誰でも送れるので、ログ行を偽造されないように改行・制御文字を潰し、
  # 長さも切る。集計しやすいように `violated-directive` / `blocked-uri` /
  # `document-uri` だけを取り出した `key=value` 形式で残す（JSON として
  # 読めない本文は先頭 200 文字を `raw=` として残す）。
  csp_report_line = lambda do |raw_body|
    body = raw_body.to_s.dup.force_encoding(Encoding::UTF_8).scrub('')
    report =
      begin
        parsed = JSON.parse(body)
        parsed = parsed['csp-report'] || parsed if parsed.is_a?(Hash)
        parsed.is_a?(Hash) ? parsed : {}
      rescue JSON::ParserError, EncodingError, TypeError
        {}
      end

    # 改行・制御文字は空白へ（1 行 1 レポートを守る）。
    clean = ->(value) { value.to_s.gsub(/[[:cntrl:]]+/, ' ').strip[0, 300] }
    directive = report['violated-directive']

    # 想定外の形（Reporting API の配列や欠損）は値をでっち上げず raw に落とす。
    if directive.is_a?(String) && directive.present?
      %w[violated-directive blocked-uri document-uri]
        .map { |key| "#{key.tr('-', '_')}=#{clean.call(report[key])}" }
        .join(' ')
    else
      "raw=#{clean.call(body)[0, 200]}"
    end
  end

  post '/csp-report', to: proc { |env|
    body = env['rack.input'].read(16_384).to_s
    Rails.logger.info("[csp] #{csp_report_line.call(body)}")
    [204, { 'Content-Type' => 'text/plain' }, []]
  }

  namespace :mercury do
    resources :images
  end

  # Mercury（廃止された WYSIWYG エディタ）は管理画面の静的ページ編集にだけ
  # 使う。`/` にマウントしたままだと、未認証でも vendored gem のコントローラ
  # （`render action: "/#{params[:type]}/#{params[:resource]}"` の動的 render）に
  # 到達できてしまう（Issue #197）。ログイン済みの管理者以外は 404 にする。
  mount Mercury::Engine => '/', constraints: ->(request) {
    person = request.env["warden"]&.user
    person.present? && person.is_admin?
  }

  # The priority is based upon order of creation:
  # first created -> highest priority.

  get "/robots.txt" => RobotsGenerator

  # URLs for sitemaps
  #
  # From Rails guide: By default dynamic segments don’t accept dots –
  # this is because the dot is used as a separator for formatted
  # routes. If you need to use a dot within a dynamic segment add a
  # constraint which overrides this – for example :id => /[^\/]+/
  # allows anything except a slash.
  #
  # That's why there's the constraints in generate URL to accept host
  # parameter with dots
  #
  get "/sitemap.xml.gz"                        => "sitemap#sitemap", format: :xml
  get "/sitemap/:sitemap_host/generate.xml.gz" => "sitemap#generate", format: :xml, :constraints => { sitemap_host: /[.\-\w]+/ }


  get "/design" => "design#design"

  # config/routes.rb
  if Rails.env.development?
    mount MailPreview => 'mail_view'
  end

  # Some non-RESTful mappings
  post '/webhooks/paypal_ipn' => 'paypal_ipn#ipn_hook', as: :paypal_ipn_hook
  # Stripe Connect の Webhook（チャージバック・返金・アカウント状態）。
  # 署名検証は StripeWebhooksController で行う。Issue #171。
  post '/webhooks/stripe' => 'stripe_webhooks#create', as: :stripe_webhook
  # Stripe Checkout の戻り先（ウォレットチャージ。Issue #178）。
  # 表示専用のページで、加算は Webhook が行う。
  get '/stripe/checkout/success' => 'stripe_checkout_return#success',
      as: :stripe_checkout_success
  get '/stripe/checkout/cancel' => 'stripe_checkout_return#cancel',
      as: :stripe_checkout_cancel
  post '/webhooks/plans' => 'plans#create'
  get '/webhooks/trials' => 'plans#get_trials'

  post '/bounces' => 'amazon_bounces#notification'

  get "/people/:person_id/inbox/:id", :to => redirect("/fi/people/%{person_id}/messages/%{id}")
  get "/listings/new/:type" => "listings#new", :as => :new_request_without_locale # needed for some emails, where locale part is already set
  get "/change_locale" => "i18n#change_locale", :as => :change_locale

  # Internal API
  namespace :int_api do
    post "/create_trial_marketplace" => "marketplaces#create"
    resources :listings, only: [], defaults: { format: :json } do
      member do
        post :update_working_time_slots
        post :update_blocked_dates
      end
      resources :blocked_dates, only: [:index], controller: 'listing/blocked_dates'
      resources :bookings, only: [:index], controller: 'listing/bookings'
    end
  end

  # UI API, i.e. internal endpoints for dynamic UI that doesn't belong to under any specific controller
  get "/ui_api/topbar_props" => "topbar_api#props"

  # Keep before /:locale/ routes, because there is locale 'vi', which matches '_lp_preview'
  # and regexp anchors are not allowed in routing requirements.
  get '/_lp_preview' => 'landing_page#preview', as: :landing_page_preview

  locale_regex_string = Sharetribe::AVAILABLE_LOCALES.map { |l| l[:ident] }.concat(Sharetribe::REMOVED_LOCALES.to_a).join("|")
  locale_matcher = Regexp.new(locale_regex_string)
  locale_matcher_anchored = Regexp.new("^(#{locale_regex_string})$")

  # Conditional routes for custom landing pages
  get '/:locale/' => 'landing_page#index', as: :landing_page_with_locale, constraints: ->(request) {
    locale_matcher_anchored.match(request.params["locale"]) &&
      CustomLandingPage::LandingPageStore.enabled?(request.env[:current_marketplace]&.id)
  }
  get '/' => 'landing_page#index', as: :landing_page_without_locale, constraints: ->(request) {
    CustomLandingPage::LandingPageStore.enabled?(request.env[:current_marketplace]&.id)
  }

  # Conditional routes for search view if landing page is enabled
  get '/:locale/s' => 'homepage#index', as: :search_with_locale, constraints: ->(request) {
    locale_matcher_anchored.match(request.params["locale"]) &&
      CustomLandingPage::LandingPageStore.enabled?(request.env[:current_marketplace]&.id)
  }
  get '/s' => 'homepage#index', as: :search_without_locale, constraints: ->(request) {
    CustomLandingPage::LandingPageStore.enabled?(request.env[:current_marketplace]&.id)
  }

  # Default routes for homepage, these are matched if custom landing page is not in use
  # Inside this constraits are the routes that are used when request has subdomain other than www
  get '/:locale/' => 'homepage#index', :constraints => { :locale => locale_matcher }, as: :homepage_with_locale
  get '/' => 'homepage#index', as: :homepage_without_locale
  get '/:locale/s', to: redirect('/%{locale}', status: 307), constraints: { locale: locale_matcher }
  get '/s', to: redirect('/', status: 307)

  # error handling: 3$: http://blog.plataformatec.com.br/2012/01/my-five-favorite-hidden-features-in-rails-3-2/
  get '/500' => 'errors#server_error'
  get '/404' => 'errors#not_found', :as => :error_not_found
  get '/406' => 'errors#not_acceptable', :as => :error_not_acceptable
  get '/410' => 'errors#gone', as: :error_gone
  get '/community_not_found' => 'errors#community_not_found', as: :community_not_found
  get '/not_available' => 'application#not_available', as: :community_not_available

  resources :communities, only: [:new, :create]


  devise_for :people, only: :omniauth_callbacks, controllers: { omniauth_callbacks: "omniauth" }

  # Adds locale to every url right after the root path
  scope "(/:locale)", :constraints => { :locale => locale_matcher } do

    put '/mercury_update' => "mercury_update#update", :as => :mercury_update

    get "/transactions/op_status/:process_token" => "paypal_service/checkout_orders#paypal_op_status", as: :paypal_op_status
    get "/transactions/transaction_op_status/:process_token" => "transactions#transaction_op_status", :as => :transaction_op_status
    get "/transactions/created/:transaction_id" => "transactions#created", as: :transaction_created
    get "/transactions/finalize_processed/:process_token" => "transactions#finalize_processed", as: :transaction_finalize_processed

    # All new transactions (in the future)
    get "/transactions/new" => "transactions#new", as: :new_transaction

    # preauthorize flow

    # Deprecated route (26-08-2016)
    get "/listings/:listing_id/book", :to => redirect { |params, request|
      "/#{params[:locale]}/listings/#{params[:listing_id]}/initiate?#{request.query_string}"
    }
    # Deprecated route (26-08-2016)
    post "/listings/:listing_id/booked"    => "preauthorize_transactions#initiated", as: :booked # POST request, no redirect

    get "/listings/:listing_id/initiate"   => "preauthorize_transactions#initiate", :as => :initiate_order
    post "/listings/:listing_id/initiated" => "preauthorize_transactions#initiated", :as => :initiated_order

    # free flow
    post "/listings/:listing_id/create_contact" => "free_transactions#create_contact", :as => :create_contact
    get "/listings/:listing_id/contact" => "free_transactions#contact", :as => :contact_to_listing

    get "/logout" => "sessions#destroy", :as => :logout
    get "/confirmation_pending" => "community_memberships#confirmation_pending", :as => :confirmation_pending
    get "/login" => "sessions#new", :as => :login

    # MCP 接続画面の短縮 URL（Issue #146）。設定画面の他のタブは
    # `/:person_id/settings/*` だが、MCP のトークンはつねにログイン中の本人の
    # ものなので `/settings/mcp` からも入れるようにする
    # （SettingsController#mcp_shortcut が本人の画面へ送る）。
    # `(/:locale)/:person_id/settings/mcp` が先に定義されていると person_id を
    # "settings" として拾ってしまうため、それより前に置く。
    get "/settings/mcp" => "settings#mcp_shortcut", :as => :mcp_settings_shortcut
    get "/login/two_factor" => "sessions#two_factor", :as => :login_two_factor
    post "/login/two_factor" => "sessions#verify_two_factor", :as => :verify_login_two_factor
    get "/listing_bubble/:id" => "listings#listing_bubble", :as => :listing_bubble
    get "/listing_bubble_multiple/:ids" => "listings#listing_bubble_multiple", :as => :listing_bubble_multiple
    get '/:person_id/settings/payments' => 'payment_settings#index', :as => :person_payment_settings
    post '/:person_id/settings/payments' => 'payment_settings#create', :as => :create_person_payment_settings
    get '/:person_id/settings/redirect_to_stripe' => 'payment_settings#redirect_to_stripe', :as => :person_payment_settings_redirect_to_stripe
    get '/:person_id/settings/stripe_callback' => 'payment_settings#stripe_callback', :as => :person_payment_settings_stripe_callback
    get '/:person_id/settings/payments/paypal_account' => 'paypal_accounts#index', :as => :paypal_account_settings_payment

    get  '/:person_id/settings/two_factor'         => 'two_factor_settings#show',    :as => :person_two_factor_settings
    post '/:person_id/settings/two_factor'         => 'two_factor_settings#create',  :as => :create_person_two_factor_settings
    post '/:person_id/settings/two_factor/confirm' => 'two_factor_settings#confirm', :as => :confirm_person_two_factor_settings
    # 管理者の二段階認証必須化（Issue #190）: 未設定の管理者は管理画面からここへ
    # 送られ、設定を開始する（開始済みなら同じ QR を出し直すだけ）。
    get  '/:person_id/settings/two_factor/setup'   => 'two_factor_settings#setup',   :as => :person_two_factor_setup
    # リカバリーコードの再発行（Issue #190）
    get  '/:person_id/settings/two_factor/recovery_codes' => 'two_factor_settings#recovery_codes',
         :as => :person_two_factor_recovery_codes
    post '/:person_id/settings/two_factor/recovery_codes' => 'two_factor_settings#regenerate_recovery_codes',
         :as => :regenerate_person_two_factor_recovery_codes
    # POST instead of DELETE: the disable form has to work without a JS method
    # override.
    post '/:person_id/settings/two_factor/disable' => 'two_factor_settings#destroy', :as => :disable_person_two_factor_settings

    # community membership related actions

    get  '/community_memberships/pending_consent' => 'community_memberships#pending_consent', as: :pending_consent
    post '/community_memberships/give_consent'    => 'community_memberships#give_consent', as: :give_consent
    get  '/community_memberships/access_denied'   => 'community_memberships#access_denied', as: :access_denied

    get  '/community_memberships/check_email_availability_and_validity' => 'community_memberships#check_email_availability_and_validity'
    get  '/community_memberships/check_invitation_code'                 => 'community_memberships#check_invitation_code'


    namespace :paypal_service do
      resources :checkout_orders do
        collection do
          get :success
          get :cancel
          get :success_processed
        end
      end
    end

    scope module: "admin2", path: "/admin", as: "admin2" do
      get '' => "dashboard#index"
      resource :plan, only: [:show]
      namespace :general do
        resources :essentials, only: %i[index] do
          collection do
            patch :update_essential
          end
        end
        resources :admin_notifications, path: 'admin-notifications', only: %i[index] do
          collection do
            patch :update_admin_notifications
          end
        end
        resources :static_content, path: 'static-content', only: %i[index]
        resources :privacy, only: %i[index] do
          collection do
            patch :update_privacy
          end
        end
        resources :domains, path: 'domain' do
          collection do
            match :test_dns, via: %i[post get]
            patch :create_domain_setup
            patch :recheck_domain_setup
            get :reset_domain_setup
            patch :confirm_domain_setup
            get :retry_domain_setup
            get :check_availability
          end
        end
      end
      namespace :design do
        resources :landing_page_versions, path: 'landing-page' do
          resources :sections, controller: 'landing_page_versions/sections'
          member do
            get :release
          end
          collection do
            get :valid_listing
          end
        end

        resources :topbar, path: 'top-bar', only: %i[index] do
          collection do
            patch :update_topbar
          end
        end

        resources :footer, only: %i[index] do
          collection do
            patch :update_footer
          end
        end

        resources :display, path: 'arrangement', only: %i[index] do
          collection do
            patch :update_display
          end
        end

        resources :logos_color, path: 'logos-and-color', only: %i[index] do
          collection do
            patch :update_logos_color
            delete :remove_files
          end
        end
        resources :cover_photos, path: 'cover-photos', only: %i[index] do
          collection do
            patch :update_cover_photos
          end
        end
      end

      namespace :users do
        resources :invitations, path: 'view-invitations', only: %i[index]
        resources :manage_users, path: 'manage-users', only: %i[index destroy] do
          member do
            get :resend_confirmation
            post :ban
            post :unban
            post :promote_admin
            patch :posting_allowed
          end
        end
        resources :signup_login, path: 'signup-and-login', only: %i[index] do
          collection do
            patch :update_signup_login
          end
        end
        resources :user_rights, path: 'user-rights', only: %i[index] do
          collection do
            patch :update_user_rights
          end
        end
        resources :user_fields, path: 'user-fields' do
          collection do
            post :order
            post :add_unit
          end
          member do
            get :delete_popup
          end
        end
        # MCP 用パーソナルアクセストークンの一覧と失効（Issue #147）。
        # 失効は取り消しができないので、POST（状態を変える操作）にしている。
        resources :api_tokens, path: 'api-tokens', only: %i[index] do
          member do
            post :revoke
          end
        end
      end
      namespace :listings do
        resources :listing_fields do
          member do
            get :delete_popup
          end
          collection do
            post :order
            post :add_unit
            get :edit_price
            get :edit_expiration
            get :edit_location
            put :update_expiration
            put :update_price
            put :update_location
          end
        end
        resources :order_types, path: 'order-types' do
          collection do
            post :add_unit
            post :order
          end
        end
        resources :categories do
          member do
            get :remove_popup
            delete :destroy_and_move
          end
          collection do
            post :order
            post :change_category
          end
        end
        resources :manage_listings, path: 'manage-listings', only: %i[index] do
          collection do
            patch :update
            patch :close
            delete :delete
            get :export
            get :export_status
          end
          member do
            put :approve
            put :reject
          end
        end
        resources :listing_approval, path: 'listing-approval', only: %i[index] do
          collection do
            patch :update_listing_approval
          end
        end
        resources :listing_comments, path: 'listing-comments', only: %i[index] do
          collection do
            patch :update_listing_comments
          end
        end
      end

      namespace :transactions_reviews, path: 'transactions-and-reviews' do
        resources :manage_reviews, path: 'manage-reviews', only: %i[index destroy] do
          member do
            get :show_review
            get :edit_review
            get :delete_review
            patch :update_review
          end
        end
        resources :conversations, path: 'view-conversations', only: %i[index show]
        resources :manage_transactions, path: 'manage-transactions', only: %i[index show] do
          member do
            patch :confirm
            patch :cancel
            patch :refund
            patch :dismiss
          end
          collection do
            get :export
            get :export_status
          end
        end
        resources :config_transactions, path: 'configure-transactions', only: %i[index] do
          collection do
            patch :update_config
          end
        end
      end

      namespace :payment_system, path: 'payment-system' do
        # 月額プランの管理（Issue #179）。Stripe の Product / Price と対応する。
        resources :monthly_plans, path: 'monthly-plans' do
          member do
            post :create_on_stripe
            patch :toggle_active
          end
        end
        resources :stripe, param: :payment_gateway do
          collection do
            patch :update_stripe_keys
            patch :common_update
          end
          member do
            patch :disable
            patch :enable
          end
        end
        resources :paypal, param: :payment_gateway do
          collection do
            get :account_create
            patch :common_update
            get :permissions_verified
          end
          member do
            patch :disable
            patch :enable
          end
        end
        resources :country_currencies, path: 'country-currency', only: %i[index] do
          collection do
            patch :update_country_currencies
            get :verify_currency
          end
        end

        resources :transaction_size, path: 'minimum-listing-price', only: %i[index] do
          collection do
            patch :save
          end
        end
      end

      namespace :emails do
        resources :email_users, path: 'compose-email', only: %i[index create]
        resources :outgoing_emails, path: 'custom-outgoing-address' do
          collection do
            get :check_email_status
            post :resend_verification_email
          end
        end
        resources :welcome_emails, path: 'welcome-email', only: %i[index] do
          collection do
            patch :update_email
          end
        end
        resources :newsletters, path: 'automatic-newsletter', only: %i[index] do
          collection do
            patch :update_newsletter
          end
        end
      end

      namespace :search_location, path: 'search-and-location' do
        resources :search, only: %i[index] do
          collection do
            patch :update_search
          end
        end
        resources :locations, path: 'location', only: %i[index] do
          collection do
            patch :update_location
          end
        end
      end

      namespace :social_media, path: 'social-media' do
        resources :social_share_buttons, path: 'social-share-buttons', only: %i[index] do
          collection do
            patch :update_share_buttons
          end
        end
        resources :image_tags, path: 'image-and-tags', only: %i[index] do
          collection do
            patch :update_image
          end
        end
        resources :twitter, only: %i[index] do
          collection do
            patch :update_twitter
          end
        end
      end

      namespace :seo do
        resources :sitemap, path: 'sitemap-and-robots', only: %i[index]
        resources :google_console, path: 'google-search-console', only: %i[index]
        resources :landing_pages, path: 'landing-page-meta-tags', only: %i[index] do
          collection do
            patch :update_landing_page
          end
        end
        resources :search_pages, path: 'search-page-meta-tags', only: %i[index] do
          collection do
            patch :update_search_pages
          end
        end
        resources :listing_pages, path: 'listing-pages-meta-tags', only: %i[index] do
          collection do
            patch :update_listing_page
          end
        end
        resources :category_pages, path: 'category-pages-meta-tags', only: %i[index] do
          collection do
            patch :update_category_page
          end
        end
        resources :profile_pages, path: 'profile-pages-meta-tags', only: %i[index] do
          collection do
            patch :update_profile_page
          end
        end
      end

      namespace :analytics do
        resources :google_manager, path: 'google-tag-manager', only: %i[index]
        resources :google, path: 'google-analytics', only: %i[index] do
          collection do
            patch :update_google
          end
        end
      end

      namespace :advanced do
        resources :recaptcha, only: %i[index] do
          collection do
            patch :update_recaptcha
          end
        end
        resources :experimental, path: 'new-features', only: %i[index] do
          collection do
            patch :update_experimental
          end
        end
        resources :delete_marketplaces, path: 'delete-marketplace', only: %i[index destroy]
        resources :custom_scripts, path: 'custom-script', only: %i[index] do
          collection do
            patch :update_script
          end
        end
      end

    end

    # get '/:locale/admin2', to: redirect('/%{locale}/admin2/dashboard')

    get '/admin2', to: redirect('/admin')
    get '/:locale/admin2(*all)', to: redirect('/%{locale}/admin%{all}')


    resources :invitations, only: [:new, :create] do
      collection do
        get :unsubscribe
        post :unsubscribe
      end
    end
    resources :user_feedbacks, :controller => :feedbacks
    resources :homepage do
      collection do
        get :sign_in
        post :join
      end
    end

    resources :listings do
      member do
        post :follow
        delete :unfollow
        delete :delete
      end
      collection do
        get :new_form_content
        get :edit_form_content
        get :more_listings
        get :browse
        get :locations_json
        get :verification_required
      end
      resources :comments, :only => [:create, :destroy]
      # Issue #106 Phase 1: 出品（ペルソナ）単位の評価投稿。
      # 既存の /:person_id/testimonials（取引レビュー）とはパスもヘルパーも別。
      resources :testimonials, only: [:create], controller: "listing_testimonials" do
        # Issue #151: レビューへの「いいね」。トグル 1 本ではなく create / destroy。
        # パスは /listings/:listing_id/testimonials/:testimonial_id/like。
        resource :like, only: [:create, :destroy], controller: "testimonial_likes"
      end
      resources :listing_images do
        collection do
          post :add_from_file
          put :add_from_url
          put :reorder
        end
      end
      resources :preauthorize_transactions, only: [], defaults: { format: :json } do
        member do
          post :stripe_confirm_intent
          post :stripe_failed_intent
        end
      end
    end

    resources :listing_images do
      member do
        get :image_status
      end
      collection do
        post :add_from_file
        put :add_from_url
      end
    end

    # 楽市楽問サブナビの遷移先（ランキング / バトル / ドキュメント）
    get 'rankings' => 'rankings#index', as: :rankings
    get 'battles' => 'battles#index', as: :battles
    get 'docs' => 'docs#index', as: :docs
    get 'browse' => 'homepage#index', as: :browse

    resources :infos do
      collection do
        get :about
        get :how_to_use
        get :terms
        get :privacy
        get :tradelaw
        get :news
      end
    end
    resource :terms do
      member do
        post :accept
      end
    end
    resources :sessions do
      collection do
        post :request_new_password
        post :change_mistyped_email
      end
    end
    resources :consent
    resource :sms do
      get :message_arrived
    end

    devise_for :people, skip: :omniauth_callbacks, controllers: { sessions: "sessions", passwords: "passwords", confirmations: "confirmations", registrations: "people", omniauth_callbacks: "omniauth" }, path_names: { sign_in: 'login' }
    devise_scope :person do
      # these matches need to be before the general resources to have more priority
      get "/people/confirmation" => "confirmations#show", :as => :confirmation
      put "/people/confirmation" => "confirmations#create"
      get "/people/sign_up" => redirect("/%{locale}/login")

      # List few specific routes here for Devise to understand those
      get "/signup" => "people#new", :as => :sign_up

      # 月額プラン（Issue #179）。
      #
      # パスをハイフン入り（`/monthly-plans`）にしているのは、直後の
      # `resources :people, param: :username, path: ""` の username 制約
      # （`/[_a-z0-9]{3,20}/`）と衝突させないため。`/plans` は username として
      # 解釈され、people#show に吸われる。
      get "/monthly-plans" => "monthly_plans#index", :as => :monthly_plans
      post "/monthly-plans/:id/subscribe" => "monthly_plans#subscribe",
           :as => :subscribe_monthly_plan
      post "/monthly-plans/subscription/cancel" => "monthly_plans#cancel",
           :as => :cancel_monthly_plan_subscription
      post "/monthly-plans/subscription/resume" => "monthly_plans#resume",
           :as => :resume_monthly_plan_subscription

      resources :people, param: :username, path: "", only: :show, constraints: { username: /[_a-z0-9]{3,20}/ }

      resources :people, except: [:show] do
        collection do
          get :check_email_availability
          get :check_email_availability_and_validity
          get :check_invitation_code
        end
        member do
          get :check_username_availability
        end
      end

      resources :people, except: [:show], path: "" do
        resources :listings do
          member do
            put :close
            put :move_to_top
            put :show_in_updates_email
          end
          collection do
            get :new_form_content
          end
        end
        resources :person_messages

        resource :inbox, only: [:show]

        resources :messages, controller: :conversations do
          collection do
            # This is only a redirect from old route, changed 2014-09-11
            # You can clean up this later
            get :received, to: 'inboxes#show'
          end
          member do
            get :confirm, to: 'confirm_conversations#confirm'
            get :cancel, to: 'confirm_conversations#cancel'
            put :confirmation, to: 'confirm_conversations#confirmation' #TODO these should be under transaction
            get :accept_preauthorized, to: 'accept_preauthorized_conversations#accept'
            get :reject_preauthorized, to: 'accept_preauthorized_conversations#reject'
            put :acceptance_preauthorized, to: 'accept_preauthorized_conversations#accepted_or_rejected'
          end
          resources :messages
          resources :feedbacks, :controller => :testimonials do
            collection do
              put :skip
            end
          end
        end
        resource :paypal_account, only: [] do
          collection do
            get :index
            get :ask_order_permission
            get :ask_billing_agreement
            get :permissions_verified
            get :billing_agreement_success
            get :billing_agreement_cancel
          end
        end
        resource :stripe_account, only: [:show, :update, :create] do
          member do
            put :send_verification
          end
        end

        resources :transactions, only: [:show, :new, :create]
        resource :settings do
          member do
            get :account
            get :notifications
            get :unsubscribe
            post :unsubscribe
            get :listings
            get :transactions
            # MCP 接続画面（Issue #146）。トークンの発行・失効は同じ画面で
            # 完結させる（平文は発行レスポンスにだけ載せる）。
            get :mcp
            post :mcp_token, action: :create_mcp_token
            delete :mcp_token, action: :destroy_mcp_token
          end
        end
        resources :testimonials
        resources :emails do
          member do
            post :send_confirmation
          end
        end
        resources :followers
        resources :followed_people
        # people
      end

      # devise scope person
    end

    get "/:person_id/messages/:conversation_type/:id" => "conversations#show", :as => :single_conversation

    get '/:person_id/settings/profile', to: redirect("/%{person_id}/settings") #needed to keep old links working

    # scope locale
  end

  id_to_username = proc do |params, req|
    username = Person.find(params[:person_id]).try(:username)
    locale = params[:locale] + "/" if params[:locale]
    if username
      "/#{locale}#{username}#{params[:path]}"
    else
      "/404"
    end
  end

  get "(/:locale)/people/:person_id(*path)" => redirect(id_to_username), :constraints => { :locale => locale_matcher, :person_id => /[a-zA-Z0-9_-]{22}/ }

  get "(/:locale)/:person_id(*path)" => redirect(id_to_username), :constraints => { :locale => locale_matcher, :person_id => /[a-zA-Z0-9_-]{22}/ }

  # Lamprey AI — API v1 namespace for chat sessions
  namespace :api do
    namespace :v1 do
      resources :chat_sessions, only: [:index, :show, :create, :update] do
        resources :attachments, only: [:create], controller: 'chat_attachments'
      end

      # Wallet top-up: 任意額 Stripe Checkout（confirm は dev 擬似決済のみ）
      resources :wallet_topup, only: [:create], controller: 'wallet_topup' do
        collection do
          post :confirm
          get :balance
          get :status
        end
      end

      # MCP 用パーソナルアクセストークン（Issue #141）。発行・一覧・失効のみ。
      # Bearer での認証は #142 で有効化する。
      resources :tokens, only: [:index, :create, :destroy]

      # AI ペルソナ（出品）の公開情報（Issue #145）。
      # MCP の search_personas / get_persona 用。read scope。
      resources :personas, only: [:index, :show]

      # ペルソナの実行（Issue #144）。MCP の run_persona 用。
      # 課金を伴うので scope は run（参照系の resources :personas とは分ける）。
      post 'personas/:id/run' => 'persona_runs#create', as: :persona_run
    end
    mount ActionCable.server => '/cable'
  end
end
