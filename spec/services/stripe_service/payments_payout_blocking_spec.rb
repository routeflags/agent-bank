# frozen_string_literal: true

require 'rails_helper'

RSpec.describe StripeService::API::Payments do
  # 送金対象の取引。payout は id / community_id / listing_author_id しか見ない。
  let(:tx) { double(id: 42, community_id: 1, listing_author_id: "seller_175") }
  let(:accounts_api) { double("stripe_accounts") }
  let(:report) { double("StripeService::Report").as_null_object }

  before do
    # wrap_in_report は Stripe アカウントを DB から引くため、レポートはスタブする。
    allow(StripeService::Report).to receive(:new).and_return(report)
  end

  def create_payment(overrides = {})
    FactoryBot.create(
      :stripe_payment,
      {
        community_id: 1,
        transaction_id: 42,
        status: "paid",
        currency: "JPY",
        sum_cents: 1200,
        commission_cents: 100,
        subtotal_cents: 1100,
        fee_cents: 0,
        real_fee_cents: 0,
        stripe_charge_id: "ch_test_175"
      }.merge(overrides)
    )
  end

  def stub_seller_account
    allow(StripeService::API::API).to receive(:accounts).and_return(accounts_api)
    allow(accounts_api).to receive(:get)
      .and_return(Result::Success.new({ stripe_seller_id: "acct_seller_175" }))
  end

  describe "送金の中止判定" do
    def payment(overrides = {})
      StripePayment.new(
        {
          community_id: 1,
          transaction_id: 42,
          status: "paid",
          currency: "JPY",
          sum_cents: 1200,
          commission_cents: 100,
          buyer_commission_cents: 0,
          subtotal_cents: 1100,
          stripe_charge_id: "ch_175",
          dispute_status: nil,
          refunded_at: nil,
          refunded_amount_cents: 0
        }.merge(overrides)
      )
    end

    it "チャージバック対応中なら送金しない" do
      create_payment(dispute_status: "under_review")

      expect { described_class.payout(tx) }
        .to raise_error(described_class::PayoutBlocked, /under_review/)
    end

    it "返金済みなら送金しない" do
      create_payment(refunded_at: Time.current)

      expect { described_class.payout(tx) }
        .to raise_error(described_class::PayoutBlocked, /返金済み/)
    end

    it "勝訴したチャージバックは送金を止めない" do
      expect(described_class.payout_blocked_reason(payment(dispute_status: "won"))).to be_nil
    end

    it "失ったチャージバックは送金しない" do
      expect(described_class.payout_blocked_reason(payment(dispute_status: "lost"))).to be_present
    end

    it "警告で終了したチャージバックは送金を止めない" do
      expect(described_class.payout_blocked_reason(payment(dispute_status: "warning_closed"))).to be_nil
    end

    it "支払い記録がなければ送金しない" do
      expect(described_class.payout_blocked_reason(nil)).to be_present
    end

    it "チャージバックも返金もなければ止めない" do
      expect(described_class.payout_blocked_reason(payment)).to be_nil
    end
  end

  describe "送金の実行と二重送金の防止" do
    it "差し止めた時刻と理由を記録し、Stripe を呼ばない" do
      payment = create_payment(dispute_status: "under_review")
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:perform_transfer)

      expect { described_class.payout(tx) }
        .to raise_error(described_class::PayoutBlocked, /under_review/)

      payment.reload
      expect(payment.status).to eq("paid")
      expect(payment.payout_blocked_at).to be_present
      expect(payment.payout_blocked_reason).to include("under_review")
    end

    it "未送金なら1回だけ送金し、idempotency key を渡す" do
      create_payment
      stub_seller_account
      expect_any_instance_of(StripePayment).to receive(:with_lock).and_call_original
      allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:separate)
      expect(StripeService::API::StripeAPIWrapper).to receive(:perform_transfer)
        .with(hash_including(
          amount_cents: 1000,
          idempotency_key: "lamprey-transfer-tx-42"
        ))
        .once
        .and_return(double(id: "tr_175"))

      described_class.payout(tx)

      payment = StripePayment.find_by(transaction_id: 42)
      expect(payment.status).to eq("transfered")
      expect(payment.stripe_transfer_id).to eq("tr_175")
      expect(payment.transfered_at).to be_present
      expect(payment.payout_blocked_at).to be_nil
    end

    it "同じ取引を2回送金しても Stripe 呼び出しは1回だけ" do
      create_payment
      stub_seller_account
      allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:separate)
      expect(StripeService::API::StripeAPIWrapper).to receive(:perform_transfer)
        .once
        .and_return(double(id: "tr_175"))

      described_class.payout(tx)
      described_class.payout(tx)

      expect(StripePayment.find_by(transaction_id: 42).status).to eq("transfered")
    end

    it "送金済みなら Stripe を呼ばずにそのまま返す" do
      payment = create_payment(status: "transfered", stripe_transfer_id: "tr_done")
      expect(StripeService::API::API).not_to receive(:accounts)
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:perform_transfer)

      result = described_class.payout(tx)

      expect(result[:status].to_s).to eq("transfered")
      expect(payment.reload.stripe_transfer_id).to eq("tr_done")
    end

    it "キャンセル済みなら送金しない" do
      payment = create_payment(status: "canceled")
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:perform_transfer)

      described_class.payout(tx)

      expect(payment.reload.status).to eq("canceled")
    end

    it "支払い記録がなければ送金しない" do
      expect { described_class.payout(tx) }
        .to raise_error(described_class::PayoutPaymentMissing, /支払い記録がない/)
    end

    it "全額返金済みなら Stripe を呼ばずに差し止める" do
      create_payment(refunded_at: Time.current, refunded_amount_cents: 1200)
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:perform_payout)
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:perform_transfer)

      expect { described_class.payout(tx) }
        .to raise_error(described_class::PayoutBlocked, /全額返金済み/)
    end

    it "出品者から取り戻さずに返金した場合は残額を送金しない" do
      payment = create_payment(refunded_at: Time.current, refunded_amount_cents: 500)
      FactoryBot.create(:stripe_refund, stripe_payment_id: payment.id,
                                        stripe_refund_id: "re_no_reverse", amount_cents: 500,
                                        status: "succeeded", reverse_transfer: false)
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:perform_payout)

      expect { described_class.payout(tx) }
        .to raise_error(described_class::PayoutBlocked, /取り戻していない返金/)
    end

    it "一部返金なら逆転後の残額だけを送金する" do
      create_payment(refunded_at: Time.current, refunded_amount_cents: 500)
      stub_seller_account
      allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:destination)
      allow(StripeService::API::StripeAPIWrapper).to receive(:get_charge)
        .and_return(double(transfer: "tr_destination"))
      allow(StripeService::API::StripeAPIWrapper).to receive(:get_transfer)
        .and_return(double(amount: 1000, amount_reversed: 500, currency: "jpy"))
      expect(StripeService::API::StripeAPIWrapper).to receive(:perform_payout)
        .with(hash_including(amount_cents: 500))
        .once
        .and_return(double(id: "po_172"))

      described_class.payout(tx)

      payment = StripePayment.find_by(transaction_id: 42)
      expect(payment.status).to eq("transfered")
      expect(payment.stripe_transfer_id).to eq("po_172")
    end

    it "逆転で送金残高が 0 なら Payout を呼ばずに完了扱いにする" do
      create_payment(refunded_at: Time.current, refunded_amount_cents: 500)
      stub_seller_account
      allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:destination)
      allow(StripeService::API::StripeAPIWrapper).to receive(:get_charge)
        .and_return(double(transfer: "tr_destination"))
      allow(StripeService::API::StripeAPIWrapper).to receive(:get_transfer)
        .and_return(double(amount: 500, amount_reversed: 500, currency: "jpy"))
      expect(StripeService::API::StripeAPIWrapper).not_to receive(:perform_payout)

      described_class.payout(tx)

      payment = StripePayment.find_by(transaction_id: 42)
      expect(payment.status).to eq("transfered")
      expect(payment.stripe_transfer_id).to eq("ZERO")
    end

    it "destination モードでも Payout に idempotency key を渡す" do
      create_payment
      stub_seller_account
      allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:destination)
      allow(StripeService::API::StripeAPIWrapper).to receive(:get_charge)
        .and_return(double(transfer: "tr_destination"))
      allow(StripeService::API::StripeAPIWrapper).to receive(:get_transfer)
        .and_return(double(amount: 1000, currency: "jpy"))
      expect(StripeService::API::StripeAPIWrapper).to receive(:perform_payout)
        .with(hash_including(idempotency_key: "lamprey-payout-tx-42"))
        .once
        .and_return(double(id: "po_175"))

      described_class.payout(tx)

      expect(StripePayment.find_by(transaction_id: 42).status).to eq("transfered")
    end

    it "Stripe エラー時は送金済みにせず Result::Error を返す" do
      create_payment
      stub_seller_account
      allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:separate)
      allow(StripeService::API::StripeAPIWrapper).to receive(:perform_transfer)
        .and_raise(StandardError, "stripe down")

      result = described_class.payout(tx)

      expect(result).to be_a(Result::Error)
      expect(StripePayment.find_by(transaction_id: 42).status).to eq("paid")
    end
  end

  # 通常の example は DatabaseCleaner のトランザクションで包まれるため、
  # 「ロック内で raise すると記録がロールバックされる」実装ミスを検出できない。
  # トランザクションなし（truncation）で検証する。
  describe "差し止め記録の永続性", :'no-transaction' => true do
    it "PayoutBlocked を投げても差し止め記録は残る" do
      payment = create_payment(dispute_status: "under_review")

      expect { described_class.payout(tx) }
        .to raise_error(described_class::PayoutBlocked)

      expect(StripePayment.find(payment.id).payout_blocked_at).to be_present
    end
  end
end
