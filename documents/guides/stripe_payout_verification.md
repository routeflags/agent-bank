# 送金の差し止め・再開を本番で一度だけ検証する（Issue #177）

#175 で入れた「チャージバック中に止まった送金を、勝訴後に一度だけ再開する」実装を、
**本番データで 1 回だけ**通して確かめるための手順。実装の説明は
`documents/guides/stripe_payout_recovery.md`、ここは実行手順だけを扱う。

対象リポジトリ: `routeflags/agent-bank` / 前提: KYC 完了（`payouts_enabled = true`）

---

## 0. 先に知っておくこと（手順の前提）

**live モードの Stripe には dispute を人工的に起票する機能がない。** テスト用の
チャージバックは test mode（`sk_test_`）専用で、ダッシュボードにも API にも
「本番で dispute を作る」手段はない。したがって #177 の「Stripe ダッシュボードで
テスト用のチャージバックを起票する」は本番では実行できない。

代わりに `lamprey:stripe:payout:drill` を使う。これは `charge.dispute.created` /
`charge.dispute.closed` と**同じ形のイベント**を `StripeService::WebhookHandler`
に直接渡す（署名検証の HTTP 部分だけを省く）。以降の処理は Stripe から受信した
ときと同じで、実際の送金は通常の `StripePayoutJob` → `Payments#payout` が行う。

| 項目 | 内容 |
|---|---|
| 変更されるもの | `stripe_payments` の dispute / payout フラグ、`stripe_webhook_events`（`evt_drill_177_*`）、`delayed_jobs` |
| 変更されないもの | Stripe の dispute（そもそも作れない）、取引の状態、返金 |
| 実際に動くお金 | `STEP=resume RUN_NOW=1` の送金 1 回だけ（出品価格 − 手数料） |

> ドリルは「専用の少額取引」に対して行う。終わったら `dispute_status = won` が
> 残るが、支払いは `transfered` で終わるので運用上の影響はない。実在の
> チャージバックではないことは `evt_drill_177_` 接頭辞で判別できる。

---

## 1. 実装の所在（どこで止まり、どこで再開するか）

| 役割 | 場所 |
|---|---|
| 差し止め条件の判定 | `StripeService::API::Payments#payout_blocked_reason`（`#payout` から呼ぶ） |
| 差し止めの記録 | 同 `#record_payout_blocked` → `stripe_payments.payout_blocked_at` / `payout_blocked_reason` |
| 差し止め時のジョブ | `StripePayoutJob#perform`（`PayoutBlocked` を rescue して正常終了。`max_attempts = 1`） |
| 再開の判定とジョブ投入 | `StripeService::WebhookHandler#resume_payout_after_dispute`（`charge.dispute.closed` の `won` / `warning_closed`、かつ `payout_blocked_at` があるときだけ 1 件積む） |
| 送金予定時刻 | `StripeService::API::Payments#payout_run_at`（destination は `available_on + 24h`、separate は即時） |
| 二重送金の防止 | `stripe_payments` 行の `with_lock` + `PAYOUT_FINISHED_STATUSES` + idempotency key `lamprey-payout-tx-<transaction_id>`（24 時間で失効） |
| Express アカウントの送金スケジュール | `StripeAPIWrapper.create_express_account` が `settings.payouts.schedule = { interval: 'manual' }` で作成。**Stripe 側のスケジュールを切り替える運用はしない**（送金はアプリが Payouts API で作る） |

管理画面に「送金を止める／再開する」ボタンはない。止めるのは差し止め条件（未決着の
dispute・返金）が成立したときだけで、再開は webhook と下記の rake のみ。

テスト環境で同じコードパスを通す spec（本番手順の前提）:

- `spec/requests/stripe_payout_resume_flow_spec.rb`（webhook → ジョブ → 送金 → 冪等）
- `spec/services/stripe_service/payout_drill_spec.rb`（この手順のドリル本体）
- `spec/tasks/lamprey_stripe_payout_drill_spec.rb`（rake の入口・既定 dry-run）

---

## 2. 事前確認（読み取りのみ）

すべて `bin/rails runner` と rake。Stripe API は呼ばない。

### 2.1 出品者の KYC

```bash
bin/rails runner '
  person = Person.find_by(username: "seller177")
  account = StripeAccount.find_by(person_id: person&.id)
  puts({
    person_id: person&.id,
    stripe_seller_id: account&.stripe_seller_id,
    charges_enabled: account&.charges_enabled,
    payouts_enabled: account&.payouts_enabled,
    details_submitted: account&.details_submitted,
    requirements_disabled_reason: account&.requirements_disabled_reason,
    connect_updated_at: account&.connect_updated_at
  }.inspect)
'
```

