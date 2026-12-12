# Issue #179 月額プランを Stripe Billing で実装する — BDD 実装計画

- 対象 Issue: routeflags/agent-bank #179
- 起点コミット: `a1a81cb27`（`main`）
- 関連: #168（課金の Stripe 統一）, #171（Webhook 受信・冪等化）, #178（任意額チャージを
  Stripe Checkout へ）, #180（Freemius 撤去。**本イシューでは触らない**）
- 作業ツリー: `agent-bank`（`main` から分岐。push / main マージ / デプロイはしない）

## 1. 目的と完了状態

月額プラン = **継続課金でウォレットにクレジットを補充する仕組み**として実装する
（Issue #179 コメントの確定仕様）。ペルソナごとの利用枠ではない。

完了状態:

1. 管理画面で月額プラン（Stripe Product / Price 対応）を作成・編集・停止できる
2. 会員が月額プランを Stripe Checkout（`mode: subscription`）で契約できる
3. `invoice.paid` で「請求額 × 付与率」のクレジットが**1 請求 1 回だけ**ウォレットに入る
4. 会員がマイページから期間末解約・解約取消できる
5. 支払い失敗 → `past_due`、3 日後に停止（Stripe 解約）＋メール通知
6. `user_plan_subscriptions` が Stripe の状態と一致する（二重課金・二重付与なし）

## 2. 調査根拠（コードベース実測）

| 確認したこと | 手段 |
|---|---|
| 任意額チャージの加算経路: `StripeService::WalletCheckout`（`mode: payment`）→ `wallet_topup_attempts` → Webhook `checkout.session.completed` → `Wallet#topup!` | `app/services/stripe_service/wallet_checkout.rb`, `app/services/stripe_service/webhook_handler.rb` 読解 |
| `Wallet#topup!` は行ロック + `stripe_payment_id`（metadata の完全一致）で冪等加算。JPY 既定 | `app/models/wallet.rb` 読解 |
| Webhook 冪等化は 3 層（`stripe_webhook_events.event_id` → `attempt.status == paid` → 台帳） | `app/services/stripe_service/webhook_handler.rb` 読解 |
| `SUPPORTED_EVENTS` は account.updated / dispute / refunded / checkout.session.completed / expired のみ。**`invoice.*` / `customer.subscription.*` は未対応** | 同上 |
| Checkout は `CHECKOUT_API_VERSION = '2024-06-20'` をリクエスト単位で使い、`with_stripe_payment_config` で必要性キーを切り替え | `app/services/stripe_service/api/stripe_api_wrapper.rb` 読解 |
| コネクテッドアカウント由来の `checkout.session.*` は `event[\"account\"]` で判別して無視している（月額でも同じ扱いが要る） | 同上 |
| `user_plan_subscriptions`: `listing_id` int NOT NULL、`billing_model` NOT NULL、`status` 既定 active、`stripe_subscription_id` は**非 UNIQUE**索引、`freemius_subscription_id` あり | `db/structure.sql:1884` |
| 状態機械は Statesman（active / paused / canceled / past_due、遷移表あり）。遷移記録は `user_plan_subscription_transitions.metadata`（text） | `app/state_machines/user_plan_subscription_state_machine.rb` |
| **チャット開始条件はウォレット残高のみ**（出品ごとの `UserPlanSubscription` は見ない）→ 「プラン契約者はどのペルソナでも使える」は追加実装不要 | `app/controllers/api/v1/chat_sessions_controller.rb:138-142` |
| `UserPlanSubscription#listing` は `UserPlanSubscriptionService`（ペルソナ購入時）と spec からのみ参照。`optional:` 化しても既存経路は壊れない | `app/services/user_plan_subscription_service.rb`, `spec/factories.rb:569` |
| 管理画面は `Admin2::*`（HAML + `content-card-*` クラス、`AdminBaseController` が `ensure_is_admin`）。`Admin2::PlansController#show` は **Freemius へリダイレクトするだけ**なので流用しない（#180 の範囲を壊さない）。サイドバー開閉は `Admin2Helper#expand_rules[:payment_system]` に controller 名を追加する必要がある | `app/controllers/admin2/plans_controller.rb`, `app/views/admin2/_sidebar.haml`, `app/helpers/admin2_helper.rb` |
| 会員向けルートは `devise_scope :person` 内の `resources :people, param: :username, path: \"\"`（username 制約 `[_a-z0-9]{3,20}`）。**`/plans` は username 制約に一致して people#show に食われる**ため、`/monthly-plans`（ハイフン入りは制約外）を使う | `config/routes.rb:657` |
| マイページは `app/views/people/show.haml`（HAML・サーバーサイド）。ウォレット残高は本人のみ表示 | `app/views/people/show.haml` |
| メールは `PersonMailer`（v2 テンプレート + layout 依存で重い）と `MailCarrier.deliver_now/later`。`parse` 用の独立メーラーが無い | `app/mailers/person_mailer.rb`, `app/utils/mail_carrier.rb` |
| 定期実行の仕組み（clockwork / whenever / Delayed::Job 再帰投入）は**無い**（`AutoRechargeCheckJob` はどこからも enqueue されていない） | `grep -rn AutoRechargeCheckJob`, `config/` 読解 |
| テスト: `spec/services/stripe_service/webhook_handler_checkout_spec.rb` が `Stripe::Event.construct_from` でイベントを組み立てる前例。管理画面は `spec/requests/admin2_*.rb`、会員画面は `spec/requests/mypage_*.rb` が前例 | 各 spec 読解 |
| ルビー/DB: gem は `vendor/bundle` に導入済み、`/tmp/mysql.sock` で MySQL 接続可（`spec/models/wallet_currency_spec.rb` 7 例 green を実測） | `bundle install` + `rspec` 実行 |

