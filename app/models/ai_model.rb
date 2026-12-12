# frozen_string_literal: true

# == Schema Information
#
# Table name: ai_models
#
#  id                  :bigint           not null, primary key
#  ai_provider_id      :bigint           not null
#  name                :string           not null
#  slug                :string           not null
#  model_id            :string           not null
#  max_tokens          :integer          default(4096)
#  context_window      :integer
#  cost_per_1k_input   :decimal(8, 6)
#  cost_per_1k_output  :decimal(8, 6)
#  supports_streaming  :boolean          default(TRUE)
#  supports_vision     :boolean          default(FALSE)
#  supports_tools      :boolean          default(FALSE)
#  is_active           :boolean          default(TRUE)
#  created_at          :datetime         not null
#  updated_at          :datetime         not null
#
# Indexes
#
#  index_ai_models_on_ai_provider_id_and_model_id  (ai_provider_id,model_id) UNIQUE
#  index_ai_models_on_ai_provider_id_and_slug      (ai_provider_id,slug) UNIQUE
#  index_ai_models_on_ai_provider_id               (ai_provider_id)
#

class AiModel < ApplicationRecord
  belongs_to :ai_provider
  has_many :listing_ai_models, dependent: :destroy
  has_many :listings, through: :listing_ai_models

  validates :name, presence: true
  validates :slug, presence: true
  validates :model_id, presence: true
  validates :slug, uniqueness: { scope: :ai_provider_id }
  validates :model_id, uniqueness: { scope: :ai_provider_id }

  scope :active, -> { where(is_active: true) }

  # Estimates the cost for a given number of tokens.
  #
  # @param input_tokens [Integer]
  # @param output_tokens [Integer]
  # @return [BigDecimal, nil] estimated cost, or nil if pricing not set
  def estimate_cost(input_tokens, output_tokens)
    cents = cost_cents(input_tokens, output_tokens)
    cents && cents / 100
  end

  # トークン数ぶんの原価を USD セントで返す（小数 2 桁・四捨五入）。
  #
  # `UsageRecord` の保存時（1 実行ごと）と、突合・原価分析（#122 / #188）の
  # 再計算（集計後のトークン数）が同じ式を使うための単一の入り口。
  # 保存側は 1 実行ずつ、分析側は集計後に対して呼ぶ（丸めの位置が違うだけで
  # 式は同じ）。
  #
  # @param input_tokens [Integer]
  # @param output_tokens [Integer]
  # @return [BigDecimal, nil] USD セント。単価未設定なら nil（無料ではない）
  def cost_cents(input_tokens, output_tokens)
    return nil unless cost_per_1k_input && cost_per_1k_output

    input_cost = BigDecimal(input_tokens.to_s) / 1000 * BigDecimal(cost_per_1k_input.to_s)
    output_cost = BigDecimal(output_tokens.to_s) / 1000 * BigDecimal(cost_per_1k_output.to_s)
    ((input_cost + output_cost) * 100).round(2)
  end
end
