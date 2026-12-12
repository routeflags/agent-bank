# 出品の transaction_process_id（決済あり / 決済なし）を決める。
#
# これまで出品の process は listing_shape が持つ process をそのままコピーしていた。
# そのため単一 shape（order_type, process=none）の marketplace では、Stripe を
# 設定していても決済ありの出品を作れず、保存し直すたびに none に戻っていた
# （Issue #189）。
#
# 決済あり / なしは listing ごとの選択（出品フォームの listing[online_payments]）で
# 決め、選択が無い場合は保存済みの process を維持する。shape を増やさないので、
# 管理者の shape 編集やカテゴリとの紐付けには影響しない。
#
# 対象となる transaction_processes は community が持つレコードを使う。process の
# 向き（author_is_seller）は shape の process から引き継ぎ、出品者が seller の
# marketplace では author_is_seller=true の process を選ぶ。
class ListingProcessSelector
  PREAUTHORIZE = :preauthorize
  NONE = :none

  # フォームの選択値を真偽として扱う（radio_button_tag は "1" / "0" を送る）
  TRUE_VALUES = [true, 1, "1", "true", "on"].freeze

  # @param community [#active_payment_types, #transaction_processes]
  # @param default_process_id [Integer, nil] shape が持つ process（選択が無いときの既定）
  def initialize(community:, default_process_id:)
    @community = community
    @default_process_id = default_process_id
  end

  attr_reader :default_process_id

  # フォームに決済あり / なしの選択肢を出すか。
  # 決済が設定されていて、向きの合う none / preauthorize の両方の process がある
  # ときだけ出す（片方しか無ければ選ばせても保存できない）。
  def selectable?
    payments_enabled? && preauthorize_process_id.present? && none_process_id.present?
  end

  # 決済が設定されているか（PaymentSettings が有効か）。
  # フォームの描画と保存で何度か呼ばれるので memoize する。
  def payments_enabled?
    return @payments_enabled if defined?(@payments_enabled)

    @payments_enabled = @community.active_payment_types.present?
  end

  # @param online_payments [String, Boolean, nil] フォームの選択。nil は「未指定」
  # @param current_process_id [Integer, nil] 保存済み出品の現在の process
  # @return [Integer, nil]
  def resolve(online_payments: nil, current_process_id: nil)
    selected_process_id(online_payments) || current_process_id.presence || default_id
  end

  # 選択が無い新規出品に使う process。決済が設定されていれば決済ありを既定にする。
  def default_id
    return default_process_id unless payments_enabled?

    preauthorize_process_id || default_process_id
  end

  private

  # 明示選択に対応する process。未指定・利用できない選択なら nil を返し、
  # 呼び出し側で「既存値の維持」にフォールバックさせる。
  def selected_process_id(online_payments)
    return nil if online_payments.nil?

    if TRUE_VALUES.include?(online_payments)
      # 決済が設定されていない community では決済ありを選ばせない
      # （決済できない出品が保存されるのを防ぐ）。
      payments_enabled? ? preauthorize_process_id : nil
    else
      none_process_id
    end
  end

  def preauthorize_process_id
    process_id_for_kind(PREAUTHORIZE)
  end

  def none_process_id
    process_id_for_kind(NONE)
  end

  def process_id_for_kind(kind)
    return nil if author_is_seller.nil?

    process = processes.find { |p| p.process.to_s == kind.to_s && p.author_is_seller == author_is_seller }
    process&.id
  end

  # shape の process が offer / request のどちら向きかを引き継ぐ。
  def author_is_seller
    return @author_is_seller if defined?(@author_is_seller)

    shape_process = processes.find { |p| p.id == default_process_id }
    @author_is_seller = shape_process&.author_is_seller
  end

  def processes
    @processes ||= @community.transaction_processes.to_a
  end
end
