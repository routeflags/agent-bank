# frozen_string_literal: true

# Issue #202: CSP の nonce 化に向けた棚卸しを機械的に出す。
#
# 生成物ではなく、リポジトリの app/views を走査するだけの読み取り専用スクリプト。
# Rails を起動しないので、どの環境でも `ruby script/csp_inventory.rb` で動く。
#
#   1. Haml の `:javascript` フィルタ（nonce の付かない生の <script> を出す）
#   2. `onclick=` などの属性ハンドラ（nonce では許可できない）
#   3. style 属性（`style="..."` と Haml の `style:` の 2 形式）
#   4. ビューに直書きされた `<script>` タグ
#
# `--html FILE...` を渡すと、代わりに保存済みの HTML を調べ、ページごとの
# インライン <script> の数と nonce の有無を出す（curl の結果を突き合わせる用）。
#
# 使い方:
#   ruby script/csp_inventory.rb                      # Markdown の表を標準出力へ
#   ruby script/csp_inventory.rb --html /tmp/*.html   # 描画結果の点検

VIEWS_DIR = File.expand_path("../app/views", __dir__)

# 属性ハンドラとみなす名前。JS の `element.onload = ...` は拾わないよう、
# 直後が `=` `:` `=>` で、かつ名前の直前が `.` でも単語文字でもないものだけを見る。
HANDLER_NAMES = %w[
  onabort onafterprint onbeforeprint onbeforeunload onblur onchange onclick
  oncontextmenu oncopy oncut ondoubleclick ondrag ondragend ondragenter
  ondragleave ondragover ondragstart ondrop onerror onfocus onhashchange
  oninput oninvalid onkeydown onkeypress onkeyup onload onmousedown
  onmouseenter onmouseleave onmousemove onmouseout onmouseover onmouseup
  onmousewheel onpaste onreset onresize onscroll onselect onsubmit onunload
  ontouchcancel ontouchend ontouchmove ontouchstart onwheel
].freeze

