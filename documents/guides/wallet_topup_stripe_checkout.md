# ウォレットの任意額チャージ（Stripe Checkout）

- 対象 Issue: #178（任意額チャージを Stripe Checkout に置き換える）
- 関連: #168（課金の Stripe 統一）, #171（Webhook 受信基盤）, #180（Freemius 撤去・
  完了済み）
- 実装計画: `documents/plans/dev/20261216_issue178_stripe_checkout_topup.md`

## 1. 何が変わったか

| 項目 | 変更前 | 変更後 |
|---|---|---|
| チャージ額 | 固定額プラン（`plan_id`）のみ | **100円〜10,000円の任意額**（円単位） |
| 決済画面 | 旧プロバイダの hosted checkout | **Stripe Checkout**（カード・3DS 対応） |
| ウォレット通貨 | USD | **JPY** |
| 加算トリガ | 旧プロバイダの Webhook / dev 擬似決済 | **Stripe Webhook（`checkout.session.completed`）** / dev 擬似決済 |

旧プロバイダ（Freemius）の Webhook とリターンページは #180 で撤去済み
（`POST /webhooks/freemius` と `GET /freemius/return` は 404）。

## 2. フロー

```
ブラウザ
  │ POST /api/v1/wallet_topup { amount_cents: 500 }
  ▼
WalletTopupController#create
  ├ amount 検証（100〜10,000 の整数）
  ├ StripeService::WalletCheckout#create!
  │   ├ wallet_topup_attempts に pending 行を作成
  │   └ Stripe::Checkout::Session.create（mode=payment / JPY / card）
  └ { checkout_url, session_id, ... } を返す
  │
  ▼ window.location.href = checkout_url
Stripe Checkout（ホスト画面。3DS はここで完結）
  │
  ├ 完了 → success_url  /stripe/checkout/success?session_id={CHECKOUT_SESSION_ID}
  └ 中断 → cancel_url   /stripe/checkout/cancel
  │
  ▼ 非同期（サーバー間）
POST /webhooks/stripe（checkout.session.completed）
  └ StripeService::WebhookHandler
      ├ stripe_webhook_events で event_id を冪等化
      ├ attempt を session id（無ければ client_reference_id）で引く
      ├ amount_total / currency をリクエスト値と突き合わせ
      └ Wallet#topup!（stripe_payment_id = session id で冪等）
```

**加算は Webhook だけで行う**。success ページは表示専用（Stripe API も呼ばない）。

## 3. API

### POST /api/v1/wallet_topup

| 入力 | 応答 |
|---|---|
| `amount_cents` 100〜10,000 の整数 | 200 `{ checkout_url, session_id, cancel_url, amount_cents, currency: "JPY", provider: "stripe" }` |
| 範囲外（99 / 0 / 10,001） | 422 `error_type=amount_out_of_range` |
| 非整数（`500.5`、空、負） | 422 `error_type=invalid_amount` |
| `plan_id` のみ | 422 `error_type=invalid_amount`（固定額プランは無い） |
| Stripe 未設定 / 管理画面で停止（`active=false`） | 503 `error_type=payment_unconfigured` |
| Stripe API エラー | 502 `error_type=checkout_failed` |
| 既存 USD ウォレットが残っている | 503 `error_type=wallet_currency_mismatch` |

### POST /api/v1/wallet_topup/confirm

development 専用（擬似決済 `dev_pi_*` を確定する）。それ以外の環境では
422 `confirm_unsupported`、他人のウォレット・範囲外の金額も拒否する。
本番の決済確定は Webhook のみ。

### GET /api/v1/wallet_topup/status

```json
{
  "topup_enabled": true,
  "dev_mode": false,
  "provider": "stripe",
  "reason": null,
  "min_amount_cents": 100,
  "max_amount_cents": 10000,
  "currency": "JPY"
}
```

固定額プランは無い（#180 で `denominations` / `fixed_prepaid_available` を撤去）。
フロントは `min_amount_cents` / `max_amount_cents` の範囲で任意額を入力する。

## 4. 運用手順

### 4.1 Stripe Dashboard の設定

1. 管理画面 → 決済設定で Stripe の API キー（制限キー `rk_live_` 可）を登録する。
   Checkout Sessions の write 権限が必要。
2. Webhook の送信先を `https://<domain>/webhooks/stripe` にし、次のイベントを購読する。
   - `checkout.session.completed`（必須）
   - `checkout.session.expired`（推奨）
   - `account.updated` / `charge.dispute.*` / `charge.refunded`（既存）
3. 署名シークレットを `STRIPE_WEBHOOK_SECRET` に設定する（カンマ区切りで複数可）。

### 4.1.1 3DS（追加認証）の扱い（#153）

Checkout Session には `payment_method_options[card][request_three_d_secure]` を
`automatic`（カード会社・SCA エンジンが要求したときだけチャレンジ）で渡している。
チャレンジは Checkout のホスト画面内で完結する。

- チャレンジに失敗してもセッションは生きているため、**加算もしないし失敗も確定
  させない**（再試行できる）。中断は `checkout.session.expired` で拾う。
- 方針の全体と根拠は `documents/guides/emv_3d_secure_stripe.md`。

