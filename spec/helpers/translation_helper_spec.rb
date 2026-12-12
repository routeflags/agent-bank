# frozen_string_literal: true

require 'spec_helper'

# 翻訳に値を埋め込むときのエスケープ（Issue #192）。
#
# `t(...).html_safe` を直接使うと補間値がエスケープされない。
# 補間値を含む翻訳はすべて `t_html` を通す方針なので、その振る舞いをここで固定する。
RSpec.describe TranslationHelper, type: :helper do
  # 期待値に英語の文言（"Transaction #42" / "past 5 days"）を含むため、
  # 環境の既定ロケールに左右されないよう en で固定する。
  around do |example|
    I18n.with_locale(:en) { example.run }
  end

  it "補間値をエスケープしてから翻訳に埋め込む" do
    url = 'https://example.com/"><img src=x onerror=alert(1)>'
    html = helper.t_html('admin2.domain.domain_adress', url: url)

    expect(html).to include('&lt;img src=x onerror=alert(1)&gt;')
    expect(html).not_to include('<img src=x')
    expect(html).to be_html_safe
  end

  it "html_safe な値（link_to の出力）はマークアップとしてそのまま通す" do
    link = helper.link_to('出品タイトル', '/ja/listings/1')
    html = helper.t_html('admin2.manage_transactions.transaction_for', link: link, transaction_id: 42)

    expect(html).to include(link)
    expect(html).to include('Transaction #42')
  end

  it "マークアップを含まない翻訳でも値をエスケープする" do
    html = helper.t_html('sessions.confirmation_pending.your_current_email_is',
                         email: '<script>alert(1)</script>@example.com')

    expect(html).to include('&lt;script&gt;alert(1)&lt;/script&gt;@example.com')
    expect(html).not_to include('<script>')
  end

  it "count: はエスケープせず I18n に渡す（複数形の判定を壊さない）" do
    singular = helper.t_html('emails.community_updates_v2.intro_paragraph', count: 1, service_name: 'Lamprey')
    plural = helper.t_html('emails.community_updates_v2.intro_paragraph', count: 5, service_name: 'Lamprey')

    expect(singular).to eq(helper.t('emails.community_updates_v2.intro_paragraph', count: 1, service_name: 'Lamprey'))
    expect(plural).to include('past 5 days')
  end
end
