# Freemius 本番決済 環境変数対応表・運用手順（**廃止**）

> **このドキュメントは廃止された（Issue #180 / 2026-12）。**
> 課金は Stripe に統一済み（Issue #168）。Freemius のコード（Webhook・
> リターンページ・API クライアント・固定額プラン定義）は撤去されており、
> ここに書かれていた手順は**実行してはいけない**（環境変数を入れても何も
> 動かない）。現行の課金は以下を参照する。
>
> - ウォレットチャージ（任意額・Stripe Checkout）:
>   [wallet_topup_stripe_checkout.md](./wallet_topup_stripe_checkout.md)
> - 月額プラン（Stripe Billing）:
>   [monthly_plans_stripe_billing.md](./monthly_plans_stripe_billing.md)
> - 返金・チャージバック: [stripe_refund_operations.md](./stripe_refund_operations.md)
>
> 以下は当時の記録（履歴）。読み物としてのみ残す。

## 旧: 対応表（現在は無効）

旧構成では次の環境変数を使っていた。いずれも `.env.example` から削除済みで、
コードからの参照も無い。

- `PRODUCT_ID` / `FREEMIUS_PRODUCT_ID`
- `PRODUCT_SECRET_KEY` / `FREEMIUS_WEBHOOK_SECRET`
- `API_BEARER_AUTHORIZATION_TOKEN` / `FREEMIUS_API_KEY`
- `FREEMIUS_API_BASE_URL`
- `FREEMIUS_TOPUP_PLAN_MAP`
- `FREEMIUS_JPY_USD_RATE` / `FREEMIUS_PLAN_PRICE_MAP` /
  `FREEMIUS_PRICE_TOLERANCE_PCT`

## 旧: 運用で行っていた作業（現在は不要）

1. Freemius Dashboard で Webhook（`POST /webhooks/freemius`）を登録する
2. Dashboard の Plans → Customization に成功リダイレクト（`/freemius/return`）
   を設定する
3. `.env` に上記のキーを投入し、`FreemiusClient.configured?` が true になることを
   確認する

撤去後はエンドポイント自体が存在しない（`/webhooks/freemius` と
`/freemius/return` は 404）。**Freemius 側の Webhook 送信先は停止・削除する**
（外部設定の変更は Issue #180 のデプロイ作業として親 Issue が行う）。