HANDLER_RE = /(?<![.\w])(#{HANDLER_NAMES.join('|')})\s*(=>|:|=)/
STYLE_HTML_RE = /style\s*=\s*"/
STYLE_HAML_RE = /\bstyle:\s*"/
RAW_SCRIPT_RE = /^\s*<script\b/

# 画面の見当づけはパスから機械的に決める（正確な描画の有無は --html で確認する）。
PAGE_GROUPS = [
  [/\Aapp\/views\/(layouts|analytics|layouts\/test)\//, "全ページ共通"],
  [/\Aapp\/views\/admin2\//, "管理画面（admin2）"],
  [/\Aapp\/views\/admin\//, "旧管理画面（admin）"],
  [/\Aapp\/views\/homepage\//, "トップ・一覧"],
  [/\Aapp\/views\/listings\//, "出品（作成・詳細）"],
  [/\Aapp\/views\/landing_page\//, "ランディングページ"],
  [/\Aapp\/views\/design\//, "デザイン編集"],
  [/\Aapp\/views\/(listing_conversations|transactions|confirm_conversations|accept_preauthorized_conversations|payment_settings|paypal_service)\//, "取引・決済"],
  [/\Aapp\/views\/(settings|people|invitations|sessions|testimonials|community_memberships)\//, "アカウント"],
  [/\Aapp\/views\/community_mailer\//, "メール"]
].freeze

def view_files
  Dir.glob(File.join(VIEWS_DIR, "**", "*")).select { |f| File.file?(f) }.sort
end

def rel(path)
  path.sub(%r{\A#{Regexp.escape(File.expand_path('..', __dir__))}/}, "")
end

def page_group(path)
  PAGE_GROUPS.each { |re, label| return label if re.match?(path) }
  "その他"
end

def read_lines(path)
  File.readlines(path, chomp: true)
rescue StandardError
  []
end

# Haml の `:javascript` フィルタ 1 つ分。開始行と JS 本体の行数を返す。
def javascript_filters(path)
  lines = read_lines(path)
  found = []
  lines.each_with_index do |line, i|
    next unless line =~ /\A(\s*):javascript\s*\z/

    indent = Regexp.last_match(1).length
    body = 0
    lines[(i + 1)..].to_a.each do |body_line|
      break if body_line.strip.empty?
      break unless body_line[/\A\s*/].length > indent

      body += 1
    end
    found << { line: i + 1, body: body }
  end
  found
end

# 1 ファイル 1 行の走査結果（ハンドラ、style、生 <script>）を集める。
#
# Haml のコメント行（`-#`・`/`・`//`）と HTML コメントは数えない。コメントに
# `onclick=` と書いただけの行をハンドラとして数えてしまうと、変換済みかどうかの
# 判定がずれるため。
Haml_COMMENT_RE = %r{\A\s*(?:-#|//|/(?:\s|$))}
HTML_COMMENT_RE = %r{\A\s*<!--}

def scan_text(path)
  hits = { handlers: [], style_html: 0, style_haml: 0, raw_script: [] }
  read_lines(path).each_with_index do |line, i|
    next if line =~ Haml_COMMENT_RE || line =~ HTML_COMMENT_RE

    hits[:style_html] += line.scan(STYLE_HTML_RE).size
    hits[:style_haml] += line.scan(STYLE_HAML_RE).size
    hits[:raw_script] << (i + 1) if line =~ RAW_SCRIPT_RE
    line.scan(HANDLER_RE) { hits[:handlers] << { line: i + 1, name: Regexp.last_match(1), value: line.strip } }
  end
  hits
end

# Markdown の表で出す。長いパスや値を 1 行に収めるため、幅は呼び出し側で詰める。
def table(headers, rows)
  out = +""
  out << "| #{headers.join(' | ')} |\n"
  out << "|#{(['---'] * headers.size).join('|')}|\n"
  rows.each { |row| out << "| #{row.join(' | ')} |\n" }
  out
end

def inventory_report
  files = view_files
  filters = []
  handlers = []
  style_html = []
  style_haml = []
  raw_scripts = []

  files.each do |path|
    name = rel(path)
    javascript_filters(path).each { |f| filters << [name, f[:line], f[:body]] }
    hits = scan_text(path)
    hits[:handlers].each { |h| handlers << [name, h[:line], h[:name]] }
    style_html << [name, hits[:style_html]] if hits[:style_html].positive?
    style_haml << [name, hits[:style_haml]] if hits[:style_haml].positive?
    hits[:raw_script].each { |line| raw_scripts << [name, line] }
  end

  out = +"# CSP 棚卸し（Issue #202）\n\n"
  out << "走査対象: `app/views` #{files.size} ファイル\n\n"

  out << "## 1. Haml の `:javascript` フィルタ: #{filters.size} 箇所 / #{filters.map(&:first).uniq.size} ファイル\n\n"
  out << "nonce の付かない生の `<script>` を出す。`javascript_tag` ではないため\n"
  out << "`content_security_policy_nonce_auto` の対象外。\n\n"
  out << table(
    ["ファイル", "行", "JS 本体の行数", "画面（パスから推定）"],
    filters.map { |name, line, body| ["`#{name}`", line, body, page_group(name)] }
  )

  out << "\n## 2. 属性ハンドラ: #{handlers.size} 箇所 / #{handlers.map(&:first).uniq.size} ファイル\n\n"
  out << "nonce では許可できない（`script-src-attr` は nonce を見ない）。\n\n"
  out << table(
    ["ファイル", "行", "属性", "画面（パスから推定）"],
    handlers.map { |name, line, attr| ["`#{name}`", line, "`#{attr}`", page_group(name)] }
  )

  style_total_html = style_html.sum { |(_, c)| c }
  style_total_haml = style_haml.sum { |(_, c)| c }
  out << "\n## 3. style 属性: #{style_total_html + style_total_haml} 箇所"
  out << "（`style=\"` #{style_total_html} 箇所 / Haml の `style:` #{style_total_haml} 箇所）\n\n"
  out << "nonce では属性を許可できないため CSS クラスへ移す必要がある。\n\n"
  style_rows = (style_html + style_haml).group_by(&:first).map do |name, entries|
    html = entries.sum { |(_, c)| c } # 同じファイルの 2 形式は合算する
    ["`#{name}`", html, page_group(name)]
  end.sort_by { |(_, count, _)| -count }
  out << table(["ファイル", "箇所数", "画面（パスから推定）"], style_rows)

  out << "\n## 4. ビュー直書きの `<script>` タグ: #{raw_scripts.size} 箇所 / #{raw_scripts.map(&:first).uniq.size} ファイル\n\n"
  out << table(
    ["ファイル", "行", "画面（パスから推定）"],
    raw_scripts.map { |name, line| ["`#{name}`", line, page_group(name)] }
  )

  out
end

def html_report(paths)
  out = +"# 描画結果のインライン script（Issue #202）\n\n"
  rows = []
  paths.each do |path|
    html = File.read(path)
    tags = html.scan(/<script\b([^>]*)>/).flatten
    inline = tags.reject { |attrs| attrs.include?("src=") }
    executable = inline.reject { |attrs| attrs =~ /type="(application\/json|text\/template|text\/plain)"/ }
    with_nonce = executable.select { |attrs| attrs =~ /\bnonce=/ }
    rows << ["`#{File.basename(path)}`", tags.size, executable.size, with_nonce.size, executable.size - with_nonce.size,
             with_nonce.map { |a| a[/nonce="([^"]+)"/, 1] }.compact.uniq.join(", ").then { |v| v.empty? ? "—" : v }]
  end
  out << table(["HTML", "<script> 総数", "実行される inline", "nonce あり", "nonce なし", "nonce の値"], rows)
  out
end

if ARGV.first == "--html"
  paths = ARGV[1..]
  abort "usage: ruby script/csp_inventory.rb --html FILE..." if paths.empty?
  puts html_report(paths)
else
  puts inventory_report
end
