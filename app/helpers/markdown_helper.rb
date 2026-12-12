module MarkdownHelper
  def markdown(text)
    if text.is_a?(String)
      markdown_renderer.render(text).html_safe
    end
  end

  def markdown_renderer
    @markdown_renderer ||= Redcarpet::Markdown.new(
      Redcarpet::Render::HTML.new(
        filter_html: true,
        hard_wrap: true,
        no_images: true,
        no_styles: true,
        # リンクは安全なスキーム（http / https / mailto / 相対パス）だけを出す。
        # `[x](javascript:...)` のようなリンクはリンク自体を生成せず、本文の
        # テキストとして残す。ランディングページ側
        # （CustomLandingPage::MarkdownHelper）と同じ方針（Issue #161）。
        safe_links_only: true
      ),
      strikethrough: true,
      underline: true,
      autolink: true,
      tables: true
    )
  end

  def markdown_line_break_to_paragraph(text)
    if text.is_a?(String)
      lines = ArrayUtils.trim(text.split(/\n/))
      lines.map do |line|
        markdown_renderer.render(line)
      end.join(' ').html_safe
    end
  end
end
