# Issue #208 本番で Sphinx を使わないことを明示する（ThinkingSphinx の方針）

- 対象 Issue: routeflags/agent-bank #208
- 起点コミット: `598ee386e`（`main`）
- 関連: #187（一覧の page 上限・sort）、#145（ペルソナ検索の共通クエリ）、
  `documents/plans/dev/20260815_phase6_search_extension.md`（Phase 6 は Sphinx
  インデックス再構築を対象外と記録）、`documents/reviews/2026-08-19_user_review_round1.md`
  P0-4（「Sphinx なしでも最低限の DB 検索（LIKE）を用意する」）

## 結論

**案 B（Sphinx を使わないことを明示し、未設定なら Sphinx を呼ばず DB 検索へ直行する）を採る。**

ルールは 1 つだけ:

> Sphinx（ThinkingSphinx）を使うのは **`SPHINX_HOST` が設定されているときだけ**。
> 未設定の環境では Sphinx には一切触れず、検索は DB 経路（`DatabaseSearchHelper`）だけで返す。

判定は `ListingIndexService::Search::SphinxConfig`（
`app/services/listing_index_service/search/sphinx_config.rb`）に集約した。
インデックス定義・差分インデックス・Sphinx 検索のすべてがこの判定に従う。

## 前提（実測・点検結果）

| 項目 | 値 | 出所 |
|---|---|---|
| 本番 `web` の警告ログ | `[SphinxAdapter] Sphinx unavailable (ThinkingSphinx::ConnectionError: ... Can't connect to server on '127.0.0.1' (115))` 直近 24h で 48 回、7 日で 631 回 | 本番ログ（#208） |
| 本番 compose のサービス | `mysql` / `redis` / `web` / `worker` / `caddy` の 5 つ。searchd は無い | `compose.production.yaml` |
| VPS メモリ | 1961 MiB 中 910 used / 1050 available、swap 2047 中 765 used | #208 |
| データ量 | MySQL ダンプは gzip で 48K | #208 |
| 検索の現状 | 例外は `rescue StandardError` で握られ、DB 検索で結果は返っていた（機能は動く） | `sphinx_adapter.rb` |
| インデックス | `config/thinking_sphinx.yml` の `production:` は `mysql41: 3564` / `address: <%= ENV['SPHINX_HOST'] || '' %>`。`SPHINX_HOST` は未設定なので ThinkingSphinx の既定 `127.0.0.1` に接続しようとしていた | 同上 |

## 案の比較

| 観点 | 案 A: 本番で Sphinx を動かす | 案 B: Sphinx を使わない（採用） |
|---|---|---|
| メモリ | searchd（常駐）+ `indexer`（再構築時のピーク）が加わる。実測 1050 MiB available・swap 765 used の余力で足りる保証がない | 追加プロセスなし。現状のまま |
| 運用工数 | インデックス初回構築、定期更新（`rake ts:rebuild` / delta）、古くなったインデックスの監視・自動復旧が要る（#208 の案 A に記載のとおり） | 追加のジョブ・監視なし |
| 検索性能 | 全文検索（日本語は `ngram_len: 1` / `min_infix_len: 3` の設定あり）で有利 | `LIKE '%語%'` はインデックスが効かない全走査。ただしデータが小さく（48K ダンプ）、出品数千件規模までは実用範囲 |
| 導入の難しさ | 本番イメージ（`Dockerfile` = `ruby:3.4.13-bookworm`）に `sphinxsearch` を入れる必要がある。bookworm のパッケージは 2.2.11 で、`config/thinking_sphinx.yml` の `version: '2.1.8'` とずれている。加えてインデックスの永続化ボリューム、初回構築、定期再構築、監視の設計が要る | 既存の構成のまま。Sphinx 依存を外すだけ |
| 検索結果の正しさ | 現在の fallback はキーワードも一部フィルタも無視していた（下記） | キーワードを DB の LIKE で当てるので、検索欄の入力が実際に効く |
| リスク | searchd の障害・インデックス不整合が新たな障害点になる | 検索は DB に依存（すでに依存している） |

**採用理由**: 警告ログの原因は「Sphinx が無いのに設定だけがある」状態の放置であり、
まずそれを直すのが筋。メモリ・運用コストの実測とデータ量から、今 Sphinx を
持ち込む必然性が薄い。将来必要になっても、`SPHINX_HOST` を設定して searchd を
置けば同じコードのままで有効になる（条件は下記）。

