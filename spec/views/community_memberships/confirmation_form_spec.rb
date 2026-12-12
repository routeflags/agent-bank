# frozen_string_literal: true

require 'rails_helper'

# 確認待ち画面のメールアドレス表示（Issue #157）。
#
# この partial は確認待ちのメールアドレスを翻訳に埋め込んで `.html_safe` して
# いた。メールアドレスは `Email` の形式検証で `<` を弾いているが、検証を経ていない
# 既存行があっても画面が HTML を実行しないことを固定する。
#
# 通常の request spec は application レイアウト（webpack 成果物）を必要とするため、
# レイアウトを外して partial 単体を描画する（`spec/views/monthly_plans_render_spec.rb`
# と同じやり方）。
RSpec.describe 'community_memberships/confirmation_form' do
  let(:community) { FactoryBot.create(:community, settings: { 'locales' => ['ja'] }) }
  let(:person) do
    FactoryBot.create(:person, community_id: community.id, is_admin: 1)
  end
  let(:pending_email) { '<img src=x onerror=alert(1)>@example.com' }

  around do |example|
    I18n.with_locale(:ja) { example.run }
  end

  before do
    # 形式検証を通さずに、フィールドの HTML を含む確認待ちメールを再現する
    Email.new(person_id: person.id,
              community_id: community.id,
              address: pending_email).save(validate: false)

    FactoryBot.create(:community_membership, person: person, community: community,
                                             status: 'pending_email_confirmation')
  end

  def render_form
    ApplicationController.render(
      partial: 'community_memberships/confirmation_form',
      layout: false,
      locals: { support_email: 'support@example.com' },
      assigns: { current_user: person, current_community: community }
    )
  end

  it 'メールアドレスに含まれる HTML をエスケープして出す（管理者向け）' do
    html = render_form

    expect(html).to include('&lt;img src=x onerror=alert(1)&gt;@example.com')
    expect(html).not_to include('<img src=x onerror=alert(1)>')
  end

  it 'メールアドレスに含まれる HTML をエスケープして出す（一般利用者向け）' do
    person.update_column(:is_admin, 0)
    html = render_form

    expect(html).to include('&lt;img src=x onerror=alert(1)&gt;@example.com')
    expect(html).not_to include('<img src=x onerror=alert(1)>')
  end
end
