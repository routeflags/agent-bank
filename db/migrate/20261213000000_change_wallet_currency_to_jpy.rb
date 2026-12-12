# frozen_string_literal: true

# Issue #178: ウォレットの通貨を JPY に統一する。
#
# 課金を Stripe に統一し（#168）、チャージは任意額（100円〜10,000円）の
# Stripe Checkout で行う。JPY はゼロ小数通貨なので、`balance_cents` /
# `amount_cents` は「円」をそのまま格納する（Stripe の `amount` と 1:1）。
#
# 既存の USD ウォレットは admin が development の擬似チャージ（dev_pi_*）で
# 作った検証データで、実入金ではない（サービス未集客）。オーナー判断により
# 換算せずゼロ起点にする。
#
# ただし「台帳（credit_transactions）と balance_cents が食い違わない」ことは
# 監査要件として維持するため、残高を消す前に相殺取引（currency_reset）を必ず
# 1 件入れる。無記録の UPDATE は台帳と矛盾するので行わない。
#
# down では既定値だけ USD に戻す。残高・台帳は復元しない（不可逆）。
# 相殺取引が台帳に残るため、何が起きたかは追跡できる。
class ChangeWalletCurrencyToJpy < ActiveRecord::Migration[8.1]
  def up
    change_column_default :wallets, :currency, from: "USD", to: "JPY"

    # 残高が 0 でない非 JPY ウォレットに相殺取引を入れる。
    # 冪等: 実行後に currency='JPY' になるため、再実行しても対象は 0 件。
    # INSERT と UPDATE は別の autocommit 文なので、間に落ちると再実行で相殺取引が
    # 二重に入る。それを避けるため、既に記録済みの wallet は対象外にする
    # （SQL 内の `--` コメントは squish で行が結合されてしまうため使わない）。
    execute(<<~SQL.squish)
      INSERT INTO credit_transactions
        (wallet_id, transaction_type, amount_cents, metadata, created_at, updated_at)
      SELECT w.id,
             'currency_reset',
             -w.balance_cents,
             JSON_OBJECT(
               'reason', 'usd_to_jpy_reset',
               'previous_currency', w.currency,
               'previous_balance_cents', CAST(w.balance_cents AS CHAR)
             ),
             NOW(6),
             NOW(6)
      FROM wallets w
      WHERE UPPER(w.currency) <> 'JPY'
        AND w.balance_cents <> 0
        AND NOT EXISTS (
          SELECT 1 FROM credit_transactions ct
          WHERE ct.wallet_id = w.id
            AND ct.transaction_type = 'currency_reset'
        )
    SQL

    execute(<<~SQL.squish)
      UPDATE wallets
      SET balance_cents = 0,
          currency = 'JPY',
          updated_at = NOW(6)
      WHERE UPPER(currency) <> 'JPY'
    SQL
  end

  def down
    change_column_default :wallets, :currency, from: "JPY", to: "USD"
  end
end