MCP（serena / context7 / codebase-memory-mcp / graphify）は本環境で未提供のため、`grep` / ファイル読解 / `git show` で代替した。

## 3. 設計判断

### 3.1 プラン定義はアプリ側テーブルを正とし、Stripe は Price 参照だけ持つ

新テーブル `monthly_plans`（コミュニティ単位）。Stripe 側 Product / Price は
`stripe_product_id` / `stripe_price_id` として参照を保持するだけ。金額・付与率の
正はアプリ側（管理画面で編集可能）に置く。

| カラム | 型 | 意味 |
|---|---|---|
| `community_id` | int NOT NULL | マルチテナント境界 |
| `name` | varchar(255) NOT NULL | 表示名 |
| `description` | text | 説明（一覧の補足） |
| `price_cents` | bigint NOT NULL | 月額（円。JPY はゼロ小数通貨なので 1:1） |
| `credit_rate_percent` | int NOT NULL DEFAULT 100 | 付与率（%）。100=同額、110=10%増し |
| `stripe_product_id` | varchar(255) | Stripe Product（`prod_*`） |
| `stripe_price_id` | varchar(255) | Stripe Price（`price_*`）。**契約には必須** |
| `active` | boolean NOT NULL DEFAULT true | 有効/停止（停止 = 新規受付停止） |
| `position` | int NOT NULL DEFAULT 0 | 表示順 |

付与額の計算は 1 箇所に集約する（`MonthlyPlan#credit_cents_for(amount_cents)`）:

```
credit = (amount_cents * credit_rate_percent / 100).floor   # 円単位・切り捨て
```

切り捨てにする理由: 端数で 1 円でも多く付与すると台帳と入金がずれる。
`1000 * 110 / 100 = 1100` / `3000 * 120 / 100 = 3600` / `10000 * 130 / 100 = 13000`
と、初期値（**仮値**）は割り切れる。

### 3.2 付与率は「契約時のスナップショット」で固定する

`user_plan_subscriptions.credit_rate_percent` に契約時点の付与率を複製する。
理由: 管理画面で付与率を変更したときに、既存契約者の付与額が遡って変わらない
（約束した率を守る）。付与計算は `plan` ではなく `subscription` のスナップショット
を読む。

