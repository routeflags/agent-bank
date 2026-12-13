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
- 金額は `$1,234.56` の形（`$` とカンマ付き）でよい。`期間` は
  `2026-10`（暦月）でも `2026-10-01..2026-10-31`（範囲）でも読み、
  **期間が対象期間の外なら注記が出る**（期間の取り違えの検出）。
- 列名が違う（`cost_usd` など）と、**見つかった見出しを並べた 1 行のエラー**
  になる（スタックトレースは出ない）。`実請求額` にリネームすれば通る。
  ファイルが無いときも同じく 1 行で止まる（標準入力なら `-`）。

### 3.4.1 どの CSV を落とすか（画面と API）

OpenAI の管理画面はこれまでにも度々構成が変わっている。以下は画面の構成に
沿った経路だが、**このリポジトリの作業環境からは画面を確認していない**。
メニューが無い・列が違うときは API（下、項目 4）に切り替える。

**必要な権限**: Usage / Costs のエクスポートは**組織の Owner（管理者）**
でのみ可能。Member やプロジェクト限定のメンバーではメニューが出ない。
API で取る場合は **Admin API キー**（組織の管理用。通常の推論用キーとは
別物）が必要。どちらも無い場合はオーナーに依頼する（自分でキーを作らない）。

1. **Usage（トークン数）** — <https://platform.openai.com/usage>
   - 期間を対象月（UTC）に合わせる。`Group by: Model` にする。
   - 右上の `Export` → CSV。列は日付・モデル・入力/出力トークン・リクエスト数。
   - ここで取れるのは**トークン数**で、金額は入っていない。
2. **Costs（金額）** — 同じ画面の `Costs` タブ、または
   <https://platform.openai.com/settings/organization/billing/overview>
   - 期間を同じにする。`Export` → CSV。列は日付・line item・金額（USD）。
   - **モデル別の金額は出ない**（line item は `gpt-4.1` などのモデル単位に
     ならないことがある）。だから `実請求額` は「モデル別の Usage のトークン
     比で按分する」か、按分を避けるなら**モデルを空にした合計 1 行**として
     入れる（合計だけで突合する）。
3. **請求書（PDF）** — <https://platform.openai.com/settings/organization/billing/history>
   - 月次請求書の PDF。**CSV ではない**ので、金額は手で転記する。
     締め日がずれる（請求書は請求確定時点の集計）ので、日次の CSV と
     一致しないことがある。突合の正本は 1 か 2 の CSV を使う。
4. **API（画面が使えないとき）** — Admin API キーで取る。

   ```bash
   # トークン数（モデル別・日別）
   curl -s -H "Authorization: Bearer $OPENAI_ADMIN_KEY" \
     'https://api.openai.com/v1/organization/usage/completions?start_time=1790812800&bucket_width=1d&group_by=model' \
     | jq '.data[] | {start_time, results: [.results[] | {model, input_tokens, output_tokens}]}'

   # 金額（line item 別・日別）
   curl -s -H "Authorization: Bearer $OPENAI_ADMIN_KEY" \
     'https://api.openai.com/v1/organization/costs?start_time=1790812800&bucket_width=1d' \
     | jq '.data[] | {start_time, results: [.results[] | {amount, line_item}]}'
   ```

   `start_time` は UTC の Unix 秒。`$OPENAI_ADMIN_KEY` は**シェルの履歴と
   リポジトリに残さない**（`read -rs` で読む、`.env` は触らない）。

取得した CSV は**リポジトリに置かない**（`.gitignore` 済みの `tmp/` に置く）。
Issue には集計値（合計トークンと合計金額）だけを書く。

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
  請求 CSV: 2 行 / 期間 2026-10-01 〜 2026-10-31
  対象 / 見積り(USD) / 実請求(USD) / 差分率 / 判定
  OpenAI/gpt-4.1 / 0.0188 / 0.0180 / +4.4% / 一致
  ---
  合計 / 0.0188 / 0.0180 / +4.4% / 一致
  ※ 合計: トークン 見積り in 4,723 / out 1,166、実請求 in 4,723 / out 1,166
  すべて閾値内です
```

差が出たときは、その行の**請求 CSV の内訳**（行番号・期間）が続く。

```text
  OpenAI/gpt-4.1 / 0.6000 / 0.4000 / +50.0% / 差異大
  ---
  合計 / 0.6900 / 0.4900 / +40.8% / 差異大
  ● OpenAI/gpt-4.1（差異大）の請求 CSV の内訳
    CSV 2 行目 / 2026-10-01..2026-10-15 / 見積り 0.3600 / 実請求 0.2500 / +44.0%
    CSV 3 行目 / 2026-10-16..2026-10-31 / 見積り 0.2400 / 実請求 0.1500 / +60.0%
  ⚠ 閾値を超えた行があります（ai_models の単価と OpenAI の実単価を確認してください）
```

読み方:

- `請求 CSV: N 行 / 期間 …` は読み込んだ請求 CSV の行数と期間。**対象期間の
  外なら ※ で注記が出る**（期間の取り違え。集計はやり直さず、CSV を取り直す）。
- `●` の内訳は、モデル単位の見積りを請求 CSV の期間で割り直したもの。
  見積りは `usage_records` の日 × モデル集計から切るので、**どの期間が原因か**を
  期間の小さい行から順に見られる（`CSV N 行目` は請求 CSV の行番号）。
- 注記（`※`）は、対象 0 件・保存値の切り捨て・単価未設定・トークン列や期間列が
  空の行を列挙する。見積りが取れないセル（金額・トークン）は 0 ではなく `-` で出る。
  利用記録が 0 件の期間は、合計の見積りも `-`（見積りなし）になる（計算結果の 0
  を「差 -100%」と読ませない）。
- 結論は 3 種類。`⚠ 閾値を超えた行があります` / `⚠ 突合できていない行があります`
  （実請求なし・見積りなし。差が無くても**「すべて閾値内」とは言わない**）/ `す
