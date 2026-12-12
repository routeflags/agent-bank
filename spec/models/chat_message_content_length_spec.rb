# frozen_string_literal: true

require "rails_helper"

# 1 メッセージの本文の上限（Issue #197）。
#
# WebSocket（PersonaChatChannel）と API（persona_runs）の両経路が
# `ChatMessage` を通るため、上限はモデルで 1 回だけ効かせる。
RSpec.describe ChatMessage, type: :model do
  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }
  let(:listing) { FactoryBot.create(:listing, community_id: community.id, author: person) }
  let(:chat_session) { FactoryBot.create(:chat_session, person_id: person.id, listing_id: listing.id) }

  def build_message(content)
    ChatMessage.new(chat_session: chat_session, role: "user", content: content)
  end

  it "上限ちょうどの本文は保存できる" do
    expect(build_message("あ" * ChatMessage::MAX_CONTENT_LENGTH)).to be_valid
  end

  it "上限を超える本文は弾く" do
    message = build_message("あ" * (ChatMessage::MAX_CONTENT_LENGTH + 1))

    expect(message).not_to be_valid
    expect(message.errors[:content]).to be_present
  end

  it "本文が無い（nil）メッセージは長さでは弾かない（既存の経路を壊さない）" do
    expect(build_message(nil)).to be_valid
  end
end