### 3.3 付与額は「請求額」から計算する（プラン定額ではなく実請求額ベース）

日割り・値引き・値上げがあっても「支払った額に見合うクレジット」になる。
`invoice.paid` の `amount_paid`（実際に入金された額）を使い、`amount_due` は
使わない。`amount_paid == 0`（クーポン・トライアル）のときは付与しない（0 円
入金に付与は発生しない）。

### 3.4 冪等化は #178 と同じ 3 層 + 請求 ID

| 層 | キー | 防ぐもの |
|---|---|---|
| 1 | `stripe_webhook_events.event_id` | 同じイベントの再送 |
| 2 | `credit_transactions.metadata.stripe_payment_id = invoice.id` | 同じ請求での二重加算 |
| 3 | `user_plan_subscriptions.stripe_subscription_id` UNIQUE | 同じサブスクの重複行（二重付与の温床） |

`Wallet#topup!` をそのまま使う。`invoice.id` を `stripe_payment_id` として渡す。
`topup!` に `metadata:` キーワードを追加し、`source: \"monthly_plan\"` / `plan_id` /
`subscription_id` / `credit_rate_percent` を台帳に残す（既存呼び出しは無変更）。

### 3.5 状態遷移

Statesman の既存 4 状態（active / paused / canceled / past_due）を使う。

| Stripe 側 | アプリ status | 付与 |
|---|---|---|
| `customer.subscription.created`（active/trialing） | active | —（付与は invoice.paid） |
| `customer.subscription.updated` | active / past_due / paused / canceled（下表） | — |
| `invoice.paid` | 変更なし（period だけ更新） | **する** |
| `invoice.payment_failed` | past_due（`past_due_since` 初回のみ記録） | しない |
| `customer.subscription.deleted` | canceled（`canceled_at`） | しない |
| 3 日経過（dunning） | canceled（`cancel_reason=dunning`） | しない |

Stripe status → アプリ status: `active`/`trialing` → active、`past_due`/`unpaid`
→ past_due、`paused` → paused、`canceled`/`incomplete_expired` → canceled。

遷移は `transition_to!` を使うが、**同じ状態への遷移はスキップ**し、遷移表に無い
遷移（例: canceled → past_due の遅延イベント）は記録だけして現在状態を壊さない
（Webhook の到着順は保証されないため）。

### 3.6 解約は期間末解約のみ（返金なし）

`cancel_at_period_end = true` を Stripe に送る（`Subscription.update`）。即時解約・
日割り返金はしない（特商法表記と一致）。解約取消（`resume`）も同じ API で
`false` に戻す。画面は現在期間末日を表示する。

### 3.7 失敗時は 3 日で停止・メール通知

Stripe の再試行に任せきりにせず、アプリ側で停止を決める。

- `invoice.payment_failed` → status `past_due`、`past_due_since` を初回のみ設定
- `MonthlyPlanDunningJob`（rake `lamprey:plans:dunning[community_id]` からも実行可）:
  `past_due` かつ `past_due_since <= 3.days.ago` の契約を Stripe で即時解約し、
  status `canceled`（`cancel_reason=dunning`）、メール通知
- 定期実行基盤が無いため **cron 設定は運用タスクとして残す**（残リスクに明記）

### 3.8 Stripe 権限不足（`rk_live_`）時の縮退

管理画面には「Stripe に Product / Price を作成」ボタンと、`stripe_price_id` の
**手入力欄**を最初から併設する。作成 API が権限不足・失敗で落ちたら:

1. 例外（`Stripe::PermissionError` / `Stripe::InvalidRequestError` / その他 `Stripe::StripeError`）を捕捉
2. プラン行は保存済みのまま（`stripe_product_id` / `stripe_price_id` は空）
3. 管理画面にエラー文言（Stripe のメッセージを含む）を表示
4. 運用者はダッシュボードで作った Price ID を手入力して保存

つまり **Stripe API が使えなくてもアプリ側のプラン定義は完成する**。

### 3.9 画面はサーバーサイド（HAML）で完結させる

