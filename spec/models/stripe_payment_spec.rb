# frozen_string_literal: true

require 'rails_helper'

RSpec.describe StripePayment do
  describe ".payout_attention" do
    def create_payment(overrides = {})
      FactoryBot.create(:stripe_payment, { transaction_id: 42, community_id: 1 }.merge(overrides))
    end

    it "差し止め中の支払いを抽出する" do
      blocked = create_payment(payout_blocked_at: Time.current, payout_blocked_reason: "差し止め")
      create_payment

      expect(described_class.payout_attention).to contain_exactly(blocked)
    end

    it "送金失敗の支払いも抽出する" do
      failed = create_payment(payout_failed_at: Time.current, payout_error: "stripe down")
      create_payment

      expect(described_class.payout_attention).to contain_exactly(failed)
    end

    it "差し止めも失敗もない支払いは抽出しない" do
      create_payment

      expect(described_class.payout_attention).to be_empty
    end

    it "送金済みの支払いはフラグが残っていても抽出しない" do
      create_payment(status: "transfered", payout_blocked_at: Time.current)

      expect(described_class.payout_attention).to be_empty
    end

    it "キャンセル済みの支払いも抽出しない" do
      create_payment(status: "canceled", payout_failed_at: Time.current)

      expect(described_class.payout_attention).to be_empty
    end
  end
end
