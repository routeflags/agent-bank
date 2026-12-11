module Admin2::TransactionsReviews
  class ManageTransactionsController < Admin2::AdminBaseController
    before_action :set_presenter

    def index; end

    def show; end

    def export
      @export_result = ExportTaskResult.create
      Delayed::Job.enqueue(ExportTransactionsJob.new(@current_user.id, @current_community.id, @export_result.id))
      render layout: false
    end

    def confirm
      unless @service.confirm
        flash[:error] = t('layouts.notifications.something_went_wrong')
      end
      redirect_to admin2_transactions_reviews_manage_transaction_path(@service.transaction)
    end

    def cancel
      unless @service.cancel
        flash[:error] = t('layouts.notifications.something_went_wrong')
      end
      redirect_to admin2_transactions_reviews_manage_transaction_path(@service.transaction)
    end

    def refund
      result = @service.refund(refund_params)

      if result.success
        flash_for_refund(result.data)
      else
        flash[:error] = result.error_msg.presence || t('layouts.notifications.something_went_wrong')
      end

      redirect_to admin2_transactions_reviews_manage_transaction_path(@service.transaction)
    end

    def dismiss
      unless @service.dismiss
        flash[:error] = t('layouts.notifications.something_went_wrong')
      end
      redirect_to admin2_transactions_reviews_manage_transaction_path(@service.transaction)
    end

    def export_status
      export_result = ExportTaskResult.find_by(token: params[:token])
      if export_result
        file_url = if export_result.file.present?
                     export_result.file.expiring_url(ExportTaskResult::AWS_S3_URL_EXPIRES_SECONDS)
                   end
        render json: { token: export_result.token, status: export_result.status, url: file_url }
      else
        render json: { status: 'error' }
      end
    end

    private

    def refund_params
      return {} unless params[:refund].present?

      params.require(:refund).permit(:amount, :reason, :reverse_transfer)
    end

    # 成功時に何が起きたかを区別して伝える。
    #   * Stripe 以外の決済 → 状態を返金済みにしただけ
    #   * Stripe が結果待ち（pending） → 後で結果を確認する必要がある
    def flash_for_refund(refund)
      if refund.nil?
        flash[:notice] = t('admin2.manage_transactions.refund.marked_only')
      elsif refund.pending?
        flash[:warning] = t('admin2.manage_transactions.refund.pending')
      else
        flash[:notice] = t('admin2.manage_transactions.refund.succeeded',
                           amount: refund_amount_label(refund),
                           reason: refund.reason.presence || t('admin2.manage_transactions.refund.no_reason'))
      end
    end

    def refund_amount_label(refund)
      return t('admin2.manage_transactions.refund.unknown_amount') if refund.nil? || refund.amount_cents.blank?

      Money.new(refund.amount_cents, refund.currency.presence || @current_community.currency).format
    end

    def set_presenter
      @service = Admin::TransactionsService.new(@current_community,
                                                params, request.format,
                                                @current_user, false, 100)
      @transactions_presenter = Admin2::TransactionsPresenter.new(params, @service)
    end
  end
end
