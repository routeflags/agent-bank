# Issue #172 Stripe 経由の返金処理を実装する — 実装計画

- 対象 Issue: routeflags/agent-bank #172
- 起点コミット: `920ac3859`（`main`）
- 関連: #171（Webhook 受信・冪等化）, #175（送金の差し止め・再開）

## 1. 目的

`Stripe::Refund` の呼び出しが存在せず、管理画面で取引を返金・紛争処理しても
Stripe 側は返金されない。購入者のカードから引き落とされた代金が戻らないままに
なるため、返金 API・管理画面操作・状態整合・失敗時の扱いを一通り実装する。

## 2. 調査根拠（コードベース実測）

| 確認したこと | 手段 |
|---|---|
| 返金 API が存在しない（`Stripe::Refund` の参照ゼロ） | `grep -rn "Refund\|refund" app/ lib/` |
| 決済は destination charges（`transfer_data.amount` = 代金 − 手数料。`application_fee_amount` は未使用） | `app/services/stripe_service/api/stripe_api_wrapper.rb#create_payment_intent` 読解 |
| 送金は取引完了後に `Payments#payout` → `Stripe::Payout`（手動スケジュール） | `payments.rb#execute_payout`, `stripe_payout_job.rb` 読解 |
| 返金は `refunded_at` で「金額を問わず送金差し止め」の暫定挙動 | `payments.rb#payout_blocked_reason`, `webhook_handler.rb#handle_charge_refunded` |
| 管理画面の返金は状態遷移のみ（Stripe 呼び出しなし） | `app/services/admin/transactions_service.rb#refund`（コメントに「There is no actual refund for now」） |
| 管理画面の「紛争」ボタンは `cancel` ルート → `disputed` へ遷移（返金ではない） | `_dispute_popup.haml`, `app/services/transaction_service/process/preauthorize.rb#cancel` |
| 状態機械は `disputed → refunded/dismissed` のみ。`paid/confirmed → refunded` が無い | `app/state_machines/transaction_process_state_machine.rb` |
| 送金済み判定は `stripe_payments.status == transfered`、送金額は `charge.transfer` の `transfer.amount` 全額 | `payments.rb#execute_payout` |
| ウォレットは取引返金と無関係（残高は AI 利用課金・トップアップ用。取引送金は Stripe Payout） | `wallet.rb`, `billing_service.rb#grant_seller_earning!` 読解 |
| テスト実行基盤（`db/structure.sql` 管理、`maintain_test_schema!`） | `spec/spec_helper.rb`, `db/` 構成確認 |
| 管理画面 request spec のログイン方法（`AuthTokens.create_login_token`） | `spec/requests/admin2_analytics_google_spec.rb` |
| `refund_application_fee: true` は ApplicationFee が無いチャージでエラーになる | Stripe 公式ドキュメント（Refunds / application fees）参照 |
| `reverse_transfer: true` は部分返金でも「返金額の割合に応じて」Transfer を自動逆転する | Stripe 公式ドキュメント（Transfer Reversals / Connect refunds）参照 |
| 制限キーで `Stripe::Refund.create` / `Stripe::Transfer.retrieve` が使える（`Charges and Refunds Write` 権限あり） | Issue 本文の前提（#173 で `login_links` 不可の実績） |

MCP（serena / context7 / codebase-memory-mcp / graphify）は本環境で未提供のため、
`grep` / ファイル読解 / 公式ドキュメント参照で代替した。

## 3. 設計判断

### 3.1 reverse_transfer / refund_application_fee の扱い

