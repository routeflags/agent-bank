# EMV 3-D セキュア（3DS2）— Stripe での導入状況と開始前条件

- 対象 Issue: routeflags/agent-bank #153（PAY.JP 前提 → **Stripe 前提に読み替え**）
- 関連: #168（課金の Stripe 統一）, #171（Webhook 基盤）, #178（ウォレットチャージ）,
  #179（月額プラン）
- 実装: `app/services/stripe_service/api/stripe_api_wrapper.rb` /
  `app/services/stripe_service/webhook_handler.rb`
- 根拠資料: J-Credit 附属文書20 別紙a「EC加盟店におけるセキュリティ対策一覧」
  2「EMV 3-Dセキュア」No.1（導入必須）

## 1. 結論（導入状況）

| 項目 | 内容 |
|---|---|
| 決済事業者 | **Stripe**（PAY.JP は使わない。2026-12-11 オーナー判断） |
| 3DS2 の導入状況 | **導入済み**。PaymentIntents / Checkout 経由で 3DS2 を要求する |
| アプリが送るパラメータ | `payment_method_options[card][request_three_d_secure] = "automatic"` |
| 対象の決済経路 | 出品の購入（オーソリ）/ ウォレットチャージ（Checkout `mode=payment`）/ 月額プラン初回（Checkout `mode=subscription`） |
| 更新課金（オフセッション） | Stripe の既定（`automatic`）。認証要求時は `invoice.payment_action_required` をメールで案内 |
| チャレンジ方式 | Stripe の SCA エンジン（3DS2）。リダイレクトではなく SDK の `handleCardAction` |

3DS2 は Stripe 側の機能で、加盟店側の追加契約・審査は不要。アプリ側で必要なのは
「要求方針を明示すること」と「チャレンジが必要になった決済を最後まで面倒を見ること」。

### 根拠（どのコードが何を送るか）

| 決済経路 | 実装 | 送るパラメータ |
|---|---|---|
| 出品の購入（オーソリ） | `StripeAPIWrapper.create_payment_intent` | `payment_method_options: { card: { request_three_d_secure: "automatic" } }` |
| ウォレットチャージ | `StripeAPIWrapper.create_checkout_session` | 同上（Session の `payment_method_options`） |
| 月額プランの初回請求 | `StripeAPIWrapper.create_subscription_checkout_session` | 同上（初回請求の PaymentIntent に効く） |
| 月額の更新課金 | Checkout では指定できない（`subscription_data` に無い） | Subscription の `payment_settings` 側。**Stripe の既定 = `automatic`** のまま運用 |

`request_three_d_secure` の値は `any` / `automatic` / `challenge` の 3 つ。
本アプリは `automatic` を 1 箇所（`StripeAPIWrapper::REQUEST_THREE_D_SECURE`）で決め、
全経路がそこを参照する。

## 2. なぜ `automatic` か（`any` を選ばなかった理由）

| 観点 | `automatic`（採用） | `any` |
|---|---|---|
| チャレンジの頻度 | イシュアのリスク判定が必要としたときだけ | 全決済で毎回 |
| 日本のカード事情 | 発行会社は RBA（リスクベース認証）で普段の利用を無認証で通すのが主流。その判断を尊重 | イシュアの判断を打ち消す |
| 離脱率 | 影響が小さい | 購入・チャージのたびに認証画面が出るため離脱が増える |
| オフセッション（更新課金） | 認証不能な場面では要求されない | 認証要求 = 失敗（`authentication_required`）になりやすい |
| ライアビリティシフト | 認証が成立した取引では得られる | 全件で得られる |

**結論**: `automatic`。3DS 義務の「導入」は満たしつつ、RBA による通過を妨げない。
不正利用が増えた場合は、値の変更ではなくまず Radar ルールで対象取引を絞り、
必要なら `REQUEST_THREE_D_SECURE` を `any` に変える（変更は 1 行）。

