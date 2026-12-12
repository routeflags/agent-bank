# frozen_string_literal: true

# 画像アップロードの許可形式を 1 か所で定義し、モデルごとに宣言する（Issue #158）。
#
# 画像は public/system 配下に保存され、同一オリジンでそのまま配信される。
# 拡張子を制限しないと、HTML や SVG を画像のふりをして置かれ、閲覧者のブラウザで
# スクリプトとして実行される余地が残る（X-Content-Type-Options: nosniff は
# 同一オリジンで配信される HTML を止めない）。
#
# 使い方:
#
#   class ListingImage < ApplicationRecord
#     include ImageAttachmentValidation
#
#     has_attached_file :image
#     validates_image_attachment :image
#   end
#
# 判定は 4 つ。いずれも Paperclip が実体から検出した値で行う。
#
#   1. Content-Type が許可形式か（宣言値。単独では偽装に弱い）
#   2. 拡張子が許可形式か（拡張子が無いファイル名は許可）
#   3. Content-Type の偽装がないか（宣言された MIME・拡張子と実体の不一致）
#   4. サイズが上限以内か
#
# 3 は has_attached_file が自動で付ける（kt-paperclip の add_required_validations。
# 新規アップロード時だけ実行される）ため、ここでは宣言しない。
# 2 が要るのは、実体が画像のまま拡張子だけ .html に付け替える偽装を
# 1 と 3 だけでは止められないため。
module ImageAttachmentValidation
  extend ActiveSupport::Concern

  # ブラウザが表示でき、HTML / XML として解釈されない形式だけを許可する。
  # SVG は XML であり script 要素を持てるため許可しない。
  CONTENT_TYPES = %w[image/jpeg image/png image/gif image/webp].freeze

  # HEIC / HEIF は iPhone の既定形式。config/initializers/paperclip.rb が
  # 受け取り時に PNG（ファイル名は .heic.png）へ変換するため、入力としてだけ許可する。
  HEIC_CONTENT_TYPES = %w[image/heic image/heif].freeze

  FILE_EXTENSIONS = %w[jpg jpeg png gif webp heic heif].freeze

  # Caddy の request_body max_size（25MB）より十分小さく、通常の写真・
  # スクリーンショットが通る大きさ。
  DEFAULT_MAX_FILE_SIZE = 10.megabytes

  class_methods do
    def validates_image_attachment(name,
                                   max_size: DEFAULT_MAX_FILE_SIZE,
                                   content_types: CONTENT_TYPES + HEIC_CONTENT_TYPES,
                                   file_extensions: FILE_EXTENSIONS)
      # 拡張子と偽装の検証は「新しいファイルが割り当てられたとき」だけ行う。
      # 既存の画像には拡張子を持たないファイル名があり、常時検証すると画像と
      # 無関係な保存（プロフィール編集など）が失敗してしまう。
      new_upload = ->(record) { record.public_send(name).dirty? }

      # 拡張子が無いファイル名も許可する。StringIO / data URI 経由のアップロードは
      # `data` のような拡張子なしの名前になり（spec/fixtures の画像差し込みや
      # 既存データで実在）、拡張子が無ければブラウザは画像として解釈しない。
      # 実体が画像であることは Content-Type とスプーフ検証で確かめている。
      file_name_patterns = file_extensions.map { |ext| /\.#{Regexp.escape(ext)}\z/i } + [/\A[^.]+\z/]

      validates_attachment_content_type name,
                                        content_type: content_types,
                                        message: :attachment_content_type_invalid,
                                        add_validation_errors_to: :base

      validates_attachment_file_name name,
                                     matches: file_name_patterns,
                                     message: :attachment_extension_invalid,
                                     add_validation_errors_to: :base,
                                     if: new_upload

      validates_attachment_size name,
                                less_than: max_size,
                                message: :attachment_file_too_large,
                                add_validation_errors_to: :base
    end
  end
end
