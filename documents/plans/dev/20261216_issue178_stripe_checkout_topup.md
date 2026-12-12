# Issue #178 任意額チャージを Stripe Checkout に置き換える — 実装計画

- 対象 Issue: routeflags/agent-bank #178
- 起点コミット: `f83c8b0a3`（`main`）
- 関連: #168（課金の Stripe 統一）, #171（Webhook 受信・冪等化）, #180（Freemius 撤去）
- 作業ツリー: `agent-bank`（`main`。push / マージ / デプロイはしない）

## 1. 目的

ウォレットの任意額チャージ（100円〜10,000円）を Freemius 固定プラン経路から
Stripe Checkout に置き換える。Freemius には任意額 Checkout が存在しないため、
現状は非開発環境で `amount_cents` が 422 になり、特定商取引法表記が前提とする
「100円〜10,000円の任意額チャージ」を提供できていない。

完了状態:

- 500円など任意額のチャージが Stripe ホスト画面（3DS 含む）で完了し、Webhook 経由で
  ウォレット残高に反映される
- 同じ `stripe_payment_id` の再送で二重加算されない
- Freemius のチャージ経路（`plan_id` 固定額）が呼べない
- ウォレットの通貨が JPY に統一されている

## 2. 調査根拠（コードベース実測）

| 確認したこと | 手段 |
|---|---|
| 現行 `create` は `plan_id` → Freemius hosted URL / dev 擬似 `dev_pi_*` の2経路。非 dev の `amount_cents` は 422 `plan_id_required` | `app/controllers/api/v1/wallet_topup_controller.rb` 読解 |
| `Wallet#topup!` は `stripe_payment_id` / `freemius_payment_id` で冪等（行ロック + `credit_transactions` 検索） | `app/models/wallet.rb` 読解 |
| `checkout.session.completed` は未対応（`SUPPORTED_EVENTS` は account.updated / dispute / refunded のみ） | `app/services/stripe_service/webhook_handler.rb` 読解 |
| 署名検証は `StripeWebhooksController`（`STRIPE_WEBHOOK_SECRET` カンマ区切り複数対応） | `app/controllers/stripe_webhooks_controller.rb` 読解 |
| Stripe 呼び出しは `StripeService::API::StripeAPIWrapper.with_stripe_payment_config` 経由で `PaymentSettings` の暗号化キーを使う。`Stripe.api_version` は `2019-12-03` に固定 | `app/services/stripe_service/api/stripe_api_wrapper.rb` 読解 |
| `Stripe::Checkout::Session` の参照はリポジトリ内にゼロ（新規実装） | `grep -rn "Stripe::Checkout\|price_data" app/ lib/ spec/` |
| `wallets.currency` は `varchar NOT NULL DEFAULT 'USD'`、`balance_cents` は `decimal(14,2)` | `db/structure.sql` |
| `credit_transactions` は (transaction_type, reference_type, reference_id) に UNIQUE（NULL は重複可）。`metadata` は text | `db/structure.sql`, `app/models/credit_transaction.rb` |
| `spec/factories.rb` の `:wallet` は既に `currency { "JPY" }`。`Person#find_or_create_wallet!` は `BillingConfig.currency`（既定 `USD`）を使う | `spec/factories.rb`, `app/models/person.rb:151`, `app/services/billing_config.rb:51` |
| `stripe_webhook_events` に event_id UNIQUE・status（pending/processed/ignored/failed）で冪等化済み | `app/models/stripe_webhook_event.rb` |
| フロントは `WalletTopupModal` のみ。額面一覧 `denominations` が空だと任意額モード（`TOPUP_AMOUNTS` + カスタム入力）。`provider === 'freemius' && checkout_url` のときだけリダイレクト | `client/app/components/WalletTopup/WalletTopupModal.js` 読解 |
| `client/` のビルド成果物は gitignore（`public/assets/`, `app/assets/webpack/`）。ソース変更はデプロイ時のビルドで反映 | `.gitignore`, `.github/workflows/deploy.yml` |
| 返金・チャージバック用の `stripe_payments` とは独立。ウォレットは AI 利用課金専用 | `app/services/stripe_service/payments.rb`, `documents/guides/billing_flow_implementation_guide.md` |
| 決済設定済み判定に使えるのは `PaymentSettings.stripe` + `api_private_key` の有無 | `app/models/payment_settings.rb`, `spec/support/payment_helpers.rb` |
| 返金ページの前例（`layout false`・認証スキップ・locale 対応 HAML/ERB） | `app/controllers/freemius_return_controller.rb`, `app/views/freemius_return/success.html.erb` |

