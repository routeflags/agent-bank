# Stripe 返金の運用ガイド（Issue #172）

Lamprey の決済は Stripe Connect の **destination charges**（プラットフォームが
決済を受け、取引完了後に出品者へ送金）です。この文書は返金を実行・確認する
担当者向けの手順です。

## 1. 管理画面から返金する

1. 管理画面 → 取引管理 → 対象取引の詳細を開く
2. ステータスに応じてボタンが変わる

| 取引状態 | ボタン | 動作 |
|---|---|---|
| `confirmed`（取引完了） | 「返金する…」 | Stripe で返金し、取引を `refunded` にする |
| `paid`（支払済・未完了） | 「返金する…」 | 同上 |
| `disputed`（紛争） | 「返金する…」（チャージバック決着後）/「払い戻しとしてマーク…」 | 決着前は Stripe が返金を拒否するため、後者（状態遷移のみ）だけ |
| PayPal など Stripe 以外 | 「払い戻しとしてマーク…」 | Stripe は呼ばず状態だけ変える（返金は PayPal 側で行う） |

3. モーダルで返金額と理由を入力する
   - **返金額を空欄にすると返金可能額を全額**返金する
   - 金額を指定すると部分返金になる（数字のみ。`1,200` のようなカンマはエラー）
   - 「出品者への送金済み分を取り戻す」は既定で ON。送金済みでも出品者の Stripe
     残高から回収する
4. 実行後、取引詳細の「返金履歴」に金額・理由・実施者・状態が残る

## 2. 失敗したとき

| エラー | 意味・対応 |
|---|---|
| `balance_insufficient` | 出品者の Stripe 残高不足で回収できなかった。残高を確認して再実行するか、「出品者への送金済み分を取り戻す」を OFF にしてプラットフォーム負担で返金する |
| `refund_disputed_payment` 相当（未決着の紛争） | Stripe は紛争中のチャージを返金できない。Stripe ダッシュボードで紛争を決着させる |
| 「既に全額返金済みです」 | 二重返金の防止。何もしない |
| 「前回の返金が処理中です」 | Stripe が `pending` を返している。Stripe ダッシュボードで成否を確認する |

失敗した返金も `stripe_refunds` に `failed`（エラーコード・メッセージ付き）で残る。

## 3. CLI からの確認・再実行

```bash
# 失敗・中断した返金の一覧
bin/rails lamprey:stripe:refund:status

# 特定取引の支払い・返金状況
bin/rails 'lamprey:stripe:refund:show[42,1]'

# 返金（既定は dry-run）
bin/rails 'lamprey:stripe:refund:run[42,1,500,購入者の申告]'
CONFIRM=1 bin/rails 'lamprey:stripe:refund:run[42,1,500,購入者の申告]'

# 出品者から取り戻さずに返金する（プラットフォーム負担）
REVERSE_TRANSFER=0 CONFIRM=1 bin/rails 'lamprey:stripe:refund:run[42,1,,]'
```

## 4. 送金への影響

- **全額返金** → 出品者への送金は行わない（送る残額がない）
- **部分返金** → Stripe が Transfer を返金額に比例して逆転し、**残額だけ**を送金する
- **出品者から取り戻さずに返金** → 残額を送金するとプラットフォームが二重負担になるため送金しない
- 送金が差し止められた取引は `bin/rails lamprey:stripe:payout:status` で確認できる
  （全額返金・取り戻しなし返金は終端なので一覧には出ない）

## 5. データの見方

- `stripe_payments.refunded_amount_cents`: 累計返金額（部分返金は合算）
- `stripe_payments.refunded_at`: 最初に返金された日時
- `stripe_refunds`: 1 回の返金要求 = 1 行（`status` / `amount_cents` / `reason` /
  `executed_by_id` / `executed_from` / `reverse_transfer` / エラー）
- Stripe ダッシュボードで作成した返金も、Webhook `charge.refunded` で
  累計返金額に反映される（`stripe_refunds` には行を作らない）