## 実装したルール

### 1. 使うかどうかの判定（`SphinxConfig`）

- `SphinxConfig.enabled?` = `ENV['SPHINX_HOST']` が空でない → Sphinx を使う
- `SphinxConfig.indexing_enabled?` = `enabled?` かつ `APP_CONFIG.use_thinking_sphinx_indexing`
  （既存の設定項目はそのまま活かし、インデックス定義のゲートにする）

### 2. Sphinx 検索（`SphinxAdapter`）

- `enabled?` が false なら、`needs_search?` の判定をせずに `DatabaseSearchHelper.fetch_from_db` を呼ぶ。
  接続を試みないので例外も `[SphinxAdapter]` の警告ログも出ない。
- `enabled?` が true のときは従来どおり。接続エラー時は今も警告を出して DB にフォールバックする
  （このときの警告は「Sphinx があるはずの環境の異常」なので残す）。
- `:listing_shape_ids` → `:listing_shape_id` のリネームは Sphinx に渡すコピーだけで行い、
  DB フォールバックには元の `search` を渡すようにした（以前はフォールバック時に
  `listing_shape_ids` が消えており、出品形状の絞り込みが落ちていた）。

### 3. インデックス定義（`app/indices/*.rb`）

- `SphinxConfig.indexing_enabled?` でガードする。未設定の環境では ThinkingSphinx の
  インデックスを定義しない。定義すると出品・カスタムフィールドの保存のたびに
  差分インデックス（DelayedDelta）のジョブが積まれ、worker が失敗し続ける。

### 4. DB 検索でもキーワードを効かせる（`DatabaseSearchHelper#apply_keywords`）

- Sphinx を使わない構成では、`search[:keywords]` を `listings.title` / `listings.description` の
  `LIKE` に当てる。半角・全角の空白で区切った語は AND（すべて含む）。
  `%` と `_` は `Listing.sanitize_sql_like` でエスケープする。
- これが無いと「Sphinx を呼ばない」だけではキーワード検索が絞り込みなしになる
  （修正前のフォールバックは実際にそうだった）。レビュー指摘 P0-4 の
  「最低限の DB 検索（LIKE）」に当たる。

## 影響

### 変わること

- 本番の検索で `[SphinxAdapter] Sphinx unavailable` の警告ログが出なくなる。
- キーワード検索が DB の LIKE で実際に絞り込まれる（`/ja/browse` の検索欄、`/api/v1/personas?query=`）。
- 本番の worker に ThinkingSphinx の差分インデックスジョブが積まれなくなる。
- DB 経路にフォールバックしたとき、出品形状（`listing_shape_ids`）の絞り込みが落ちなくなる。

### 変わらないこと・制約（DB 経路では未対応のまま）

| 検索パラメータ | 扱い |
|---|---|
| `categories` / `listing_shape_ids` / `author_id` / `include_closed` / `run_mode` / `ai_model_id` / `has_persona` / `sort_by` | 従来どおり DB で絞り込み・並び替え |
| `keywords` | 今回から DB の LIKE で絞り込む |
| `price_cents` / `fields`（`numeric_range` / `selection_group`） / `latitude` `longitude` `distance_max` / `sort` | **DB 経路では無視される**（修正前のフォールバックと同じ）。必要になったら別 Issue で DB 側の絞り込みを実装する |

- LIKE は前方一致以外にインデックスが効かないため、出品数が増えると検索が遅くなる。
- 日本語の一致は DB の照合順序に従う（MariaDB の utf8mb4 で大文字小文字・全角半角の扱いを確認したうえで使う）。
- 本番 DB の MariaDB（`mariadb:11.4`）の FULLTEXT は MySQL の `ngram` パーサに相当する
  日本語トークナイズを持たない（MDEV-10267 は未マージ）ため、`FULLTEXT` への置き換えは採っていない。

## 将来 Sphinx を入れる条件（目安）

次のいずれかに当てはまったら、案 A に切り替える（コード変更は不要で、searchd を置いて
`SPHINX_HOST` を設定するだけ）。

1. 出品（ペルソナ）が数千件規模になり、キーワード検索の応答が目標（例: p95 で 300ms 以内）を超える。
2. 複数語の関連度順（`field_weights` によるタイトル優先など）や、カスタムフィールドの全文検索が必要になる。
3. 価格帯・カスタムフィールド（`fields`）・位置情報の絞り込みを検索エンジン側で一括して行いたくなる。