`charges_enabled` と `payouts_enabled` が **true** でなければここで中止する。
KYC 未完了なら出品者に案内する: `https://connect.stripe.com/setup/e/acct_1UlkaxFYyVnmErv6/tyFW0K1FY4ga`

### 2.2 `account.updated` が届いているか

```bash
bin/rails runner '
  StripeWebhookEvent.where(event_type: "account.updated").order(:id).last(5).each do |e|
    puts [e.event_id, e.status, e.processed_at].join(" ")
  end
'
```

### 2.3 対象取引の金額・状態・送金予定

`42` / `1` は対象の `transaction_id` と `community_id` に置き換える。

```bash
bin/rails runner '
  tx = Transaction.find(42)
  payment = StripePayment.find_by(transaction_id: tx.id, community_id: 1)
  puts({
    transaction_id: tx.id, state: tx.current_state, payment_gateway: tx.payment_gateway,
    unit_price: tx.unit_price.format, commission: tx.commission.format,
    listing_quantity: tx.listing_quantity, buyer_commission: tx.buyer_commission.format
  }.inspect)
  puts({
    status: payment&.status, sum_cents: payment&.sum_cents,
    commission_cents: payment&.commission_cents, subtotal_cents: payment&.subtotal_cents,
    available_on: payment&.available_on, stripe_charge_id: payment&.stripe_charge_id,
    stripe_transfer_id: payment&.stripe_transfer_id, transfered_at: payment&.transfered_at,
    dispute_status: payment&.dispute_status, disputed_at: payment&.disputed_at,
    payout_blocked_at: payment&.payout_blocked_at,
    payout_blocked_reason: payment&.payout_blocked_reason,
    payout_failed_at: payment&.payout_failed_at, payout_error: payment&.payout_error
  }.inspect)
  puts "送金予定: #{StripeService::API::API.payments.payout_run_at(payment) || "即時"}"
'
```

確認すること:

- `status` が `paid`（未送金）、`stripe_transfer_id` が空
- `dispute_status` が空（まだ差し止めていない）
- 出品価格と手数料が想定どおり（例: 出品価格 ¥12,000・手数料 10% → 送金 ¥10,800）
- `payout_run_at` が「出品価格 − 手数料」を送れるだけの残高がプラットフォームに
  ある時刻か（destination は `available_on + 24h`）
- **最低価格 ¥1・最低手数料 ¥1** のため、価格が低すぎると手数料で消えて送金額が
  ¥0 になる。ドリルは ¥1,000 以上を推奨

### 2.4 オーナーに Stripe ダッシュボードで見てもらう項目

エージェントは Stripe API を叩かない（読み取りも不可）ので、次は画面で確認する。

| 見る場所 | 確認すること |
|---|---|
| Connect → 出品者アカウント | 「本人確認済み」「入金有効」、残高 |
| Payments → 対象チャージ | Transfer が 1 件だけか、金額が「出品価格 − 手数料」か |
| Payouts（プラットフォーム） | 対象日の Payout が 0 件であること（送金前） |
| Disputes | 対象チャージに本物の dispute が付いていないこと |

---

## 3. 手順（KYC 完了後、1 回だけ）

`STEP=status` は読み取りのみ。`block` / `resume` は `CONFIRM=1` がないと dry-run
（予告だけ）で止まる。**block を実行したら必ず resume まで進める**（block のまま
放置するとその取引の送金は永久に止まる）。

### 3.1 差し止めを確認する

```bash
# 予告（何も書き換えない）
STEP=block bin/rails 'lamprey:stripe:payout:drill[42,1]'

# 実行: dispute.created を流し、送金予定日のジョブを実行して差し止めを記録する
STEP=block CONFIRM=1 bin/rails 'lamprey:stripe:payout:drill[42,1]'
```

期待する結果:

- 出力に `差し止め: payout_blocked_at=... reason="チャージバック対応中（needs_response）..."`
- `status=paid`、`stripe_transfer_id` が空のまま（**資金は動かない**）

```bash
# 一覧に出る（これが #177 の完了条件の 1 つ）
bin/rails lamprey:stripe:payout:status
```

### 3.2 勝訴させて再開する

```bash
# 予告
STEP=resume CONFIRM=1 bin/rails 'lamprey:stripe:payout:drill[42,1]'

# 実行: dispute.closed(won) を流し、再開ジョブを 1 件だけ積む
STEP=resume CONFIRM=1 bin/rails 'lamprey:stripe:payout:drill[42,1]'
```

期待する結果:

- `再開ジョブの予定: <run_at>`（`available_on + 24h`）
- `stripe_payments.payout_blocked_at` が消える
- この時点では送金していない（`RUN_NOW=1` を付けていないため）

