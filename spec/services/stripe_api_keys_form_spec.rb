# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Payments::StripeApiKeysForm do
  let(:publishable_key) { "pk_test_#{'p' * 30}" }

  def valid_form(secret_key:, public_key: publishable_key)
    described_class.new(api_private_key: secret_key, api_publishable_key: public_key)
  end

  it "標準の test secret key を受け付ける" do
    expect(valid_form(secret_key: "sk_test_#{'s' * 30}")).to be_valid
  end

  it "test restricted key（rk_test_）を受け付ける" do
    expect(valid_form(secret_key: "rk_test_#{'r' * 30}")).to be_valid
  end

  it "無効な prefix の secret key を拒否する" do
    expect(valid_form(secret_key: "rk_live_#{'r' * 30}")).not_to be_valid
  end

  it "secret key の長さが許可範囲外なら拒否する" do
    expect(valid_form(secret_key: "rk_test_short")).not_to be_valid
  end

  it "publishable key の形式チェックを維持する" do
    expect(valid_form(secret_key: "rk_test_#{'r' * 30}", public_key: "not-a-pk")).not_to be_valid
  end

  describe "環境ごとの secret key pattern" do
    let(:settings) { YAML.unsafe_load_file(Rails.root.join("config/config.defaults.yml")) }

    it "production は sk_live_ と rk_live_ を許可し、test key を拒否する" do
      pattern = Regexp.new(settings.fetch("production").fetch("stripe_private_key_pattern"))

      expect(pattern).to match("sk_live_#{'s' * 30}")
      expect(pattern).to match("rk_live_#{'r' * 30}")
      expect(pattern).not_to match("rk_test_#{'r' * 30}")
    end

    it "staging は test と live の sk_ / rk_ を許可する" do
      pattern = Regexp.new(settings.fetch("staging").fetch("stripe_private_key_pattern"))

      %w[sk_test_ rk_test_ sk_live_ rk_live_].each do |prefix|
        expect(pattern).to match("#{prefix}#{'x' * 30}")
      end
    end
  end
end
