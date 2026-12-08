require "spec_helper"

RSpec.describe TwoFactorHelper, type: :helper do
  let(:provisioning_uri) do
    ROTP::TOTP.new(ROTP::Base32.random, issuer: "Sharetribe").provisioning_uri("testperson")
  end

  describe "#two_factor_qr_code_svg" do
    it "returns an inline svg element" do
      svg = helper.two_factor_qr_code_svg(provisioning_uri)

      expect(svg).to start_with("<svg")
      expect(svg).to end_with("</svg>")
    end

    it "omits the XML declaration so that the element can be embedded in HTML" do
      svg = helper.two_factor_qr_code_svg(provisioning_uri)

      expect(svg).not_to include("<?xml")
    end

    it "scales with CSS instead of a fixed pixel size" do
      svg = helper.two_factor_qr_code_svg(provisioning_uri)

      expect(svg).to include("viewBox=")
    end

    it "encodes the same QR code for the same URI" do
      expect(helper.two_factor_qr_code_svg(provisioning_uri))
        .to eq helper.two_factor_qr_code_svg(provisioning_uri)
    end
  end
end
