# frozen_string_literal: true

require 'rails_helper'

# Issue #178: マイグレーション後は USD のウォレットが残らず、JPY に統一される。
# 残高を書き換える場合は credit_transactions に相殺記録を必ず残す。
#
# 列の DEFAULT 変更は DDL（暗黙コミット）なので no-transaction で実行する。
RSpec.describe Wallet, "currency", :'no-transaction' => true do
  it "新規ウォレットの既定通貨は JPY" do
    Wallet.reset_column_information
    expect(Wallet.new.currency).to eq("JPY")
  end

  it "BillingConfig の既定通貨は JPY" do
    expect(BillingConfig.currency).to eq("JPY")
  end

  it "Person#find_or_create_wallet! は JPY で作る" do
    community = FactoryBot.create(:community)
    person = FactoryBot.create(:person, community_id: community.id)

    wallet = person.find_or_create_wallet!(community: community)
    expect(wallet.currency).to eq("JPY")
  end

  describe "Wallet#topup!" do
    let(:community) { FactoryBot.create(:community) }
    let(:person) { FactoryBot.create(:person, community_id: community.id) }
    let(:wallet) do
      FactoryBot.create(:wallet, person: person, community: community, balance_cents: 0)
    end

    it "円単位で加算し、台帳に stripe_payment_id を残す" do
      tx = wallet.topup!(500, stripe_payment_id: "pi_1")

      expect(wallet.reload.balance_cents).to eq(500)
      expect(tx.transaction_type).to eq("topup")
      expect(tx.metadata).to include("pi_1")
    end

    it "同じ stripe_payment_id では二重加算しない" do
      wallet.topup!(500, stripe_payment_id: "pi_1")

      expect(wallet.topup!(500, stripe_payment_id: "pi_1")).to be_nil
      expect(wallet.reload.balance_cents).to eq(500)
      expect(wallet.credit_transactions.where(transaction_type: "topup").count).to eq(1)
    end

    it "接頭辞が同じ別 ID（pi_1 と pi_10）を区別する" do
      wallet.topup!(500, stripe_payment_id: "pi_1")
      wallet.topup!(600, stripe_payment_id: "pi_10")

      expect(wallet.reload.balance_cents).to eq(1100)
      expect(wallet.credit_transactions.where(transaction_type: "topup").count).to eq(2)
    end

    it "試行記録があっても person を削除できる（外部キーで詰まらない）" do
      FactoryBot.create(:wallet_topup_attempt,
                        wallet: wallet,
                        amount_cents: 500,
                        stripe_checkout_session_id: "cs_cascade")

      expect { person.destroy }.to change(Wallet, :count).by(-1)
      expect(WalletTopupAttempt.where(wallet_id: wallet.id).count).to eq(0)
    end
  end
end