MCP（serena / context7 / codebase-memory-mcp / graphify）は本環境で未提供のため、
`grep` / ファイル読解 / 公式ドキュメント参照で代替した。

## 3. 設計判断

### 3.1 金額の単位（JPY はゼロ小数通貨）

JPY は最小通貨単位が「円」であり、Stripe の `amount` も円単位。既存の
`amount_cents` / `balance_cents` は「円」を格納している（`MIN_TOPUP_CENTS = 100`
= 100円）。したがって **アプリの `*_cents` = Stripe の `amount`（1:1）** とし、
カラム名の変更（リネーム）は本イシューでは行わない。混乱を避けるため、Stripe
へ渡す値は常に「円」であることをサービス層のコメントとテストで固定する。

### 3.2 通貨 JPY 化と既存 USD ウォレットの扱い

本番 `wallets` は 3 行のみで、すべて `currency='USD'`。中身は admin が development の
擬似チャージ（`dev_pi_*`）で作った検証データで実入金ではない（サービス未集客）。
オーナー判断により**後方互換は不要・ゼロ起点でよい**。

| 項目 | 決定 | 理由 |
|---|---|---|
| `wallets.currency` 既定 | `USD` → `JPY` に変更（マイグレーション） | 新規ウォレットが USD で作られると Stripe（JPY）と食い違う |
| 既存 USD 行の残高 | 相殺取引を `credit_transactions` に入れてから 0 にし、`currency='JPY'` に更新 | 「台帳と `balance_cents` が食い違わない」ことを監査可能性の要件として維持する。無記録の `update_all` は台帳と矛盾するため不可 |
| 相殺取引の型 | `transaction_type='currency_reset'`、`amount_cents = -balance_cents`、`metadata: {reason, previous_currency, previous_balance_cents}` | 既存型（topup/refund/...）を汚さず、後から「通貨統一の一括処理」と特定できる |
| 換算 | しない（USD 残高は持ち越さない） | 実入金が無い検証データのため |
| `down` | 既定値を `USD` に戻すのみ。残高・台帳は復元しない | 不可逆な一括処理であることを明示（データ消失ではない。相殺は台帳に残る） |
| `BillingConfig.currency` | `JPY` を返すよう変更（`config/billing.yml` の値も JPY に） | `Person#find_or_create_wallet!` の既定値が USD のままだと新規行が USD になる |

### 3.3 Checkout Session の API バージョン

`StripeAPIWrapper` は `Stripe.api_version = '2019-12-03'` に固定している。
`line_items[].price_data` は 2020-03-02 以降のパラメータで、旧バージョンでは
`line_items[].name/amount/currency` 形式になる。バージョン依存の揺れを避けるため、
**Checkout Session だけはリクエスト単位で `stripe_version` を明示**し、
`price_data` 形式（現行 Stripe の標準）で作る。

- リクエストレベル `stripe_version` は stripe-ruby の第2引数オプションで指定でき、
  制限キー（`rk_live_`）でも利用できる（stripe-5.55.0 の `Util::OPTS_USER_SPECIFIED`
  に含まれ、`StripeClient` が `Stripe-Version` ヘッダに載せることを実装で確認済み）
- グローバルの `Stripe.api_version` は変えない（既存の destination charge / 返金の挙動を動かさない）
- Webhook で読む `amount_total` / `payment_intent` / `metadata` / `currency` /
  `payment_status` は旧新どちらのバージョンにも存在する安定フィールドのみ

### 3.4 冪等化の3層

| 層 | 仕組み | 防ぐもの |
|---|---|---|
| ① イベント | `stripe_webhook_events.event_id` UNIQUE（#171 既存） | Stripe のイベント再送 |
| ② セッション | `wallet_topup_attempts.status='paid'` なら加算しない | 同一セッションに対する別イベント・手動再実行 |
| ③ 台帳 | `Wallet#topup!(stripe_payment_id:)`（既存。行ロック + 完全一致検索） | 別経路からの二重加算 |

