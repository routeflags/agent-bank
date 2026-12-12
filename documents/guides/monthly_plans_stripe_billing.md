# 月額プラン（Stripe Billing）運用ガイド — Issue #179

月額プランは「**継続課金でウォレットにクレジットを補充する**」仕組みです。
ペルソナごとの利用枠ではありません。契約者は**どのペルソナでも**使えます
（利用時の消費は従来どおりウォレット残高から）。

- 対象 Issue: routeflags/agent-bank #179
- 関連: #168（課金の Stripe 統一）, #171（Webhook 基盤）, #178（任意額チャージ）

## 1. 全体の流れ

```
管理画面でプラン作成（/admin/payment-system/monthly-plans）
  └─ Stripe Product / Price を作成（できない場合は Price ID を手入力）
        │
会員が /monthly-plans で「このプランを契約する」
  └─ Stripe Checkout（mode: subscription）
        │
        ├─ customer.subscription.created → 契約行を作る
        └─ invoice.paid                   → 請求額 × 付与率をウォレットに加算
```

決済の**確定は Webhook だけ**が行います（リダイレクトでは加算しません）。

## 2. 付与額の計算

```
付与クレジット = floor(請求額（amount_paid, 円） × 付与率（%） / 100)
```

- 通貨は JPY（ゼロ小数通貨）。`price_cents` = Stripe の `unit_amount` = 円。
- 切り捨て（floor）: 1 円でも多く付与すると台帳と入金がずれるため。
- **プラン定額ではなく実請求額**を使う。日割り・値引き・値上げでも「支払った額に
  見合うクレジット」になる。`amount_paid == 0`（クーポン等）は付与しない。
- **付与率は契約時にスナップショット**される（`user_plan_subscriptions.credit_rate_percent`）。
  管理画面でプランを編集しても、既存契約者の付与率は遡って変わらない。

## 3. 初期プラン（仮値）

`lib/tasks/lamprey_monthly_plans.rake` に**叩き台**があります。

| 月額 | 付与率 | 毎月の付与クレジット |
|---|---|---|
| 1,000 円 | 110% | 1,100 |
| 3,000 円 | 120% | 3,600 |
| 10,000 円 | 130% | 13,000 |

```bash
bin/rails 'lamprey:plans:seed_defaults[1]'   # community_id=1
```

> **この 3 つは仮値**です。正式な価格・付与率は管理画面で決めてください。
> 作成後は Stripe の Price ID を入れる必要があります（下記）。

## 4. Stripe Product / Price の作り方

管理画面の「Stripe に作成」を押すと、Product（`prod_*`）と月額 Price
（`price_*`、`recurring.interval=month`）を作り、プランに保存します。

**制限キー（`rk_live_`）で Products / Prices の書き込み権限が無い場合**は、
`Stripe::PermissionError` を捕捉してエラーを表示し、プラン行はそのまま残ります。
その場合はダッシュボードで Price を作り、`Stripe Price ID` に**手入力**して
保存してください（逃げ道として常設）。

注意点:

- Stripe の Price は**不変**（`unit_amount` を後から変更できない）。価格を変える
  ときは「Stripe に作成」で**新しい Price** を作り、`stripe_price_id` を差し替える。
  既存契約者は旧 Price のまま課金が続く（Stripe の仕様）。
- アプリ側の `price_cents` と Stripe の `unit_amount` は二重管理。**両方**直すこと。

## 5. Webhook の設定

エンドポイント: `POST /webhooks/stripe`（署名検証は `STRIPE_WEBHOOK_SECRET`）。

購読が必要なイベント:

| イベント | 用途 |
|---|---|
| `customer.subscription.created` | 契約行の作成 |
| `customer.subscription.updated` | 状態・期間・`cancel_at_period_end` の同期 |
| `customer.subscription.deleted` | 解約（`canceled`） |
| `invoice.paid` | **クレジット付与** |
| `invoice.payment_succeeded` | 同上（旧 API 互換。冪等なので二重付与しない） |
| `invoice.payment_action_required` | **3DS（SCA）の追加認証をメールで案内**（#153） |
| `invoice.payment_failed` | `past_due` へ |

**エンドポイントの API バージョンは固定してください**（推奨: `2024-06-20`）。
2025 系の API では `invoice.subscription` が
`invoice.parent.subscription_details.subscription` に移ります。実装は両方を
読む互換ヘルパーを持っていますが、挙動を固定するためバージョン指定を推奨します。

コネクテッドアカウント由来の `checkout.session.*` / `invoice.*` /
`customer.subscription.*` は無視します（プラットフォームの入金だけを加算する）。

## 6. 冪等化（二重課金・二重付与を防ぐ）