| 項目 | 決定 | 理由 |
|---|---|---|
| `reverse_transfer` | destination charges では **原則 true**（出品者から送金済み分を取り戻す） | 返金はプラットフォーム残高から引き落とされる。取り戻さないと出品者が代金を保持したままプラットフォームだけが負担する |
| `refund_application_fee` | **常に false（指定しない）** | 本実装は `application_fee_amount` を使わず `transfer_data.amount` の差額で手数料を確保している。`ApplicationFee` オブジェクトが存在しないため true は Stripe エラーになる |
| 手数料の実質的な扱い | 全額返金ではプラットフォーム手数料も実質返る（返金額 = 代金全額、回収 = 出品者取り分のみ） | Stripe の ApplicationFee を返さない代わりに、差額で手数料を保持する既存設計を維持する |
| 送金済み（payout 済み）での返金 | `reverse_transfer: true` を試みる。出品者残高不足で失敗したら **失敗として記録し、管理者に判断を委ねる**（`reverse_transfer=false` で再実行可能） | 黙ってプラットフォーム負担にしない。可逆な運用判断はオーナー/管理者に残す |

### 3.2 部分的返金と送金可否

出品者取り分 `seller_share = sum_cents - commission_cents - buyer_commission_cents`
（= `transfer_data.amount`）、送金残額 `payable = transfer.amount - transfer.amount_reversed`。

| 条件 | 送金 |
|---|---|
| 返金なし | 送金する（従来どおり） |
| 部分返金 | **送金する**。金額は `payable`（Stripe が按分逆転した後の残額） |
| 全額返金 | 送金しない（送る残額がない） |
| `reverse_transfer: false` で返金した実績あり | 送金しない（残額を送るとプラットフォームが二重負担） |

**重要な修正（Plan Architect レビュー M3）**: 当初案の「`refunded_cents >= seller_share`
なら送金しない」は誤りだった。Stripe の按分逆転は
`amount_reversed = transfer.amount × 返金額 / チャージ額` で行われ、部分返金後の
出品者には正当な残額が口座に残る。その残額を送金しないと、正しい金銭が
Stripe 口座に眠ったまま「差し止め中」として永久に残る。送金ゲートは
「全額返金か」「取り戻しなし返金があるか」の 2 つだけにした。

- 旧レコード互換: `refunded_amount_cents` が未設定（0）で `refunded_at` がある場合は
  「全額返金」とみなして差し止める（#175 までの挙動を維持）。
- 端数: 按分逆転は 1 セント程度ずれ得るが、送金額は Stripe の
  `transfer.amount_reversed` を正とするため、自前の按分計算はしない。
- 全額返金・取り戻しなし返金は「終端」なので `payout_blocked_at` を立てない
  （`lamprey:stripe:payout:status` の監視一覧を汚さない）。

### 3.3 二重返金の防止

1. `StripePayment` 行の `with_lock` で判定〜Stripe 呼び出し〜記録を直列化
2. 累計返金額が返金可能額（`sum_cents`）に達していたら Stripe を呼ばずエラー
3. Stripe の idempotency key に **実行前の累計返金額** を含める
   `lamprey-refund-tx-<tx.id>-<refunded_before>-<amount>-rt<0|1>`
   - クラッシュ後の再送: 累計が変わらない → 同じ key → 同じ Refund が返る
   - 正当な 2 回目の部分返金: 累計が変わっている → 別 key → 新規 Refund
4. `stripe_refunds.stripe_refund_id` の一意インデックスで二重記録を吸収

**修正（レビュー M1）**: 当初案はキーに金額だけを含めていたため、「500 円を
2 回」の 2 回目が同じキーになり、Stripe が同一 Refund を返して**成功したように
見えて 1 円も追加返金されない**不具合があった。

### 3.3.1 累計返金額の単一の真実（レビュー M2）

`refund()` は支払い行のロックを保持したまま Stripe 呼び出しと記録を行う。
Webhook（`handle_charge_refunded`）も同じ行のロック内で `charge.amount_refunded`
との `max` を取るため、二重計上しない。金額計算は `StripePayment` の
`refunded_cents` / `remaining_refundable_cents` / `fully_refunded?` に集約し、
`Payments` はそのモデルメソッドを呼ぶ（配列ハッシュ用の重複実装を持たない）。

### 3.3.2 紛争（チャージバック）中の返金（レビュー M4）