`stripe_payment_id` には **Checkout Session ID（`cs_...`）** を使う。
`payment_intent` はイベントによっては欠ける（async 系・一部の決済手段）ため、
キーにすると「ある回だけ別キーになる」＝二重加算の余地が残る。session id は
`checkout.session.*` の全イベントに必ず入るので、こちらを主キーにする。
PaymentIntent ID は監査用に `wallet_topup_attempts.stripe_payment_intent_id` へ記録する。

### 3.5 金額突き合わせと「取りこぼし」の扱い

Webhook で受け取った `amount_total` を「正」とし、作成時のリクエスト値
（`wallet_topup_attempts.amount_cents`）と突き合わせる。

| 条件 | 挙動 |
|---|---|
| `amount_total == attempt.amount_cents` かつ `currency == 'jpy'` | `Wallet#topup!` で加算 |
| 不一致（金額 or 通貨） | **加算しない**。`attempt.status='amount_mismatch'`・`amount_total_cents`・`error_message` を記録し、`Rails.logger.error` を出す。イベントは `processed` として記録（例外を投げない） |
| `payment_status != 'paid'` | 加算しない（`pending` のまま。非同期決済は本イシュー対象外） |
| `metadata['source'] != 'wallet_topup'` | `:ignored` を返し、イベント記録を `ignored` にする |
| `metadata` は正しいが attempt が引けない | 加算しない。警告ログのみ（`processed`） |

**セッション作成と `stripe_checkout_session_id` 保存の間で落ちた場合**（Stripe 側は
支払い済み・アプリ側は未記録）を取りこぼさないため、session id で見つからないときは
`client_reference_id`（= `attempt.id`）でフォールバックし、見つかったら session id を
埋めてから加算する。

例外を投げない理由: 投げると Stripe が無期限に再送し、`stripe_webhook_events` が
failed のまま溜まる。金額不一致は「アプリ側の記録」で運用が気づくべき事象であり、
自動再試行で解決しない。

### 3.6 監査用テーブル `wallet_topup_attempts` を追加する

「不一致を記録する」要件と「どのセッションが自アプリ由来か」を満たすため、
Checkout Session 作成時に 1 行作る。

| カラム | 型 | 用途 |
|---|---|---|
| `wallet_id` / `person_id` / `community_id` | bigint / varchar(22) / int | 加算先。person は metadata と二重に持つ |
| `stripe_checkout_session_id` | varchar UNIQUE | Webhook の突き合わせキー |
| `stripe_payment_intent_id` | varchar | 監査用 |
| `amount_cents` | bigint | リクエスト時の金額（円） |
| `amount_total_cents` | bigint | Stripe が返した `amount_total`（不一致検知用） |
| `currency` | varchar default 'JPY' | 通貨検証 |
| `status` | varchar default 'pending' | pending / paid / expired / amount_mismatch / failed |
| `error_message` | varchar(255) | 失敗理由 |
| `credited_transaction_id` | bigint | 加算した `credit_transactions.id` |

`wallet_id` は FK（ON DELETE 既定 = RESTRICT）。`Wallet#destroy` が
`wallet_topup_attempts` を `dependent: :destroy` で消さないと、**チャージ経験のある人の
削除が外部キーで失敗する**ため、`Wallet` に対応する `has_many` を追加する。

`Wallet#topup!` の冪等キー（`stripe_payment_id`）と二重管理になるが、役割が違う:
attempt = 「決済試行の監査」、credit_transactions = 「残高の台帳」。

### 3.7 API 契約（既存クライアントを壊さない）

`POST /api/v1/wallet_topup`

| 入力 | 応答 |
|---|---|
| `amount_cents` 100〜10,000 の整数 | 200 `{ checkout_url, session_id, cancel_url, amount_cents, currency: "JPY", provider: "stripe" }` |
| 範囲外（99/0/10,001） | 422 `{ error, error_type: "amount_out_of_range" }` |
| 非整数（`500.5`/空/負） | 422 `{ error, error_type: "invalid_amount" }` |
| `plan_id` のみ（Freemius 経路） | 422 `{ error, error_type: "plan_id_removed" }`（経路停止） |
| Stripe 未設定、または管理画面で停止（`active=false`） | 503 `{ error, error_type: "payment_unconfigured", reason: "stripe_not_configured" }` |
| Stripe API エラー | 502 `{ error, error_type: "checkout_failed" }` |
| 既存 USD ウォレット（移行漏れ） | 503 `{ error, error_type: "wallet_currency_mismatch" }` |
| 未認証 | 401（既存 concern） |
| dev かつ Stripe 未設定 | 200 dev 擬似決済（既存 `payment_intent_id` / `dev_mode: true` を維持） |

