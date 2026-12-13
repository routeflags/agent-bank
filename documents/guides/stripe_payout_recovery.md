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
- 差し止め（`PayoutBlocked`）は失敗ではなく正常な待機状態なので、通知も失敗記録もせず、
  ジョブは成功として終える。
- 自動再試行はしない。管理者が状況を確認して次の rake で再実行する。

```bash
# 差し止め・失敗中の支払いを一覧（読み取りのみ）
bin/rails lamprey:stripe:payout:status

# #175 デプロイ後に一度だけ。デプロイ前に止まった送金を失敗ジョブから復元する
# （既定は dry-run。対象一覧を確認してから CONFIRM=1 で実行する）
bin/rails lamprey:stripe:payout:backfill
CONFIRM=1 bin/rails lamprey:stripe:payout:backfill

# 指定取引の送金を再実行（既定は対象の表示のみ）
bin/rails 'lamprey:stripe:payout:retry[42,1]'
CONFIRM=1 bin/rails 'lamprey:stripe:payout:retry[42,1]'
```

`retry` はジョブを積むだけ。dispute が続いていれば `payout` が再び差し止めるので、
`lost` の取引が誤って送金されることはない。`retry` も初回と同じ予定時刻
（`:destination` は `available_on + 24h`、`:separate` は即時）で積むため、
表示される「送金予定」を確認してから実行する。

> **#175 デプロイ時の必須作業**: `CONFIRM=1 bin/rails lamprey:stripe:payout:backfill` を一度実行する。
> それ以前の実装（#171）は差し止めを DB に記録していないため、失敗した
> `StripePayoutJob` から `payout_blocked_at` を復元し、既に won / warning_closed で
> 決着している取引はその場で再開ジョブを積む。

## 二重送金を防ぐ範囲と限界

Stripe の idempotency key は **24 時間**で失効する。Stripe 側の送金は成功したが
DB 更新だけが失敗した場合、24 時間以内の再実行は同一結果になるが、それ以降は
二重送金になり得る。管理者が `retry` する前には、Stripe ダッシュボードで対象取引の
Transfer / Payout が既に存在しないか確認する。

同じ理由で、**Stripe 側で失敗した送金も 24 時間は同じ idempotency key で同じエラーが
返る**（Stripe は成功・失敗を問わずレスポンスを保存する）。5xx / タイムアウトで失敗した
直後に `retry` しても、原因が直っていなければ同じエラーが返るだけなので、
`payout_error` を確認して原因を直し、時間をおいて（または Stripe ダッシュボードで
状態を確認してから）再実行する。

また `charge.dispute.funds_reinstated` は購読していない。won 直後の再送金が
残高不足で失敗することがあるため、`payout_error` を確認し、時間をおいて再実行する。

## 切り分け

1. `lamprey:stripe:payout:status` で対象取引を確認する。
2. `dispute_status` が `lost` の場合は自動再開の対象外。必要なら返金・補償の判断を別途行う。
3. `payout_error` がある場合は Stripe ダッシュボードのエラー内容と突き合わせる。
4. 再実行後も `payout_blocked_at` が残る場合は、webhook が届いているか
   （`stripe_webhook_events`）と `dispute_status` を確認する。

## 本番での検証（Issue #177）

本番（live モード）の Stripe には dispute を起票する手段がない（テスト用 dispute は
test mode 専用）。そのため本番確認は、dispute と同じ形のイベントを
`WebhookHandler` に渡すドリルで行う。

```bash
STEP=status bin/rails 'lamprey:stripe:payout:drill[42,1]'
STEP=block  CONFIRM=1 bin/rails 'lamprey:stripe:payout:drill[42,1]'
STEP=resume CONFIRM=1 bin/rails 'lamprey:stripe:payout:drill[42,1]'
```

手順・事前確認・切り戻し・記録項目は `documents/guides/stripe_payout_verification.md`
にまとめてある。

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
