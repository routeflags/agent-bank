# Issue #175 — 勝訴したチャージバック後に出品者送金を安全に再開する

- 作成: 2026-12-12 / Product Manager
- 対象ブランチ: `feat/171-stripe-webhooks`（#173 / #174 のローカルコミットを含む）
- 正本 Issue: https://github.com/routeflags/agent-bank/issues/175
- 関連: #171（Webhook と送金停止・本番デプロイ済み）, #172（返金）, #173（Express Connect・ローカル済み）

## 1. 問題

#171 で `charge.dispute.created` を受けると `StripePayment#dispute_status` が更新され、
`StripeService::API::Payments#payout` が `PayoutBlocked` を投げて送金を止める。
しかし送金ジョブ `StripePayoutJob` は `max_attempts = 1` で、dispute 対応中に一度失敗すると
再試行されない。`charge.dispute.closed` が `won` / `warning_closed` になっても送金ジョブは
再登録されず、勝訴しても出品者への送金が永久に止まる。

## 2. ゴール / 非ゴール

**ゴール**

1. dispute が `won` / `warning_closed` で決着したとき、**実際に差し止められた送金だけ**を1回再開する。
2. webhook 再送・job 再試行・並行実行で二重送金しない。
3. `lost` など不利な決着では再開しない。
4. 送金失敗・差し止めを DB に記録し、管理者が状況確認・再実行できる手段を用意する。
5. 上記を spec で検証する。

**非ゴール**

- 返金時の分配再計算（#172 の領域）。
- 管理画面 UI への送金再実行ボタン追加（今回は rake + 運用ドキュメントで代替）。
- 本番デプロイ・push（オーナー承認が必要）。

## 3. 現状把握（根拠）

| 確認したこと | 方法 / ファイル |
|---|---|
| `StripePayoutJob` は `max_attempts=1`、`payout` の例外を Airbrake 通知して再送出 | `app/jobs/stripe_payout_job.rb` を通読 |
| 送金可否は `payout_blocked_reason` が `refunded_at` と `dispute_status` で判定。`won`/`warning_closed` は許可 | `app/services/stripe_service/api/payments.rb` |
| webhook は `event_id` で冪等化（processed は再処理しない）。`charge.dispute.created/closed` は同じ `handle_dispute` | `app/services/stripe_service/webhook_handler.rb`, `spec/services/stripe_service/webhook_handler_spec.rb` |
| `StripePayment#status` は store の Entity builder で **Symbol** に変換される（`transfered` 比較は `.to_s` が必要） | `app/services/stripe_service/store/stripe_payment.rb:28`, `spec/factories.rb:472` |
| `perform_transfer` / `perform_payout` は idempotency key 未指定 | `app/services/stripe_service/api/stripe_api_wrapper.rb:134-154` |
| stripe-ruby 5.55.0 は `create(params, opts)` で `opts[:idempotency_key]` を受け付ける | `vendor/bundle/.../stripe-5.55.0/lib/stripe/api_operations/create.rb`, `stripe_client.rb` |
| 既存テストは `PaymentStore.get` をスタブしており、DB ロックを入れると成立しない | `spec/services/stripe_service/payments_payout_blocking_spec.rb` |
| `structure.sql` に dispute 列・`stripe_webhook_events` は反映済み（test DB も稼働確認） | `grep db/structure.sql`, `bundle exec rspec` 既存 10 件 green |

## 4. 設計方針

### 4.1 状態モデル（マイグレーション追加）

`stripe_payments` に送金リカバリ用の列を追加する。

| 列 | 型 | 意味 |
|---|---|---|
| `payout_blocked_at` | datetime | 送金が差し止められた時刻。「再開待ち」のフラグを兼ねる |
| `payout_blocked_reason` | string | 差し止め理由（運用表示用） |
| `payout_failed_at` | datetime | Stripe エラー等で送金処理が失敗した時刻 |
| `payout_error` | string | 直近の送金失敗メッセージ（255 文字） |

`payout_blocked_at` を使う理由: 決着が送金予定日より**前**に来たケースで早期送金しないため。
「ジョブが実際に走って止められた」ことだけを再開トリガにする。