未決着の紛争があるチャージは Stripe が返金を拒否する（`refund_disputed_payment`）。
そのため `Payments.refund` と管理画面の `refundable?` の両方で未決着の
`dispute_status` を弾く。`disputed` 状態の取引では、従来どおり
「返金済みとしてマーク」（状態遷移のみ）の導線を残す（PayPal と同じ経路）。

### 3.3.3 Stripe 以外の決済（レビュー M5）

`StripePayment` 行を持たない取引（PayPal 等）は、従来どおり状態遷移だけで
「返金済み」にする（返金自体は各決済サービス側で行う既存運用を壊さない）。

### 3.3.4 状態遷移の原子性（レビュー M6）

`transition_to!` は `current_state` を先に書いてから Statesman の遷移を行う。
遷移が失敗すると「状態だけ返金済み・遷移記録や通知なし」で復旧できなくなるため、
返金経路では `ActiveRecord::Base.transaction` で包み、失敗時は `Result::Error` を返す。

### 3.4 失敗時の扱い

| 事象 | 扱い |
|---|---|
| 出品者残高不足で逆転不可 | `stripe_refunds` に `failed` + エラーコード/メッセージを記録し、管理画面にエラー表示。`reverse_transfer=false` で再実行できる（プラットフォーム負担を選択） |
| 返金期限切れ・返金不可チャージ | Stripe エラーをそのまま記録し、状態遷移は行わない |
| 二重返金（既に全額返金済み） | Stripe を呼ばず「既に全額返金済み」エラー。状態は変更しない |
| 返金成功後の状態遷移失敗 | 返金記録と `refunded_at` は残す（送金は差し止められる）。状態遷移の失敗はログとエラー表示に残し、管理画面で再操作できる |

### 3.5 監査記録（実施者・金額・理由）

新テーブル `stripe_refunds`（1 回の返金要求 = 1 行。部分返金の複数回を表現できる）:

- `stripe_payment_id` / `community_id` / `transaction_id` / `stripe_charge_id`
- `stripe_refund_id`（一意）, `amount_cents`, `currency`, `status`（pending/succeeded/failed）
- `reverse_transfer`, `refund_application_fee`
- `reason`（管理者入力。Stripe へは `metadata.lamprey_refund_reason` として渡す）
- `executed_by_id`, `executed_from`（admin / rake）
- `error_code`, `error_message`, `succeeded_at`

Stripe へは `metadata: { sharetribe_transaction_id:, lamprey_refund_reason:, lamprey_executed_by: }` を渡し、
Stripe ダッシュボードでも理由・実施者が追えるようにする。

### 3.6 ウォレット

取引返金は Stripe Payout（銀行送金）の巻き戻しで完結し、ウォレット残高には
影響しない（ウォレットは AI 利用課金・トップアップ専用）。したがって本 Issue で
ウォレット記録の変更は行わない（「該当しない」と判断）。

## 4. BDD タスク一覧

### T1. 返金 API（StripeService::API）

- [x] **T1-1 Stripe ラッパに返金呼び出しを追加**
  - Given: destination charges のチャージ `ch_x` がある
  - When: `StripeAPIWrapper.create_refund(...)` を呼ぶ
  - Then: `Stripe::Refund.create` に `charge` / `amount`（部分返金時のみ）/ `reverse_transfer` / `metadata` / idempotency key を渡す
  - 例: `create_refund(community: 1, charge_id: "ch_x", amount_cents: nil, reverse_transfer: true, metadata: {...}, idempotency_key: "lamprey-refund-tx-42-1200-rt1")`
  - 異常系: Stripe が `Stripe::InvalidRequestError` を投げたらそのまま伝播（上位で記録）
- [x] **T1-2 `Payments.refund`（正常系・全額／未送金）**
  - Given: `status=paid`（未送金）・`sum_cents=1200`・`commission=120` の支払い
  - When: `refund(tx, executed_by_id: "admin_1", reason: "購入者の申告")`
  - Then: Stripe に全額返金（`amount` 未指定）+ `reverse_transfer: true` で 1 回だけ呼び、`stripe_refunds` に succeeded 行（実施者・金額・理由）を残し、`refunded_at` と `refunded_amount_cents=1200` を更新する
  - 例: 返金レコード `amount_cents: 1200, reason: "購入者の申告", executed_by_id: "admin_1", reverse_transfer: true`
