# frozen_string_literal: true

require 'rails_helper'

require Rails.root.join("db/migrate/20261213000000_change_wallet_currency_to_jpy").to_s

# Issue #178: 既存 USD ウォレットを JPY に統一するデータマイグレーション。
#
# 本番の USD 残高は検証データで、換算せずゼロ起点にする（オーナー判断）。
# ただし台帳（credit_transactions）と balance_cents が食い違わないよう、
# 相殺取引を 1 件入れてから 0 にすることを検証する。
RSpec.describe ChangeWalletCurrencyToJpy, :'no-transaction' => true do
  let(:migration) { described_class.new }
  let(:community) { FactoryBot.create(:community) }
  let(:person) { FactoryBot.create(:person, community_id: community.id) }

  def create_wallet(balance_cents, currency)
    wallet = FactoryBot.create(:wallet,
                              person: person,
                              community: community,
                              balance_cents: 0)
    # 本番と同じく「残高は台帳から積まれたもの」として作る。
    wallet.topup!(balance_cents, stripe_payment_id: "pi_seed_#{balance_cents}") if balance_cents.positive?
    wallet.update_columns(currency: currency)
    wallet.reload
  end

  after do
    ActiveRecord::Base.connection.change_column_default(:wallets, :currency, "JPY")
    Wallet.reset_column_information
  end

  it "USD 残高を相殺取引で消して JPY にする" do
    wallet = create_wallet(602_001, "USD")

    migration.up
    wallet.reload

    expect(wallet.currency).to eq("JPY")
    expect(wallet.balance_cents).to eq(0)

    reset = wallet.credit_transactions.where(transaction_type: "currency_reset").sole
    expect(reset.amount_cents).to eq(-602_001)
    expect(reset.metadata).to include("usd_to_jpy_reset")
    expect(reset.metadata).to include("USD")

    # 台帳の合計 = 残高（矛盾しない）
    expect(wallet.credit_transactions.sum(:amount_cents)).to eq(wallet.balance_cents)
  end

  it "残高 0 の USD 行は相殺取引を作らず通貨だけ変える" do
    wallet = create_wallet(0, "USD")

    migration.up
    wallet.reload

    expect(wallet.currency).to eq("JPY")
    expect(wallet.credit_transactions.where(transaction_type: "currency_reset").count).to eq(0)
  end

  it "既に JPY の行は何もしない" do
    wallet = create_wallet(1500, "JPY")

    migration.up
    wallet.reload

    expect(wallet.currency).to eq("JPY")
    expect(wallet.balance_cents).to eq(1500)
    expect(wallet.credit_transactions.where(transaction_type: "currency_reset").count).to eq(0)
  end

  it "再実行しても相殺取引は重複しない（冪等）" do
    wallet = create_wallet(1200, "USD")

    migration.up
    migration.up

    expect(wallet.credit_transactions.where(transaction_type: "currency_reset").count).to eq(1)
    expect(wallet.reload.balance_cents).to eq(0)
  end

  it "相殺取引の後に UPDATE が落ちた場合でも、再実行で二重計上しない" do
    wallet = create_wallet(300, "USD")

    # INSERT だけ成功し、UPDATE 前に中断した状態を再現する。
    ActiveRecord::Base.connection.execute(<<~SQL.squish)
      INSERT INTO credit_transactions
        (wallet_id, transaction_type, amount_cents, metadata, created_at, updated_at)
      VALUES (#{wallet.id}, 'currency_reset', -300,
              JSON_OBJECT('reason', 'usd_to_jpy_reset'), NOW(6), NOW(6))
    SQL

    migration.up
    wallet.reload

    expect(wallet.credit_transactions.where(transaction_type: "currency_reset").count).to eq(1)
    expect(wallet.balance_cents).to eq(0)
    expect(wallet.credit_transactions.sum(:amount_cents)).to eq(wallet.balance_cents)
  end

  it "down で既定値だけ USD に戻す（残高・台帳は復元しない）" do
    wallet = create_wallet(800, "USD")
    migration.up

    migration.down
    Wallet.reset_column_information

    expect(Wallet.new.currency).to eq("USD")
    expect(wallet.reload.balance_cents).to eq(0)
    expect(wallet.credit_transactions.where(transaction_type: "currency_reset").count).to eq(1)
  end
end
