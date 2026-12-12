# == Schema Information
#
# Table name: chat_attachments
#
#  id                 :integer          not null, primary key
#  chat_session_id    :integer          not null
#  person_id          :string(255)      not null
#  image_file_name    :string(255)
#  image_content_type :string(255)
#  image_file_size    :integer
#  image_updated_at   :datetime
#  created_at         :datetime         not null
#  updated_at         :datetime         not null
#
# Indexes
#
#  fk_rails_617d1d368c  (chat_session_id)
#  fk_rails_f9af74d956  (person_id)
#

# frozen_string_literal: true

# Image attachment for chat messages (DESIGN.md §15 composer 📎 control).
# Uploaded via API::V1::ChatAttachmentsController, referenced from
# ChatMessage#metadata["attachment_id"].
class ChatAttachment < ApplicationRecord
  include ImageAttachmentValidation

  belongs_to :chat_session
  belongs_to :person

  has_attached_file :image,
                    styles: { medium: "600x600>" },
                    convert_options: { all: "-strip" }

  # チャットの添付は会話に埋め込む画像だけ。サイズは既存の 5MB を維持する
  # （一般の画像アップロードは 10MB。Issue #158）。
  validates_image_attachment :image, max_size: 5.megabytes
end
