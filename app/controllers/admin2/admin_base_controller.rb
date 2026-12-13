# This controller is parent for all controllers handling the admin area functions

class Admin2::AdminBaseController < ApplicationController
  layout 'layouts/admin'

  # 管理画面（/admin 配下）の保護（Issue #120）。
  #
  # 1. `ADMIN_ALLOWED_IPS` が設定されているときだけ、送信元 IP の許可リストを強制する。
  # 2. `ADMIN_BASIC_AUTH_USER` / `ADMIN_BASIC_AUTH_PASSWORD` が両方設定されている
  #    ときだけ、Basic 認証を要求する（固定 IP を用意できない環境向けの代替）。
  # どちらも未設定なら何もしない（開発・テストの挙動は従来どおり）。
  #
  # prepend にしているのは、未ログイン時のリダイレクト（ensure_is_admin）より
  # 先に 403 / 401 を返すため。IP 制限を先に評価し、許可 IP からのアクセスに
  # 対してだけ Basic 認証を問う。
  prepend_before_action :restrict_admin_by_ip, :require_admin_basic_auth

  before_action :ensure_is_admin

  # 管理者の二段階認証（TOTP）を必須化する（Issue #190）。
  #
  # `ensure_is_admin` の後に置いているのは、管理者権限を持たない人には
  # 問い合わせないため（"ensure_is_admin" が redirect するとチェーンは止まる）。
  # 強制は管理画面の入口で行う: TOTP を設定していない管理者は、
  # `/settings/two_factor/setup` へ送られ、設定を終えるまで管理画面を使えない。
  #
  # `active_for_authentication?` でログイン自体を拒まない理由、および他の画面
  # までブロックしない理由は documents/guides/security_hardening.md の「11.」を
  # 参照。
  before_action :enforce_admin_two_factor

  # 現在の言語の `@community_customization` を用意する（Issue #206）。
  #
  # 管理画面の view（`admin2/_locale_input_fields`・
  # `admin2/users/signup_login/index`・`admin2/users/user_rights/_posting_rights`）
  # は現在の言語の行を直接読む。`ApplicationController#set_locale` は該当する行
  # が無いと nil を入れるため、そのままだと「設定をまだ入れていない言語」で
  # `NoMethodError`（nil に対して属性を読む）になる。保存はしない組み立て済みの
  # レコードを入れておく。
  before_action :set_community_customization

  #Allow admin to access admin panel before email confirmation
  skip_before_action :cannot_access_without_confirmation

  def clp_enabled
    @current_plan.try(:[], :features).try(:[], :landing_page) &&
      CustomLandingPage::LandingPageStore.enabled?(@current_community&.id)
  end

  private

  # ENV の IP 許可リストに無い送信元には 403 を返す（ログイン状態に関係なく）。
  # ADMIN_ALLOWED_IPS が未設定なら何もしない。
  def restrict_admin_by_ip
    return unless AdminAccessControl.ip_restriction_enabled?
    return if AdminAccessControl.ip_allowed?(request.remote_ip)

    Rails.logger.warn(
      "[AdminAccessControl] /admin へのアクセスを IP で拒否しました: " \
      "remote_ip=#{request.remote_ip.inspect} path=#{request.path}"
    )
    head :forbidden
  end

  # ENV の Basic 認証（ADMIN_BASIC_AUTH_USER / ADMIN_BASIC_AUTH_PASSWORD）を要求する。
  # 未設定なら何もしない。失敗時は 401 + `WWW-Authenticate` を返す。
  #
  # 認証の実装は ApplicationController#check_http_auth と同じ
  # `authenticate_with_http_basic` / `request_http_basic_authentication` を使う。
  def require_admin_basic_auth
    return unless AdminAccessControl.basic_auth_enabled?

    authorized = authenticate_with_http_basic do |user, password|
      AdminAccessControl.basic_auth_valid?(user, password)
    end
    return if authorized

    # ブラウザは最初のリクエストに資格情報を付けないため、ヘッダが有った場合だけ
    # 記録する（打ち間違いと、未認証の初回アクセスを区別する）。
    if request.authorization.present?
      Rails.logger.warn(
        "[AdminAccessControl] /admin の Basic 認証に失敗しました: path=#{request.path}"
      )
    end
    request_http_basic_authentication(AdminAccessControl::BASIC_AUTH_REALM)
  end

  def setup_seo_service
    @seo_service = SeoService.new(@current_community, params)
  end

  # 二段階認証（TOTP）未設定の管理者を設定画面へ送る（Issue #190）。
  #
  # 教科書に有効でない人（またはすでに設定済み）は何もしない。
  # `ADMIN_TWO_FACTOR_ENFORCEMENT=off` で無効化できる（AdminTwoFactorPolicy）。
  def enforce_admin_two_factor
    return unless AdminTwoFactorPolicy.required?(@current_user, @current_community)

    flash[:notice] = t("two_factor_settings.messages.admin_enrollment_required")
    redirect_to person_two_factor_setup_path(@current_user)
  end

  def set_community_customization
    @community_customization = find_or_initialize_customizations_for_locale(I18n.locale)
  end

  def find_or_initialize_customizations_for_locale(locale)
    @current_community.community_customizations.find_by_locale(locale) || build_customization_with_defaults(locale)
  end

  # 地域の `community_customizations` がまだ無いときの既定値。
  #
  # 管理画面の設定ページは「地域ごとのコピー」を編集するので、行が無い地域でも
  # その場で組み立てて描画する（保存はしない）。以前はこのメソッドが
  # `Admin2::General::EssentialsController` にだけ定義されていて、同じ
  # `find_or_initialize_customizations_for_locale` を使う privacy / user-rights が
  # `NoMethodError`（500）になっていた。呼び出し側と同じ基底クラスに置く。
  def build_customization_with_defaults(locale)
    @current_community.community_customizations.build(
      slogan: @current_community.slogan,
      description: @current_community.description,
      locale: locale
    )
  end

  def find_customizations
    @customizations = @current_community.community_customizations
                                        .where(locale: @current_community.locales)
  end

  def find_or_initialize_customizations(locales)
    locales.each_with_object({}) do |locale, customizations|
      customizations[locale] = find_or_initialize_customizations_for_locale(locale)
    end
  end
end