React 16.1（クラスコンポーネントのみ）だが、webpack ビルドを伴う変更は行わない。
会員向け `/monthly-plans`、管理画面 `/admin/payment-system/monthly-plans` は HAML の
サーバーサイドフォーム。マイページには既存ウォレット欄の下にテキストリンクを
1 本足すだけ（`app/views/people/show.haml`）。

### 3.10 `listing_id` の NULL 許容と既存購入経路の維持

`listing_id` を NULL 許容にし、`belongs_to :listing, optional: true` にする。
ペルソナ購入経路（`UserPlanSubscriptionService`）は従来どおり `listing_id` を
設定するので壊れない。月額プラン契約の行は `listing_id = NULL` /
`monthly_plan_id = 設定` / `billing_model = 'subscription'`。
`period_usage_tokens` は**残す**（削除すると購入経路の既存データと
`BillingService` の参照に波及する。回数枠を持たないので未使用のまま）。

## 4. BDD タスク一覧

各タスクは「振る舞い」単位。`[正常]` `[異常]` `[端]` は期待する振る舞いのバリエーション。

### T0. スキーマとモデル

- マイグレーション `create_monthly_plans`
- マイグレーション `add_stripe_fields_to_user_plan_subscriptions`:
  `listing_id` NULL 許可 / `monthly_plan_id` bigint / `credit_rate_percent` int /
  `stripe_customer_id` varchar / `past_due_since` datetime / `canceled_at` datetime /
  `cancel_reason` varchar / `stripe_subscription_id` を UNIQUE に
- `app/models/monthly_plan.rb`: 検証（name 必須・コミュニティ内一意、`price_cents`
  整数 50〜100,000、`credit_rate_percent` 整数 100〜1000、`position` 整数）
  - `[正常] price_cents=1000, rate=110 → credit_cents_for(1000) == 1100`
  - `[端] credit_cents_for(0) == 0` / `credit_cents_for(999) == 1098`（切り捨て）
  - `[異常] price_cents=-1 / \"1000.5\" / nil → invalid`、`rate=99 → invalid`
  - `[正常] active スコープが position, id 昇順に並ぶ`
- `app/models/user_plan_subscription.rb`: `belongs_to :monthly_plan, optional: true`、
  `belongs_to :listing, optional: true`、`plan_subscription?`
- `spec/factories.rb`: `:monthly_plan`、`:user_plan_subscription` に
  `monthly_plan` を渡せる trait（既存呼び出しは無変更）

### T1. 管理画面: プラン CRUD（`/admin/payment-system/monthly-plans`）

既存の `namespace :payment_system` 配下に置く（サイドバーの既存グループ・
`Admin2Helper#expand_rules` の `payment_system` に `monthly_plans` を追加すれば
開閉とハイライトが揃う）。新規 namespace を作らない。

- `[正常]` 一覧 GET → 200、名前・月額・付与率・実効付与額・Price ID 有無・状態が出る
- `[正常]` 作成 POST（name/price_cents/credit_rate_percent/description/position）
  → 302 + flash、行が 1 件増える
- `[異常]` 作成 POST で price_cents 空 → 422（入力保持・エラー表示）
- `[正常]` 編集 PATCH → 302、値が更新される
- `[正常]` 停止 PATCH（active=false）→ 会員向け一覧から消える（既存契約は active のまま）
- `[異常]` 一般会員が GET → 管理画面の権限エラー（既存 `ensure_is_admin` の挙動）
- データ例: `{name: \"ライト\", price_cents: 1000, credit_rate_percent: 110}`

### T2. 管理画面: Stripe Product / Price 作成（縮退つき）

- `[正常]` ボタン POST → Stripe stub が `prod_x` / `price_x` を返す → 保存され
  画面に Price ID が出る
- `[異常]` `Stripe::PermissionError`（制限キーで権限不足）→ 302/200 で一覧に戻り、
  `flash[:error]` に Stripe のメッセージ。プラン行は残り `stripe_price_id` は空