`GET /api/v1/wallet_topup/status` は Stripe 前提に変更。`denominations` は常に `[]`、
`fixed_prepaid_available: false`、`fx_rate` を削除し、`min_amount_cents` /
`max_amount_cents` / `currency: "JPY"` を追加する。フロントが読むのは
`topup_enabled` / `denominations` / `dev_mode` / `fixed_prepaid_available` で、
いずれも互換（`fixed_prepaid_available` は false 固定）。

### 3.7.1 Stripe 設定済み判定

`PaymentSettings.stripe` の行があり、**`active` が真**で、`api_private_key` が
入っていることを条件にする。管理画面の「停止」スイッチ（`active=false`）が
チャージにも効くようにするため。

### 3.7.2 Bearer スコープ

`POST` は既存どおり `read` スコープのまま。Checkout Session を作るだけで金銭は
動かず、実際の支払いは本人が Stripe のホスト画面で行う必要があるため、`run`
スコープへ切り替える必然性はない（切替は MCP クライアントの後方互換を壊す）。
連打は `config/initializers/rack_attack.rb` の `/api/v1` スロットルで抑える。

### 3.8 フロントエンド（最小差分）

`WalletTopupModal.handleSubmit` の任意額分岐に「`checkout_url` があればリダイレクト」
を足すだけ（固定額分岐と同じ挙動）。既存契約（`checkout_url` を受けたら遷移）に
揃えるための 5 行程度の変更で、新しい props や state は追加しない。
webpack ビルドはデプロイ時に行われるため、ソース編集で足りる（成果物は
gitignore 済み）。

### 3.9 リダイレクト先

| 用途 | URL | 挙動 |
|---|---|---|
| `success_url` | `GET /stripe/checkout/success?session_id={CHECKOUT_SESSION_ID}&lang=ja` | 完了ページ。attempt を session id で引き、`paid` なら「残高に反映しました」、`pending` なら「反映処理中」を表示（Stripe API は呼ばない） |
| `cancel_url` | `GET /stripe/checkout/cancel?lang=ja` | キャンセル案内（「もう一度お試しください」） |

`FreemiusReturnController` と同じく `layout false`・認証フィルタスキップ・常時 200。
決済確定は Webhook のみが行い、ページは表示専用（ページ表示で加算しない）。

## 4. BDD シナリオ（タスク一覧）

### T1. 通貨 JPY 化マイグレーション

- **T1-1** 新規ウォレットの既定通貨が JPY: `Wallet.new.currency == "JPY"`（カラム既定値変更）
- **T1-2** 既存 USD 残高の相殺: `currency='USD', balance_cents=602001` の行を 1 件用意して `up` 実行 → `currency='JPY'`・`balance_cents=0`・`credit_transactions` に `currency_reset -602001` が 1 件（metadata に previous_currency/previous_balance_cents）
- **T1-3** 残高 0 の USD 行: 相殺取引を作らず `currency='JPY'` のみ更新
- **T1-4** 既に JPY の行: 何もしない（取引件数が増えない）
- **T1-5** `down`: 既定値が USD に戻る（残高は復元されない。台帳は残る）
- **T1-6** 冪等: `up` を 2 回流しても相殺取引が重複しない（2 回目は対象 0 件）

### T2. Stripe Checkout Session 作成サービス

`StripeService::WalletCheckout`（新規）。`Stripe::Checkout::Session.create` はスペックでスタブ。

