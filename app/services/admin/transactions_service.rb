module Admin
  class TransactionsService
    PER_PAGE = 30

    attr_reader :community, :params, :format, :current_user, :personal, :per_page

    def initialize(community, params, format, current_user, personal = false, per_page = PER_PAGE)
      @community = community
      @params = params
      @format = format
      @current_user = current_user
      @personal = personal
      @per_page = per_page
    end

    def transactions
      @transactions ||= transactions_scope
        # 利用者指定の per_page は上限付きで受ける（Issue #167）
        .paginate(page: ParamUtils.page_number(params[:page]),
                  per_page: ParamUtils.per_page(params[:per_page], default: per_page))
    end

    def transaction
      @transaction ||= transactions_scope.find(params[:id])
    end

    def count
      @count ||= transactions_scope.count
    end

    def transactions_scope
      scope = Transaction.exist.initialized.by_community(community.id)

      if personal
        scope = scope.for_person(current_user)
      end

      if params[:q].present?
        pattern = "%#{params[:q]}%"
        scope = scope.search_by_party_or_listing_title(pattern)
      end
      if params[:status].present? && params[:status].is_a?(String) || params[:status]&.reject(&:empty?).present?
        scope = scope.where(current_state: params[:status])
      end
      # 未知の `?sort=` は既定の並び順（last_activity）に落とす（Issue #187）。
      # `sort_column` が whitelist 外の値を nil で返すので、nil を「既定」の
      # 合図として扱う。
      column = sort_column
      if column.nil?
        scope = scope.with_payment_conversation_latest(sort_direction)
        scope = scope.for_csv_export if format == :csv
      else
        scope = scope.with_payment_conversation
          .includes(:listing)
          .order("#{column} #{sort_direction}")
      end
      scope
    end

    # 並び順の whitelist。既定（last_activity = 最終メッセージ順）はカラムではなく
    # `with_payment_conversation_latest` で並べるため、ここでは nil を返す。
    def sort_column
      column = case params[:sort]
               when "listing"
                "listings.title"
               when "started"
                "created_at"
               end
      column = "transactions.#{column}" if column.present? && column.index('.').nil?
      column
    end

    def sort_direction
      if params[:direction] == "asc"
        "asc"
      else
        "desc" #default
      end
    end

    def confirm
      return false unless can_transition_to?(:confirmed)

      result = TransactionService::Transaction.complete(
        community_id: community.id, transaction_id: transaction.id,
        message: nil, sender_id: nil,
        metadata: metadata
      )
      result.success
    end

    def cancel
      return false unless can_transition_to?(:canceled)

      result = TransactionService::Transaction.cancel(
        community_id: community.id, transaction_id: transaction.id,
        message: nil, sender_id: nil,
        metadata: metadata
      )
      result.success
    end

    # 管理者の返金操作（Issue #172）。
    #
    # Stripe 決済なら Stripe 返金を実行し、成功したときだけ取引を返金済みにする。
    # Stripe 決済でない（PayPal 等）取引は従来どおり状態遷移だけで「返金済み」
    # にする（返金自体は Stripe 外で行う既存の運用を壊さない）。
    #
    # @param refund_params [Hash] amount / reason / reverse_transfer
    # @return [Result::Success, Result::Error] 成功時 data は stripe_refunds の記録
    def refund(refund_params = {})
      unless can_transition_to?(:refunded)
        return Result::Error.new(I18n.t("admin2.manage_transactions.refund.errors.not_refundable"))
      end

      # Stripe の支払い記録が無い決済（PayPal 等）は状態遷移のみ
      return transition_refunded(Result::Success.new(nil)) if latest_stripe_payment.nil?

      result = StripeService::API::API.payments.refund(
        transaction,
        amount_cents: refund_params[:amount].presence,
        reason: refund_params[:reason].presence,
        executed_by_id: current_user&.id,
        executed_from: "admin",
        reverse_transfer: reverse_transfer_requested?(refund_params[:reverse_transfer])
      )
      return result unless result.success

      transition_refunded(result)
    end

    def dismiss
      transition_to!(:dismissed)
    end

    private

    def can_transition_to?(new_status)
      transaction && state_machine.can_transition_to?(new_status)
    end

    def latest_stripe_payment
      transaction.stripe_payments.order(:id).last
    end

    # 状態遷移を1つのトランザクションに包む。
    # transition_to! は current_state を先に書き込むため、遷移が失敗すると
    # 「状態だけ返金済み・遷移記録や通知なし」で復旧できなくなる（#172 レビュー）。
    def transition_refunded(result)
      ActiveRecord::Base.transaction { transition_to!(:refunded) }
      result
    rescue StandardError => e
      Rails.logger.error(
        "[Admin::TransactionsService] refund transition failed transaction_id=#{transaction.id}: #{e.message}"
      )
      Result::Error.new(I18n.t("admin2.manage_transactions.refund.errors.transition_failed"))
    end

    # チェックボックス未指定（パラメータなし）は「取り戻す」を既定とする。
    def reverse_transfer_requested?(value)
      return true if value.nil?

      !!ActiveModel::Type::Boolean.new.cast(value)
    end

    def transition_to!(new_state)
      return false unless can_transition_to?(new_state)

      transaction.update_column(:current_state, new_state)
      state_machine.transition_to!(new_state, metadata)
    end

    def state_machine
      @state_machine ||= TransactionProcessStateMachine.new(transaction, transition_class: TransactionTransition)
    end

    def metadata
      { user_id: current_user.id, executed_by_admin: true }
    end
  end
end