### 4.2 送金再開フロー

```
charge.dispute.closed (won / warning_closed)
  └─ payment.with_lock
       ├─ dispute_status 等を更新
       ├─ 再開条件を判定
       │   ・dispute_status が RESOLVED
       │   ・payout_blocked_at が存在（＝実際に止められた）
       │   ・refunded_at が無い
       │   ・status が transfered / canceled でない
       ├─ Delayed::Job.enqueue(StripePayoutJob.new(tx, community), priority: 9)
       └─ payout_blocked_at / payout_blocked_reason を nil に戻す
```

enqueue とフラグ解除を同一 DB トランザクションで行い、「再送で二重 enqueue」と
「フラグだけ消えて enqueue されない」の両方を防ぐ。

### 4.3 二重送金の防止（多層防御）

1. **イベント冪等化**: `stripe_webhook_events.event_id` unique（既存）。
2. **状態ガード**: `payout_blocked_at` を enqueue 時に消すため、別イベントで再度 enqueue されない。
3. **行ロック**: `Payments#payout` は `StripePayment` 行を `with_lock` し、
   ・`status == :transfered` なら API を呼ばずに返す
   ・dispute / 返金判定 → 送金 → `transfered` 更新までを直列化
4. **Stripe idempotency key**: `perform_transfer` は `lamprey-transfer-tx-<id>`、
   `perform_payout` は `lamprey-payout-tx-<id>` を付与。
   プロセス断絶で `transfered` 更新前に再実行されても Stripe 側で同一結果を返す。

### 4.4 失敗の記録と再実行

- `Payments#payout` が差し止めたら `payout_blocked_at` / `payout_blocked_reason` を保存して `PayoutBlocked` を送出。
- `StripePayoutJob` は `Result::Error`（`wrap_in_report` が握りつぶす Stripe エラー）と例外の両方で
  `payout_failed_at` / `payout_error` を保存。
- 成功時は 4 つの列をクリア。
- 運用タスク `lib/tasks/lamprey_stripe_payouts.rake`
  - `lamprey:stripe:payout:status` … 差し止め・失敗中の支払いを一覧
  - `lamprey:stripe:payout:retry[transaction_id,community_id]` … 再投入（送金可否は `payout` が再判定）
- 再試行方針: 自動再開は dispute 決着イベント時のみ。stripe エラーは自動再試行せず、
  管理者が状況を確認して rake で再実行する（二重送金は 4.3 で防止）。

## 5. BDD シナリオ

### 正常系

| # | Given | When | Then |
|---|---|---|---|
| S1 | payment: status=paid, dispute=under_review, `payout_blocked_at` あり | `charge.dispute.closed` status=**won** | dispute_status=won, `payout_blocked_at`=nil, `StripePayoutJob` が1件 enqueue |
| S2 | 同上 | status=**warning_closed** | 同上 |
| S3 | S1 の後、ジョブを実行（Stripe スタブ） | `perform` | transfer が1回、status=transfered、`payout_blocked_at`/`payout_failed_at` クリア |
| S4 | payment: status=paid、差し止めなし | `charge.dispute.closed` won | enqueue **しない**（早期送金の回避） |

### 異常系

| # | Given | When | Then |
|---|---|---|---|
| S5 | `payout_blocked_at` あり | `charge.dispute.closed` status=**lost** | enqueue しない、dispute_status=lost、`payout_blocked_at` は残る |
| S6 | 返金済み（`refunded_at`） | closed won | enqueue しない |
| S7 | status=transfered | closed won | enqueue しない |
| S8 | status=canceled | closed won | enqueue しない |
| S9 | 未送金で dispute 継続中 | `Payments#payout` | `PayoutBlocked`、`payout_blocked_at`/reason を記録、Stripe API を呼ばない |

### エッジケース（冪等性・競合）

