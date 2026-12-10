module Persons::PaymentSettingsCommon

  # オンボーディング開始時に聞くのは事業者区分だけ。国・本人確認・銀行口座は
  # Stripe のホスト画面で入力する（国は日本に固定）。
  STRIPE_ACCOUNT_FORM_ONBOARDING_ATTRIBUTES = %i[business_type].freeze
  STRIPE_ACCOUNT_BUSINESS_TYPES = %w[individual company].freeze

  StripeAccountFormOnboarding = FormUtils.define_form("StripeAccountFormOnboarding",
                                                      *STRIPE_ACCOUNT_FORM_ONBOARDING_ATTRIBUTES).with_validations do
    validates_inclusion_of :business_type, in: STRIPE_ACCOUNT_BUSINESS_TYPES
  end
end