### 4.2 監視すべき状態

```sql
-- 未加算のまま残っている決済（要対応）
SELECT id, person_id, amount_cents, amount_total_cents, status, error_message, created_at
FROM wallet_topup_attempts
WHERE status IN ('amount_mismatch', 'failed')
ORDER BY created_at DESC;

-- 反映待ちが長時間残っている（Webhook 未到達の疑い）
SELECT id, person_id, amount_cents, created_at
FROM wallet_topup_attempts
WHERE status = 'pending' AND created_at < NOW() - INTERVAL 30 MINUTE;

-- 金額不一致のイベント記録
SELECT event_id, event_type, status, error_message, processed_at
FROM stripe_webhook_events
WHERE status = 'failed'
ORDER BY processed_at DESC LIMIT 50;
```

| 状態 | 意味 | 対応 |
|---|---|---|
| `paid` | 加算済み | なし |
| `pending` | セッション作成済み・未決済（または Webhook 未到達） | Stripe Dashboard でセッションを確認 |
| `expired` | セッション期限切れ（未加算） | なし（ユーザーが再試行） |
| `amount_mismatch` | 金額または通貨がリクエスト値と違う（**未加算**） | Stripe のセッションを確認し、必要なら手動で `Wallet#topup!` |
| `failed` | Stripe エラー / ウォレット消失（未加算） | ログと Stripe を確認 |

### 4.3 手動での加算（amount_mismatch 対応時）

```ruby
# rails console
wallet = Person.find("<person_id>").wallet
wallet.topup!(<円>, stripe_payment_id: "cs_...")  # session id を冪等キーにする
```

## 5. 設計メモ

- **冪等化は 3 層**: `stripe_webhook_events.event_id` → `wallet_topup_attempts.status='paid'`
  → `Wallet#topup!(stripe_payment_id:)`（台帳の完全一致）。
- **冪等キーは Checkout Session ID**。`payment_intent` はイベントによって欠けることが
  あるため、キーにすると二重加算の余地が残る。PI は監査用に attempt へ記録する。
- **金額は Stripe の `amount_total` を正**とし、リクエスト値と突き合わせる。不一致時は
  例外を投げず（Stripe の無期限再送を避ける）`amount_mismatch` を記録する。
- **コネクテッドアカウント側の `checkout.session.*` は無視**する（出品者アカウントで
  作られたセッションでプラットフォームに入金がないのに加算されないように）。
- **JPY はゼロ小数通貨**。`amount_cents` / `balance_cents` は「円」を表す（Stripe の
  `amount` と 1:1）。カラム名は歴史的経緯で `_cents` のまま。
- **セッション作成と session id 保存の間で落ちた場合**は、Webhook が
  `client_reference_id`（= attempt.id）で復旧し、session id を backfill してから加算する。
- **擬似決済（dev）は development のみ**。`/confirm` は環境でゲートし、他人のウォレット
  と範囲外金額を拒否する（擬似 ID はクライアントで作れるため）。

## 6. 通貨の移行（USD → JPY）

`db/migrate/20261213000000_change_wallet_currency_to_jpy.rb`。

- 既定値を `JPY` に変更
- 既存の非 JPY ウォレットは、相殺取引（`credit_transactions.transaction_type='currency_reset'`）
  を 1 件入れてから `balance_cents = 0`、`currency = 'JPY'` に更新
- INSERT と UPDATE は別の autocommit 文のため、**相殺取引が既にある wallet は対象外**に
  して再実行しても二重計上しない（マイグレーションが途中で落ちても安全）
- 換算はしない（本番の USD 残高は development の擬似チャージ由来の検証データで、
  実入金ではないため。オーナー承認済み）
- `down` は既定値だけ `USD` に戻す（残高・台帳は復元しない。`down` 後に新規作成される
  ウォレットは USD になる点に注意）

## 7. テスト

```bash
DATABASE_URL='mysql2://root@localhost/sharetribe_wh_test?socket=%2Ftmp%2Fmysql.sock&encoding=utf8mb4' \
  active_storage_service=local BUNDLE_PATH=vendor/bundle \
  bundle exec rspec spec/requests/api/v1/wallet_topup_spec.rb \
    spec/services/stripe_service/wallet_checkout_spec.rb \
    spec/services/stripe_service/webhook_handler_checkout_spec.rb \
    spec/requests/stripe_checkout_return_spec.rb \
    spec/models/wallet_currency_spec.rb \
    spec/migrations/change_wallet_currency_to_jpy_spec.rb \
    spec/requests/wallet_topup_status_spec.rb
```

Stripe の本番 API は叩かない（`Stripe::Checkout::Session.create` を全スペックでスタブ）。

## 8. 未対応（別 Issue）

- チャージに対する Stripe 手数料の扱い（現在はプラットフォーム負担、クレジットは満額）
- 返金（チャージ分の払い戻し）と自動リチャージの Stripe 化
- 非同期決済（`checkout.session.async_payment_succeeded`）の購読と、`amount_mismatch`
  の能動通知（現状は DB とログのみ。§4.2 の SQL を定期実行する運用でカバー）
