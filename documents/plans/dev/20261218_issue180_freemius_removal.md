# Issue #180 Freemius 依存を撤去する — BDD 実装計画

- 対象 Issue: routeflags/agent-bank #180
- 起点コミット: `de272cd6b`（`main`）
- 関連: #168（課金の Stripe 統一。親）, #171（Stripe Webhook 受信基盤）,
  #172（返金）, #175（送金・payout resume）, #178（任意額チャージを Stripe
  Checkout へ）, #179（月額プランを Stripe Billing で実装）
- 前提: 課金は Stripe に統一済み。集客前・契約者 0 名・実入金なしのため**後方互換は
  持たない**（Freemius のコードパスは完全撤去し、`plan_id` の 422 応答のような
  「旧クライアント向けの逃げ道」も残さない）。
- 作業ツリー: `agent-bank`（push / main マージ / デプロイ / 外部設定変更はしない）
- 触らない: `AGENTS.md`（別作業が編集中。Freemius 記述の削除が必要な行は報告のみ）、
  `script/`（別作業が編集中）

## 1. 目的と完了状態

完了状態:

1. Freemius のコードパス（controller / service / initializer / rake / ルート /
   ビュー / ロケール / クライアント）が存在せず、呼ばれない
2. 課金導線は「チャージ = Stripe Checkout」「月額 = Stripe Billing」の 2 本だけに
   なる（`Wallet#topup!` は `stripe_payment_id` 一本）
3. 既存残高・台帳（`credit_transactions` / `wallets`）は変化しない。
   過去の Freemius 決済の台帳行は metadata に `freemius_payment_id` を残したまま
   履歴として保持する（読み取り専用の記録。新規書き込みはしない）
4. `git grep -i freemius` の残りが「意図して残した記録」だけになる

## 2. 調査根拠（コードベース実測）

| 確認したこと | 手段 |
|---|---|
| 撤去対象の全件（コード・spec・config・locale・client・documents） | `git grep -ic freemius`（31 ファイル / 449 行） |
| `config/config.defaults.yml` には既に Freemius 記述なし（#178 で除去済み） | `grep -rn -i freemius config/config.defaults.yml` |
| `BillingConfig` にも Freemius 参照なし | `app/services/billing_config.rb` 読解 |
| 管理画面（`app/views/admin2`, `config/locales/admin2`）に Freemius 文言なし | `git grep -i freemius app/views app/controllers/admin` |
| `Wallet#topup!` の呼び出し元は 4 箇所。Freemius 以外はすべて `stripe_payment_id` | `git grep -n 'topup!('` → `wallet_topup_controller`（dev 擬似）, `stripe_service/webhook_handler`（チャージ）, `stripe_service/monthly_plan_credit`（月額付与）, `user_plan_subscription_service`（旧プラン契約） |
| `Wallet#refund!` の呼び出し元は Freemius Webhook のみ（Stripe 返金は `stripe_payments` 側で処理） | `git grep -n 'refund!'` + `app/services/stripe_service/webhook_handler.rb#handle_charge_refunded` |
| `freemius_subscription_id` 列の参照は削除対象の Webhook のみ | `git grep -n freemius_subscription_id` |
| `freemius_topup_plans` initializer は起動時検証のみ（他から参照なし） | `config/initializers/freemius_topup_plans.rb` 読解 |
| クライアントの固定額プラン経路はサーバーが常に `denominations: []` を返すため死んでいる | `app/controllers/api/v1/wallet_topup_controller.rb#topup_status_payload` |
| `client/node_modules` が無く webpack ビルドは実行できない → クライアント変更は
  死んだ固定額分岐の削除に限定し、構文は `tsc` パースで検証 | `ls client/node_modules`（0 件） |
| `schema_format = :sql` 固定、`dump_schema_after_migration = false`（test） | `config/application.rb:151`, `config/environments/test.rb:66` |

## 3. タスク分解（BDD: 振る舞い単位 + 具体例）

### T1. Freemius Webhook 受信の撤去（バックエンド）

- 振る舞い: `POST /webhooks/freemius` はルートが存在せず 404 になる
- 具体例: `post "/webhooks/freemius", params: { type: "payment.created", objects: … }` → 404（加算も発生しない）
- 削除: `app/controllers/freemius_webhooks_controller.rb`, `config/routes.rb` の
  `post '/webhooks/freemius'`, `spec/requests/freemius_webhooks_spec.rb`