- **T2-1** 500円: `mode: 'payment'`・`currency: 'jpy'`・`line_items[0].price_data.unit_amount=500`・`quantity=1`・`success_url`/`cancel_url`・`metadata` に `person_id`/`community_id`/`amount_cents`/`source='wallet_topup'`・`client_reference_id=attempt.id`
- **T2-2** 境界値 100 と 10,000 は成功、99 と 10,001 は `InvalidAmount`
- **T2-3** 非整数（`nil` / `""` / `"500.5"` / `"abc"`）は `InvalidAmount`
- **T2-4** Stripe 未設定（`PaymentSettings` 無し）は `NotConfigured`。Session は作らない
- **T2-5** `Stripe::StripeError` 発生時は `CreateFailed` を送出し、attempt を `failed` にする
- **T2-6** 成功時に `wallet_topup_attempts` が 1 行（`pending`・`stripe_checkout_session_id`・`amount_cents`）作られる。ウォレットが無ければ JPY で作られる
- **T2-7** 既存 USD ウォレット（移行漏れ）は JPY へ黙って補正せず明示的にエラー（`InvalidCurrency`）→ 二重通貨の混在を防ぐ

### T3. `POST /api/v1/wallet_topup`（request spec）

- **T3-1** 500円 → 200・`checkout_url` / `provider='stripe'` / `amount_cents=500` / `currency='JPY'`、Stripe は 1 回だけ呼ばれる
- **T3-2** 100 と 10,000 は成功、99 / 10,001 / 0 / -100 は 422 `amount_out_of_range`、Stripe は呼ばない
- **T3-3** `amount_cents` 未指定 → 422 `invalid_amount`
- **T3-4** `plan_id` のみ → 422 `plan_id_removed`（Freemius 経路停止。`FreemiusClient` は呼ばない）
- **T3-5** Stripe 未設定 → 503 `payment_unconfigured`
- **T3-6** Stripe が `Stripe::StripeError` → 502 `checkout_failed`
- **T3-7** 未認証 → 401
- **T3-8** 未知の余計なパラメータが付いても 500 にならない
- **T3-9** 連打しても二重加算されない（応答は都度 200、加算は Webhook の T4 で担保）

### T4. Webhook `checkout.session.completed`

- **T4-1** 正常系: attempt（500円・pending）に対し `amount_total=500`/`currency='jpy'`/`payment_status='paid'`/`payment_intent='pi_1'` → `balance_cents` が 500 増え、`credit_transactions` に `topup` が 1 件（`stripe_payment_id='pi_1'`）、attempt が `paid`・`credited_transaction_id` 設定
- **T4-2** 同一イベント再送（同じ `event_id`）→ `duplicate`。残高不変
- **T4-3** 別 `event_id` で同じ session が再送 → attempt が `paid` のため加算しない（残高不変・取引件数不変）
- **T4-4** `amount_total != attempt.amount_cents`（500円請求に対し 100円）→ 加算しない。attempt が `amount_mismatch`・`amount_total_cents=100`・`error_message` 付き。イベントは `processed`（再送ループにしない）
- **T4-5** `currency='usd'` → T4-4 と同じ扱い（`amount_mismatch`）
- **T4-6** `payment_status='unpaid'` → 加算しない（attempt は `pending` のまま）
- **T4-7** attempt が存在しない session → 加算せず警告ログのみ。例外を投げない
- **T4-8** `metadata.source` が別機能 → `ignored`
- **T4-9** `payment_intent` が nil（理論上）→ `stripe_payment_id` に session id を使い、加算は成功し冪等も効く
- **T4-10** `checkout.session.expired` → attempt を `expired` にする（加算しない）
- **T4-11** person / wallet が削除済み → 加算せず `failed`＋ログ。例外は投げない

### T5. `GET /api/v1/wallet_topup/status`

- **T5-1** Stripe 設定済み → `topup_enabled=true`・`provider='stripe'`・`denominations=[]`・`fixed_prepaid_available=false`・`min_amount_cents=100`・`max_amount_cents=10000`・`currency='JPY'`
- **T5-2** Stripe 未設定 → `topup_enabled=false`・`reason='payment_unconfigured'`
- **T5-3** `fx_rate` を返さない／Freemius のプラン一覧を返さない
- **T5-4** 未認証 401

### T6. リダイレクト先ページ

- **T6-1** `GET /stripe/checkout/success?session_id=<paid の attempt>` → 200・「残高に反映しました」
- **T6-2** `GET /stripe/checkout/success?session_id=<pending>` → 200・「反映処理中」
- **T6-3** `session_id` 無し・不正 → 200（案内のみ。500 にしない）
- **T6-4** `GET /stripe/checkout/cancel` → 200・キャンセル案内。未認証でも 200
- **T6-5** `lang=en` で英語表示