- [x] **T1-3 正常系・送金済み**
  - Given: `status=transfered`（送金済み）・`transfered_at` ありの支払い
  - When: `refund(tx)`
  - Then: 未送金と同じく `reverse_transfer: true` で返金し、記録を残す（送金状態は `transfered` のまま、`refunded_at` を記録）
- [x] **T1-4 部分返金**
  - Given: `sum_cents=1200` の支払い
  - When: `refund(tx, amount_cents: 500)`
  - Then: `amount: 500` で返金し、`refunded_amount_cents=500` を記録。2 回目に `amount_cents: 500` を実行すると累計 1000 になる
  - 異常系: `amount_cents: 1300`（返金可能額超過）は Stripe を呼ばずエラー
- [x] **T1-5 二重返金の防止**
  - Given: 全額返金済み（`refunded_amount_cents == sum_cents`）
  - When: 再度 `refund(tx)`
  - Then: Stripe を呼ばず、`Result::Error`（「既に全額返金済み」）を返し、`stripe_refunds` も増えない
  - 併せて: 同じ金額の再送は idempotency key が同じで、Stripe 側でも二重にならない
- [x] **T1-6 失敗（残高不足・期限切れ）**
  - Given: Stripe が `balance_insufficient` を返す
  - When: `refund(tx)`
  - Then: `stripe_refunds` に failed 行（`error_code` / `error_message`）を残し、`refunded_at` は更新せず `Result::Error` を返す
- [x] **T1-7 返金対象外（チャージ無し・返金不可）**
  - Given: `stripe_charge_id` が空、または支払いが pending
  - When: `refund(tx)`
  - Then: Stripe を呼ばず `Result::Error`（「返金できる支払いがありません」）

### T2. 送金可否と送金額の整合（部分返金対応）

- [x] **T2-1 全額返金は送金しない**
  - Given: `refunded_amount_cents == sum_cents`
  - When: `payout(tx)`
  - Then: `PayoutBlocked`（「全額返金済み」）。Stripe を呼ばない
- [x] **T2-2 一部返金は残額を送金する**
  - Given: `sum=1200, commission=120, refunded=500`（出品者取り分 1080 > 500）
  - When: `payout(tx)`
  - Then: `reverse_transfer` 後の `transfer.amount - transfer.amount_reversed` を送金し、`status=transfered` にする
  - 例: `transfer.amount=1080, amount_reversed=500` → 送金 580
- [x] **T2-3 出品者から取り戻さずに返金したら送金しない**
  - Given: `reverse_transfer: false` で成功した `stripe_refunds` がある
  - When: `payout(tx)`
  - Then: 差し止め理由を記録して送金しない（残額を送るとプラットフォームが二重負担）
  - 注: レビュー M3 により「`refunded >= seller_share` で止める」案は破棄した（§3.2）
- [x] **T2-4 旧レコード互換**
  - Given: `refunded_at` あり・`refunded_amount_cents` が 0/nil の行
  - When: `payout(tx)`
  - Then: 従来どおり「返金済み」として送金を差し止める
- [x] **T2-5 逆転で残高が 0 になった場合は Stripe Payout を呼ばない**
  - Given: `transfer.amount - amount_reversed <= 0`
  - When: `payout(tx)`
  - Then: `Stripe::Payout` を呼ばず、`stripe_transfer_id="ZERO"` で完了扱いにする

### T3. Webhook との整合

- [x] **T3-1 `charge.refunded` で累計返金額を記録**
  - Given: `charge.amount_refunded = 500` のイベント
  - When: WebhookHandler が処理
  - Then: `refunded_amount_cents=500`・`refunded_at` を記録する（アプリ起票でない返金＝Stripe ダッシュボード返金も拾う）
