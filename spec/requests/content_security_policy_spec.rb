# frozen_string_literal: true

require "rails_helper"

# CSP の導入（Issue #191）。
#
# 強制ではなく **Report-Only** で配る。違反レポートの受け口（`/csp-report`）は
# コントローラを通さず、ログに 1 行残して 204 を返す。
RSpec.describe "Content-Security-Policy", type: :request do
  it "Report-Only のヘッダを返し、report-uri に /csp-report を指す" do
    get "/"

    header = response.headers["Content-Security-Policy-Report-Only"]
    expect(header).to be_present
    expect(header).to include("default-src 'self'")
    expect(header).to include("report-uri /csp-report")
    # 強制ヘッダは出さない（切り替えるまで画面を壊さない）。
    expect(response.headers["Content-Security-Policy"]).to be_nil
  end

  it "違反レポートを受け取り、ログに残して 204 を返す" do
    payload = {
      "csp-report" => {
        "document-uri" => "https://example.test/ja/",
        "violated-directive" => "script-src",
        "blocked-uri" => "https://evil.test/x.js"
      }
    }.to_json

    allow(Rails.logger).to receive(:info)
    post "/csp-report", params: payload, headers: { "CONTENT_TYPE" => "application/csp-report" }

    expect(response).to have_http_status(:no_content)
    expect(Rails.logger).to have_received(:info).with(/\[csp\] .*evil\.test/)
  end
end