| 層 | キー | 防ぐもの |
|---|---|---|
| 1 | `stripe_webhook_events.event_id` | 同じイベントの再送 |
| 2 | `credit_transactions.metadata.stripe_payment_id = invoice.id` | 同じ請求での二重加算 |
| 3 | `user_plan_subscriptions.stripe_subscription_id` UNIQUE | 同じサブスクの重複行 |

加えて Checkout 作成時に「継続中の契約があれば作らない」ガードがあります。

## 7. 状態遷移

`user_plan_subscriptions.status` が正（Statesman の履歴は監査用）。

| きっかけ | 遷移 |
|---|---|
| `customer.subscription.created`（active/trialing） | → active |
| `invoice.paid` | past_due → active（付与あり） |
| `invoice.payment_action_required` | **変えない**（認証待ち。付与なし。メールで案内） |
| `invoice.payment_failed` | → past_due（付与なし、`past_due_since` 記録） |
| `customer.subscription.updated` | Stripe の status に追従 |
| `customer.subscription.deleted` | → canceled |
| ダニング（3 日経過） | → canceled（`cancel_reason=dunning`） |

`canceled` は終端。遅れて届いた `past_due` 等では巻き戻りません。

### 7.1 更新課金で 3DS（SCA）の認証が要求されたとき（#153）

Stripe が `invoice.payment_action_required` を送ってきたら、**停止も `past_due` も
せず**、会員に認証 URL（`invoice.hosted_invoice_url`）をメールで案内します。

```
invoice.payment_action_required
  └ 状態は active のまま（付与もしない）
      └ MonthlyPlanMailer#payment_action_required（認証 URL を案内）
認証完了 → invoice.paid → クレジット付与（past_due なら active に戻る）
未認証のまま期限切れ → invoice.payment_failed → past_due → ダニング（3 日）
```

- 「支払えなかった」ではなく「本人の認証待ち」なので、即時に契約を止めない
  （認証すれば済んだ契約を失わない）。
- 最終的な停止は既存の `invoice.payment_failed` → ダニングに任せる（停止経路を
  2 つに増やさない）。
- メール送信に失敗しても Webhook は成功させる（状態を変えないため、通知 1 通の
  損失で済む）。
- 更新課金の 3DS は Stripe の既定（`automatic`）で動く。方針の全体は
  `documents/guides/emv_3d_secure_stripe.md` を参照。

## 8. ダニング（支払い失敗 → 3 日で停止）

`invoice.payment_failed` で `past_due` にし、**3 日後**に停止します。

```bash
bin/rails 'lamprey:plans:dunning[1]'   # community_id を絞る場合
bin/rails 'lamprey:plans:dunning'      # 全コミュニティ
```

停止 = Stripe のサブスクリプションを即時解約 → `canceled`（`dunning`）→ メール通知。

> **定期実行の設定は運用タスクです。** このリポジトリに cron / scheduler は
> ありません。以下は例（毎日 4:00）。
>
> ```cron
> 0 4 * * * cd /path/to/app && RAILS_ENV=production bin/rails 'lamprey:plans:dunning' >> log/dunning.log 2>&1
> ```

Stripe 自身の再試行メールは別途届きます（Stripe の設定に依存）。アプリからの
通知は「停止した」タイミングの 1 通だけです。

## 9. 解約

会員は `/monthly-plans` から「期間末に解約する」を押せます
（`cancel_at_period_end=true`）。**日割り返金はしません**（特商法の表記と一致）。
「解約を取り消す」で予約を取り消せます。

## 10. 運用チェックリスト

- [ ] 管理画面でプランを有効化し、`stripe_price_id` が入っている
- [ ] Webhook のエンドポイント URL・シークレット・API バージョンを設定
- [ ] 上の 6 イベントを購読
- [ ] ダニングの cron を設定
- [ ] 価格を変えたら「Stripe に作成」で新 Price を作り、アプリ側も更新

## 11. 既知の制約

1. **返金・チャージバックではクレジットを戻さない**（`charge.refunded` は
   `stripe_payments` のみ更新）。返金した場合は台帳に残るので、必要なら手動で
   別途対応する。
2. Webhook が漏れた請求の復旧は手動: `CONFIRM=1 bin/rails 'lamprey:plans:credit_invoice[in_xxx,1]'`
   （`Wallet#topup!` が冪等なので何度でも安全）。
3. `invoice.paid` に metadata が無く契約行も無い場合は付与できない（ERROR ログ
   のみ）。管理画面で契約状況を確認し、2 の手順で補填する。
4. 二重契約の競合（同時に 2 つの Checkout を完了）は、2 件目の契約行を**作らない**
   ことで二重付与を防ぐ。この場合 2 件目は課金だけ発生するため、Stripe 側で
   サブスクリプションを解約し返金する（ERROR ログに `duplicate live plan
   subscription` が出る）。
5. 画面の HTML はサーバーサイド（HAML）。React のビルドは不要。