- [x] **T3-2 二重受信しても金額が壊れない**
  - Given: 同じ `charge.refunded` が 2 回届く
  - When: 処理する
  - Then: 2 回目は冪等（`StripeWebhookEvent` で duplicate）で、`refunded_amount_cents` は大きい方/同じ値のまま

### T4. 状態遷移

- [x] **T4-1 `paid → refunded` と `confirmed → refunded` を許可**
  - Given: `current_state=paid` または `confirmed`
  - When: 返金成功後に `:refunded` へ遷移
  - Then: 遷移でき、`current_state=refunded` になる
- [x] **T4-2 既存遷移を壊さない**
  - Given: 既存の `disputed → refunded` / `paid → canceled` / `paid → disputed`
  - Then: 既存 spec が green のまま

### T5. 管理画面

- [x] **T5-1 返金実行（全額）**
  - Given: Stripe 決済の confirmed 取引を管理者が開いている
  - When: 返金モーダルで理由を入れて実行
  - Then: Stripe 返金が走り、`current_state=refunded`・成功フラッシュ（返金額/実施者つき）で詳細へ戻る
  - 例: `patch /ja/admin/transactions-reviews/manage-transactions/1/refund` with `{ refund: { amount: "", reason: "購入者の申告" } }`
- [x] **T5-2 部分返金の入力**
  - Given: 返金可能額 1200 円
  - When: 金額 500 で実行
  - Then: 500 円の返金が記録され、取引状態は `refunded`（部分返金でも返金済みとして扱う。送金は残額ルールで判定）
  - 異常系: 返金可能額超過・0 円・非数値はエラー表示し、Stripe を呼ばない
- [x] **T5-3 二重実行の防止**
  - Given: 全額返金済みの取引
  - When: 再度返金を実行
  - Then: 「既に全額返金済み」エラーを表示し、状態遷移しない
- [x] **T5-4 返金履歴の表示**
  - Given: `stripe_refunds` に succeeded/failed 行がある
  - When: 取引詳細を表示
  - Then: 金額・理由・実施者・実行日時・status が表示される
- [x] **T5-5 Stripe 以外・返金不可の取引**
  - Given: PayPal 取引、または Stripe 支払いが無い取引
  - Then: 返金 UI から実行できない（エラー表示）、状態は変わらない
- [x] **T5-6 失敗時の表示**
  - Given: Stripe が残高不足エラーを返す
  - When: 返金を実行
  - Then: エラーフラッシュに要因と「出品者から取り戻さずに返金する」選択肢がある旨を表示し、取引状態は変わらない

### T6. 運用（rake）

- [x] **T6-1 返金状況の一覧**
  - Given: failed / pending の `stripe_refunds` がある
  - When: `lamprey:stripe:refund:status`
  - Then: 取引 ID・金額・理由・エラーを表示する（読み取りのみ）
- [x] **T6-2 CLI からの返金再実行**
  - Given: 管理者が CLI で返金したい
  - When: `lamprey:stripe:refund:run[42,1,500,"理由"]`（既定 dry-run）→ `CONFIRM=1`
  - Then: `Payments.refund` を `executed_from="rake"` で実行し、結果と状態遷移を表示する

### T7. 回帰・横断

- [x] **T7-1 既存の送金・Webhook spec が green**
  - `spec/services/stripe_service/payments_payout_blocking_spec.rb`
  - `spec/services/stripe_service/webhook_handler_spec.rb`
  - `spec/requests/stripe_webhooks_spec.rb`
- [x] **T7-2 新規 spec**
  - `spec/models/stripe_refund_spec.rb`
  - `spec/services/stripe_service/api/payments_refund_spec.rb`
  - `spec/services/admin/transactions_service_refund_spec.rb`
  - `spec/requests/admin2_manage_transactions_refund_spec.rb`
- [x] **T7-3 本番 API を叩かない**
  - すべての spec で Stripe 呼び出しをスタブし、外部通信なしで完結する

## 5. 変更予定ファイル

