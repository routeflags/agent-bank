# frozen_string_literal: true

# == Schema Information
#
# Table name: monthly_plans
#
#  id                   :bigint           not null, primary key
#  community_id         :integer          not null
#  name                 :string(255)      not null
#  description          :text(65535)
#  price_cents          :bigint           not null
#  credit_rate_percent  :integer          not null, default(100)
#  stripe_product_id    :string(255)
#  stripe_price_id      :string(255)
#  active               :boolean          not null, default(TRUE)
#  position             :integer          not null, default(0)
#  created_at           :datetime         not null
#  updated_at           :datetime         not null
#
# Indexes
#
#  index_monthly_plans_on_community_id_active_position  (community_id,active,position)
#  index_monthly_plans_on_community_id_name            (community_id,name) UNIQUE
#

# 月額プランの定義（Issue #179）。
#
# 月額プランは「継続課金でウォレットにクレジットを補充する」仕組みで、出品
# （ペルソナ）には紐付かない。契約者はどのペルソナでも使える（消費はウォレット
# 残高からの引き落としで、出品による制限はしない）。
#
# 金額・付与率の正はこのテーブル（管理画面で編集する）。Stripe 側の Product /
# Price は参照だけを保持し、作成できない環境（制限キー `rk_live_` で Products
# の書き込み権限が無い等）でも、Price ID を手入力すれば運用を継続できる。
#
# price_cents / credit_rate_percent の単位は「円」と「%」。JPY はゼロ小数通貨
# なので Stripe の `unit_amount` と `price_cents` は 1:1 で対応する。
#
# 注: 下記の初期プラン値（1,000/3,000/10,000 円、110/120/130%）は **仮値**。
# 正式な付与率は管理画面で決める（`lib/tasks/lamprey_monthly_plans.rake`）。
class MonthlyPlan < ApplicationRecord
  MIN_PRICE_CENTS = 50
  MAX_PRICE_CENTS = 100_000
  MIN_CREDIT_RATE_PERCENT = 100
  MAX_CREDIT_RATE_PERCENT = 1_000

  belongs_to :community
  # 契約中のプランは削除できない（付与額の根拠が消えるため。FK でも制限）。
  has_many :user_plan_subscriptions, dependent: :restrict_with_error

  validates :name, presence: true, length: { maximum: 60 },
                   uniqueness: { scope: :community_id }
  validates :price_cents,
            numericality: { only_integer: true,
                            greater_than_or_equal_to: MIN_PRICE_CENTS,
                            less_than_or_equal_to: MAX_PRICE_CENTS }
  validates :credit_rate_percent,
            numericality: { only_integer: true,
                            greater_than_or_equal_to: MIN_CREDIT_RATE_PERCENT,
                            less_than_or_equal_to: MAX_CREDIT_RATE_PERCENT }
  validates :position, numericality: { only_integer: true }
  validates :stripe_product_id, :stripe_price_id, length: { maximum: 255 },
                                                  allow_blank: true
  validate :numeric_inputs_are_integers

  scope :active, -> { where(active: true) }
  scope :ordered, -> { order(:position, :id) }

  # コミュニティの有効プランを表示順に返す（会員向け一覧）。
  #
  # @param community_id [Integer]
  # @return [ActiveRecord::Relation<MonthlyPlan>]
  def self.available_for(community_id)
    active.where(community_id: community_id).ordered
  end

  # 管理画面の一覧（停止中も含む）。
  def self.catalog_for(community_id)
    where(community_id: community_id).ordered
  end

  # タスク引数の community_id を検証して返す（Issue #194）。
  #
  # 本番で `community_id=1`（存在しないコミュニティ）にプランが作られ、管理画面にも
  # 購入導線にも出なくなった。原因は「引数をそのまま外部キーに書いた」ことなので、
  # 書き込み前に実在を確かめる。
  #
  # 引数が空のときに推測しないのは、コミュニティが複数あるときに別のコミュニティへ
  # 作って同じ事故になるため。1 つだけのときだけそれを既定にする。
  #
  # @param value [String, Integer, nil]
  # @return [Integer]
  # @raise [ArgumentError] 未指定でコミュニティが 1 つに定まらない / 実在しない ID
  def self.resolve_community_id(value)
    id = value.to_s.strip

    if id.empty?
      ids = Community.order(:id).pluck(:id)
      unless ids.size == 1
        raise ArgumentError,
              "community_id を指定してください（候補: #{ids.join(', ')}）"
      end

      return ids.first
    end

    unless id.match?(/\A\d+\z/) && Community.exists?(id: id.to_i)
      raise ArgumentError,
            "community_id=#{id} は存在しません" \
            "（候補: #{Community.order(:id).pluck(:id).join(', ')}）"
    end

    id.to_i
  end

  # 請求額に対する付与クレジット。
  #
  # 切り捨て（floor）にする: 1 円でも多く付与すると台帳と入金がずれる。
  # 例: rate 110% のとき 1,000円 → 1,100 / 999円 → 1,098。
  #
  # @param amount_cents [Numeric] 請求額（円）
  # @return [Integer] 付与クレジット（円）
  def credit_cents_for(amount_cents)
    amount = amount_cents.to_d
    return 0 if amount <= 0

    (amount * credit_rate_percent / 100).floor
  end

  # 月額（price_cents）を払ったときに付与されるクレジット（表示用）。
  def monthly_credit_cents
    credit_cents_for(price_cents)
  end

  # 会員が契約を開始できる状態か（有効かつ Stripe Price がある）。
  def subscribable?
    active? && stripe_price_id.present?
  end

  private

  # 小数・カンマ入りの入力は integer カラムだと黙って切り捨てられる
  # （"1000.5" → 1000）。金額はそのまま請求額に直結するので、キャスト前の
  # 生の値で弾く（レビュー指摘 🟡10）。
  def numeric_inputs_are_integers
    %i[price_cents credit_rate_percent position].each do |attr|
      raw = read_attribute_before_type_cast(attr)
      next if raw.nil? || raw == ""
      next if raw.to_s.match?(/\A-?\d+\z/)

      errors.add(attr, "は整数で入力してください")
    end
  end
end