### 3.3 送金を実行する

送金予定時刻を過ぎている場合は、その場で実行して結果を見る。

```bash
STEP=resume CONFIRM=1 RUN_NOW=1 bin/rails 'lamprey:stripe:payout:drill[42,1]'
```

送金予定時刻より前だと Stripe が `balance_insufficient` を返すことがある（その場合
は `payout_error` が残る）。予定時刻まで待てるなら 3.2 で積んだジョブに任せ、
`bin/rails lamprey:stripe:payout:status` で消えるのを待つ。

期待する結果:

- 出力に `送金: status=transfered stripe_transfer_id="po_..." transfered_at=...`
- `bin/rails lamprey:stripe:payout:status` が「差し止め・失敗中の送金はありません」

### 3.4 二重送金しないことを確認する

```bash
# 1) 同じ勝訴イベントをもう一度流してもジョブは積まれない
STEP=resume CONFIRM=1 bin/rails 'lamprey:stripe:payout:drill[42,1]'
#    → 「送金済み・キャンセル済みの支払いです」で中止（新しいジョブは積まれない）

# 2) 手動の再実行も何もしない
CONFIRM=1 bin/rails 'lamprey:stripe:payout:retry[42,1]'
#    → 「送金済み・キャンセル済みのため何もしません」

# 3) Stripe ダッシュボードで、対象チャージの Transfer / Payout が 1 件だけか
#    （金額が「出品価格 − 手数料」と一致するか）
```

---

## 4. 失敗したときの切り戻し

### 送金したくないと判断した（block の後）

`STEP=resume` を実行しなければ、`payout_blocked_at` が残る限り送金されない。
ブロックを解除したいだけなら、積まれたジョブを消す（resume 後に撤回する場合）。

```bash
# 積まれている再開ジョブを確認（読み取り）
bin/rails runner '
  Delayed::Job.where(failed_at: nil).where("handler LIKE ?", "%StripePayoutJob%").each do |job|
    payload = job.payload_object
    puts [job.id, job.run_at, payload.transaction_id, payload.community_id].join(" ")
  end
'

# 特定のジョブだけ取り消す（上の一覧で id を確認してから）
bin/rails runner 'Delayed::Job.find(123).destroy'
```

### 送金が失敗した（`payout_error` がある）

```bash
bin/rails lamprey:stripe:payout:status            # payout_failed_at / payout_error を確認
CONFIRM=1 bin/rails 'lamprey:stripe:payout:retry[42,1]'
```

- `balance_insufficient` は残高待ち。時刻をおいて再実行する
- **idempotency key は 24 時間で失効する**。Stripe 側で成功したのに DB 更新だけ
  失敗した可能性があるときは、再実行の前に Stripe ダッシュボードで Payout の有無
  を確認する（二重送金を避ける）
- 同じ 24 時間以内の再実行は、Stripe が同じエラーを返すことがある。原因を直して
  から実行する

### ドリルを誤った取引に対して実行した

`dispute_status` が付いて送金が止まる（安全側）。`STEP=resume` を流せば戻る。
不要な `payout_blocked_at` が残っている場合は 3.2 の resume で解消する。

---

## 5. 記録する実測値

Issue #177 にコメントし、#175 にも転記する。

| 項目 | 例 |
|---|---|
| 実施日時（開始・終了） | 2026-01-15 14:00 JST 〜 14:20 |
| 対象 | `transaction_id=42` / `community_id=1` / 出品者 `seller177` |
| 金額 | 出品価格 ¥12,000 / 手数料 ¥1,200 / 送金 ¥10,800 |
| Stripe オブジェクト | `stripe_charge_id=ch_...` / `stripe_transfer_id=po_...` / Transfer `tr_...` |
| 差し止め | `payout_blocked_at`、`payout_blocked_reason`、合成イベント ID（`evt_drill_177_block_*`） |
| 再開 | 積まれた `delayed_jobs.id` と `run_at`、勝訴イベント ID（`evt_drill_177_resume_*`） |
| 結果 | `transfered_at`、`payout_error`（あれば）、`lamprey:stripe:payout:status` の出力 |
| 二重送金の確認 | Transfer / Payout が各 1 件、再実行で増えないこと |

---

## 6. オーナーの承認が必要な事項

1. **本番で実際に資金移動が起きる**（送金額は「出品価格 − 手数料」1 回分）
2. 出品者 `seller177` の KYC 完了（`payouts_enabled = true`）
3. ドリル専用の少額取引（¥1,000 程度の自己購入）を 1 件作ってよいか
4. 実施日時（送金予定時刻を過ぎていること）
5. Stripe ダッシュボードの残高・Payout・Transfer の確認（エージェントは API を叩かない）