| 種別 | パス |
|---|---|
| 新規 | `db/migrate/20261215000000_create_stripe_refunds.rb` |
| 新規 | `db/migrate/20261215000100_add_refunded_amount_to_stripe_payments.rb` |
| 更新 | `db/structure.sql` |
| 新規 | `app/models/stripe_refund.rb` |
| 更新 | `app/models/stripe_payment.rb` |
| 更新 | `app/services/stripe_service/api/stripe_api_wrapper.rb` |
| 更新 | `app/services/stripe_service/api/payments.rb` |
| 更新 | `app/services/stripe_service/store/stripe_payment.rb` |
| 更新 | `app/services/stripe_service/webhook_handler.rb` |
| 更新 | `app/state_machines/transaction_process_state_machine.rb` |
| 更新 | `app/services/admin/transactions_service.rb` |
| 更新 | `app/controllers/admin2/transactions_reviews/manage_transactions_controller.rb` |
| 更新 | `app/views/admin2/transactions_reviews/manage_transactions/_mark_as_refunded_popup.haml` |
| 更新 | `app/views/admin2/transactions_reviews/manage_transactions/_status.haml` |
| 新規 | `app/views/admin2/transactions_reviews/manage_transactions/_refunds.haml` |
| 更新 | `app/views/admin2/transactions_reviews/manage_transactions/show.haml` |
| 新規 | `lib/tasks/lamprey_stripe_refunds.rake` |
| 更新 | `config/locales/admin2/ja.yml`, `config/locales/admin2/en.yml` |
| 更新 | `spec/factories.rb` |
| 新規 | spec 4 本（上記 T7-2） |
| 更新 | `spec/services/stripe_service/payments_payout_blocking_spec.rb`（部分返金の期待値） |

## 6. リスク・制約

- 本番 Stripe API は叩かない（実返金になる）。検証は spec + スタブのみ。
- 制限キー前提: `Stripe::Refund.create` / `Stripe::Transfer.retrieve` / `Stripe::Charge.retrieve` のみ使用（`login_links` 等は使わない）。
- `db:migrate` はローカル開発 DB の schema_migrations 不整合で失敗する既知問題があるため、`RAILS_ENV=test` で migration を適用し、`db/structure.sql` は必要な差分（新テーブル + 新カラム + schema_migrations）だけを手で追加した（ダンプ全体を上書きすると AUTO_INCREMENT や CHARSET の無関係な差分が 30 ハンク以上混入する）。
- 送金済みの返金で出品者残高が不足する場合、プラットフォームが損失を負うか返金を諦めるかの判断が必要（実装は「失敗として記録し管理者に委ねる。`reverse_transfer=false` で再実行可能」）。
- Stripe が返金を `pending`（残高不足時に保留）で返した場合、成功するまで累計返金額に加算しない。pending 中は次の返金を保留し、`lamprey:stripe:refund:status` で監視する。**pending のまま失敗した場合の自動クローズは未実装**（`charge.refund.updated` の購読は今回の範囲外）。Stripe ダッシュボードで確認し、必要なら `stripe_refunds` を手当てする。
- 返金メール（`TransactionRefundedJob`）は返金額を本文に含めない。文面は「紛争承認」前提から中立な表現に修正したが、金額表示は未対応。
- ページ描画を伴う spec（管理画面 show、メール本文）は、この環境では webpack 生成物 `vendor-bundle.js` が無く `Sprockets::FileNotFound` で失敗する（既存の環境制約）。Haml の構文検証は `Haml::Template` で実施済み。

## 7. Plan Architect レビューの反映

計画をサブエージェント（Plan Architect 相当、読み取り専用）に実コードと
突き合わせてレビューさせ、以下を反映した。