| # | Given | When | Then |
|---|---|---|---|
| S10 | 同じ `charge.dispute.closed` を再送 | 2回 POST | `StripePayoutJob` は1件だけ、200 |
| S11 | 異なる event_id の closed won が2回来る | 2回処理 | `payout_blocked_at` が1回目で消えるため enqueue は1件 |
| S12 | `Payments#payout` を2回呼ぶ | 1回目成功後に2回目 | transfer は1回のみ（transfered ガード） |
| S13 | `payout` 成功 | - | `perform_transfer` に idempotency key が渡る |
| S14 | Stripe エラー（`Result::Error`） | ジョブ実行 | status=paid のまま、`payout_failed_at`/`payout_error` を記録 |
| S15 | dispute 中に止められた後 lost、その後 `payout` | 再実行 | 依然 `PayoutBlocked`（lost では送金しない） |

## 6. タスク分解

| # | タスク | 変更ファイル | 期待する振る舞い | テスト |
|---|---|---|---|---|
| T1 | 送金リカバリ列の追加 | `db/migrate/20261212000000_add_payout_recovery_to_stripe_payments.rb`, `db/structure.sql`, `app/models/stripe_payment.rb`（annotation/scope） | 4列が追加され、`payout_attention` scope で差し止め・失敗中を列挙できる | `spec/models/stripe_payment_spec.rb`（scope） |
| T2 | 送金判定・実行のロックと冪等化 | `app/services/stripe_service/api/payments.rb` | transfered 早期 return、差し止め記録、`with_lock` で直列化、成功時クリア | `spec/services/stripe_service/payments_payout_blocking_spec.rb`（既存を拡張） |
| T3 | Stripe 呼び出しへ idempotency key | `app/services/stripe_service/api/stripe_api_wrapper.rb` | transfer/payout に key が渡る | T2 の spec で検証 |
| T4 | dispute 決着時の再 enqueue | `app/services/stripe_service/webhook_handler.rb` | S1/S2/S4〜S8/S10/S11 | `spec/services/stripe_service/webhook_handler_spec.rb`（既存に追加） |
| T5 | ジョブの失敗記録 | `app/jobs/stripe_payout_job.rb` | S14、差し止め時は記録しない | `spec/jobs/stripe_payout_job_spec.rb`（新規） |
| T6 | 署名付き webhook の結合確認 | - | S10、S19 を request spec で確認（200 / enqueue 1件 / 1回だけ送金） | `spec/requests/stripe_webhooks_spec.rb`（既存に追加） |
| T7 | 運用タスク | `lib/tasks/lamprey_stripe_payouts.rake` | status / retry が動く。retry は送金可否を再判定 | T1 の scope テスト + 手動確認 |
| T8 | ドキュメント | `documents/guides/stripe_payout_recovery.md`, 本計画書 | 再開条件・再試行方針・切り分け手順が分かる | レビュー |

## 7. テストデータ例

- charge: `ch_test_175`, dispute: `dp_test_175`, amount: 1200 JPY, reason: `fraudulent`
- payment: community_id=1, transaction_id=42, status=`paid`, sum=1200, commission=100,
  subtotal=1100, fee=0, real_fee=0, currency=`JPY`
- event_id: `evt_175_won`, `evt_175_lost`, `evt_175_warn`

## 8. 受け入れ条件との対応

| Issue の完了条件 | 対応 |
|---|---|
| 停止後に won / warning_closed で一度だけ再実行 | S1, S2, S11 |
| lost は再開しない | S5, S15 |
| 再送・再試行で二重 payout しない | S10〜S13 |
| Stripe test mode で実送金確認 | **未実施**（テストキー・Connect 実アカウントが必要）。手順をガイドに記載し、残リスクとして報告 |

## 9. リスク・留意点

- ⚠️ webhook の順序逆転（closed → created）で `dispute_status` が巻き戻る可能性は既存挙動。
  今回は「誤送金しない」方向にしか作用しないため対象外とし、Issue に残す。
- ⚠️ `with_lock` 中に Stripe API を呼ぶため、同一 payment への webhook 更新は待たされる。
  呼び出しは短時間で、二重送金防止を優先する。
- ⚠️ `payout_blocked_reason` は日本語の固定文言。表示・翻訳は今回の対象外。
- ⚠️ 外部コントリビュータの PR #176 は「送金予定前でも即時再開」「status の Symbol 比較漏れ」
  「idempotency key なし」の懸念があり、本実装では採用しない（オーナー判断でクローズ可能）。