- 正常系/異常系/エッジの洗い出しは「削除により消滅」: 署名不正 401 / 未知 plan_id
  スキップ / 二重配信冪等 / subscription 状態同期 — いずれも Stripe 側
  （`stripe_webhook_events` + `attempt.status`）が担う

### T2. Freemius 決済後リターンページの撤去

- 振る舞い: `GET /freemius/return` は 404。Stripe の戻り先
  （`GET /stripe/checkout/success|cancel`）は従来どおり 200
- 削除: `app/controllers/freemius_return_controller.rb`,
  `app/views/freemius_return/success.html.erb`, ルート,
  `spec/requests/freemius_return_spec.rb`
- 具体例: `get "/freemius/return?payment_id=1&plan_id=2&signature=x"` → 404。
  同時に既存の `spec/requests/stripe_checkout_return_spec.rb` は green のまま

### T3. Freemius 専用サービスの撤去

- 削除: `app/services/freemius_client.rb`, `app/services/freemius_pricing.rb`,
  `app/services/freemius_topup_plans.rb`,
  `config/initializers/freemius_topup_plans.rb`
- 振る舞い: `FreemiusClient` / `FreemiusPricing` / `FreemiusTopupPlans` は
  NameError（未定義）。起動ログに `[FreemiusTopupPlans]` が出ない = zum
- 具体例: `bundle exec rails zeitwerk:check` が成功し、`rails runner`
  で参照しても未定義
- spec 削除: `spec/services/freemius_client_spec.rb`,
  `spec/services/freemius_pricing_spec.rb`,
  `spec/services/freemius_topup_plans_spec.rb`
- 従属する表示: `app/views/listings/show.haml` の USD 目安ブロック
  （`FreemiusPricing.configured?` 依存）を削除。具体例: 円価格 ¥3,000 の出品詳細
  に `$` 表記が出ない（`lamprey.listings.usd_billing_note` も削除）

### T4. `Wallet#topup!` / `refund!` を Stripe 一本化

- 振る舞い: `topup!` の受け付ける監査キーは `stripe_payment_id` のみ。
  `freemius_payment_id:` を渡すと `ArgumentError`（未知キーワード）
- 具体例: `wallet.topup!(1000, stripe_payment_id: "pi_1")` → 1 回目は加算、
  2 回目は `nil`（冪等）。metadata は `{"stripe_payment_id"=>"pi_1"}`
- `refund!` は `stripe_payment_id:` のみで「元の topup を逆仕訳し、二重記録しない」
  振る舞いを維持（Stripe 返金の将来利用に備え削除しない。呼び出し元は現状なし）
- 削除: `freemius_payment_id` 引数、`find_credited_transaction` /
  `scope_for_provider` の freemius 分岐

### T5. チャージ API から固定額（plan_id）互換の残骸を撤去

- 振る舞い: `POST /api/v1/wallet_topup` は `amount_cents` だけを受け付ける
- 具体例: `{ plan_id: "5678" }` のみ → 422 `error_type=invalid_amount`
  （`plan_id_removed` という専用分岐は廃止）
- 具体例: `{ plan_id: "5678", amount_cents: 1000 }` → 200（金額を優先。既存
  振る舞いを維持）
- `GET /api/v1/wallet_topup/status` は `denominations` /
  `fixed_prepaid_available` を返さない（`topup_enabled` / `provider` /
  `min_amount_cents` / `max_amount_cents` / `currency` のみ）
- spec: `spec/requests/api/v1/wallet_topup_spec.rb`,
  `spec/requests/wallet_topup_status_spec.rb` を上記の期待に更新

### T6. クライアントの Freemius 由来 UI を撤去

- 振る舞い: チャージモーダルは常に任意額（100〜10,000 円）入力だけで完結する
- 具体例: `denominations` が空でなくてもプラン一覧を描画しない（props 自体を削除）。
  `plan_id` を POST しない。USD 目安文言（`topup_fx_note` / `topup_usd_estimate`）
  を表示しない
- 変更: `client/app/components/WalletTopup/WalletTopupModal.js`,
  `walletTopupApi.js`, `client/app/startup/ChatPanelApp.js`,
  `client/app/startup/MypageWalletApp.js`, `app/helpers/chat_panel_helper.rb`
