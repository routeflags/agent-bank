# frozen_string_literal: true

require 'spec_helper'

# Issue #172: 管理画面の取引返金（Stripe）
describe "Admin2 manage transactions refund", type: :request do
  around do |example|
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = false
    example.run
    ActionController::Base.allow_forgery_protection = original
  end

  let(:domain) { "admin2-refund.custom.org" }
  let(:community) { FactoryBot.create(:community, domain: domain, use_domain: true, settings: { "locales" => ["ja"] }) }
  let(:admin) do
    FactoryBot.create(:person, username: "admin2refund", community_id: community.id,
                               member_of: community, member_is_admin: true)
  end
  let(:seller) { FactoryBot.create(:person, member_of: community, given_name: "Hanako", family_name: "Seller") }
  let(:buyer) { FactoryBot.create(:person, member_of: community) }
  let(:listing) { FactoryBot.create(:listing, community_id: community.id, author: seller) }

  # Statesman は遷移履歴から現在の状態を決めるため、状態を整えるには
  # transaction_transitions の行が必要（本番では決済フローが作る）。
  def set_state!(transaction, state)
    transaction.transaction_transitions.create!(to_state: state, sort_key: 1, most_recent: true)
    transaction.update_columns(current_state: state)
    transaction.reload
  end

  def create_transaction(state: "confirmed")
    transaction = FactoryBot.create(
      :transaction,
      starter: buyer,
      community: community,
      listing: listing,
      current_state: state,
      payment_gateway: "stripe",
      unit_price_cents: 1200,
      unit_price_currency: "JPY"
    )
    set_state!(transaction, state)
    transaction
  end

  def create_payment(transaction, overrides = {})
    FactoryBot.create(
      :stripe_payment,
      {
        community_id: community.id,
        tx: transaction,
        status: "paid",
        currency: "JPY",
        sum_cents: 1200,
        commission_cents: 120,
        buyer_commission_cents: 0,
        subtotal_cents: 1080,
        fee_cents: 0,
        real_fee_cents: 0,
        stripe_charge_id: "ch_admin_172"
      }.merge(overrides)
    )
  end

  def admin_sign_in
    token = UserService::API::AuthTokens.create_login_token(admin.id)[:token]
    get "http://#{domain}/ja?auth=#{token}"
  end

  def refund_path_for(transaction)
    "http://#{domain}/ja/admin/transactions-and-reviews/manage-transactions/#{transaction.id}/refund"
  end

  before do
    allow(StripeService::Report).to receive(:new).and_return(double("StripeService::Report").as_null_object)
    allow(StripeService::API::StripeAPIWrapper).to receive(:charges_mode).and_return(:destination)
    admin_sign_in
  end

  it "確定済み取引を全額返金し、取引を返金済みにする" do
    transaction = create_transaction
    payment = create_payment(transaction)

    expect(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
      .with(hash_including(charge_id: "ch_admin_172", amount_cents: 1200, reverse_transfer: true))
      .once
      .and_return(double(id: "re_admin_172", amount: 1200))

    patch refund_path_for(transaction), params: { refund: { reason: "購入者の申告" } }

    expect(response).to have_http_status(:redirect)
    expect(transaction.reload.current_state).to eq("refunded")

    payment.reload
    expect(payment.refunded_amount_cents).to eq(1200)
    refund = payment.stripe_refunds.last
    expect(refund.status).to eq("succeeded")
    expect(refund.reason).to eq("購入者の申告")
    expect(refund.executed_by_id).to eq(admin.id)
    expect(refund.executed_from).to eq("admin")
  end

  it "送金済みの取引も返金できる" do
    transaction = create_transaction(state: "confirmed")
    payment = create_payment(transaction, status: "transfered", transfered_at: Time.current)

    allow(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
      .and_return(double(id: "re_admin_paid", amount: 1200))

    patch refund_path_for(transaction), params: { refund: { reason: "商品未着" } }

    expect(transaction.reload.current_state).to eq("refunded")
    expect(payment.reload.refunded_amount_cents).to eq(1200)
  end

  it "部分返金を受け付ける" do
    transaction = create_transaction
    payment = create_payment(transaction)

    expect(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
      .with(hash_including(amount_cents: 500))
      .once
      .and_return(double(id: "re_admin_partial", amount: 500))

    patch refund_path_for(transaction), params: { refund: { amount: "500", reason: "一部返品" } }

    expect(transaction.reload.current_state).to eq("refunded")
    expect(payment.reload.refunded_amount_cents).to eq(500)
    expect(payment.remaining_refundable_cents).to eq(700)
  end

  it "全額返金済みなら二重に返金せず、状態も変えない" do
    transaction = create_transaction
    payment = create_payment(transaction, refunded_at: Time.current, refunded_amount_cents: 1200)

    expect(StripeService::API::StripeAPIWrapper).not_to receive(:create_refund)

    patch refund_path_for(transaction), params: { refund: { reason: "再実行" } }

    expect(response).to have_http_status(:redirect)
    expect(transaction.reload.current_state).to eq("confirmed")
    expect(payment.reload.refunded_amount_cents).to eq(1200)
  end

  it "返金金額が返金可能額を超えたらエラーにし、状態を変えない" do
    transaction = create_transaction
    create_payment(transaction)

    expect(StripeService::API::StripeAPIWrapper).not_to receive(:create_refund)

    patch refund_path_for(transaction), params: { refund: { amount: "5000" } }

    expect(transaction.reload.current_state).to eq("confirmed")
  end

  it "Stripe が失敗したら状態を変えない" do
    transaction = create_transaction
    payment = create_payment(transaction, status: "transfered", transfered_at: Time.current)

    allow(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
      .and_raise(Stripe::InvalidRequestError.new("Insufficient funds", nil, code: "balance_insufficient"))

    patch refund_path_for(transaction), params: { refund: { reason: "残高不足" } }

    expect(response).to have_http_status(:redirect)
    expect(transaction.reload.current_state).to eq("confirmed")

    refund = payment.reload.stripe_refunds.last
    expect(refund.status).to eq("failed")
    expect(refund.error_code).to eq("balance_insufficient")
  end

  it "返金済みの取引は再度返金できない" do
    transaction = create_transaction(state: "refunded")
    create_payment(transaction, refunded_at: Time.current, refunded_amount_cents: 1200)

    expect(StripeService::API::StripeAPIWrapper).not_to receive(:create_refund)

    patch refund_path_for(transaction), params: { refund: { reason: "再実行" } }

    expect(transaction.reload.current_state).to eq("refunded")
  end

  it "未送金（paid）の取引も返金できる" do
    transaction = create_transaction(state: "paid")
    payment = create_payment(transaction)

    allow(StripeService::API::StripeAPIWrapper).to receive(:create_refund)
      .and_return(double(id: "re_paid", amount: 1200))

    patch refund_path_for(transaction), params: { refund: { reason: "未発送" } }

    expect(transaction.reload.current_state).to eq("refunded")
    expect(payment.reload.refunded_amount_cents).to eq(1200)
  end

  it "Stripe 以外の決済は従来どおり状態だけ返金済みにする" do
    transaction = create_transaction(state: "confirmed")
    transaction.update_columns(payment_gateway: "paypal")

    expect(StripeService::API::StripeAPIWrapper).not_to receive(:create_refund)

    patch refund_path_for(transaction), params: { refund: { reason: "PayPal 側で返金済み" } }

    expect(transaction.reload.current_state).to eq("refunded")
  end
end