| 指摘 | 判定 | 対応 |
|---|---|---|
| M1 idempotency key の衝突で部分返金が黙って成功扱い | 受け入れ | key に `refunded_before` を含める |
| M2 累計返金額の計算がモデルと service で二重定義 | 受け入れ | モデルに集約し、`Payments` はモデルメソッドを使う |
| M3 送金ゲートの誤り（`refunded >= seller_share` で止める） | 受け入れ | 「全額返金」「取り戻しなし返金」の 2 条件に修正 |
| M4 未決着の紛争があると Stripe 返金は必ず失敗 | 受け入れ | service と UI の両方でガード。`disputed` は従来の状態遷移導線を残す |
| M5 PayPal の紛争クローズが退行する | 受け入れ | Stripe 支払いが無い取引は従来どおり状態遷移のみ |
| M6 状態遷移の半端な確定で復旧不能 | 受け入れ | 遷移をトランザクションで包み、失敗時はエラーを返す |
| M7 `refunded_at` を見る他 2 箇所（Webhook 再開 / PayoutBackfill） | 受け入れ | `fully_refunded?` に変更（部分返金は再開対象） |
| M8 返金メールが「紛争承認」前提 | 受け入れ（文面のみ） | ja/en を中立な表現に修正。金額表示は未対応 |
| M9 テスト計画の漏れ | 受け入れ | factory 追加、`:no-transaction` の失敗永続性 spec、既存 spec の更新 |
| S1 全額返金が `payout_attention` を汚す | 受け入れ | 終端の差し止めでは `payout_blocked_at` を立てない |
| S6 Stripe の返金 status を保存 / pending の扱い | 受け入れ | Stripe の status を保存し、pending は累計に加算しない |
| S7 金額パースが緩い（"1,200" → 1 円） | 受け入れ | `\A\d+\z` で厳密に検証 |
| S8 i18n が ja/en だけ | 対応不要と判断 | `config/initializers/i18n.rb` で全 locale が default_locale に fallback する設定になっている |
| S2 管理画面と rake のオーケストレーション重複 | 部分採用 | 遷移の原子性・状態判定は rake 側にも同じガードを入れた。サービス抽出は将来対応 |
| S4 `:separate` モードの返金分岐 | 対応不要と判断 | 本番は `APP_CONFIG.stripe_charges_mode = :destination` 固定。`:separate` は `reverse_transfer` が無意味になるため、将来 `:separate` を有効化する際の課題として残す |
| S5 `stripe_payment_id` 列名がウォレット metadata と紛らわしい | 記録 | migration とモデルのコメントに明記（リネームは影響大のため見送り） |

## 8. 検証結果

環境: `DATABASE_URL='mysql2://root@localhost/sharetribe_wh_test?...' active_storage_service=local bundle exec rspec ...`
（外部通信なし。Stripe はすべてスタブ）

| spec | 件数 | 結果 |
|---|---|---|
| `spec/models/stripe_refund_spec.rb`（新規） | 10 | すべて成功 |
| `spec/services/stripe_service/api/payments_refund_spec.rb`（新規） | 19 | すべて成功 |
| `spec/services/stripe_service/payments_payout_blocking_spec.rb`（更新） | 20 | すべて成功 |
| `spec/services/stripe_service/webhook_handler_spec.rb`（更新） | 17 | すべて成功 |
| `spec/requests/stripe_webhooks_spec.rb`（更新） | 12 | すべて成功 |
| `spec/requests/admin2_manage_transactions_refund_spec.rb`（新規） | 9 | すべて成功 |
| `spec/controllers/admin2/transactions_reviews/manage_transactions_controller_spec.rb`（更新） | 8 | 6 成功 / 2 失敗（既知の環境制約） |

- 上記 2 件の失敗は、webpack 生成物 `vendor-bundle.js` が無いため
  `TransactionCancellationDismissedJob` / `TransactionRefundedJob` のメール本文が
  `Sprockets::FileNotFound` で失敗するもの（`dismiss` は今回未変更の既存テストで
  同じ理由で失敗する）。返金の状態・記録を検証するアサーションは失敗箇所より
  前で通過している。
- `bundle exec rubocop`（変更ファイル + 新規ファイル）: offense 0。
- Haml 構文: `Haml::Template` で 4 テンプレート（`_status` / `show` / `_refunds` /
  `_stripe_refund_popup`）がコンパイルできることを確認。
- rake: `rake -T` で `lamprey:stripe:refund:status` / `:show` / `:run` が登録されることを確認。
- **本番 Stripe API は一切叩いていない**。