- `[異常]` `Stripe::InvalidRequestError` / 通信エラー（`Stripe::APIConnectionError`）
  も同じ縮退
- `[正常]` 手入力で `stripe_price_id` を保存できる（Stripe 呼び出しなし）
- `[異常]` Stripe 未設定（`PaymentSettings` 無し）→ 「Stripe が未設定」エラー、
  プラン行は残る

### T3. 契約開始（Stripe Checkout `mode: subscription`）

- `[正常]` `POST /monthly-plans/:id/subscribe` → Stripe stub が Checkout URL を返す
  → 303 でホスト画面へ。セッション引数に `mode=subscription` /
  `line_items[0][price]=plan.stripe_price_id` /
  `subscription_data.metadata.source=monthly_plan` /
  `metadata.person_id` / `metadata.plan_id` が入る
- `[異常]` 停止中プラン → 422 相当（「このプランは受付を停止しました」）
- `[異常]` `stripe_price_id` が空 → 422 相当（「Price ID 未設定」）
- `[異常]` Stripe 未設定 → 「決済が未設定」
- `[異常]` 既に active/past_due の月額契約がある → 二重契約を防ぐ（「すでに契約中」）
- `[端]` 過去に `stripe_customer_id` を保存済みなら `customer` に使い、無ければ
  `customer_email` を渡す（Customer の重複作成を避ける）

### T4. Webhook: サブスクリプション同期

- `[正常]` `customer.subscription.created`（status=active, metadata に person_id /
  plan_id / community_id）→ `user_plan_subscriptions` が 1 行でき、`listing_id` は NULL、
  `credit_rate_percent` はプランの値、`stripe_customer_id` / period が入る
- `[正常]` 同じイベント再送 → 行が増えない（event_id 冪等）
- `[正常]` `customer.subscription.updated`（`cancel_at_period_end=true`）→ ローカルも true
- `[正常]` `customer.subscription.updated`（status=past_due）→ status past_due
- `[正常]` `customer.subscription.deleted` → status canceled + `canceled_at`
- `[異常]` metadata が無い他人のサブスク → 行を作らず `:ignored`
- `[異常]` コネクテッドアカウント由来（`event[\"account\"]` あり）→ 無視
- `[端]` 遷移表に無い遷移（canceled 済みに past_due が来る）→ 状態を壊さず記録

### T5. Webhook: `invoice.paid` の冪等付与

- `[正常]` サブスク `sub_1`（rate 110%）に `amount_paid=1000` の請求 `in_1`
  → ウォレット +1100、`credit_transactions` 1 件（type=topup、metadata に
  `in_1` / `monthly_plan`）、period が更新される
- `[端]` 同じ `invoice.paid` を event_id 違いで再送 → 残高不変（台帳 1 件のまま）
- `[端]` `amount_paid=0`（クーポン）→ 付与 0（台帳に行を作らない）、period は更新
- `[端]` `amount_paid=3000`, rate 120% → +3600
- `[端]` `amount_paid=999`, rate 110% → +1098（切り捨て 1098.9）
- `[異常]` 通貨が jpy でない → 付与せず WARN ログ
- `[異常]` `stripe_subscription_id` が未知 → Stripe から 1 回だけ取り直して行を作る。
  それでも駄目なら付与せず `:ignored` + ERROR ログ（二重付与より欠落を選ぶ。手当ては運用）
- `[異常]` `invoice.paid` で `customer.subscription.*` より先に届いても、上記復旧で
  付与が漏れない

### T6. Webhook: `invoice.payment_failed`

- `[正常]` → status past_due、`past_due_since` 設定、付与なし
- `[端]` 2 回目の失敗 → `past_due_since` は上書きしない
- `[正常]` その後 `invoice.paid` → status active に戻り付与される

### T7. ダニング（3 日で停止・通知）

- `[正常]` `past_due_since = 4.days.ago` の契約 → Stripe 解約呼び出し + status canceled
  （`cancel_reason=dunning`）+ メール 1 通