### T7. フロントエンド（差分のみ・ビルド不要）

- **T7-1** 任意額で `checkout_url` を受けたら `window.location.href` へ遷移
- **T7-2** dev 擬似決済（`payment_intent_id`）は従来どおり `/confirm`
- **T7-3** `amount_out_of_range` / `payment_unconfigured` の文言表示

### T8. ドキュメント

- **T8-1** `documents/guides/` の課金ガイド／運用手順に「任意額チャージ = Stripe Checkout」を追記（管理画面での Stripe 設定、Webhook の `checkout.session.completed` 購読）

## 5. 実装ファイル一覧

| 種別 | パス |
|---|---|
| マイグレーション | `db/migrate/20261213000000_change_wallet_currency_to_jpy.rb`, `db/migrate/20261213000100_create_wallet_topup_attempts.rb` |
| モデル | `app/models/wallet_topup_attempt.rb`（新規）, `app/models/wallet.rb`（JPY ガード追加） |
| サービス | `app/services/stripe_service/wallet_checkout.rb`（新規）, `app/services/stripe_service/webhook_handler.rb`（イベント追加）, `app/services/stripe_service/api/stripe_api_wrapper.rb`（`create_checkout_session` 追加） |
| コントローラ | `app/controllers/api/v1/wallet_topup_controller.rb`（書き換え）, `app/controllers/stripe_checkout_return_controller.rb`（新規） |
| ビュー | `app/views/stripe_checkout_return/success.html.erb`, `app/views/stripe_checkout_return/cancel.html.erb` |
| ルート | `config/routes.rb`（`GET /stripe/checkout/success`, `GET /stripe/checkout/cancel`） |
| 翻訳 | `config/locales/ja.yml`, `config/locales/en.yml`（`lamprey.stripe_checkout_return.*`） |
| 設定 | `config/billing.yml`（currency JPY） |
| フロント | `client/app/components/WalletTopup/WalletTopupModal.js` |
| テスト | `spec/requests/api/v1/wallet_topup_spec.rb`（書き換え）, `spec/requests/wallet_topup_status_spec.rb`（更新）, `spec/services/stripe_service/wallet_checkout_spec.rb`（新規）, `spec/services/stripe_service/webhook_handler_checkout_spec.rb`（新規）, `spec/requests/stripe_checkout_return_spec.rb`（新規）, `spec/models/wallet_currency_spec.rb`（新規）, `spec/migrations/change_wallet_currency_to_jpy_spec.rb`（新規） |

## 6. テスト実行

```bash
DATABASE_URL='mysql2://root@localhost/sharetribe_wh_test?socket=%2Ftmp%2Fmysql.sock&encoding=utf8mb4' \
  active_storage_service=local BUNDLE_PATH=vendor/bundle \
  bundle exec rspec spec/requests/api/v1/wallet_topup_spec.rb \
    spec/services/stripe_service/ spec/requests/stripe_checkout_return_spec.rb \
    spec/models/wallet_currency_spec.rb spec/migrations/change_wallet_currency_to_jpy_spec.rb \
    spec/requests/wallet_topup_status_spec.rb
```

マイグレーション追加後は **dump とテスト DB 再作成を分ける**（`db:schema:load` は
structure.sql を「読む」だけで、生成はしない）:

```bash
# 1) 開発 DB に適用してから structure.sql を再生成
DATABASE_URL='mysql2://root@localhost/sharetribe_wh_dev?socket=%2Ftmp%2Fmysql.sock&encoding=utf8mb4' \
  BUNDLE_PATH=vendor/bundle bundle exec rails db:migrate
DATABASE_URL='...同...' BUNDLE_PATH=vendor/bundle bundle exec rails db:structure_dump

# 2) テスト DB を作り直す
DATABASE_URL='...test...' RAILS_ENV=test BUNDLE_PATH=vendor/bundle bundle exec rake db:schema:load
```

`SCHEMA_FORMAT` は `config/application.rb` で `:sql` に固定済みのため不要。
`db:structure_dump` は `lib/tasks/db.rake` のカスタムタスクで `AUTO_INCREMENT=` を
除いてくれる（環境由来の差分を減らすため必ずこちらを使う）。

