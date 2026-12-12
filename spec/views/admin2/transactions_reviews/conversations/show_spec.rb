# frozen_string_literal: true

require 'rails_helper'

# 管理画面の会話詳細（Issue #192）。
#
# 見出しの `t("admin2.view_conversations.participants", ...)` を `.html_safe` して
# おり、利用者が設定できる表示名（given_name 等）がエスケープされないまま出ていた。
# 表示名に HTML が入っていても画面が実行しないことを固定する。
#
# 通常の request spec は application レイアウト（webpack 成果物）を必要とするため、
# テンプレート単体を描画する（`spec/views/community_memberships/confirmation_form_spec.rb`
# と同じやり方）。
RSpec.describe 'admin2/transactions_reviews/conversations/show' do
  let(:payload) { '<img src=x onerror=alert(1)>' }
  let(:community) { FactoryBot.create(:community, settings: { 'locales' => ['en'] }) }
  let(:starter) { FactoryBot.create(:person, community_id: community.id, username: 'show192starter') }
  let(:recipient) { FactoryBot.create(:person, community_id: community.id, username: 'show192recipient') }

  let(:conversation) do
    FactoryBot.create(:conversation, community: community).tap do |c|
      FactoryBot.create(:participation, conversation: c, person: starter, is_starter: true)
      FactoryBot.create(:participation, conversation: c, person: recipient, is_starter: false)
    end
  end

  let(:service) do
    Admin2::ConversationsService.new(
      community: community,
      params: ActionController::Parameters.new(id: conversation.id)
    ).tap do |s|
      # 見出し（参加者の表示名）を見るための spec なので、メッセージ一覧は空にする
      allow(s).to receive(:conversation_messages).and_return([])
    end
  end

  before do
    # 表示名は利用者が設定できるので、形式検証を通さない既存行を再現する
    starter.update_columns(given_name: payload, image_file_name: 'avatar.png')
    recipient.update_columns(given_name: payload, image_file_name: 'avatar.png')
    conversation
  end

  def render_show
    Admin2::TransactionsReviews::ConversationsController.render(
      template: 'admin2/transactions_reviews/conversations/show',
      layout: false,
      assigns: { service: service }
    )
  end

  it '参加者の表示名をエスケープして出す' do
    html = render_show

    expect(html).to include('&lt;img src=x onerror=alert(1)&gt;')
    expect(html).not_to include('<img src=x onerror=alert(1)>')
  end
end
