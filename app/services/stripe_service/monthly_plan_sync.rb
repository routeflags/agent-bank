# frozen_string_literal: true

module StripeService
  # Stripe のサブスクリプション / 請求からローカルの契約行
  # （UserPlanSubscription）を作・更新する（Issue #179）。
  #
  # Webhook の到着順は保証されない（`invoice.paid` が
  # `customer.subscription.created` より先に届くことがある）。そのため
  # 「行が無ければ metadata から作る」経路をここに集約し、
  # `customer.subscription.*` と `invoice.*` の両方から呼べるようにする。
  #
  # 行の同一性は `stripe_subscription_id`（UNIQUE）で決める。二重に作ろうと
  # しても UNIQUE 制約が弾き、その場合は既存行を返す（二重付与の温床を作らない）。
  class MonthlyPlanSync
    SOURCE = "monthly_plan"

    # Stripe の subscription.status → アプリの status。
    # `unpaid` は「支払いが取れていない」なので past_due と同じ扱いにする。
    STATUS_MAP = {
      "active" => "active",
      "trialing" => "active",
      "past_due" => "past_due",
      "unpaid" => "past_due",
      # `incomplete` は初回支払い（3DS 等）が未完了。付与も利用もしない。
      "incomplete" => "past_due",
      "paused" => "paused",
      "canceled" => "canceled",
      "incomplete_expired" => "canceled"
    }.freeze

    class << self
      # `customer.subscription.*` のオブジェクトをローカル行に反映する。
      #
      # @param subscription [Hash, Stripe::Subscription]
      # @param canceled [Boolean] `customer.subscription.deleted` なら true
      # @return [UserPlanSubscription, nil] 自アプリの契約でなければ nil
      def from_subscription(subscription, canceled: false)
        return nil if subscription.nil?

        stripe_id = value(subscription, "id").to_s
        return nil if stripe_id.blank?

        row = find_or_bootstrap(
          stripe_subscription_id: stripe_id,
          metadata: value(subscription, "metadata"),
          customer_id: value(subscription, "customer"),
          current_period_start: value(subscription, "current_period_start"),
          current_period_end: value(subscription, "current_period_end"),
          initial_status: STATUS_MAP[status_of(subscription)]
        )
        return nil if row.nil?

        row = mark_canceled(row) if canceled || status_of(subscription) == "canceled"
        apply_subscription!(row, subscription)
        row
      end

      # ローカル行を引く。無ければ metadata から作る。
      #
      # `metadata` は `source=monthly_plan` と `person_id` / `plan_id` が揃って
      # いる場合だけ行を作る（他人のサブスク・別機能のサブスクを取り込まない）。
      #
      # @return [UserPlanSubscription, nil]
      def find_or_bootstrap(stripe_subscription_id:, metadata: {}, customer_id: nil,
                            current_period_start: nil, current_period_end: nil,
                            initial_status: nil)
        stripe_id = stripe_subscription_id.to_s
        return nil if stripe_id.blank?

        existing = UserPlanSubscription.find_by(stripe_subscription_id: stripe_id)
        return existing if existing

        create_from_metadata!(
          stripe_id: stripe_id,
          metadata: normalize_metadata(metadata),
          customer_id: customer_id,
          current_period_start: current_period_start,
          current_period_end: current_period_end,
          initial_status: initial_status
        )
      rescue ActiveRecord::RecordNotUnique
        UserPlanSubscription.find_by(stripe_subscription_id: stripe_id)
      end

      # 請求書（invoice）から契約を引く。`invoice.paid` の入口。
      #
      # @return [UserPlanSubscription, nil]
      def from_invoice(invoice, canceled: false)
        return nil if invoice.nil?

        stripe_id = subscription_id_of(invoice)
        return nil if stripe_id.blank?

        row = find_or_bootstrap(
          stripe_subscription_id: stripe_id,
          metadata: invoice_metadata(invoice),
          customer_id: value(invoice, "customer"),
          current_period_start: nil,
          current_period_end: nil
        )
        return nil if row.nil?

        row = mark_canceled(row) if canceled
        row
      end

      # 請求書の対象期間（`lines.data[0].period`）を取り出す。
      #
      # @return [Array<Integer, Integer>, nil] [start, end] の Unix 秒
      def invoice_period(invoice)
        line = first_line(invoice)
        period = value(line, "period")
        return nil if period.nil?

        [value(period, "start"), value(period, "end")]
      end

      # 請求書から契約対象期間をローカルに反映する。
      def apply_invoice_period!(row, invoice)
        start_at, end_at = invoice_period(invoice)
        return row if start_at.nil? && end_at.nil?

        attrs = {}
        attrs[:current_period_start] = Time.zone.at(start_at) if start_at.present?
        attrs[:current_period_end] = Time.zone.at(end_at) if end_at.present?
        row.update!(attrs) if attrs.any?
        row
      end

      private

      def create_from_metadata!(stripe_id:, metadata:, customer_id:,
                                current_period_start:, current_period_end:,
                                initial_status: nil)
        return nil unless metadata["source"].to_s == SOURCE

        person = Person.find_by(id: metadata["person_id"])
        plan = MonthlyPlan.find_by(id: metadata["plan_id"])
        if person.nil? || plan.nil?
          Rails.logger.error(
            "[MonthlyPlanSync] cannot bootstrap subscription=#{stripe_id}: " \
            "person=#{metadata['person_id'].inspect} " \
            "plan=#{metadata['plan_id'].inspect}"
          )
          return nil
        end

        # 二重契約の防波堤: Checkout 作成時のガードをすり抜けた場合
        # （同じ人が 2 つの Checkout を完了した等）は行を増やさない。
        # 行を作らないので付与も発生しない。運用で Stripe 側を解約する。
        if live_plan_subscription_exists?(person, plan)
          Rails.logger.error(
            "[MonthlyPlanSync] duplicate live plan subscription: " \
            "person=#{person.id} plan=#{plan.id} stripe=#{stripe_id}"
          )
          return nil
        end

        UserPlanSubscription.create!(
          person: person,
          monthly_plan: plan,
          billing_model: UserPlanSubscription::PLAN_BILLING_MODEL,
          status: initial_status.presence || "active",
          # 契約時点の付与率をスナップショットする（後からプランを編集しても
          # 既存契約者の付与額は変わらない）。
          credit_rate_percent: plan.credit_rate_percent,
          stripe_subscription_id: stripe_id,
          stripe_customer_id: customer_id.presence,
          current_period_start: epoch_time(current_period_start),
          current_period_end: epoch_time(current_period_end),
          cancel_at_period_end: false
        )
      end

      def live_plan_subscription_exists?(person, plan)
        UserPlanSubscription
          .plan_subscriptions
          .where(person_id: person.id, monthly_plan_id: plan.id)
          .where(status: %w[active past_due])
          .exists?
      end

      def apply_subscription!(row, subscription)
        attrs = subscription_attributes(subscription)
        row.update!(attrs) if attrs.any?

        mapped = STATUS_MAP[status_of(subscription)]
        row.sync_status!(mapped, reason: "stripe_subscription") if mapped
        row
      end

      def subscription_attributes(subscription)
        attrs = {}
        customer = value(subscription, "customer")
        attrs[:stripe_customer_id] = customer if customer.present?

        cancel_at_period_end = value(subscription, "cancel_at_period_end")
        unless cancel_at_period_end.nil?
          attrs[:cancel_at_period_end] = !!cancel_at_period_end
        end

        start_at = value(subscription, "current_period_start")
        end_at = value(subscription, "current_period_end")
        attrs[:current_period_start] = epoch_time(start_at) if start_at.present?
        attrs[:current_period_end] = epoch_time(end_at) if end_at.present?
        attrs.compact
      end

      # 解約を記録する。キャンセル理由が既にあればそれを保つ（user が先に
      # 期間末解約を押していれば dunning で上書きしない）。
      def mark_canceled(row)
        row.mark_canceled!(reason: row.cancel_reason.presence || "stripe")
        row
      end

      def status_of(subscription)
        value(subscription, "status").to_s
      end

      def normalize_metadata(metadata)
        return {} unless metadata.respond_to?(:[])

        keys = %w[source person_id plan_id community_id]
        keys.each_with_object({}) do |key, acc|
          raw = metadata[key]
          acc[key] = raw.to_s if raw.present?
        end
      end

      # invoice から契約 ID を取る（subscription / parent.subscription_details）。
      def subscription_id_of(invoice)
        direct = value(invoice, "subscription")
        return direct if direct.is_a?(String)
        return value(direct, "id").to_s if direct.respond_to?(:[])

        details = value(value(invoice, "parent"), "subscription_details")
        value(details, "subscription").to_s
      end

      # invoice に埋め込まれた契約 metadata を探す。
      #
      # 新しい API は `subscription_details.metadata` を持つ。古い API でも
      # Price の metadata（作成時に source/plan_id を入れている）から拾える
      # ようにしておく（行が無いまま付与が消えるのを避けるため）。
      def invoice_metadata(invoice)
        parent_details = value(value(invoice, "parent"), "subscription_details")
        candidates = [
          value(value(invoice, "subscription_details"), "metadata"),
          value(parent_details, "metadata"),
          value(first_line(invoice), "metadata"),
          value(value(first_line(invoice), "price"), "metadata")
        ]
        merged = candidates.each_with_object({}) do |candidate, acc|
          acc.merge!(normalize_metadata(candidate)) if candidate.respond_to?(:[])
        end
        merged.merge("source" => SOURCE)
      end

      def first_line(invoice)
        lines = value(invoice, "lines")
        data = value(lines, "data")
        return nil if data.nil?

        data.respond_to?(:first) ? data.first : nil
      end

      def epoch_time(raw)
        return nil if raw.blank?

        Time.zone.at(raw.to_i)
      end

      # Hash / Stripe::StripeObject の両方から値を取る。
      #
      # 文字列キーを優先し、無ければシンボルキーを見る（Stripe の JSON は文字列
      # キーだが、テストではシンボルで書きたくなることがある）。
      def value(object, key)
        return nil unless object.respond_to?(:[])

        raw = object[key]
        return raw unless raw.nil?

        object[key.to_sym]
      rescue StandardError
        nil
      end
    end
  end
end
