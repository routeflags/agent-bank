# frozen_string_literal: true

module CustomLandingPage
  # ランディングページの背景画像（ActiveStorage 経由）の許可形式（Issue #158）。
  #
  # ActiveStorage はモデル検証を持たず、blob の content_type をそのまま
  # 同一オリジンで配信する。HTML / SVG を保存すると閲覧者のブラウザでスクリプトとして
  # 実行されるため、保存前にここで判定する。
  # 許可する形式は Paperclip の ImageAttachmentValidation と揃える。
  class AssetValidator
    class InvalidFileError < StandardError; end

    # ブラウザが表示でき、HTML / XML として解釈されない形式。
    ALLOWED_CONTENT_TYPES = ImageAttachmentValidation::CONTENT_TYPES
    ALLOWED_EXTENSIONS = %w[jpg jpeg png gif webp].freeze
    MAX_FILE_SIZE = ImageAttachmentValidation::DEFAULT_MAX_FILE_SIZE

    class << self
      # 受け付けられないアップロードなら InvalidFileError を投げる。
      # 呼び出し側（SectionService）はエラーをそのまま管理画面の flash に出す。
      def validate!(file)
        raise InvalidFileError, err(:landing_page_asset_extension_invalid) unless allowed_extension?(file)
        raise InvalidFileError, err(:landing_page_asset_content_type_invalid) unless allowed_content?(file)
        raise InvalidFileError, err(:landing_page_asset_too_large) if file.size.to_i > MAX_FILE_SIZE

        true
      end

      private

      def allowed_extension?(file)
        extension = File.extname(file.original_filename.to_s).delete_prefix(".").downcase
        ALLOWED_EXTENSIONS.include?(extension)
      end

      # 宣言された Content-Type ではなく実体で判定する。
      def allowed_content?(file)
        ALLOWED_CONTENT_TYPES.include?(detect_content_type(file))
      end

      def detect_content_type(file)
        File.open(file.path) { |io| Marcel::MimeType.for(io) }
      rescue Errno::ENOENT, TypeError
        file.content_type.to_s
      end

      def err(key)
        I18n.t(key, scope: "errors.messages")
      end
    end
  end
end
