# frozen_string_literal: true

require "rails_helper"

# CSP の導入（Issue #191）と nonce 化（Issue #202）。
#
# 強制ではなく **Report-Only** で配る。緩和（`'unsafe-inline'` / `img-src https:`）
# は「外すと壊れる」と実測で確認したものだけを残している。`'unsafe-eval'` は
# #202 の最終段階で外した（読み込み時に評価される呼び出しが無いことを配信
# バンドルで確認済み）。実測と判断は `documents/guides/security_hardening.md`
# の 9.8。違反レポートの受け口（`/csp-report`）はコントローラを通さず、1 行だけ
# ログに残して 204 を返す。
RSpec.describe "Content-Security-Policy", type: :request do
  def policy_header
    response.headers["Content-Security-Policy-Report-Only"]
  end

  it "Report-Only のヘッダを返し、report-uri に /csp-report を指す" do
    get "/"

    expect(policy_header).to be_present
    expect(policy_header).to include("default-src 'self'")
    expect(policy_header).to include("base-uri 'self'")
    expect(policy_header).to include("object-src 'none'")
    expect(policy_header).to include("frame-ancestors 'self'")
    expect(policy_header).to include("form-action 'self'")
    expect(policy_header).to include("report-uri /csp-report")
    # 強制ヘッダは出さない（切り替えるまで画面を壊さない）。
    expect(response.headers["Content-Security-Policy"]).to be_nil
  end

  # ここが変わったら 9.8 の根拠（バンドルの eval 呼び出し、Haml の
  # `:javascript`、`style="..."` の件数）も見直すこと。
  it "残している緩和は実測で必要なものだけ" do
    get "/"

    expect(policy_header).to include("script-src 'self' 'unsafe-inline'")
    # 読み込み時に評価される `Function("return this")()` / `eval` は無い。
    expect(policy_header).not_to include("unsafe-eval")
    expect(policy_header).to include("style-src 'self' 'unsafe-inline'")
    expect(policy_header).to include("img-src 'self' data: https:")
    expect(policy_header).to include("font-src 'self' data:")
    expect(policy_header).to include("connect-src 'self' wss:")
  end

  it "違反レポートを 1 行の key=value に縮めてログに残し、204 を返す" do
    payload = {
      "csp-report" => {
        "document-uri" => "https://example.test/ja/",
        "violated-directive" => "script-src-elem",
        "blocked-uri" => "https://evil.test/x.js"
      }
    }.to_json

    allow(Rails.logger).to receive(:info)
    post "/csp-report", params: payload, headers: { "CONTENT_TYPE" => "application/csp-report" }

    expect(response).to have_http_status(:no_content)
    expect(Rails.logger).to have_received(:info).with(
      "[csp] violated_directive=script-src-elem blocked_uri=https://evil.test/x.js " \
      "document_uri=https://example.test/ja/"
    )
  end

  # レポートは誰でも送れる。改行をそのまま通すとログ行を偽造できる。
  it "改行や制御文字を潰して 1 行に収める" do
    payload = {
      "csp-report" => {
        "document-uri" => "https://example.test/ja/",
        "violated-directive" => "style-src",
        "blocked-uri" => "inline\n[csp] violated_directive=fake"
      }
    }.to_json

    allow(Rails.logger).to receive(:info)
    post "/csp-report", params: payload, headers: { "CONTENT_TYPE" => "application/csp-report" }

    expect(response).to have_http_status(:no_content)
    expect(Rails.logger).to have_received(:info).with(
      "[csp] violated_directive=style-src " \
      "blocked_uri=inline [csp] violated_directive=fake " \
      "document_uri=https://example.test/ja/"
    )
  end

  # 形式の違う本文（壊れた JSON、Reporting API の配列など）でも 204 で受け流す。
  it "JSON でない本文でも 204 を返し、先頭だけ残す" do
    allow(Rails.logger).to receive(:info)
    post "/csp-report", params: "not json", headers: { "CONTENT_TYPE" => "application/csp-report" }

    expect(response).to have_http_status(:no_content)
    expect(Rails.logger).to have_received(:info).with("[csp] raw=not json")
  end

  # 誰でも POST できるので、解釈できない形でも 5xx にしない。
  it "Reporting API の配列形式でも 204 を返す" do
    payload = [{ "type" => "csp-violation", "body" => { "blockedURL" => "https://evil.test/x.js" } }].to_json

    allow(Rails.logger).to receive(:info)
    post "/csp-report", params: payload, headers: { "CONTENT_TYPE" => "application/reports+json" }

    expect(response).to have_http_status(:no_content)
    expect(Rails.logger).to have_received(:info).with(/\A\[csp\] raw=\[\{.*evil\.test/)
  end
end
