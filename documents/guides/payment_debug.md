# 決済デバッグ手順（**廃止**: Freemius 用だった）

> **このドキュメントは廃止された（Issue #180 / 2026-12）。**
> ここに書かれていた `lamprey:debug:payment` は Freemius API に依存していたため
> 撤去した（`lib/tasks/lamprey_payment_debug.rake` を削除）。課金は Stripe に
> 統一済み（Issue #168）。
>
> 現行の切り分けは以下を参照する。
>
> - チャージが反映されない:
>   [wallet_topup_stripe_checkout.md](./wallet_topup_stripe_checkout.md)
>   （Webhook `checkout.session.completed` → `Wallet#topup!` の経路）
> - 返金・チャージバック:
>   [stripe_refund_operations.md](./stripe_refund_operations.md)
> - Stripe 側の生ログ: Stripe Dashboard → Developers → Events / Webhooks
> - アプリ側の受信記録: `stripe_webhook_events` テーブル（event_id で冪等化）

## 旧: 手順（現在は実行不可）

旧手順は `bin/rails 'lamprey:debug:payment[<payment_id>]'` で Freemius 側の決済・
plan・ローカルのウォレットを突き合わせていた。タスクごと削除したため、
コマンドは存在しない。

## 残っている調査手段

- `credit_transactions` の metadata（`stripe_payment_id`）で加算記録を照会する
- `wallet_topup_attempts` の `status`（`pending` / `paid` / `expired`）を見る
- `stripe_webhook_events` の受信履歴を見る
