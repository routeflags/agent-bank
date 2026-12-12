require "spec_helper"

# Issue #161: 出品説明の Markdown はリンクのスキームを制限する。
#
# ランディングページ側（CustomLandingPage::MarkdownHelper）は `safe_links_only`
# を指定済み。 /browe やメールで使うこちらも同じ方針に揃え、`javascript:` などの
# スキームが `href` に入らないことを固定する。
describe MarkdownHelper, type: :helper do
  def rendered(text)
    helper.markdown(text)
  end

  it "http / https のリンクはそのまま出す" do
    expect(rendered("[例](https://example.com/a)"))
      .to include('<a href="https://example.com/a">例</a>')
  end

  it "相対パスとアンカーはリンクとして出す" do
    expect(rendered("[一覧](/ja/browse)")).to include('<a href="/ja/browse">一覧</a>')
    expect(rendered("[先頭](#top)")).to include('<a href="#top">先頭</a>')
  end

  it "autolink の URL は従来どおりリンクになる" do
    expect(rendered("https://example.com/x")).to include('<a href="https://example.com/x">')
  end

  it "javascript: スキームのリンクは生成しない" do
    html = rendered("[click](javascript:alert(1))")

    expect(html).not_to include("<a")
    expect(html).not_to include("href")
    # リンクにせず、書かれたテキストとして残す
    expect(html).to include("click")
  end

  it "スキームの大文字小文字を変えても通さない" do
    expect(rendered("[click](JaVaScRiPt:alert(1))")).not_to include("<a")
  end

  it "vbscript: / data: のリンクも生成しない" do
    expect(rendered("[click](vbscript:msgbox(1))")).not_to include("<a")
    expect(rendered("[click](data:text/html;base64,PHNjcmlwdD4=)")).not_to include("<a")
  end

  it "生の HTML は引き続き無効（filter_html）" do
    html = rendered("<script>alert(1)</script>")

    expect(html).not_to include("<script")
  end

  it "markdown_line_break_to_paragraph も同じレンダラを使う" do
    expect(helper.markdown_line_break_to_paragraph("[click](javascript:alert(1))"))
      .not_to include("<a")
  end
end
