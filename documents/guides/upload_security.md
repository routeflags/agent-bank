# アップロードの保存先と許可形式（Issue #158）

画像アップロードの保存先・公開範囲と、許可する拡張子 / Content-Type / サイズ、
`public/` に置いてはいけないものの扱いをまとめる。

- 実装の入口: `app/models/concerns/image_attachment_validation.rb`
  （Paperclip のモデル検証）と `lib/rack_middleware/public_upload_guard.rb`
  （`/system/` の配信制限）
- 対象 Issue: routeflags/agent-bank#158

---

## 1. 保存先と公開範囲（調査結果）

| 経路 | モデル / 添付 | 保存先（実ファイル） | 公開範囲 | 備考 |
|---|---|---|---|---|
| 出品画像（ウィザード） | `ListingImage#image` | `public/system/images/<listing_image_id>/<style>/<file>` | **公開**（認証不要） | `ListingImagesController#add_from_file` / `add_from_url` |
| 出品画像（メール埋め込み） | `ListingImage#email_image` | 同上 | 公開 | サーバー側で合成（`compose_email_image`） |
| プロフィール画像 | `Person#image` | `public/system/images/<person_id>/<style>/<file>` | **公開** | `PeopleController` / 管理画面 |
| チャット添付 | `ChatAttachment#image` | `public/system/images/<chat_attachment_id>/medium/<file>` | **公開**（URL は推測困難な ID ではない） | `POST /api/v1/chat_sessions/:id/attachments` |
| コミュニティロゴ・カバー画像・favicon | `Community#logo` など | `public/system/images/<community_id>/<style>/<file>` | 公開 | 管理画面（`Admin2::Design::*`） |
| ソーシャルロゴ | `Community::SocialLogo#image` | 同上 | 公開 | 管理画面 |
| Mercury エディタ画像 | `MercuryImage#image` | `public/system/mercury/images/images/<id>/<style>/<file>` | 公開（ただし URL と不一致で 404） | §5 参照 |
| ランディングページ背景画像 | `Community has_many_attached :landing_page_assets`（ActiveStorage） | `storage/`（`active_storage_service: local`）→ 配信は `/rails/active_storage/blobs/...` | 公開（署名付き URL） | `CustomLandingPage::SectionService` |
| CSV エクスポート | `ExportTaskResult#file` | S3 `file-exports/`（`s3_permissions: :private`） | **非公開** | 生成物。S3 未設定時はローカル |

Paperclip の保存先は `config/application.rb` の `paperclip_defaults` で決まる。
`:attachment` は複数形（`image` → `images`）。本番は S3 未設定（`.env` に
AWS のキーが無い）なので、すべて `public/system` にファイル保存される。

**配信のされ方**:

- `Caddyfile` は `reverse_proxy web:3000` のみで、`file_server` を持たない。
  静的配信は Rails 側（`compose.production.yaml` の `RAILS_SERVE_STATIC_FILES` 既定
  `true` → `ActionDispatch::Static`）。
- 実測（2026-12-12）: `GET /system/images/10/small_3x2/19.png` → `200`、
  `content-type: image/png`、`x-content-type-options: nosniff`。
  **URL を知っていれば誰でも取得できる**（認証なし）。
- 本番の `public/system` は Docker の named volume（`public_system`）を
  `/opt/app/public/system` にマウントしている。ホストの
  `/opt/agent-bank/public/system` は rsync で残った複製で、配信対象ではない。

---

## 2. 許可する形式（実装後）

モデル検証 `validates_image_attachment` で宣言する。

| 対象 | Content-Type | 拡張子 | 上限 |
|---|---|---|---|
| `ListingImage#image` / `#email_image` | jpeg / png / gif / webp（+ heic / heif） | jpg jpeg png gif webp heic heif（拡張子なしも可） | 10MB |
| `Person#image` | 同上 | 同上 | 9MB（既存値） |
| `ChatAttachment#image` | 同上 | 同上 | 5MB（既存値） |
| `Community#logo` / `wide_logo` / `cover_photo` / `small_cover_photo` | 同上 | 同上 | 10MB |
| `Community#favicon` | 上記 + `image/x-icon` / `image/vnd.microsoft.icon` | 上記 + `ico` | 10MB |
| `Community::SocialLogo#image` | 画像共通 | 画像共通 | 10MB |
| `MercuryImage#image` | 画像共通 | 画像共通 | 10MB |
| ランディングページ背景（ActiveStorage） | jpeg / png / gif / webp（実体で判定） | jpg jpeg png gif webp | 10MB |

補足:

- **SVG は許可しない**。SVG は XML で `<script>` を持てるため、同一オリジンで配信
  すると XSS になる（`nosniff` は同一オリジンの HTML/XML 配信を止めない）。