べて閾値内です`。

差分率は `(見積り − 実請求) / 実請求`。正なら見積り過大、負なら過少。
見積りが無い行（`見積りなし`）は差分率を `-` にする。

判定は 4 種類。

| 判定 | 意味 |
|---|---|
| 一致 | 差が閾値以内（既定 ±10%） |
| 差異大 | 差が閾値を超えた。§4 の切り分けへ |
| 実請求なし | `usage_records` にあるが請求 CSV に行が無い（期間の取り違え、モデル名の未解決） |
| 見積りなし | 請求 CSV にあるが `usage_records`/`ai_models` に無い（未登録モデル、期間外） |

## 4. 差分が出たときの見直し方

まず出力の `●`（請求 CSV の内訳）を見る。**全期間で同じ率だけずれている**なら
単価表（またはキャッシュ割引）、**1 期間だけ大きくずれている**なら記録漏れ・
二重記録を疑う。以下はその上での切り分け。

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

## 9. 実データが来たときの手順（1 コマンド単位）

前提: 対象月を決める（UTC の暦月、§3.2）。先に §3.1 の単価表を確認する。
請求 CSV は**リポジトリに置かない**（`.gitignore` 済みの `tmp/` に置く）。

```bash
# 1. 見積りを集計する。まず対象 0 件でないことと、モデル名を目で見る
bin/rails 'lamprey:billing:usage_export[2026-10-01,2026-10-31]'

# 2. 請求 CSV の雛形をファイルに作る（OUT= を付けたときだけ書き込む）
OUT=tmp/billing/invoice_2026-10.csv \
  bin/rails 'lamprey:billing:invoice_template[2026-10-01,2026-10-31]'

# 3. 請求画面（§3.4.1）の金額を `実請求額` に転記する。
#    モデル別の金額が取れないときは、モデルを空にした合計 1 行にする
$EDITOR tmp/billing/invoice_2026-10.csv

# 4. 突合（既定の閾値 ±10%）
bin/rails 'lamprey:billing:reconcile[2026-10-01,2026-10-31,tmp/billing/invoice_2026-10.csv]'

# 5. Issue #122 の受入条件（±5%）で確認
THRESHOLD_PCT=5 \
  bin/rails 'lamprey:billing:reconcile[2026-10-01,2026-10-31,tmp/billing/invoice_2026-10.csv]'
```

本番 DB で流すときは集計をコンテナ内で行い、請求 CSV は標準入力で渡す
（コンテナにファイルを置かない）。

```bash
ssh ubuntu@153.126.189.79 \
  "sudo -n docker compose -f /opt/agent-bank/compose.production.yaml exec -T web \
   bin/rails 'lamprey:billing:reconcile[2026-10-01,2026-10-31,-]'" \
  < tmp/billing/invoice_2026-10.csv
```

結果の残し方:

- 閾値内なら、Issue #122 に **期間 / 合計トークン / 見積り USD / 実請求 USD /
  差分率** を貼る。**CSV 本体と API キーは貼らない**（§7）。
- `差異大` なら §4 の順に切り分け、原因（単価表・キャッシュ割引・記録漏れ・
  期間の取り違え）を Issue に書く。`●` の内訳がどの期間かを示してくれる。
- `実請求なし` / `見積りなし` が残ったら、突合は未完了。**「閾値内」と報告しない**
  （ツールも `⚠ 突合できていない行があります` と出す）。
- 単価表を直したら 4 を再実行し、当月が閾値内に戻ることを確認する
  （過去の保存値は遡らない。§8）。

チェックリスト:

- [ ] 対象月は UTC の暦月で、OpenAI 側の期間と同じ
- [ ] `ai_models` の単価が §3.1 の表と一致している
- [ ] `usage_export` のモデル名が請求 CSV と対応している
- [ ] `実請求額` は USD（円建てならエラーになる）
- [ ] `差異大` があれば原因を特定し、Issue に書いた
- [ ] 5 が ±5% で閾値内、かつ `実請求なし` / `見積りなし` が 0 件
- [ ] CSV・API キー・顧客データをリポジトリや Issue に含めていない

実請求 CSV がまだ無い間も、突合経路は spec で固定してある
（`spec/services/billing_invoice_reconciliation_spec.rb`、
`spec/tasks/lamprey_billing_spec.rb`）。`spec/fixtures/files/` の請求 CSV
（列の意味は同ディレクトリの `README.md`）を使って、一致・しきい値内・
しきい値超え・列欠損・未知モデルの 5 パターンを**ファイル指定と標準入力の
両方**で検証している。突合の出力やエラーを変えたら、先に
`bundle exec rspec spec/services/billing_invoice_reconciliation_spec.rb spec/tasks/lamprey_billing_spec.rb`
を通す。

## 10. 既知の制限

- 突合の粒度は**モデル × 期間**。ユーザー別・プロジェクト別の内訳は見ない
  （OpenAI の Costs は project / line item で割れるが、こちら側の
  `usage_records` に project の軸が無い）。
- プロンプトキャッシュ・Batch API の割引は見積りに入っていない。キャッシュが
  効いていると見積りが数 % 上振れする（§4-2）。
- 請求 CSV にモデル別の金額が無い場合（合計 1 行だけ）は、どのモデルが原因かは
  分からない。トークン比での按分は**推測**なので、ツールはやらない。
- 同じモデルの行を複数の期間に分けて書いた場合、内訳の見積りは
  `usage_records` の日次集計から切り出す。`usage_records` の日付（UTC）と
  請求 CSV の期間がずれていると、内訳の見積りだけがぶれる。
