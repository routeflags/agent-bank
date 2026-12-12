# 課金の実測校正（usage_records ↔ OpenAI 実請求）

- 対象: Issue #122（突合の道具・手順）、#94（原価の小数化）、#99（E2E 実測）
- 関連: `documents/plans/dev/20261212_monthly_plan_pricing.md`（#188 の原価分析）
- 道具: `lib/tasks/lamprey_billing.rake`、`app/services/billing_usage_report.rb`、
  `app/services/billing_invoice_reconciliation.rb`、`app/services/billing_plan_margin.rb`

## 1. 何を突合するのか

| 列 | 単位 | 意味 |
|---|---|---|
| `usage_records.input_tokens` / `output_tokens` | トークン | プロバイダーが返した `usage`（`prompt_tokens` / `completion_tokens`） |
| `usage_records.cost_cents` | **USD セント** | `ai_models.cost_per_1k_*`（USD / 1,000 トークン）から計算した原価 |
| `usage_records.charge_cents` | **円** | 利用者への請求額（出品単価 円 / 100 万トークン × トークン数） |

突合するのは **`cost_cents`（原価）と OpenAI の実請求**。どちらも USD なので
為替は挟まない。`charge_cents` は売上側で、原価の突合対象ではない
（原価率の分析は §6 と #188 の計画書）。

## 2. 見積りの前提（見直すときに読む）

- 記録されるトークン数は **プロバイダーの申告値**。`PersonaExecutorJob` の
  `ESTIMATED_TOKENS_PER_CHAR = 1.0` / `INPUT_OVERHEAD_TOKENS_PER_MESSAGE = 4`
  （`app/jobs/persona_executor_job.rb:46-48`）は **生成前の残高クリップ用の
  見積り**で、課金・請求には使われない。つまりこの 2 つの係数は実請求との
  ズレの原因にはならない（残高の見積りが外れるだけ）。
- ストリーミングでは `stream_options.include_usage: true` を送り、最後の
  チャンクの `usage` を保存する（`app/services/ai/open_ai_adapter.rb`）。
  `usage` が欠けた場合だけ出力文字数からの推定にフォールバックし、その行は
  `input_tokens = 0` になる。**この行があれば実請求の方が大きくなる。**
- `cost_cents` は 1 実行ごとに小数 2 桁で丸める。集計時は「合計トークン数 ×
  単価」で計算し直す（`AiModel#cost_cents` を共用）。突合ツールはこの
  再計算値を使う。

### 保存値が 0 の行がある理由

#94 で `cost_cents` を integer → decimal(14,2) に変える前は、1 実行 1 セント
未満の原価が `to_i` で 0 に潰れていた。本番にはその時期の行が残っており、
`cost_cents` の合計は 0.00 になる（2026-10 時点の実測）。**保存値ではなく
再計算値を見ること。** ツールは保存値と再計算値の両方を出し、差があれば
「保存値 cost_cents の合計が再計算値より少ない」と注記する。

## 3. 手順

### 3.1 単価表が OpenAI の現行価格と合っているか確認する

`ai_models.cost_per_1k_input/output` は USD / 1,000 トークン。
OpenAI の価格表（USD / 100 万トークン）を 1,000 で割った値と一致するはず。

| model_id | cost_per_1k_input | cost_per_1k_output | OpenAI の公表値（/1M） |
|---|---|---|---|
| gpt-4.1 | 0.002 | 0.008 | $2.00 / $8.00 |
| gpt-4.1-mini | 0.0004 | 0.0016 | $0.40 / $1.60 |
| gpt-4.1-nano | 0.0001 | 0.0004 | $0.10 / $0.40 |
| gpt-4o | 0.0025 | 0.01 | $2.50 / $10.00 |
| gpt-4o-mini | 0.00015 | 0.0006 | $0.15 / $0.60 |
| o3 | 0.01 | 0.04 | $10.00 / $40.00 |
| o4-mini | 0.0011 | 0.0044 | $1.10 / $4.40 |

