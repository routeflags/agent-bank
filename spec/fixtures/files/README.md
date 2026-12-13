# 請求 CSV の fixture（Issue #122 の突合 E2E）

`lamprey:billing:reconcile` に食わせる「実運用に近い」請求 CSV。
どれも OpenAI の管理画面から落とした値を、`lamprey:billing:invoice_template`
の列に転記した形にしてある（正式な列名は下）。

## 列の意味

| 列 | 単位 | 意味 |
|---|---|---|
| `期間` | `YYYY-MM` または `YYYY-MM-DD..YYYY-MM-DD` | OpenAI の請求は UTC の暦月。中間集計なら半開区間でよい |
| `モデル` | — | OpenAI 側の表記（`gpt-4.1-2025-04-14`）。`ai_models.model_id` に前方一致で解決する。空にすると「合計（手入力）」 |
| `input_tokens` | トークン | 入力（`prompt_tokens`）の合計。空でもよい（金額だけ突合する） |
| `output_tokens` | トークン | 出力（`completion_tokens`）の合計。空でもよい |
| `実請求額` | **USD** | 実際に請求された金額。`$` とカンマは付いたままでよい（`$1,234.56`）。円建てはエラー |

英語の見出し（`period` / `model` / `input tokens` / `output tokens` /
`実請求額`）も読む。BOM 付きでもよい（`BillingInvoiceReconciliation::HEADER_ALIASES`）。

## 各ファイル

| ファイル | 期待する結果 |
|---|---|
| `openai_invoice_sample.csv` | 一致（gpt-4.1 は一致、gpt-4o-mini は +4.2% でしきい値内） |
| `openai_invoice_over_threshold.csv` | 差異大（gpt-4.1 を半期で分けた 2 行。合計 +50%） |
| `openai_invoice_missing_amount.csv` | 列欠損（`total_cost_usd` は `実請求額` ではない → ParseError） |
| `openai_invoice_unknown_model.csv` | 未知モデル（`gpt-5-preview-*` は `ai_models` に無い → 見積りなし） |

金額とトークン数は、`spec/tasks/lamprey_billing_spec.rb` が同じ期間に作る
`usage_records`（gpt-4.1 を 10/05 と 10/20、gpt-4o-mini を 10/25）に合わせてある。
fixture を変えるときは spec の `record_invoice_usage` も合わせること。