> `automatic` は Stripe の既定値でもある。それでも明示するのは、Stripe 側の既定が
> 変わってもアプリの挙動を固定するため。

## 3. 3DS チャレンジが必要になったときの流れ（出品の購入）

```
ブラウザ                          Rails                              Stripe
   |  POST /listings/:listing_id/initiated
   |------------------------------->|
   |                                | PaymentIntent.create(confirm: true)
   |                                |---------------------------------->|
   |                                |<-- status=requires_action --------|
   |<-- { requires_action: true, client_secret } ----|
   | stripe.handleCardAction(client_secret)  → 3DS2 チャレンジ
   | 成功: POST .../stripe_confirm_intent → オーソリ済み（requires_capture）→ preauthorized
   | 失敗: POST .../stripe_failed_intent  → payment_intent_failed（取引は削除）
```

- 状態機械: `initiated → payment_intent_requires_action → preauthorized` /
  `payment_intent_action_expired` / `payment_intent_failed`
  （`app/state_machines/transaction_process_state_machine.rb`）。
- 認証待ちのまま 15 分経つと `TransactionPaymentIntentCancelJob` が
  `payment_intent_action_expired` にして取引を解放する（在庫・予約を塞がない）。
- フロントの失敗時メッセージは 3DS 専用の案内
  （`error_messages.stripe.authentication_failed`）。

## 4. 3DS を含む決済が失敗したときの扱い

| 経路 | きっかけ | 挙動 |
|---|---|---|
| 出品の購入（ブラウザ起点） | `handleCardAction` のエラー | 専用メッセージを表示 → `stripe_failed_intent` で `payment_intent_failed`（取引削除） |
| 出品の購入（ブラウザが戻らない） | `payment_intent.payment_failed` | 支払いを `failed` にし、認証待ちの取引を `payment_intent_failed` にする |
| ウォレットチャージ | Checkout 上で再試行可 | **失敗を確定させない**（`payment_intent.payment_failed` は無視。中断は `checkout.session.expired`） |
| 月額の更新課金 | `invoice.payment_action_required` | 状態は変えず、認証 URL をメールで案内（§5） |

`payment_intent.payment_failed` は `stripe_payments` に行がある決済（= 出品の購入）
だけを対象にする。Checkout の PaymentIntent は行を持たないため自動的に除外される。

リトライ方針: 同じ取引を自動で再試行はしない（在庫・予約の二重押さえを避ける）。
購入者はカードを変えて最初からやり直す。チャージは Checkout のセッション内で再試行できる。

## 5. 月額の更新課金で SCA が要求されたとき（`invoice.payment_action_required`）

**停止しない。メールで認証を案内する。**

```
invoice.payment_action_required
  └ MonthlyPlanSync.from_invoice → 自アプリの契約行（無ければ :ignored）
      ├ 状態は変えない（active のまま。付与もしない）
      └ MonthlyPlanMailer#payment_action_required
          → invoice.hosted_invoice_url で認証を案内
認証完了 → invoice.paid → クレジット付与・past_due なら active に戻る
未認証のまま期限切れ → invoice.payment_failed → past_due → ダニング（3 日）→ canceled
```

理由: `payment_action_required` は「支払えなかった」ではなく「本人の認証待ち」。
即時に止めると、認証すれば済んだ契約を失う。最終的な停止は既存の
`invoice.payment_failed` → ダニングに任せる（停止経路を 2 つに増やさない）。

メール送信に失敗しても Webhook は 200 で終わらせる（状態を変えないため、
Stripe の再送で他の処理が二重に走るリスクだけが増える）。

## 6. Webhook の購読イベント（#153 で追加）

| イベント | 用途 |
|---|---|
| `invoice.payment_action_required` | 更新課金の追加認証をメールで案内 |
| `payment_intent.payment_failed` | 認証失敗を記録し、認証待ちの取引を終わらせる |