本番 Stripe API は一切叩かない（`Stripe::Checkout::Session.create` は全スペックでスタブ。
`spec/support/webmock.rb` が `WebMock.disable_net_connect!` なので、スタブ漏れは
ネットワークエラーで落ちる）。

### 6.1 `spec/migrations/` の扱い（前例なし）

このリポジトリに migration spec の前例がないため、次の形に固定した:

- `require Rails.root.join("db/migrate/<file>")` で migration クラスを直接ロード
- 適用済みスキーマとの差を作るため、テストデータを `update_columns` で USD に戻す
- 列 DEFAULT の変更（DDL）は MySQL で暗黙コミットされるため `:'no-transaction' => true`
  でトランザクション隔離を外し、`after` で DEFAULT を JPY に戻す

## 7. 残リスク

| リスク | 影響 | 対応 |
|---|---|---|
| `stripe_version` のリクエスト単位指定 | セッション作成 502 | stripe-ruby 5.55.0 の実装で送信可能なことを確認済み（`Util::OPTS_USER_SPECIFIED` → `Stripe-Version` ヘッダ）。本番テストモードで 1 回確認する運用（#168 受け入れ時） |
| Webhook 到着が success ページ表示より遅い | 残高表示が古い | success ページに「反映まで数秒かかる場合がある」を明記。attempt を session id で引いて paid/pending を出し分ける。ポーリングは本イシュー対象外 |
| 本番の既存 USD 残高（3 行・検証データ）をゼロにする | 検証データ消失 | オーナー承認済み。相殺取引を台帳に残す |
| 金額不一致が `processed` に吸収される | 運用が見落とすと未加算の決済が残る | `wallet_topup_attempts.status='amount_mismatch'` を一次指標にし、`documents/guides/wallet_topup_stripe_checkout.md` に確認手順を記載 |
| フロントのビルドがこの環境でできない | 画面の目視確認不可 | 変更を「`checkout_url` 受信時のリダイレクト」と「error_type 別の文言」に限定し、ロジックは request spec で担保 |
| Stripe 手数料はプラットフォーム負担（クレジットは `amount_total` 満額） | 原価に手数料分が乗る | 手数料控除は本イシュー対象外（必要なら #168 で料率を決めてから） |
| 非同期決済（`async_payment_succeeded`）を購読しない | `pending` のまま残る attempt がある | `payment_method_types: ['card']` 固定なので実質発生しない。発生したら attempt を見て手動対応 |
| 連打で pending の attempt と Checkout Session が増える | Stripe オブジェクト増 | 金額の二重加算は 3 層で防止。`/api/v1` の rack_attack throttle（60 req/5min）で実用上抑制 |
| `db/structure.sql` の再生成で環境由来の差分が混ざる | レビューしづらい | `db:structure_dump` を使い、無関係な差分は手で戻す |

## 8. Plan Architect レビューの反映

レビューは「条件付き承認」。Must 6 件・Should 11 件を受け、以下のとおり対応した。