値下げがあった場合は管理画面（または `ai_models`）を先に直す。単価表が古いと
**見積りだけが上振れする**（過去の行の再計算値も一緒に動く点に注意）。

### 3.2 期間を決める

OpenAI の請求は UTC の暦月。`usage_records.created_at` も UTC。
月初〜月末で揃える。

```text
2026-10-01 〜 2026-10-31   （= from=2026-10-01, to=2026-10-31）
```

### 3.3 利用記録を集計する（読み取り専用）

```bash
# 本番: 集計はコンテナの中で実行し、CSV だけをホストへ持ち帰る。
ssh ubuntu@153.126.189.79 \
  "sudo -n docker compose -f /opt/agent-bank/compose.production.yaml exec -T \
   -e OUT=/tmp/usage_2026-10.csv web \
   bin/rails 'lamprey:billing:usage_export[2026-10-01,2026-10-31]'"
ssh ubuntu@153.126.189.79 \
  "sudo -n docker compose -f /opt/agent-bank/compose.production.yaml exec -T \
   web cat /tmp/usage_2026-10.csv" > usage_2026-10.csv

# 開発環境ならそのまま標準出力（dry-run）。OUT= を付けたときだけファイルに書く。
bin/rails 'lamprey:billing:usage_export[2026-10-01,2026-10-31]'
OUT=tmp/usage_2026-10.csv bin/rails 'lamprey:billing:usage_export[2026-10-01,2026-10-31]'
```

`OUT` を付けずにリダイレクトすると、サマリ（テキスト）と CSV が混ざる。
CSV が必要なときは `OUT=` を使う。

出力:

1. サマリ（実行数 / トークン / 原価 USD / 請求 円、モデル別の内訳）
2. CSV（`日付, モデル, 実行数, input_tokens, output_tokens, 原価_usd_cents, 請求額_jpy`）

CSV は「日 × モデル」の粒度。ピボットすればモデル別・日別のどちらにもなる。

### 3.4 OpenAI の請求を書き出す

1. <https://platform.openai.com/usage>（Usage）で期間を指定し、`Costs` を
   エクスポートする（USD の金額）。モデル別の内訳が要るときは `Usage` の
   トークン数も一緒に控える。
2. `lamprey:billing:invoice_template` で雛形を作り、金額を転記する
   （モデルの行は `usage_records` から自動で埋まる）。

```bash
bin/rails 'lamprey:billing:invoice_template[2026-10-01,2026-10-31]'
```

雛形（`実請求額` は **USD**）:

```csv
期間,モデル,input_tokens,output_tokens,実請求額
2026-10-01..2026-10-31,gpt-4.1,4723,1166,0.0188
2026-10-01..2026-10-31,gpt-4o-mini,1963,875,0.0008
```

- モデル名は OpenAI 側の表記（`gpt-4.1-2025-04-14`）でよい。`ai_models.model_id`
  と完全一致 → 前方一致（`model_id-`）の順に解決し、複数候補があれば
  **最も長い `model_id`** を採る（`gpt-4o` / `gpt-4o-mini` の取り違え防止）。
- `モデル` を空にした 1 行だけでもよい（管理画面の合計額だけを突合する
  場合）。その行は「合計（手入力）」として合計で比較する。
- `input_tokens` / `output_tokens` は任意。入れると**トークン段階でのズレ**も
  出るので、原因の切り分けが速い。
- 空の金額・円建ての金額（`円` / `¥`）は行番号付きでエラーになる（黙って
  読み飛ばさない）。

### 3.5 突合する

```bash
# 本番（請求 CSV は標準入力で渡す。コンテナにファイルを置かなくてよい）
ssh ubuntu@153.126.189.79 \
  "sudo -n docker compose -f /opt/agent-bank/compose.production.yaml exec -T web \
   bin/rails 'lamprey:billing:reconcile[2026-10-01,2026-10-31,-]'" < invoice_2026-10.csv

# ローカル
bin/rails 'lamprey:billing:reconcile[2026-10-01,2026-10-31,tmp/invoice_2026-10.csv]'
# 閾値を変える
THRESHOLD_PCT=5 bin/rails 'lamprey:billing:reconcile[...]'
```

