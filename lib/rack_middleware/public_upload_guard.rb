# frozen_string_literal: true

# public/system（Paperclip のアップロード保存先）の配信を画像の拡張子に限定する
# （Issue #158）。
#
# 背景:
# - アップロードは public/system に保存され、本番は RAILS_SERVE_STATIC_FILES=true で
#   Rails（ActionDispatch::Static）がそのまま配信する。
# - 配信時の Content-Type は拡張子で決まる。.html / .svg / .sql などが置かれると、
#   同一オリジンでのスクリプト実行やバックアップの配信につながる。
# - アップロード経路は ImageAttachmentValidation で制限済みだが、運用ミス
#   （バックアップや .env を public/ に置く等）はここで止める。
#
# config/application.rb で ActionDispatch::Static より前に差し込む。
class PublicUploadGuard
  # 配信してよい拡張子。ImageAttachmentValidation::FILE_EXTENSIONS に ico を足した
  # もの（お気に入りアイコンは .ico を受け付ける）。
  ALLOWED_EXTENSIONS = %w[jpg jpeg png gif webp ico heic heif].freeze

  # 拡張子を持たないファイル（StringIO / data URI 経由の `data` など）は許可する。
  # 拡張子が無ければブラウザは画像として解釈しない（テキスト / octet-stream）。
  # ただしドットで始まる隠しファイル（.env など）は拡張子無し扱いにせず拒否する。

  PREFIX = "/system/"

  def initialize(app)
    @app = app
  end

  def call(env)
    return not_found if blocked?(env["PATH_INFO"])

    @app.call(env)
  end

  # 配信を拒否すべきパスか。public/system の外は対象外。
  def blocked?(path)
    decoded = decode(path)
    return false unless decoded.start_with?(PREFIX)

    name = File.basename(decoded)
    return true if name.start_with?(".")

    extension = File.extname(name).delete_prefix(".").downcase
    return false if extension.empty?

    ALLOWED_EXTENSIONS.exclude?(extension)
  end

  private

  # %2E などで拡張子を隠したパスも同じ判定にかける。
  def decode(path)
    Rack::Utils.unescape_path(path.to_s)
  rescue ArgumentError
    path.to_s
  end

  def not_found
    [404, { "Content-Type" => "text/plain" }, ["Not Found"]]
  end
end