- `[端]` `past_due_since = 2.days.ago` → 何もしない
- `[端]` `active` の契約 → 何もしない
- `[異常]` Stripe 解約が失敗 → 状態を変えずログ・メールもしない（次回再試行）
- `[正常]` rake `lamprey:plans:dunning` から同じ処理を呼べる

### T8. 会員向け画面（`/monthly-plans`）

- `[正常]` 未契約で GET → 有効プラン一覧（月額・毎月の付与クレジット・付与率）と
  「契約する」ボタン
- `[正常]` 契約中で GET → プラン名・次回更新日・状態・「期間末に解約」ボタン
- `[正常]` `cancel_at_period_end=true` で GET → 「◯月◯日に解約されます」+「解約を取り消す」
- `[正常]` 解約 POST → Stripe stub 呼び出し + 302 + flash、ローカルも true
- `[正常]` 解約取消 POST → false に戻る
- `[異常]` 未ログインで GET → ログインへ
- `[異常]` 契約が無いのに解約 POST → 404 相当（他人の契約は操作できない）

### T9. マイページ導線

- `[正常]` 本人のマイページに「月額プラン」リンクが出る（他人のページには出ない）

### T10. テスト・ドキュメント

- 上記シナリオを spec 化（`spec/models/monthly_plan_spec.rb`,
  `spec/services/stripe_service/monthly_plan_*_spec.rb`,
  `spec/requests/monthly_plans_spec.rb`, `spec/requests/admin2_payment_monthly_plans_spec.rb`,
  `spec/jobs/monthly_plan_dunning_job_spec.rb`）
- ガイド `documents/guides/monthly_plans_stripe_billing.md`（運用手順・仮値の明記）
- 変更ファイルで RuboCop offense 0

## 5. テスト実行手順

```bash
DATABASE_URL='mysql2://root@localhost/sharetribe_wh_test?socket=%2Ftmp%2Fmysql.sock&encoding=utf8mb4' \
  RAILS_ENV=test active_storage_service=local BUNDLE_PATH=vendor/bundle \
  bundle exec rspec spec/models/monthly_plan_spec.rb spec/services/stripe_service/ spec/requests/monthly_plans_spec.rb
```

マイグレーション追加後は `SCHEMA_FORMAT=sql RAILS_ENV=test rake db:schema:load` で
テスト DB を作り直す。Stripe はすべてスタブ（`allow(Stripe::Checkout::Session).to receive(:create)` 等）。

## 6. 残リスク（計画時点）

1. **ダニングの定期実行基盤が無い**。cron（`rake lamprey:plans:dunning`）の設定は
   デプロイ作業。未設定なら「3 日で停止」は手動実行時のみ。
2. `invoice.paid` と `customer.subscription.created` の到着順は保証されない。
   復旧経路（Stripe からの取り直し 1 回）で埋めるが、metadata が欠けたサブスクは
   救えない（管理画面で手当て）。
3. Stripe Price の `unit_amount` と `monthly_plans.price_cents` は**二重管理**。
   管理画面で両方を編集できるため乖離しうる（付与は請求額ベースなので付与額は
   壊れないが、表示価格と請求額がずれる）。ガイドに「Price を変えたら両方直す」と明記。
4. 既存の Freemius 経路（`freemius_webhooks_controller`, `FreemiusTopupPlans`）は
   #180 まで残る。月額プランとは独立なので干渉しない。
5. 本番 Stripe API は一切叩かない（テストはスタブ）。実課金での E2E は未検証。

## 7. Plan Architect レビューの反映（実装時に判断したこと）

レビューは「条件付き承認」。指摘ごとの対応を以下に記録する。