| # | 指摘 | 対応 |
|---|---|---|
| M1 | `wallet_topup_attempts.wallet_id` の FK が `Person#destroy` を壊す | `Wallet has_many :wallet_topup_attempts, dependent: :destroy` を追加。cascade を spec で固定 |
| M2 | `with_stripe_payment_config` が例外時に `Stripe.api_key` を戻さない | `begin/ensure` で必ず `reset_configurations`。設定行なしは `nil` で早期 return。spec 2 本追加 |
| M3 | 「他機能のセッションは ignored」が構造上不可能 | `dispatch` の戻り値が `:ignored` なら記録も `ignored` に。既存 4 イベントは `nil` を返すので挙動不変 |
| M4 | session id 保存前に落ちると「支払い済み・未加算」 | `client_reference_id`（= attempt.id）でフォールバックし、session id を backfill してから加算。spec 追加 |
| M5 | `PaymentSettings.active` を見ていない | `configured?` を `active` 必須に変更（停止スイッチを尊重）。spec 追加 |
| M6 | `db:schema:load` は dump しない | §6 を `db:migrate` + `db:structure_dump` + `db:schema:load` に修正 |
| S1 | 冪等キーは payment_intent ではなく session id | 3.4 を修正し、実装も session id に変更（PI は監査記録） |
| S2 | `Wallet#topup!` の重複判定が全行走査 | metadata の LIKE で候補を絞ってから JSON 完全一致（既存の `refund_recorded?` と同じ手法）。`pi_1` / `pi_10` の区別を spec で固定 |
| S3 | `mark_expired!` / `mark_paid!` が状態を上書き | `mark_expired!` は `pending` のみ、`mark_paid!` は既存の `credited_transaction_id` を nil で上書きしない |
| S4 | `Wallet` の通貨不変条件が弱い | サービス層で JPY 以外を `InvalidCurrency` で拒否（モデル検証は移行期の既存行を壊さないため追加しない） |
| S5 | 連打時の扱い | §7 に明記（rack_attack throttle で抑制、二重加算は 3 層で防止） |
| S6 | POST の Bearer スコープが `read` | §3.7.2 に判断理由を明記（セッション作成だけでは金銭は動かない。変更は MCP 互換を壊す） |
| S7 | 手数料の扱い | §7 に明記（クレジットは満額、手数料控除は対象外） |
| S8 | `spec/migrations/` の前例がない | §6.1 に方式を明記 |
| S9 | structure.sql の環境差分 | `db:structure_dump` を使い、無関係な差分を手で戻す |
| S10 | ドキュメント未着手 | `documents/guides/wallet_topup_stripe_checkout.md` を新規作成 |
| S11 | async 決済の扱い | §7 に明記（card 固定のため実質発生しない） |

## 9. 検収レビュー（2 回目）の反映

実装後の検収で「条件付き承認」。Must 3 件・Should のうち 9 件を採択して修正した。

| # | 指摘 | 対応 |
|---|---|---|
| Must 1 | dev 擬似 `/confirm` が本番でも任意額を加算できる（`dev_pi_` 接頭辞だけで判定、所有者・金額未検証。**既存の穴**） | `confirm` を `Rails.env.development?` でゲート。`wallet.person_id == current_user.id` と金額範囲を検証。拒否ケース 3 本の spec を追加 |
| Must 2 | 通貨マイグレーションが部分失敗時に冪等でない（INSERT と UPDATE が別 autocommit） | `NOT EXISTS (currency_reset)` を追加。部分失敗→再実行の spec を追加。あわせて `UPPER(currency)` で大文字小文字の揺れも吸収 |
| Must 3 | 追加 spec に rubocop 指摘 | 修正し、変更 33 ファイルで offense 0 を確認 |
| Should 1 | コネクテッドアカウント側の `checkout.session.*` を信頼している | `dispatch` で `event['account']` 付きの checkout イベントを `:ignored` に（プラットフォーム入金がないのに加算されない）。spec 追加 |
| Should 4 | 戻りページの paid 表示が他人にも見える | `@settled` も所有者限定に。未ログイン・他人の spec を追加 |
| Should 5 | `lang` がフロントから送られない | Modal が `document.documentElement.lang` を `lang` として送る |
| Should 6 | `payment_intent` が expand されると壊れる | 文字列 / オブジェクト両対応の `payment_intent_id_for` を追加。spec 追加 |
| Should 7 | dev 擬似 create が配列・ハッシュで 500、`"100abc"` を 100 として受理 | 本番経路と同じ正規化（`\A\d+\z` + 範囲）に統一。spec 追加 |
| Should 8 | `@community` nil で 502 | `@community&.id` |
| Should 9 | `Wallet` の schema annotation が USD のまま | JPY に更新 |
| Should 11 | テスト不足 | 上記の spec を追加（dev confirm 拒否 3・環境/所有者/金額、amount_total 欠落、expand 済み PI、戻りページの他人・未ログイン、status の active=false、マイグレーション部分失敗） |
| Should 2,3,12 | async 決済の購読、不一致通知、Freemius リンク | スコープ外（#180 / 運用）として docs に明記 |

### 9.1 追加で見つかった実装上の罠

- `<<~SQL.squish` の中に `--` コメントを書くと**行が結合されて以降の句がコメントアウト**される（NOT EXISTS が効かず二重計上）。SQL 内コメントは使わず Ruby コメントに書く
- `Stripe::Checkout::Session` は型付きリソースなので、`construct_from` で欠けたフィールドは `NoMethodError` になる。`session['amount_total']` のようにハッシュアクセスで読む（実際の payload には存在するが、防御的に）
