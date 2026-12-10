module StripeService::API

  class Accounts
    def get(community_id:, person_id: nil)
      Result::Success.new(stripe_accounts_store.get(person_id: person_id, community_id: community_id))
    end

    def get_active_users(community_id:)
      stripe_accounts_store.get_active_users(community_id: community_id)
    end

    # Express のコネクテッドアカウントを作る。
    #
    # 本人確認と銀行口座の登録は Stripe のホスト画面で行うため、ここで受け取るのは
    # 事業者区分（individual / company）とメール・プロフィール URL だけ。
    def create_onboarding(community_id:, person_id:, body:)
      metadata = { sharetribe_community_id: community_id,
                   sharetribe_person_id: person_id,
                   sharetribe_mode: stripe_api.charges_mode(community_id) }
      result = stripe_api.create_express_account(community: community_id, account_info: body, metadata: metadata)
      data = body.merge(stripe_seller_id: result.id, community_id: community_id, person_id: person_id)
      Result::Success.new(stripe_accounts_store.create(opts: data))
    rescue StandardError => e
      allow_stripe_exceptions(e)
    end

    # Stripe のホスト画面へ送るための Account Link を作る。
    #
    # refresh_url はリンクの有効期限が切れたときに Stripe が開く先で、
    # 新しいリンクを作り直す必要がある（同じ URL に戻すだけでは再開できない）。
    # onboarding 済みのアカウントには account_update を使う。
    def create_account_link(community_id:, account_id:, return_url:, refresh_url:, type:)
      account_link_params = {
        account: account_id,
        refresh_url: refresh_url,
        return_url: return_url,
        type: type
      }
      result = stripe_api.create_account_link(community: community_id, account_link_params: account_link_params)
      result[:url]
    end

    # オンボーディング済みの出品者を Express ダッシュボードへ送る URL を作る。
    def create_dashboard_link(community_id:, account_id:)
      result = stripe_api.create_express_dashboard_link(community: community_id, account_id: account_id)
      result[:url]
    end

    # Stripe から最新のアカウント状態を取得して DB を更新する。
    # Webhook（account.updated）が届く前でも設定画面を正しく出すために使う。
    def refresh_status(community_id:, person_id:)
      account = stripe_accounts_store.get(person_id: person_id, community_id: community_id)
      return Result::Success.new(account) if account.nil? || account[:stripe_seller_id].blank?

      stripe_account = stripe_api.get_seller_account(community: community_id, account_id: account[:stripe_seller_id])
      Result::Success.new(stripe_accounts_store.update_connect_status(stripe_seller_id: account[:stripe_seller_id],
                                                                      account: stripe_account))
    rescue StandardError => e
      allow_stripe_exceptions(e)
    end

    def create_customer(community_id:, person_id:, body:)
      data = { community_id: community_id, person_id: person_id}
      Result::Success.new(stripe_accounts_store.create_customer(opts: data))
    rescue StandardError => e
      allow_stripe_exceptions(e)
    end

    def update_field(community_id:, person_id:, field:, value:)
      Result::Success.new(stripe_accounts_store.update_field(community_id: community_id, person_id: person_id, field: field, value: value))
    rescue StandardError => e
      allow_stripe_exceptions(e)
    end

    def destroy(community_id:, person_id:)
      Result::Success.new(stripe_accounts_store.destroy(community_id: community_id, person_id: person_id))
    rescue StandardError => e
      allow_stripe_exceptions(e)
    end

    def delete_seller_account(community_id:, person_id: nil)
      account = stripe_accounts_store.get(person_id: person_id, community_id: community_id)
      if account && account[:stripe_seller_id].present?
        res = Result::Success.new(stripe_api.delete_account(community: community_id, account_id: account[:stripe_seller_id]))
        stripe_accounts_store.destroy(person_id: person_id, community_id: community_id)
        res
      else
        Result::Success.new()
      end
    rescue StandardError => e
      allow_stripe_exceptions(e)
    end

    private

    def stripe_api
      StripeService::API::API.wrapper
    end

    def stripe_accounts_store
      StripeService::Store::StripeAccount
    end

    def allow_stripe_exceptions(e)
      if e.class.name =~ /^Stripe/ || e.message =~ /^Stripe/
        Result::Error.new(e.message)
      else
        raise e
      end
    end
  end
end