切り替えるときの作業（未実施・承認後）:

1. 本番イメージ（`Dockerfile`）に `sphinxsearch` を入れる（bookworm では 2.2.11。
   `thinking_sphinx.yml` の `version` も揃える）か、compose に searchd のサービスを追加する。
2. `compose.production.yaml` に Sphinx のサービスとボリューム（インデックスの置き場）、
   `mem_limit`、ヘルスチェックを追加し、`web` / `worker` に `SPHINX_HOST` を渡す。
3. 初回のインデックス作成（`rake ts:index`）と、定期再構築（cron / `rake ts:rebuild`）の実行経路を用意する。
4. 本番で `SPHINX_HOST` を設定して再起動し、検索が warning なしで成功することを確認する。
5. この文書の「前提」「結論」を実測値で更新する。

## 検証（この作業で実行したこと）

検証は手元（macOS / Ruby 3.4.10 + 既存の `vendor/bundle`、テスト用 DB は別名で作成）で行った。
なおこのチェックアウトの `.ruby-version` と `Gemfile` は 3.4.13 を指しているが、
手元の `vendor/bundle` が 3.4.10 向けにビルドされていたため、
実行時だけ `ruby '3.4.10'` にした一時 Gemfile を使った（コミットには含めていない）。

| 検証 | コマンド | 結果 |
|---|---|---|
| ユニット | `bundle exec rspec spec/services/listing_index_service/search/sphinx_config_spec.rb spec/services/listing_index_service/search/sphinx_adapter_spec.rb` | 11 examples, 0 failures |
| 既存の検索スペック | `bundle exec rspec spec/services/listing_index_service/database_search_helper_spec.rb` | 20 examples, 2 failures（既存のペルソナフィルタの 2 件。DB 既定 `listings.default_run_mode = 'run_online'` によるものでこの変更以前から失敗） |
| 検索 API の E2E | `bundle exec rspec spec/requests/api/v1/personas_spec.rb` | 32 examples, 0 failures |
| インデックス定義の有無 | `rails runner` で `SphinxConfig` と `ThinkingSphinx::Configuration#indices` を確認 | `SPHINX_HOST` なし → `indices=0` / あり → `6`（`listing_core` / `listing_delta` など） |
| compose 設定 | `docker compose -f compose.production.yaml config -q`（`.env.example` を一時的に `.env` にコピーして実行、後で削除） | 終了コード 0（サービスは `mysql` / `redis` / `web` / `worker` / `caddy` の 5 つのまま） |
| Docker での依存確認 | `docker run --rm ruby:3.4.13-bookworm apt-cache policy sphinxsearch` | `2.2.11-8+b1`（bookworm には存在するが、設定の `version: '2.1.8'` とはずれる） |
| RuboCop | `bundle exec rubocop app/services/listing_index_service/search/ app/indices/ spec/services/listing_index_service/` | no offenses |

未実施:

- 本番サーバーでの確認（デプロイはオーナー承認後）。
- `/ja/browse` の HTML を描画するリクエストスペック（`spec/requests/api/v1/personas_browse_parity_spec.rb`）は、
  この作業環境にアセット（`vendor-bundle`）が無く 500 になったため未確認。CI / 開発機での確認が必要。
- Docker での compose 起動と、コンテナ内での実際の検索（YAML の検証は上記の `config -q` で実施済み）。

## 残課題（フォローアップ）

1. DB 経路で無視されるフィルタ（`price_cents` / `fields` / 位置情報の距離 / `sort`）の扱いを決める。
   必要なら `DatabaseSearchHelper` に DB 側の絞り込みを追加する。
2. キーワード検索の性能計測（出品件数 × 語数の LIKE の実行時間）。出品が増えたら
   「将来 Sphinx を入れる条件」の判断材料にする。
3. キーワードで絞り込まれることをリクエストスペック（`/ja/browse` と `/api/v1/personas`）で固定する。
   今回はユニット（`spec/services/listing_index_service/database_search_helper_spec.rb`）でのみ固定した
   （この作業環境はアセットが無く `/ja/browse` のリクエストスペックを実行できない）。
   冒頭コメントは新仕様に合わせて更新済み。
4. 本番の `.env` に誤って `SPHINX_HOST` が入っていないことを、デプロイ時に確認する。