出力:

```text
[lamprey:billing:reconcile] 期間 2026-10-01 〜 2026-10-31（UTC） / 閾値 ±10% / 通貨 USD
  対象 / 見積り(USD) / 実請求(USD) / 差分率 / 判定
  OpenAI/gpt-4.1 / 0.0188 / 0.0180 / +4.4% / 一致
  ---
  合計 / 0.0188 / 0.0180 / +4.4% / 一致
  ※ 合計: トークン 見積り in 4,723 / out 1,166、実請求 in 4,723 / out 1,166
  すべて閾値内です
```

差分率は `(見積り − 実請求) / 実請求`。正なら見積り過大、負なら過少。

判定は 4 種類。

| 判定 | 意味 |
|---|---|
| 一致 | 差が閾値以内（既定 ±10%） |
| 差異大 | 差が閾値を超えた。§4 の切り分けへ |
| 実請求なし | `usage_records` にあるが請求 CSV に行が無い（期間の取り違え、モデル名の未解決） |
| 見積りなし | 請求 CSV にあるが `usage_records`/`ai_models` に無い（未登録モデル、期間外） |

## 4. 差分が出たときの見直し方

差分の大きさより**符号とトークンの有無**で切り分ける。

1. **トークンがずれている**（`※ トークン 見積り in/out … 実請求 in/out …`）
   - 実請求 > 記録: 記録できていない実行がある。`usage` 欠落のフォールバック
     （`input_tokens = 0`）の行、タイムアウト後にプロバイダー側だけ課金された
     実行、別プロジェクト/別キーでの利用を疑う。
   - 記録 > 実請求: 二重記録（同じ実行で 2 行）、`chat_messages` と
     `usage_records` の対応の取り違えを疑う。
2. **トークンは合うが金額がずれる**
   - 見積り > 実請求: `ai_models` の単価が高い（値下げ未反映）、または
     **プロンプトキャッシュ**。キャッシュされた入力は割引価格で課金されるが、
     `prompt_tokens` には含まれるため、こちらの見積りは定価で数えてしまう。
     キャッシュが効いている期間は数 % の上振れが正常。
   - 見積り < 実請求: 単価が安すぎる（値上げ未反映）、または割引のない
     入出力（`o3` などの reasoning 系は出力単価が高い）。
3. **モデル名が解決できていない**（判定「見積りなし」で生のモデル名が出る）
   - OpenAI 側の新しいモデル名が `ai_models` に無い。管理画面で追加する。
4. 以上のどれでもない 1〜2% の差は、1 実行ごとの小数 2 桁丸めと、集計後に
   丸める当ツールの差で説明できる（本番の 1 実行あたりの原価は 1 セント未満
   がほとんどで、`cost_cents` の保存値は丸め誤差を多く含む）。

見直しの後、単価表を直したら、その月の突合を再実行して閾値内に戻ることを
確認する（過去の見積りは遡って変わらないので、当月以降で確認する）。

## 5. 閾値の考え方

- 既定は **±10%**（`THRESHOLD_PCT`）。根拠:
  - 当月の原価は数円〜数十円の規模で、1 回の実行の丸め（最大 0.005 USD セント）
    でも相対差が数 % 出る。±5% で回すと常に警報が出て形骸化する。
  - 一方、単価表の取り違え（10 倍・100 倍）やモデルの入れ替えは 10% を
    はるかに超える。±10% でも検出力は落ちない。
- **±5% で見たいとき**は `THRESHOLD_PCT=5`。Issue #122 の受入条件（±5%）を
  確認する場合はこちらを使い、超えた分は §4 の説明を Issue に残す。
- 金額が小さいうちは率が暴れるので、**トークンの突合を主、金額を従**に見る。

## 6. 原価率（#188）を見たいとき