- 制約: ビルド（webpack）は node_modules 不在で実行不可。構文は `tsc --jsx
  preserve` のパースで検証し、ロジックは「死んだ分岐の削除」に限定する

### T7. 設定・ロケール・ENV の整理

- `.env.example`: `FREEMIUS_*` と Freemius 固有名（`PRODUCT_SECRET_KEY`,
  `PRODUCT_ID`, `API_BEARER_AUTHORIZATION_TOKEN`）を削除
- `config/locales/ja.yml` / `en.yml`: `lamprey.freemius_return.*`,
  `lamprey.listings.usd_billing_note`, `lamprey.chat.topup_fixed_title` /
  `topup_select_plan` / `topup_fx_note` / `topup_usd_estimate` /
  `topup_credit_label` / `topup_invalid_plan` を削除
- 具体例: `I18n.t("lamprey.freemius_return.success_title")` が translation
  missing を返す（参照側が無いことを `git grep` で確認）
- 管理画面ロケール（`config/locales/admin2/*`）は変更なし（Freemius 文言なし）

### T8. DB スキーマから `freemius_subscription_id` を除去

- 振る舞い: `user_plan_subscriptions` に Freemius 列が無い
- 具体例: 新規マイグレーションで列と索引を削除。`db/structure.sql` を再ダンプ
- 履歴マイグレーション `20261015064307_add_freemius_subscription_id_…` は
  **残す**（適用済み履歴を書き換えない）
- 残高・台帳テーブルには一切触れない（既存残高の保持）

### T9. rake タスクの整理

- `lib/tasks/lamprey_payment_debug.rake` は Freemius API 依存のデバッグ専用 →
  削除（`lamprey:debug:payment` は存在しなくなる）
- `lib/tasks/lamprey_purchases.rake` の説明文に残る Freemius 表現を Stripe に
  置換（機能は変更しない）

### T10. ドキュメント

- `documents/guides/freemius_production_setup.md` / `payment_debug.md` は
  「廃止」明記のスタブに置換（削除ではなく、外部リンク切れを避けつつ手順を
  実行させない）
- `documents/guides/dev_persona_purchase_flow.md` は冒頭に廃止バナー（本文は
  履歴として保持）
- `documents/guides/manual_purchase_grant.md` /
  `wallet_topup_stripe_checkout.md` は Freemius 前提の記述を Stripe に更新
- `documents/plans/dev/*` の過去計画は**履歴として残す**（当時の記録）

### T11. 検証

- `bundle exec rspec`: 撤去対象 spec の削除 + 更新後の関連 spec が green
  （`wallet_topup_spec` / `wallet_topup_status_spec` /
  `stripe_checkout_return_spec` / `stripe_webhooks_spec` /
  `wallet_currency_spec` / `wallet_seller_earning_spec` /
  `mypage_wallet_spec` / `monthly_plans` 関連）
- `bundle exec rubocop` 変更ファイル offense 0
- `bundle exec rails zeitwerk:check` 成功
- `rails routes | grep -i freemius` が空
- クライアント JS の構文チェック（`tsc` パース）
- `git grep -i freemius` の残件を分類して報告

## 4. 残す Freemius 記述（意図的な記録）

| 対象 | 理由 |
|---|---|
| `db/migrate/20261015064307_add_freemius_subscription_id_to_user_plan_subscriptions.rb` | 適用済みマイグレーション履歴は書き換えない（T8 で新規 migration により列を削除） |
| `documents/plans/dev/*`（過去の実装計画） | 当時の設計判断の記録。書き換えると履歴が失われる |
| `documents/guides/freemius_production_setup.md` / `payment_debug.md` の廃止バナー | 旧手順の実行を止めるための注記 |
| 過去の `credit_transactions.metadata` の `freemius_payment_id` | 決済履歴（DB データ）。コードからの参照は無く、残高保持のため削除しない |

## 5. デプロイ時に必要な外部作業（本イシューでは実施しない）

1. Freemius Dashboard の Webhook 送信先（`/webhooks/freemius`）を停止・削除
   （親 Issue が実施）
2. 本番 `.env` / シークレットマネージャから `FREEMIUS_*` / `PRODUCT_SECRET_KEY` /
   `PRODUCT_ID` / `API_BEARER_AUTHORIZATION_TOKEN` を削除
3. Freemius 側の hosted checkout リンクが残っていれば無効化（着地ページが 404 に
   なるため）