| # | 指摘 | 対応 |
|---|---|---|
| 🔴1 | Stripe API 層のタスクが無い | `StripeAPIWrapper` に `create_subscription_checkout_session` / `update_subscription` / `cancel_subscription` / `create_product` / `create_recurring_price` / `payment_enabled?` を追加（計画 T0.5 相当） |
| 🔴2 | `status` と Statesman `current_state` の二重管理 | **`status` カラムを正**とし、Statesman は監査用に併記（`record_transition`）。判定は `ALLOWED_TRANSITIONS` テーブルで行い、`can_transition_to?`（Statesman の履歴）には依存しない |
| 🔴3 | 終端状態の巻き戻り | `ALLOWED_TRANSITIONS["canceled"] = []` で `canceled` からの遷移を不可に。遷移表に無い遷移は状態を変えない |
| 🔴4 | `invoice.subscription` の API バージョン差 | `subscription` / `parent.subscription_details.subscription` の両対応（spec も両方）。ガイドに対応バージョン固定を明記 |
| 🔴5 | ダニングのメールがタスクに無い | `MonthlyPlanMailer#canceled_after_failed_payment` + text/html テンプレート + locale + spec を追加 |
| 🟡6 | 二重サブスクの競合 | Checkout 作成時のガード + `MonthlyPlanSync` で「継続中の契約があれば行を作らない」（ERROR ログ、付与も発生しない）。残リスクとしてガイドに記載 |
| 🟡7 | `billing_model="subscription"` の意味衝突 | `PLAN_BILLING_MODEL = "monthly_plan"` に変更（`BillingService` の分岐に到達しない） |
| 🟡8 | Customer の二重管理 | `person.stripe_customer_id`（StripeAccount）を最優先、無ければ `user_plan_subscriptions.stripe_customer_id` |
| 🟡9 | Price は不変 | 「Stripe に作成」で新 Price を作り差し替える運用。`existing_product` があれば Product は再利用。ガイドに明記 |
| 🟡10 | `"1000.5"` が cast で通る | `MonthlyPlan#numeric_inputs_are_integers`（キャスト前の生値で検証）を追加。モデル＋管理画面 spec で固定 |
| 🟡11 | Webhook 内の Stripe 再取得失敗 | Stripe 呼び出しは Webhook 内で**行わない**方針に変更（invoice の metadata から bootstrap）。復旧は rake `lamprey:plans:credit_invoice` |
| 🟡12 | 管理画面の配置・locale・community スコープ | `/admin/payment-system/monthly-plans`（既存 namespace）、`expand_rules` とサイドバーに追加、`community_id` は strong params で受け取らず `@current_community` から設定。会員側は `available_for(@current_community.id)` でクロスコミュニティを 404 相当に |
| 🟡13 | 返金時のクレジット | 「返金・チャージバックではクレジットを戻さない」方針をガイドに明記（#172 の返金は `stripe_payments` の範囲） |
| 🟡14 | `incomplete` / 付与先ウォレット | `incomplete` は `past_due` に写像して行を作る（付与しない）。付与先は**プランのコミュニティ**のウォレット（`plan.community_id`） |
| 🟢15 | `topup!` の metadata merge 順 | 予約キー（`stripe_payment_id` / `freemius_payment_id`）を最後にマージ |
| 🟢16 | XOR 検証と FK | `listing_or_monthly_plan` 検証 + `add_foreign_key :user_plan_subscriptions, :monthly_plans` |
| 🟢17 | `period_usage_tokens` を残す | 残す（月額行は 0 のまま）。`billing_model` を分けたことで `process_subscription_usage` には到達しない |
| 🟢18 | テストの流儀 | `spec_helper` / DatabaseCleaner / CSRF 無効化 / `enable_stripe_for` を既存 spec に合わせた。**webpack 成果物が無い環境では描画系の例を pending**（既存 `mypage_wallet_spec` と同じ扱い） |
| 🟢19 | 細部 | `past_due_since` は active 復帰で nil、connected account フィルタをコードに明記、`configured?` を `payment_enabled?` に集約、`live_plan_for` をモデルに集約 |

実装で追加したもの（計画の T0.5 相当）: `StripeAPIWrapper#payment_enabled?`、
`MonthlyPlan::ALLOWED_TRANSITIONS`、`UserPlanSubscription.live_plan_for` /
`.dunning_due`、`MonthlyPlanMailer`、`MonthlyPlanDunningJob`、
`lib/tasks/lamprey_monthly_plans.rake`。

