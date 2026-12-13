# frozen_string_literal: true

require 'spec_helper'

# 本番で配信する収集物（Sprockets の application.js）に既知脆弱な jQuery 1.x が
# 混ざっていないことを守る（Issue #204、CVE-2019-11358 / CVE-2020-11022・11023）。
describe "配信する application.js の jQuery" do
  it "jQuery 3.7 系を配信し、1.x を含まない" do
    js = Rails.application.assets["application.js"].to_s

    expect(js).to include("jQuery JavaScript Library v3.7")
    expect(js).not_to include("jQuery JavaScript Library v1.")
  end
end
