# チャージバック後の送金再開（Issue #175）

Stripe のチャージバック（dispute）で止まった出品者送金を、勝訴後に安全に再開するための
運用手順と実装の説明。

## なぜ必要か

`StripePayoutJob` は `max_attempts = 1` で一度しか実行されない。dispute 対応中に
送金ジョブが走ると `StripeService::API::Payments::PayoutBlocked` で止まり、その後
`charge.dispute.closed` が `won` / `warning_closed` になってもジョブは再登録されない。
そのままだと、プラットフォームが勝訴しても出品者への送金が永久に止まる。

## 振る舞い

### 送金を止める条件

`StripeService::API::Payments#payout` は次の場合に送金せず、`PayoutBlocked` を投げる。

- `stripe_payments.refunded_at` がある（返金済み）
- `dispute_status` が `won` / `warning_closed` 以外（`needs_response` / `under_review` /
  `lost` / `charge_refunded` など）
- 支払い記録がない

止めたときは `payout_blocked_at` と `payout_blocked_reason` を記録する。

### 送金を再開する条件

`charge.dispute.closed` を受信し、次をすべて満たすときだけ `StripePayoutJob` を1件積む。

1. `dispute_status` が `won` または `warning_closed`
2. `payout_blocked_at` がある（＝実際にジョブが走って止められた）
3. `refunded_at` がない
4. `status` が `transfered` / `canceled` ではない

再開時は `payout_blocked_at` / `payout_blocked_reason` を同じトランザクションで消す。
これにより、同じイベントの再送や別 ID の closed イベントが重なっても二重に積まない。

> `payout_blocked_at` を条件にしているのは、dispute が送金予定日より前に決着した場合に
> 早期送金しないため。「ジョブが実際に止められた」ことだけを再開トリガにする。

### 二重送金を防ぐ仕組み

| 層 | 仕組み |
|---|---|
| 1 | `stripe_webhook_events.event_id` の一意制約（既存の webhook 冪等化） |
| 2 | `payout_blocked_at` を enqueue 時に消す（イベント重複・別イベント対策） |
| 3 | `stripe_payments` 行の `with_lock` で「送金済みチェック → 送金 → `transfered` 更新」を直列化 |
| 4 | Stripe の idempotency key（`lamprey-transfer-tx-<id>` / `lamprey-payout-tx-<id>`） |

## 送金失敗の追跡と再実行

- `StripePayoutJob` は Stripe エラー（`Result::Error`）と例外のとき、
  `payout_failed_at` / `payout_error` を記録する。
- 差し止め（`PayoutBlocked`）は失敗ではなく正常な待機状態なので記録しない。
- 自動再試行はしない。管理者が状況を確認して次の rake で再実行する。

```bash
# 差し止め・失敗中の支払いを一覧（読み取りのみ）
bin/rails lamprey:stripe:payout:status

# 指定取引の送金を再実行（送金可否は payout 側が再判定）
bin/rails 'lamprey:stripe:payout:retry[42,1]'
```

`retry` はジョブを積むだけ。dispute が続いていれば `payout` が再び差し止めるので、
`lost` の取引が誤って送金されることはない。

## 切り分け

1. `lamprey:stripe:payout:status` で対象取引を確認する。
2. `dispute_status` が `lost` の場合は自動再開の対象外。必要なら返金・補償の判断を別途行う。
3. `payout_error` がある場合は Stripe ダッシュボードのエラー内容と突き合わせる。
4. 再実行後も `payout_blocked_at` が残る場合は、webhook が届いているか
   （`stripe_webhook_events`）と `dispute_status` を確認する。

## 未検証（Stripe test mode）

このリポジトリのローカル `.env` には **live キー**（`pk_live_` / `rk_live_`）しかなく、
実送金の test mode 確認は行っていない。確認する場合は、テスト用の
`sk_test_` キーと Connect のテストアカウント・テストカードを用意し、
次を test mode で実施する。

1. テスト決済を作成し、`stripe_payments` を作る。
2. `charge.dispute.created` 相当の状態にして `StripePayoutJob` を実行し、
   `payout_blocked_at` が記録されることを確認する。
3. `charge.dispute.closed`（`won`）を送信し、ジョブが1件だけ積まれることを確認する。
4. ジョブ実行後に Stripe ダッシュボードで Transfer / Payout が1件だけであることを確認する。
5. 同じ webhook を再送し、Transfer / Payout が増えないことを確認する。