既存の購読（`checkout.session.*` / `invoice.paid` / `invoice.payment_failed` /
`customer.subscription.*` / `charge.*` / `account.updated`）に追加する。
`payment_intent.*` もコネクテッドアカウント側は無視する（`connected_account_event?`）。

## 7. 開始前条件（チェックリスト）

| # | 条件 | 状態 | 確認方法 |
|---|---|---|---|
| 1 | 決済事業者を Stripe に統一（PAY.JP を使わない） | ✅ | オーナー判断（2026-12-11） |
| 2 | 全カード決済経路で `request_three_d_secure: automatic` を送る | ✅ | ユニットテスト（`spec/services/stripe_service/api/stripe_api_wrapper_spec.rb`） |
| 3 | 3DS チャレンジ（`requires_action`）をブラウザで完遂できる | ✅ | 実装済み（`stripe_payment.js` / `stripe_confirm_intent`） |
| 4 | チャレンジ失敗時の案内と後始末 | ✅ | 専用メッセージ + `payment_intent_failed` |
| 5 | 更新課金の SCA 要求を通知する | ✅ | `invoice.payment_action_required` → メール |
| 6 | Webhook で 2 イベントを購読 | ⬜ **デプロイ時にダッシュボードで追加** | Stripe Dashboard → Webhooks |
| 7 | テストモードで 3DS 必須カードの受け入れ試験 | ⬜ **本番前** | `4000 0027 6000 3184` でチャージ / 購入を 1 回ずつ |
| 8 | 本番ライブキーで Checkout が作成できることの確認 | ⬜ **デプロイ後すぐ** | 100 円チャージを 1 回（実際に課金される） |

> 7・8 は**本番 Stripe API を叩く行為**なので、このイシューでは実施していない。
> デプロイ手順の一部として、オーナー承認のうえ実施する。

## 8. テスト

```bash
BUNDLE_PATH=/tmp/ab-vendor-bak/bundle.1797042550 \
  DATABASE_URL='mysql2://root@localhost/sharetribe_wh_test?socket=%2Ftmp%2Fmysql.sock&encoding=utf8mb4' \
  RAILS_ENV=test active_storage_service=local \
  bundle exec rspec spec/services/stripe_service/api/stripe_api_wrapper_spec.rb \
    spec/services/stripe_service/webhook_handler_payment_intent_spec.rb \
    spec/services/stripe_service/webhook_handler_monthly_plan_spec.rb \
    spec/mailers/monthly_plan_mailer_spec.rb
```

Stripe は全てスタブ（`Stripe::PaymentIntent.create` / `Stripe::Checkout::Session.create` /
`Stripe::Event.construct_from`）。実 API は呼ばない。

## 9. 残リスク・未対応

1. **Checkout `mode=subscription` に `payment_method_options` を渡せることは実 API で
   未検証**（OpenAPI 仕様と SDK のスタブテストでのみ確認）。テストモードの
   スモーク（§7 #7）が最初の実証。万一拒否される場合は、この 1 行を外しても
   Stripe の既定（`automatic`）で 3DS は効く（挙動は変わらない）。
2. **3DS 失敗の理由コードを保存していない**（`stripe_payments` にカラムが無い）。
   `stripe_payment_intent_status = failed` とログ（`[StripeWebhook] payment intent
   failed ... reason=authentication_failure`）だけ。傾向分析が必要になったら
   カラム追加を検討する。
3. **更新課金の 3DS は Stripe の既定任せ**。Subscription の
   `payment_settings.payment_method_options` を明示したい場合は、Webhook の
   `customer.subscription.created` 後に Subscription API で更新する実装が別途必要。
4. **3DS の通過率・離脱率は計測していない**。必要なら `payment_intent.*` の
   イベントを `stripe_webhook_events` に残して集計する。
5. メール文面は ja / en のみ（他会員 locale では翻訳が欠ける）。
