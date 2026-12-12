# frozen_string_literal: true

require 'rails_helper'

# 管理画面のドメイン設定見出し（Issue #192）。
#
# ここは `t('admin2.domain.domain_adress', url: ...).html_safe` でコミュニティの
# ドメインを翻訳に埋め込んでいた。ドメインは管理者が設定する値なので、既存行に
# HTML が入っていても画面が実行しないことを固定する。
#
# 通常の request spec は application レイアウト（webpack 成果物）を必要とするため、
# partial 単体を描画する（`spec/views/community_memberships/confirmation_form_spec.rb`
# と同じやり方）。
RSpec.describe 'admin2/general/domains/header' do
  let(:payload) { 'evil.example"><script>alert(1)</script>' }
  let(:community) { FactoryBot.create(:community, settings: { 'locales' => ['en'] }, use_domain: true) }
  let(:presenter) do
    Admin::DomainsPresenter.new(
      service: Admin::DomainsService.new(
        community: community,
        plan: { features: { whitelabel: true } },
        params: {}
      )
    )
  end

  before do
    # 形式検証を通さずに、HTML を含むドメインの既存行を再現する
    community.update_column(:domain, payload)
    community.reload
  end

  def render_header
    ApplicationController.render(
      partial: 'admin2/general/domains/header',
      layout: false,
      assigns: { presenter: presenter }
    )
  end

  it 'コミュニティのドメインをエスケープして出す' do
    html = render_header

    expect(html).to include('&lt;script&gt;alert(1)&lt;/script&gt;')
    expect(html).not_to include('<script>alert(1)</script>')
  end
end
