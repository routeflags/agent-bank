# Issue #178: ウォレットチャージ（Stripe Checkout）のテスト補助。
#
# 本番 Stripe API は絶対に叩かない。`Stripe::Checkout::Session.create` を必ず
# スタブしてからリクエストを送る。
module StripeCheckoutHelpers
  # 管理画面の Stripe 設定に相当する行を作る（api_private_key が入っていれば
  # 「Stripe が設定済み」と判定される）。
  def enable_stripe_for(target_community)
    # 32 文字（16 の倍数）にしておくと padding なしの復号と整合する。
    private_key = TransactionService::Store::PaymentSettings.encrypt_value(
      'rk_test_' + ('0' * 24), false
    )
    FactoryBot.create(:payment_settings,
                      community_id: target_community.id,
                      payment_gateway: 'stripe',
                      payment_process: 'preauthorize',
                      active: true,
                      api_verified: true,
                      api_private_key: private_key,
                      api_publishable_key: 'pk_test_123456789012345678901234')
  end

  # Checkout Session 作成をスタブし、返す double を返す。
  def stub_stripe_checkout_session(id: "cs_test_123",
                                   url: "https://checkout.stripe.com/c/pay/cs_test_123")
    session = double("Stripe::Checkout::Session", id: id, url: url)
    allow(Stripe::Checkout::Session).to receive(:create).and_return(session)
    session
  end
end

RSpec.configure do |config|
  config.include StripeCheckoutHelpers
end
