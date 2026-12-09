# == Schema Information
#
# Table name: stripe_webhook_events
#
#  id            :bigint           not null, primary key
#  event_id      :string(255)      not null
#  event_type    :string(255)      not null
#  status        :string(255)      not null, default("pending")
#  attempts      :integer          not null, default(0)
#  error_message :string(255)
#  processed_at  :datetime
#  created_at    :datetime         not null
#  updated_at    :datetime         not null
#
# Indexes
#
#  index_stripe_webhook_events_on_event_id                  (event_id) UNIQUE
#  index_stripe_webhook_events_on_event_type_and_created_at (event_type,created_at)
#

# Stripe から受け取った Webhook イベントの受信記録。
#
# event_id の一意制約で同じイベントの再送を弾く（冪等化）。処理に失敗した
# イベントは failed として残し、Stripe の再送で再処理できるようにする。
class StripeWebhookEvent < ApplicationRecord
  STATUSES = %w[pending processed ignored failed].freeze

  validates :event_id, presence: true, uniqueness: true
  validates :event_type, presence: true
  validates :status, inclusion: { in: STATUSES }
end
