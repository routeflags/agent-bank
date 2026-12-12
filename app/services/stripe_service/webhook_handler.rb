# Stripe から届く Webhook イベントを処理する。
#
# - 受信したイベントは stripe_webhook_events に記録する
# - 同じ event_id の再送は処理しない（冪等）
# - 処理に失敗したら failed を記録して例外を投げ、呼び出し側が 500 を返して
#   Stripe に再送させる
module StripeService
  class WebhookHandler
    SUPPORTED_EVENTS = %w[
      account.updated
      charge.dispute.created
      charge.dispute.closed
      charge.refunded
      checkout.session.completed
      checkout.session.expired
      customer.subscription.created
      customer.subscription.deleted
      customer.subscription.updated
      invoice.paid
      invoice.payment_action_required
      invoice.payment_failed
      invoice.payment_succeeded
      payment_intent.payment_failed
    ].freeze

    class << self
      # @return [Symbol] :processed / :ignored / :duplicate
      def handle(event)
        record = claim(event)
        return :duplicate if record.nil?

        unless SUPPORTED_EVENTS.include?(event.type)
          record.update!(status: "ignored", processed_at: Time.current)
          return :ignored
        end

        # 自アプリのものではないイベント（別機能の Checkout など）は
        # dispatch が :ignored を返す。
        if dispatch(event) == :ignored
          record.update!(status: "ignored", processed_at: Time.current)
          return :ignored
        end

        record.update!(status: "processed", processed_at: Time.current, error_message: nil)
        :processed
      rescue StandardError => e
        record&.update_columns(status: "failed", error_message: e.message.truncate(255), updated_at: Time.current)
        raise
      end

      private

      # 受信記録を作る。既に処理済みなら nil を返す。
      def claim(event)
        record = StripeWebhookEvent.find_or_create_by!(event_id: event.id) do |r|
          r.event_type = event.type
        end
        return nil if record.status == "processed"

        record.update!(attempts: record.attempts + 1, status: "pending")
        record
      rescue ActiveRecord::RecordNotUnique
        # 同時受信（同じイベントが並行して届いた）は重複として扱う
        nil
      end

      def dispatch(event)
        object = event.data.object

        # コネクテッドアカウント側のイベントはプラットフォームの残高・契約に
        # 反映しない。出品者が自分のアカウントで `source=wallet_topup` の
        # Checkout を作っても、プラットフォームに入金がないまま残高が増えない
        # ようにする。月額プラン（invoice / customer.subscription）も同じ理由で
        # 除外する。
        return :ignored if connected_account_event?(event)

        case event.type
        when "account.updated"
          handle_account_updated(object)
        when "charge.dispute.created"
          handle_dispute(object, resume_payout: false)
        when "charge.dispute.closed"
          handle_dispute(object, resume_payout: true)
        when "charge.refunded"
          handle_charge_refunded(object)
        when "checkout.session.completed"
          handle_checkout_session_completed(object)
        when "checkout.session.expired"
          handle_checkout_session_expired(object)
        when "customer.subscription.created", "customer.subscription.updated"
          sync_monthly_plan_subscription(object)
        when "customer.subscription.deleted"
          sync_monthly_plan_subscription(object, canceled: true)
        when "invoice.paid", "invoice.payment_succeeded"
          credit_monthly_plan(object)
        when "invoice.payment_action_required"
          notify_monthly_plan_action_required(object)
        when "invoice.payment_failed"
          mark_monthly_plan_past_due(object)
        when "payment_intent.payment_failed"
          record_failed_payment_intent(object)
        end
      end

      # コネクテッドアカウント由来のイベントか。
      #
      # プラットフォーム（目的地）の PaymentIntent と、出品者アカウント側で
      # 作られた PaymentIntent を取り違えないよう `payment_intent.` も含める。
      def connected_account_event?(event)
        return false if event["account"].blank?

        prefixes = %w[checkout.session. invoice. customer.subscription. payment_intent.]
        prefixes.any? { |prefix| event.type.to_s.start_with?(prefix) }
      end

      # ウォレットチャージの Checkout 完了（Issue #178）。
      #
      # 冪等性は 3 層で担保する:
      #   1. stripe_webhook_events.event_id（claim）— 同じイベントの再送を弾く
      #   2. attempt.status == 'paid' — 同じセッションの別イベント・手動再実行を弾く
      #   3. Wallet#topup! の stripe_payment_id — 台帳レベルでの二重加算を弾く
      #
      # 金額は Stripe の amount_total を正とし、作成時のリクエスト値
      # （attempt.amount_cents）と突き合わせる。食い違った場合は**加算しない**。
      # 例外を投げると Stripe が無期限に再送するため、記録だけ残して正常終了
      # させる（運用は amount_mismatch を見る）。
      def handle_checkout_session_completed(session)
        return if session.nil?

        attempt = find_topup_attempt(session)
        return :ignored if attempt == :ignored
        return if attempt.nil?
        return if attempt.paid?
        # 非同期決済（後日確定）は本イシューの対象外。未確定なら加算しない。
        return unless session["payment_status"].to_s == "paid"

        amount_total = session["amount_total"].to_i
        currency = session["currency"].to_s
        mismatch = mismatch_reason(attempt, amount_total, currency)
        if mismatch
          attempt.mark_amount_mismatch!(
            amount_total_cents: amount_total,
            currency: currency.upcase,
            message: mismatch
          )
          Rails.logger.error(
            "[StripeWebhook] wallet topup mismatch attempt=#{attempt.id} session=#{session['id']}: #{mismatch}"
          )
          return
        end

        credit_wallet_for_topup!(attempt, amount_total, session)
      end

      # Checkout Session が期限切れになった（加算しない）。
      def handle_checkout_session_expired(session)
        return if session.nil?

        attempt = find_topup_attempt(session)
        return :ignored if attempt == :ignored
        return if attempt.nil?
        return if attempt.paid?

        attempt.mark_expired!
      end

      # 自アプリが作ったウォレットチャージのセッションかどうかを判定して引く。
      #
      # metadata の source で他の Checkout 用途（将来のペルソナ購入など）を
      # はじく。自アプリのものではない場合は :ignored を返し、イベント記録を
      # ignored にする（処理対象外であることを運用で見分けられるようにする）。
      #
      # セッション作成と session id の保存の間でプロセスが落ちた場合に
      # 「支払い済みだが加算されない」ままにしないため、`client_reference_id`
      # （= attempt.id）でもフォールバックして引く。見つかったら session id を
      # 埋めてから返す。
      #
      # @return [WalletTopupAttempt, nil, :ignored]
      def find_topup_attempt(session)
        metadata = session["metadata"]
        source = metadata.respond_to?(:[]) ? metadata["source"] : nil
        return :ignored unless source.to_s == StripeService::WalletCheckout::SOURCE

        attempt = WalletTopupAttempt.find_by(stripe_checkout_session_id: session["id"])
        attempt ||= find_attempt_by_client_reference(session)

        if attempt.nil?
          Rails.logger.warn(
            "[StripeWebhook] wallet topup attempt not found for session=#{session['id']}"
          )
          return nil
        end

        backfill_session_id!(attempt, session)
        attempt
      end

      # `client_reference_id`（= attempt.id）から試行記録を引く。
      def find_attempt_by_client_reference(session)
        reference = session["client_reference_id"].to_s
        return nil unless reference.match?(/\A\d+\z/)

        WalletTopupAttempt.find_by(id: reference.to_i)
      end

      # session id が未保存の試行記録を埋める（Webhook 側からの復旧）。
      def backfill_session_id!(attempt, session)
        return if attempt.stripe_checkout_session_id.present?

        attempt.update!(stripe_checkout_session_id: session["id"])
        Rails.logger.warn(
          "[StripeWebhook] backfilled session id for attempt=#{attempt.id} session=#{session['id']}"
        )
      rescue ActiveRecord::RecordNotUnique
        # 並行受信で先に埋まった。そのまま続行して加算の冪等性に任せる。
        nil
      end

      # @return [String, nil] 不一致の理由（一致していれば nil）
      def mismatch_reason(attempt, amount_total, currency)
        unless currency.casecmp?("jpy")
          return "currency #{currency.inspect} is not jpy"
        end

        return nil if amount_total == attempt.amount_cents.to_i

        "amount_total #{amount_total} != requested #{attempt.amount_cents.to_i}"
      end

      # ウォレットに加算し、試行記録を paid にする。
      #
      # 同じ `stripe_payment_id` で既に加算済みなら Wallet#topup! が nil を返す。
      # その場合も試行記録は paid にしておく（再送時の一次判定で弾けるように）。
      def credit_wallet_for_topup!(attempt, amount_total, session)
        wallet = attempt.wallet
        if wallet.nil?
          attempt.mark_failed!("ウォレットが見つかりません")
          Rails.logger.error(
            "[StripeWebhook] wallet missing for topup attempt=#{attempt.id}; not credited"
          )
          return
        end

        payment_id = payment_id_for(session)
        transaction = wallet.topup!(amount_total, stripe_payment_id: payment_id)
        attempt.mark_paid!(
          amount_total_cents: amount_total,
          payment_intent_id: payment_intent_id_for(session),
          transaction_id: transaction&.id
        )

        if transaction.nil?
          Rails.logger.info(
            "[StripeWebhook] wallet topup already credited attempt=#{attempt.id} payment=#{payment_id}"
          )
        end
      end

      # 冪等キー。Checkout Session のイベントには必ず session id が入るため、
      # これを主キーにする（`payment_intent` はイベントによって欠けることがあり、
      # キーがぶれると二重加算の余地が残る）。PI は監査用に attempt へ記録する。
      def payment_id_for(session)
        session["id"]
      end

      # PaymentIntent ID を文字列として取り出す。Stripe が expand 済みの
      # オブジェクトを返す設定でも壊れないようにする（監査記録専用）。
      def payment_intent_id_for(session)
        payment_intent = session["payment_intent"]
        return payment_intent if payment_intent.is_a?(String)

        payment_intent.respond_to?(:id) ? payment_intent.id : nil
      end

      # 月額プランの契約状態をローカルに同期する（Issue #179）。
      #
      # 自アプリの契約でない（metadata に目印が無い）場合は :ignored を返し、
      # イベント記録も ignored にする。
      def sync_monthly_plan_subscription(subscription, canceled: false)
        row = StripeService::MonthlyPlanSync.from_subscription(
          subscription, canceled: canceled
        )
        return :ignored if row.nil?

        row
      end

      # 請求の支払い完了でウォレットにクレジットを付与する（冪等）。
      #
      # `invoice.paid` と `invoice.payment_succeeded` の両方を購読しているが、
      # 付与は `Wallet#topup!` が invoice.id で冪等化するため二重にならない。
      def credit_monthly_plan(invoice)
        result = StripeService::MonthlyPlanCredit.call(invoice)
        ignored_statuses = %i[missing_invoice unknown_subscription]
        return :ignored if ignored_statuses.include?(result.status)

        result
      end

      # 支払い失敗で past_due にする（付与はしない。3 日後に停止する）。
      def mark_monthly_plan_past_due(invoice)
        row = StripeService::MonthlyPlanSync.from_invoice(invoice)
        return :ignored if row.nil?

        row.mark_past_due!
        Rails.logger.warn(
          "[StripeWebhook] monthly plan past_due subscription=#{row.id} " \
          "invoice=#{invoice['id']}"
        )
        row
      end

      # 月額の更新課金で 3DS（SCA）の追加認証が要求された（Issue #153）。
      #
      # これは「支払えなかった」ではなく「本人の認証待ち」なので、past_due
      # にも停止にもしない。代わりに認証用の URL をメールで案内する。
      # 認証されないまま Stripe の期限が来れば `invoice.payment_failed` が
      # 届き、既存の past_due → ダニング（3 日で停止）に自然に乗る。
      #
      # 付与も状態変更も行わないため、二重受信しても台帳は動かない。
      def notify_monthly_plan_action_required(invoice)
        return if invoice.nil?

        row = StripeService::MonthlyPlanSync.from_invoice(invoice)
        return :ignored if row.nil?

        Rails.logger.warn(
          "[StripeWebhook] monthly plan payment_action_required " \
          "subscription=#{row.id} invoice=#{invoice['id']}"
        )
        deliver_action_required_mail(row, invoice)
        row
      end

      # 認証 URL を案内するメールを送る。
      #
      # 通知の失敗で webhook を 500 にしない（Stripe の再送で他の処理が
      # 二重に走るのを避ける）。このハンドラは状態を変えないので、メールが
      # 送れなかった場合の損失は通知 1 通だけ。
      def deliver_action_required_mail(row, invoice)
        community = row.monthly_plan&.community || row.person.community
        MonthlyPlanMailer
          .payment_action_required(row.person, community, row, invoice)
          .deliver_now
      rescue StandardError => e
        Rails.logger.error(
          "[StripeWebhook] action required mail failed " \
          "subscription=#{row.id}: #{e.class}: #{e.message}"
        )
      end

      # 3DS チャレンジを含む決済が失敗した（Issue #153）。
      #
      # ブラウザ側の失敗通知（PreauthorizeTransactionsController#stripe_failed_intent）
      # が届かなかった場合（ユーザーが認証画面を閉じた等）に、支払いを失敗と
      # して記録し、14 分間 `payment_intent_requires_action` のまま残る取引を
      # 終わらせる（TransactionPaymentIntentCancelJob が 15 分後に期限切れに
      # するのを待たない）。
      #
      # ウォレットチャージ・月額プランの PaymentIntent は stripe_payments に
      # 行を持たないため対象外。Checkout の画面では同じセッションで再試行
      # できるので失敗を確定させない（中断は checkout.session.expired で扱う）。
      def record_failed_payment_intent(intent)
        return if intent.nil?

        payment = StripePayment.find_by(stripe_payment_intent_id: intent.id)
        return :ignored if payment.nil?

        payment.update!(
          stripe_payment_intent_status: StripePayment::PAYMENT_INTENT_FAILED
        )
        Rails.logger.warn(
          "[StripeWebhook] payment intent failed payment=#{payment.id} " \
          "intent=#{intent.id} reason=#{payment_intent_failure_reason(intent)}"
        )
        finish_transaction_after_failed_intent(payment)
        payment
      end

      # 失敗した取引を終わらせる。3DS の認証待ちだった取引だけが対象
      # （`payment_intent_failed` への遷移はその状態からのみ可能）。
      def finish_transaction_after_failed_intent(payment)
        tx = payment.tx
        return if tx.nil? || tx.deleted?
        return unless tx.current_state.to_s == "payment_intent_requires_action"

        TransactionService::StateMachine.transition_to(tx.id, :payment_intent_failed)
      rescue StandardError => e
        # 遷移に失敗しても webhook は成功させる。保険は 15 分後の
        # TransactionPaymentIntentCancelJob（期限切れ）。
        Rails.logger.error(
          "[StripeWebhook] payment intent failed transition error " \
          "transaction=#{payment.transaction_id}: #{e.class}: #{e.message}"
        )
      end

      # 失敗理由（監査ログ用）。3DS の失敗は `authentication_failure` /
      # `payment_intent_authentication_failure`、それ以外は decline_code も見る。
      def payment_intent_failure_reason(intent)
        error = intent["last_payment_error"]
        return "unknown" if error.blank?

        [error["code"], error["decline_code"]].compact.join("/").presence || "unknown"
      end

      # 出品者アカウントの本人確認進捗を保存する。
      def handle_account_updated(account)
        StripeService::Store::StripeAccount.update_connect_status(stripe_seller_id: account.id, account: account)
      end

      # チャージバックの発生・決着を支払いに記録する。
      # 送金してよいかの判定は StripeService::API::Payments が行う。
      #
      # Issue #175: 決着が won / warning_closed で、実際に送金を止めていた場合は
      # 未送金分のジョブを1度だけ積み直す。
      def handle_dispute(dispute, resume_payout:)
        payment = StripePayment.find_by(stripe_charge_id: dispute.charge)
        return if payment.nil?

        payment.with_lock do
          payment.update!(
            dispute_status: dispute.status,
            disputed_at: payment.disputed_at || Time.zone.at(dispute.created),
            dispute_amount_cents: dispute.amount,
            dispute_reason: dispute.reason
          )

          resume_payout_after_dispute(payment) if resume_payout
        end
      end

      # 送金を止めていた決着が送金可能（won / warning_closed）になったときだけ再開する。
      # - lost などでは再開しない
      # - 全額返金済み・送金済み・キャンセル済みは対象外
      # - 部分返金は残額を送金できるので再開する（#172。送金額は
      #   execute_payout が Transfer 残額から計算する）
      # - payout_blocked_at を同じトランザクションで消すことで、イベント再送や
      #   別イベントで二重にジョブを積まない（ジョブ側も冪等）
      def resume_payout_after_dispute(payment)
        return unless StripePayment::RESOLVED_DISPUTE_STATUSES.include?(payment.dispute_status.to_s)
        return if payment.payout_blocked_at.blank?
        return if payment.fully_refunded?
        return if StripePayment::PAYOUT_FINISHED_STATUSES.include?(payment.status.to_s)

        Delayed::Job.enqueue(
          StripePayoutJob.new(payment.transaction_id, payment.community_id),
          payout_resume_options(payment)
        )
        payment.update!(payout_blocked_at: nil, payout_blocked_reason: nil)
      end

      # 初回送金と同じスケジュールで再開する（早期送金・残高不足を避ける）。
      def payout_resume_options(payment)
        options = { priority: 9 }
        run_at = StripeService::API::API.payments.payout_run_at(payment)
        options[:run_at] = run_at if run_at.present?
        options
      end

      # 返金された支払いを記録する（Issue #172）。
      #
      # アプリ起票の返金（管理画面・rake）だけでなく、Stripe ダッシュボードでの
      # 返金もここで拾う。累計返金額は Stripe の amount_refunded を正とする。
      # 送金可否の判定は StripeService::API::Payments が行う。
      def handle_charge_refunded(charge)
        payment = StripePayment.find_by(stripe_charge_id: charge.id)
        return if payment.nil?
        return if charge.amount_refunded.to_i <= 0

        payment.with_lock do
          payment.update!(
            refunded_at: payment.refunded_at || Time.current,
            refunded_amount_cents: [payment.refunded_amount_cents.to_i, charge.amount_refunded.to_i].max
          )
        end
      end
    end
  end
end