- **HEIC / HEIF** は iPhone の既定形式。`config/initializers/paperclip.rb` が受け取り時に
  PNG（`.heic.png`）へ変換するため、入力としてだけ許可している。
- **拡張子なしのファイル名**（`data` など）は許可する。StringIO / data URI 経由の
  アップロードがこの形になり、既存データにも存在する。拡張子が無ければブラウザは
  画像として解釈しない（実体は Content-Type とスプーフ検出で確認している）。
- Content-Type は Paperclip が保持する値（多くの場合、アップロード時に宣言された値）を
  見るため、**それだけでは偽装に弱い**。`has_attached_file` が自動で付けるスプーフ検出
  （`Paperclip::Validators::MediaTypeSpoofDetectionValidator`）が実体と突き合わせる。
  拡張子の制限は、実体が画像のまま拡張子だけ `.html` に付け替える偽装を止めるために要る。
- サイズ超過などのメッセージは `config/locales/ja.yml` の `errors.messages.attachment_*`。
  `config/config.defaults.yml` の `max_image_filesize`（10MB）はブラウザ側の事前チェックと
  S3 直アップロードのポリシー用で、**サーバー側の判定はモデル検証**。

---

## 3. `public/system` の配信制限

`lib/rack_middleware/public_upload_guard.rb` が `/system/` 配下のリクエストを
拡張子で判定し、画像以外は **404** を返す（`ActionDispatch::Static` より前）。

| パス | 結果 |
|---|---|
| `/system/images/1/original/photo.jpg` | 配信 |
| `/system/images/abc/original/data`（既存の拡張子なし） | 配信 |
| `/system/images/1/original/backup.sql` | 404 |
| `/system/images/1/original/evil.html` / `.svg` | 404 |
| `/system/images/1/original/.env`（隠しファイル） | 404 |
| `/system/paperclip_attachments.yml` | 404（内部設定ファイル） |

これは「運用ミスで `public/system` に置かれたファイル」を配信しないための最後の壁で、
アップロード経路の制限（§2）とは独立している。

---

## 4. `public/` に置いてはいけないもの

- バックアップ（`*.sql`）、`.env`、鍵、ログ、アーカイブ（`*.zip` / `*.tar.gz`）、
  データベースダンプを `public/` 配下に置かない。置く場所はリポジトリ外
  （サーバーなら `/var/backups` など）。
- `.gitignore` は `public/system/*` を丸ごと無視し、Paperclip が生成する
  `public/system/paperclip_attachments.yml` だけを追跡する。
  以前はディレクトリ単位の列挙だったため、`public/system/mercury` など
  列挙漏れのディレクトリがコミットされ得た。
- 万一 `public/system` に置いてしまっても、§3 のガードで画像以外は配信されない。

---

## 5. 既知の制約・残タスク

| 項目 | 状態 | 方針 |
|---|---|---|
| 保存先を `public/` の外へ分離（認証付き配信） | 未対応 | `:path` を変えると既存 URL がすべて 404 になる。移行（旧パスのコピー + URL 変換）とセットで別 Issue にする |
| Paperclip の `:path` に `:class` が無く、同じ添付名・同じ id のモデル同士で保存先が衝突する（`ListingImage#image` と `ChatAttachment#image` など） | 未対応（既存の挙動） | 上と同じ理由で単独では変えられない。`:class` を加える移行とセットで扱う |
| `MercuryImage` は `:path`（`public/system/mercury/images/...`）と `:url`（`/system/:class/...`）が一致せず、URL が 404 になる | 未対応（既存の不具合） | 管理画面のエディタ画像。`:url` を `:path` に合わせる小修正で直せる |
| `CreateSquareImagesJob` 内の再処理用クラスは独自の検証（9MB）を持つ | 変更なし | アップロード経路ではなく再処理専用のため、`validates_image_attachment` は適用していない |
| アップロード済み画像は誰でも取得できる（推測可能な連番 URL） | 未対応 | 商品画像は公開前提。チャット添付は推測されにくいが非公開ではない。非公開が必要なら保存先分離（上記）と合わせて対応する |

---

## 6. 確認方法

```bash
# 画像は配信され、画像以外は 404（テスト環境）
BUNDLE_PATH=... RAILS_ENV=test bundle exec rspec \
  spec/models/image_attachment_validation_spec.rb \
  spec/middleware/public_upload_guard_spec.rb \
  spec/requests/public_system_serving_spec.rb \
  spec/services/custom_landing_page/asset_validator_spec.rb
```

本番で配信状態を見る場合（読み取りのみ）:

```bash
curl -s -o /dev/null -D - "https://<domain>/system/images/<id>/small_3x2/<file>.png"
# => 200 / content-type: image/png / x-content-type-options: nosniff
```