```bash
bin/rails 'lamprey:billing:effective_cost[2026-10-01,2026-10-31]'
USD_JPY_RATE=150 UNIT_PRICE=1000 bin/rails 'lamprey:billing:effective_cost[...]'

# プランごとの損益・上限付与率・損益分岐（消費率）
COMMISSION_PCT=0 PAYMENT_FEE_PCT=3.6 USD_JPY_RATE=150 UNIT_PRICE=1000 \
  bin/rails 'lamprey:billing:plan_margins[2026-10-01,2026-10-31]'
```

- `原価(円)` は為替（`USD_JPY_RATE`、既定 150）で換算した実測原価。
- `1クレジット原価` は **出品単価に対する原価の比**（1 クレジット = 1 円）。
  過去の `charge_cents` に依存しないので、#94 以前の 0 円請求や外れ値の
  影響を受けない。プランの損益はこちらで見る。
- `UNIT_PRICE` を省略すると、価格が設定された出品の最頻値を代表値に使う。
- `plan_margins` は「付与クレジットを全部使った場合」の損益と、
  **付与クレジットの何割を使うと赤字になるか**（損益分岐の消費率）を出す。
  1 回あたりの平均トークンはその期間の実測値で割った目安。

### 6.1 原価分析の前提を上書きする（`plan_margins`）

| 環境変数 | 既定 | 意味 |
|---|---|---|
| `USD_JPY_RATE` | 150 | 為替（円/USD） |
| `UNIT_PRICE` | 出品の最頻値 | 出品単価（円/100 万トークン） |
| `COMMISSION_PCT` | プラン行の community の `payment_settings` | プラットフォーム手数料率（%）。**消費時に実際に使われるのは購入者の community の設定**なので、プラン行の community とずれている間はこちらで実効値を渡す |
| `PAYMENT_FEE_PCT` | 0（未考慮） | 決済手数料率（%）。現金収支からのみ引く（売上 − 原価の粗利は変わらない） |

本番は `COMMISSION_PCT` が必須（プラン行が community 1、実効値は community 6 の
0%）。このずれと、それによる上限付与率の差は
`documents/plans/dev/20261212_monthly_plan_pricing.md` §11 にまとめてある。

## 7. 注意

- 突合・分析のツールは **SELECT のみ**。セッションを `READ ONLY` にして実行し、
  終了時に戻す（`LampreyBilling.read_only`）。例外は下の §8（明示的に `APPLY=1`
  を渡したときだけ書き換えるバックフィル）。
- API キー・請求 CSV そのものは**リポジトリに置かない**（`.env` も触らない）。
  集計値（トークン数・金額）だけを Issue に書く。
- 突合の結果は Issue #122 に、原価率の結果は #188 に残す。

## 8. 保存済み `cost_cents` の扱い（Issue #196）

`usage_records.cost_cents` は**行の作成時点の単価**で保存する。単価を後から
変えても過去の行は遡及しない（会計の一貫性を優先する）。

ただし #94 より前は `to_i` の切り捨てで 1 実行 1 セント未満が 0 に潰れており、
本番 25 件（2026-10-12〜10-27）がすべて `0.00` だった。これは「原価が 0」ではなく
**欠損**なので、一度だけ再計算して埋める。

```bash
# dry-run（既定）。差分と合計だけ出す
bin/rails 'lamprey:billing:backfill_cost_cents[2026-10-01,2026-10-31]'

# 適用。metadata に再計算日時・使った単価・再計算前の値を残す（updated_at は触らない）
APPLY=1 bin/rails 'lamprey:billing:backfill_cost_cents[2026-10-01,2026-10-31]'
```

- 単価が未設定のモデルはスキップする（保存値を 0 に潰さない）。
- 突合（§3）と原価分析（§6）は元々「トークン数 × 現在の単価」で再計算している
  ため、バックフィルの前後で結論は変わらない。変わるのは**保存値に依存する
  監視**（逆ザヤ・日次集計）を足したときだけ。
