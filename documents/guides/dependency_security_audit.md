# 依存ライブラリの脆弱性監査（Brakeman / bundler-audit / Dependabot）

- 対象 Issue: #160（脆弱性の継続確認・更新の仕組み）、#166（見送りの棚卸し）
- 最終更新: 2026-12-12
- 実行環境: Ruby 3.4.13 / Rails 8.1.2 / Brakeman 8.1.1 / bundler-audit 0.9.3 / MySQL 8.4

この文書は「いま何が検出されていて、どれを直し、どれを理由付きで見送っているか」の正本。
`bundler-audit` / `brakeman` の見送りは設定ファイル側（`.bundler-audit.yml` /
`config/brakeman.ignore`）に理由付きで書いてあるので、**判断を変えたときは両方を直す**。

## 1. 仕組み

| 何を | どこで | 落ちる条件 |
|------|--------|-----------|
| 依存 gem の既知脆弱性 | CircleCI `security` ジョブ — `bundle exec bundler-audit check --update` | `.bundler-audit.yml` の `ignore:` に無い勧告が 1 件でもある |
| Rails の静的解析 | CircleCI `security` ジョブ — `bundle exec brakeman -q -z --no-pager` | `config/brakeman.ignore` に無い警告が 1 件でもある（Weak 含む） |
| 依存の更新 PR | Dependabot（`.github/dependabot.yml`、毎週月曜 09:00 JST） | — |

`bundler-audit check --update` は実行のたびに [ruby-advisory-db](https://github.com/rubysec/ruby-advisory-db) を更新する。
**新しい CVE が出ただけで CI は赤くなる**（コードは変わっていない）。それがこのゲートの目的なので、
赤くなったら §9 の手順で「上げる」か「理由付きで見送る」かを決める。

Dependabot は bundler / npm（ルートと `client/`）/ GitHub Actions の 4 系統。パッチ更新は 1 本にまとめ、
メジャー更新は個別 PR で来る。**マージ条件は CI（`security` を含む）が緑であること**。

## 2. ローカルでの実行

```bash
# 依存 gem（brakeman / bundler-audit は development,test グループ）
bundle install

# 依存 gem の脆弱性（初回は勧告 DB を clone するので少し待つ）
bundle exec bundler-audit check --update

# Rails の静的解析（-z: 警告があれば exit 1）
bundle exec brakeman -q -z --no-pager
```

## 3. 初回突合の結果（2026-12-12）

### 3.1 bundler-audit

| 段階 | ユニークな勧告 | gem 数 | Critical | High | Medium | Low | Unknown |
|------|---------------:|-------:|---------:|-----:|-------:|----:|--------:|
| 着手時（8 gem 更新前） | 152 | 32 | 5 | 24 | 45 | 18 | 60 |
| 本対応後 | 125 | 26 | 5 | 20 | 42 | 18 | 40 |

- 「ユニーク」は `Gemfile.lock` のプラットフォーム別エントリ（`nokogiri` など）で同じ勧告が
  複数回出力されるため、`gem + 勧告 ID` で重複を除いた数。生の出力は 180 ブロックだった。
- 27 件（5 gem）は今回の更新で解消した（§4）。
- 残り 125 件（26 gem）は §5 / §6 のとおり理由付きで見送り、`.bundler-audit.yml` に記録した。

### 3.2 brakeman（8.1.1 / Rails 8.1.2）

| 深刻度（confidence） | 件数（#166 時点） | 誤検知（ignore 継続） | コード修正（#157 / #192 で解消） |
|---------------------|-----:|-------:|----------------------:|
| High | 6 | 6 | 0 |
| Medium | 7 | 5 | 2 |
| Weak | 25 | 12 | 13 |
| **合計** | **38** | **23** | **15** |

Issue #166 が前提にしていた「Weak 25 件」は再現した（現在も Weak 25 件）。ただし High 6 / Medium 7 も
同時に検出されており、CI を緑にするには 38 件すべての扱いを決める必要があった。
1 件ずつの仕分けは §7。

2026-12-12 時点の再測定（`bundle exec brakeman -q -z --no-pager`）:

- `Security Warnings: 0` / `Ignored Warnings: 23` / obsolete な ignore entry 0。
- ignore に残っている 23 件はすべて実際の警告と一致している（誤検知のみ）。
- #166 時点の 38 件のうち 15 件はコード修正で消えた。うち 6 件は #157 で先に修正済みで、
  ignore が古いまま残っていた（警告とも一致しなくなっていた）。詳細は §7.1。

### 3.3 npm audit（今回はゲート化していない）

`npm audit --package-lock-only` で測った現状（2026-12-12）:

| 対象 | 合計 | Critical | High | Moderate | Low |
|------|-----:|---------:|-----:|---------:|----:|
| リポジトリ直下 | 1 | 0 | 0 | 1 | 0 |
| `client/` | 137 | 12 | 47 | 63 | 15 |

`client/` の 137 件は、いま CI に足すと必ず赤くなる（baseline を作っても実質「全部見送り」になる）。
依存のメジャー更新（webpack 3 系など）とセットで扱う必要があるため、**今回はゲート化せず別 Issue に分離**した（§8 FIX-NPM）。

## 4. 更新した gem（#166 の 8 gem）

`bundle update <gem> --conservative` → 関連 spec 実行、の順で 1 件ずつ確認した。

| gem | 前 | 後 | 解消した勧告 | 検証 | 判定 |
|-----|----|----|-------------|------|------|
| puma | 5.6.9 | 8.2.0 | 10（High 2 / Unknown 8） | `bundle exec puma --version` = 8.2.0、rspec 一式が起動することを確認 | **更新**（test グループ専用。本番は Passenger） |
| oj | 3.16.15 | 3.17.8 | 11（High 1） | `spec/utils/json_utils_spec.rb` 4 examples 0 failures | **更新**（アプリコードから `Oj.` の直接利用なし。`ostruct` 依存が外れたため Gemfile に明示追加） |
| jwt | 3.1.2 | 3.4.0 | 1（High） | `spec/controllers/omniauth_controller_spec.rb` 16 examples 0 failures | **更新** |
| omniauth | 2.1.4 | 2.4.2 | 1 | 同上 16 examples 0 failures、`spec/requests/omniauth_spec.rb` 17/19 | **更新** |
| css_parser | 1.21.1 | 3.6.0 | 4（Medium 2） | premailer の `to_inline_css` / `to_plain_text` を直接実行して CSS インライン化を確認（§10 の制約参照） | **更新** |
| sinatra | 3.2.0 | — | 0 | 解決不可（後述） | **据え置き** |
| rack-protection | 3.2.0 | — | 0 | 解決不可（後述） | **据え置き** |
| rubyzip | 2.3.2 | — | 0 | 解決不可（後述） | **据え置き** |

### 4.1 据え置いた 3 gem と、実際に出たエラー

```
# sinatra 4.2 を試したとき
Because activerecord-session_store >= 2.0.0, < 2.1.0 depends on rack >= 2.0.8, < 3
  and sinatra >= 4.0.0 depends on rack >= 3.0.0, < 4,
activerecord-session_store >= 2.0.0, < 2.1.0 is incompatible with sinatra >= 4.0.0.

# rack-protection 4.2.2 を試したとき
Because rack-protection >= 4.0.0 depends on rack >= 3.0.0, < 4
  and rack-attack >= 5.4.0, < 6.7.0 depends on rack >= 1.0, < 3,
rack-protection >= 4.0.0 is incompatible with rack-attack >= 5.4.0, < 6.7.0.

# rubyzip 3.6.0 を試したとき
Because selenium-webdriver >= 4.2.0, < 4.35.0 depends on rubyzip >= 1.2.2, < 3.0
  and Gemfile depends on selenium-webdriver ~> 4.29.1,
  rubyzip >= 1.2.2, < 3.0 is required.
```

つまり **sinatra / rack-protection は「Rack 3 へ上げるか」の判断が先**（`activerecord-session_store` と
`rack-attack` が rack < 3 を要求している）。rubyzip は selenium-webdriver の更新待ちでテスト専用。
sinatra も fake_stripe（テスト専用）の依存。rack-protection だけは omniauth 経由で本番にも入るが、
修正版は Rack 3 前提なので同じ FIX-RACK3 で扱う。

## 5. 見送った gem と対応方針

対応方針の `FIX-*` は §8 の別 Issue 提案と対応する。

注意: このうち Rails 本体（`activestorage` / `actionpack` / `actionview` / `activesupport` / `actionmailbox`）の
勧告は修正版が **8.1.4.1 以降** を示しており、`Gemfile` が `gem 'rails', '8.1.2'` で完全固定しているため
そのままでは解消しない。FIX-RAILS-PATCH で固定を外してパッチ版に上げる。

| gem | 版 | 件数 | 深刻度 | 本番到達性 | 対応方針 |
|-----|----|-----:|--------|-----------|---------|
| addressable | 2.9.0 | 19 | Medium 11 / Low 8 | 本番（URL パース） | FIX-PARSE-PATCH（2.10.0） |
| nokogiri | 1.19.2 | 14 | High 1 / Medium 1 / Low 2 / Unknown 10 | 本番（HTML パース） | FIX-PARSE-PATCH（1.19.5） |
| activestorage | 8.1.2 | 13 | Critical 1 / High 1 / Medium 5 / Low 1 / Unknown 5 | 本番（Rails） | FIX-RAILS-PATCH（Rails 8.1.x パッチ） |
| websocket-driver | 0.8.0 | 9 | Critical 1 / High 5 / Unknown 3 | 本番（ActionCable）/ テスト | FIX-WEBSOCKET（Critical 1 件を含む） |
| actionpack | 8.1.2 | 8 | High 2 / Medium 4 / Low 1 / Unknown 1 | 本番（Rails） | FIX-RAILS-PATCH（Rails 8.1.x パッチ） |
| loofah | 2.25.1 | 8 | Medium 5 / Unknown 3 | 本番（サニタイズ） | FIX-HTML-PATCH（2.25.3） |
| net-imap | 0.6.2 | 8 | High 1 / Medium 2 / Low 1 / Unknown 4 | 本番（メール） | FIX-PATCH-OTHERS（0.6.4.1） |
| rack | 2.2.23 | 7 | High 1 / Medium 4 / Low 2 | 本番（Rails） | FIX-RACK-PATCH（2.2.26。rack < 3 は activerecord-session_store / rack-attack の制約） |
| actionview | 8.1.2 | 5 | Medium 4 / Unknown 1 | 本番（Rails） | FIX-RAILS-PATCH（Rails 8.1.x パッチ） |
| activesupport | 8.1.2 | 5 | High 1 / Medium 1 / Unknown 3 | 本番（Rails） | FIX-RAILS-PATCH（Rails 8.1.x パッチ） |
| crass | 1.0.6 | 5 | Unknown 5 | 本番（CSS パース） | FIX-PARSE-PATCH（1.0.8） |
| concurrent-ruby | 1.3.6 | 3 | High 1 / Medium 1 / Unknown 1 | 本番（ActiveSupport） | FIX-PATCH-OTHERS（1.3.7） |
| rails-html-sanitizer | 1.7.0 | 3 | Medium 2 / Unknown 1 | 本番（サニタイズ） | FIX-HTML-PATCH（1.7.2） |
| image_processing | 1.14.0 | 2 | Critical 2 | 本番（画像変換） | FIX-IMAGE-PROCESSING（1 系 → 2 系で API 変更） |
| msgpack | 1.8.0 | 2 | High 1 / Unknown 1 | 本番（bootsnap） | FIX-PATCH-OTHERS（1.8.7） |
| passenger | 6.0.27 | 2 | Critical 1 / High 1 | 本番（Web サーバー） | FIX-PASSENGER（ansible の Passenger 設定とセットで更新） |
| rack-protection | 3.2.0 | 2 | High 1 / Low 1 | 本番（omniauth）/ テスト | FIX-RACK3（sinatra が 3.2.0 を固定） |
| sinatra | 3.2.0 | 2 | Medium 1 / Unknown 1 | テスト専用（fake_stripe） | FIX-RACK3（Sinatra 4 は rack >= 3 必須） |
| actionmailbox | 8.1.2 | 1 | Low 1 | 本番（Rails） | FIX-RAILS-PATCH（Rails 8.1.x パッチ） |
| bcrypt | 3.1.21 | 1 | Unknown 1 | 本番（Devise） | FIX-PATCH-OTHERS（3.1.22） |
| faraday | 1.10.5 | 1 | High 1 | 本番（HTTP クライアント） | FIX-PATCH-OTHERS（1.10.6） |
| json | 2.19.3 | 1 | Low 1 | 本番 | FIX-PATCH-OTHERS（2.19.9） |
| mail | 2.9.0 | 1 | Medium 1 | 本番（メール） | FIX-PATCH-OTHERS（2.9.1） |
| oauth2 | 2.0.18 | 1 | High 1 | 本番（SNS ログイン） | FIX-PATCH-OTHERS（2.0.22） |
| rubyzip | 2.3.2 | 1 | High 1 | テスト専用（selenium-webdriver） | FIX-SELENIUM（selenium-webdriver < 4.35 が rubyzip < 3.0） |
| websocket-extensions | 0.1.5 | 1 | High 1 | 本番（ActionCable）/ テスト | FIX-WEBSOCKET（websocket-driver と同時） |

## 6. 検出全件（bundler-audit、125 件）

`対応方針` は §8 の別 Issue 提案。`修正版` は勧告が示す最低バージョン。

| gem | 勧告 ID | 深刻度 | 内容 | 修正版 | 対応方針 |
|-----|---------|--------|------|--------|---------|
| activestorage | CVE-2026-122006 | Critical | Possible arbitrary file write and read in Active Storage image analysis | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| activestorage | GHSA-v924-7rp8-4mxh | High | Possible arbitrary file read and remote code execution in Active Storage video previews, analysis and image processing | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| activestorage | CVE-2026-33658 | Medium | Rails Active Storage has a possible DoS vulnerability in proxy mode via multi-range requests | ~> 7.2.3, >= 7.2.3.1, ~> 8.0.4, >= 8.0.4.1, >= 8.1.2.1 | FIX-RAILS-PATCH |
| activestorage | GHSA-3w93-6hmw-whh4 | Medium | Unsigned Content-Type in Active Storage GCS direct uploads with cache_control | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| activestorage | GHSA-4v2w-w6g6-f8f8 | Medium | Possible DoS vulnerability in Active Storage proxy mode via storage errors during streaming | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| activestorage | GHSA-hfr4-8rjc-97m2 | Medium | Possible circumvention of file size limits in Active Storage direct uploads to Google Cloud Storage | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| activestorage | GHSA-p2pm-g2h6-7j5j | Medium | Possible DoS vulnerability in Active Storage filename handling | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| activestorage | GHSA-3f4q-8x5m-76v8 | Low | Possible local file disclosure in Active Storage video previews and analysis | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| activestorage | CVE-2026-33173 | Unknown | Rails Active Storage has possible content type bypass via metadata in direct uploads | ~> 7.2.3, >= 7.2.3.1, ~> 8.0.4, >= 8.0.4.1, >= 8.1.2.1 | FIX-RAILS-PATCH |
| activestorage | CVE-2026-33174 | Unknown | Rails Active Storage has a possible DoS vulnerability when in proxy mode via Range requests | ~> 7.2.3, >= 7.2.3.1, ~> 8.0.4, >= 8.0.4.1, >= 8.1.2.1 | FIX-RAILS-PATCH |
| activestorage | CVE-2026-33195 | Unknown | Rails Active Storage has possible Path Traversal in DiskService | ~> 7.2.3, >= 7.2.3.1, ~> 8.0.4, >= 8.0.4.1, >= 8.1.2.1 | FIX-RAILS-PATCH |
| activestorage | CVE-2026-33202 | Unknown | Rails Active Storage has possible glob injection in its DiskService | ~> 7.2.3, >= 7.2.3.1, ~> 8.0.4, >= 8.0.4.1, >= 8.1.2.1 | FIX-RAILS-PATCH |
| activestorage | CVE-2026-66066 | Unknown | Possible arbitrary file read and remote code execution in Active Storage variant processing | ~> 7.2.3, >= 7.2.3.2, ~> 8.0.5, >= 8.0.5.1, >= 8.1.3.1 | FIX-RAILS-PATCH |
| websocket-driver | CVE-2026-140016 | Critical | Message corruption and denial of service triggered by crafted client message | >= 0.9.0 | FIX-WEBSOCKET |
| websocket-driver | CVE-2026-140011 | High | permessage-deflate-ruby: Memory exhaustion triggered by message decompression | >= 0.9.0 | FIX-WEBSOCKET |
| websocket-driver | CVE-2026-140015 | High | Memory exhaustion after WebSocket close | >= 0.9.1 | FIX-WEBSOCKET |
| websocket-driver | CVE-2026-144293 | High | Excessive memory use caused by draft-75/76 buffering | >= 0.9.2 | FIX-WEBSOCKET |
| websocket-driver | CVE-2026-144294 | High | Memory exhaustion when a client ignores the Close frame | >= 0.9.2 | FIX-WEBSOCKET |
| websocket-driver | CVE-2026-61666 | High | Denial of service via malformed Host header | >= 0.8.2 | FIX-WEBSOCKET |
| websocket-driver | CVE-2026-54463 | Unknown | Memory exhaustion via abuse of protocol length headers | >= 0.8.1 | FIX-WEBSOCKET |
| websocket-driver | CVE-2026-54464 | Unknown | Resource limit bypass via message compression | >= 0.8.1 | FIX-WEBSOCKET |
| websocket-driver | CVE-2026-54465 | Unknown | Memory exhaustion in HTTP header parser | >= 0.8.1 | FIX-WEBSOCKET |
| image_processing | GHSA-jm85-wxjw-3vv5 | Critical | Code execution through image_processing operation dispatch | >= 2.0.3 | FIX-IMAGE-PROCESSING |
| image_processing | GHSA-v99p-m5vm-fqqc | Critical | Command execution through MiniMagick option names | >= 2.0.1 | FIX-IMAGE-PROCESSING |
| passenger | GHSA-h72w-932f-78mf | Critical | Unauthenticated command execution in Passenger | >= 6.2.2, < 7.0.0, >= 7.0.1 | FIX-PASSENGER |
| passenger | GHSA-mcc6-9385-p432 | High | Passenger instance directory race can allow local privilege escalation | >= 6.2.2, < 7.0.0, >= 7.0.1 | FIX-PASSENGER |
| nokogiri | CVE-2026-79770 | High | Nokogiri CSS selector tokenizer has regular expression backtracking | >= 1.19.3 | FIX-PARSE-PATCH |
| nokogiri | CVE-2026-79771 | Medium | Nokogiri XSLT transform has a memory leak | >= 1.19.3 | FIX-PARSE-PATCH |
| nokogiri | GHSA-8678-w3jw-xfc2 | Low | Nokogiri: XML::Schema on JRuby allows network requests when NONET is set, bypassing CVE-2020-26247 | >= 1.19.4 | FIX-PARSE-PATCH |
| nokogiri | GHSA-v995-44v6-5fqm | Low | Possible SSRF on JRuby when resolving external DTDs or entities with `NONET` set | >= 1.19.5 | FIX-PARSE-PATCH |
| nokogiri | GHSA-3w22-6jfg-527w | Unknown | Use-After-Free in Nokogiri when replacing an attribute value | >= 1.19.5 | FIX-PARSE-PATCH |
| nokogiri | GHSA-4p39-36wj-23h4 | Unknown | Possible Mutation XSS when serializing `noscript` content in `Nokogiri::HTML5` documents | >= 1.19.5 | FIX-PARSE-PATCH |
| nokogiri | GHSA-5prr-v3j2-97mh | Unknown | Nokogiri: Possible Out-of-Bounds Read in `Nokogiri::XML::NodeSet#[]` | >= 1.19.4 | FIX-PARSE-PATCH |
| nokogiri | GHSA-5v8h-3h3q-446p | Unknown | Nokogiri: Possible Use-After-Free when `Nokogiri::XML::Document#encoding=` raises an exception | >= 1.19.4 | FIX-PARSE-PATCH |
| nokogiri | GHSA-9cv2-cfxc-v4v2 | Unknown | Nokogiri: Null Pointer Dereference calling methods on uninitialized wrapper classes | >= 1.19.4 | FIX-PARSE-PATCH |
| nokogiri | GHSA-g9g8-vgvw-g3vf | Unknown | Possible invalid memory read when calling `Nokogiri::XML::Node#initialize_copy_with_args` with incorrect argument type | >= 1.19.4 | FIX-PARSE-PATCH |
| nokogiri | GHSA-p67v-3w7g-wjg7 | Unknown | Nokogiri: Possible Use-After-Free when directly using `NokogirI::XML::XPathContext` beyond document lifetime | >= 1.19.4 | FIX-PARSE-PATCH |
| nokogiri | GHSA-phwj-rprq-35pp | Unknown | Nokogiri: Possible Use-After-Free when setting an attribute value via `Nokogiri::XML::Attr#value=` or `#content=` | >= 1.19.4 | FIX-PARSE-PATCH |
| nokogiri | GHSA-wfpw-mmfh-qq69 | Unknown | Nokogiri: Possible Use-After-Free in XInclude Processing | >= 1.19.4 | FIX-PARSE-PATCH |
| nokogiri | GHSA-wjv4-x9w8-wm3h | Unknown | Nokogiri: Possible Use-After-Free when setting `Document#root=` to an invalid node type | >= 1.19.4 | FIX-PARSE-PATCH |
| actionpack | GHSA-2gff-2mmg-m73p | High | Possible IP spoofing in Action Dispatch RemoteIp | >= 8.1.4.1 | FIX-RAILS-PATCH |
| actionpack | GHSA-wm3x-v3qw-4jh3 | High | Possible Strong Parameters bypass in Parameters#each_key in Action Pack | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| actionpack | GHSA-2586-8ghr-69fj | Medium | Possible restoration of destroyed sessions in Action Dispatch CacheStore | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| actionpack | GHSA-r9jg-fmfx-2gv6 | Medium | Possible cache poisoning in Action Pack content negotiation | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| actionpack | GHSA-rwvh-fw6r-pwvp | Medium | Possible DoS vulnerability in Action Controller Live streaming | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| actionpack | GHSA-x6mj-8jx9-qhqv | Medium | Possible sensitive session information leak in Active Storage proxy mode | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| actionpack | GHSA-gmj8-hvj3-49mw | Low | Missing SameSite attribute on session cookies from Action Pack session stores | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| actionpack | CVE-2026-33167 | Unknown | Rails has a possible XSS vulnerability in its Action Pack debug exceptions | >= 8.1.2.1 | FIX-RAILS-PATCH |
| net-imap | CVE-2026-42258 | High | net-imap vulnerable to command Injection via unvalidated Symbol inputs | ~> 0.4.24, ~> 0.5.14, >= 0.6.4 | FIX-PATCH-OTHERS |
| net-imap | CVE-2026-47240 | Medium | Net::IMAP: Command Injection via non-synchronizing literal in "raw" argument | ~> 0.5.15, >= 0.6.4.1 | FIX-PATCH-OTHERS |
| net-imap | CVE-2026-47242 | Medium | Net::IMAP: Command Injection via ID command argument | ~> 0.5.15, >= 0.6.4.1 | FIX-PATCH-OTHERS |
| net-imap | CVE-2026-47241 | Low | Net::IMAP: Denial of Service via incomplete raw argument validation | ~> 0.5.15, >= 0.6.4.1 | FIX-PATCH-OTHERS |
| net-imap | CVE-2026-42245 | Unknown | net-imap has quadratic complexity when reading response literals | ~> 0.4.24, ~> 0.5.14, >= 0.6.4 | FIX-PATCH-OTHERS |
| net-imap | CVE-2026-42246 | Unknown | net-imap vulnerable to STARTTLS stripping via invalid response timing | ~> 0.3.10, ~> 0.4.24, ~> 0.5.14, >= 0.6.4 | FIX-PATCH-OTHERS |
| net-imap | CVE-2026-42256 | Unknown | net-imap vulnerable to denial of service via high iteration count for `SCRAM-*` authentication | ~> 0.4.24, ~> 0.5.14, >= 0.6.4 | FIX-PATCH-OTHERS |
| net-imap | CVE-2026-42257 | Unknown | net-imap vulnerable to command Injection via "raw" arguments to multiple commands | ~> 0.4.24, ~> 0.5.14, >= 0.6.4 | FIX-PATCH-OTHERS |
| rack | GHSA-5v64-555j-wjxm | High | Multipart parser retains parsed data in its scan buffer, allowing denial of service via memory exhaustion. | ~> 2.2.25, ~> 3.1.23, >= 3.2.8 | FIX-RACK-PATCH |
| rack | CVE-2026-142590 | Medium | Rack: `Rack::Multipart::Parser` preserves CRLF from multipart part headers in parsed parameter names (incomplete fix for CVE-2026-26962) | ~> 2.2.26, ~> 3.1.24, >= 3.2.9 | FIX-RACK-PATCH |
| rack | CVE-2026-142591 | Medium | Rack: `Rack::QueryParser` separator pattern allocates ~48 bytes per space after `&`, allowing denial of service via memory amplification | ~> 2.2, >= 2.2.26, ~> 3.1.24, >= 3.2.9 | FIX-RACK-PATCH |
| rack | CVE-2026-142593 | Medium | Rack: `Rack::Directory` lists directories outside the root when `..` follows a symbolic link | ~> 2.2, >= 2.2.26, ~> 3.1.24, >= 3.2.9 | FIX-RACK-PATCH |
| rack | GHSA-wvg4-6p58-3gh3 | Medium | Rack::Static `header_rules` bypass via unnormalized dot segments in the request path | ~> 2.2.25, ~> 3.1.23, >= 3.2.8 | FIX-RACK-PATCH |
| rack | CVE-2026-142594 | Low | Rack: `Rack::Multipart` extracts the boundary by substring match rather than parameter parsing, allowing parser differentials and WAF bypass | ~> 2.2.26, ~> 3.1.24, >= 3.2.9 | FIX-RACK-PATCH |
| rack | GHSA-p8x9-v4hv-2w4g | Low | Multipart boundary guard skips a leading empty or quoted `boundary` parameter, allowing parser differentials and WAF bypass | ~> 2.2.25, ~> 3.1.23, >= 3.2.8 | FIX-RACK-PATCH |
| activesupport | GHSA-8474-xrp6-wh69 | High | Possible DoS vulnerability in Active Support safe_constantize | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| activesupport | GHSA-2w9f-fxwj-w2qf | Medium | Possible XSS vulnerability in Active Support MessagePack serializer | >= 8.1.4.1 | FIX-RAILS-PATCH |
| activesupport | CVE-2026-33169 | Unknown | Rails Active Support has a possible ReDoS vulnerability in number_to_delimited | ~> 7.2.3, >= 7.2.3.1, ~> 8.0.4, >= 8.0.4.1, >= 8.1.2.1 | FIX-RAILS-PATCH |
| activesupport | CVE-2026-33170 | Unknown | Rails Active Support has a possible XSS vulnerability in SafeBuffer#% | ~> 7.2.3, >= 7.2.3.1, ~> 8.0.4, >= 8.0.4.1, >= 8.1.2.1 | FIX-RAILS-PATCH |
| activesupport | CVE-2026-33176 | Unknown | Rails Active Support has a possible DoS vulnerability in its number helpers | ~> 7.2.3, >= 7.2.3.1, ~> 8.0.4, >= 8.0.4.1, >= 8.1.2.1 | FIX-RAILS-PATCH |
| concurrent-ruby | CVE-2026-54904 | High | Concurrent Ruby - `AtomicReference#update` livelocks when the stored value is `Float::NAN` | >= 1.3.7 | FIX-PATCH-OTHERS |
| concurrent-ruby | CVE-2026-54905 | Medium | Concurrent Ruby - `ReentrantReadWriteLock` read-count overflow grants a write lock without exclusivity | >= 1.3.7 | FIX-PATCH-OTHERS |
| concurrent-ruby | CVE-2026-54906 | Unknown | Concurrent Ruby - ReadWriteLock allows wrong-thread write release and stray read-release counter corruption | >= 1.3.7 | FIX-PATCH-OTHERS |
| msgpack | CVE-2026-126366 | High | msgpack-ruby JRuby decoder makes uncapped header-count allocations; a 5-byte message forces multi-GiB OOM | >= 1.8.7 | FIX-PATCH-OTHERS |
| msgpack | CVE-2026-54522 | Unknown | DFVULN-839 - Use-After-Free in MessagePack::Buffer#clear Enables Cross-Buffer Disclosure | >= 1.8.2 | FIX-PATCH-OTHERS |
| rack-protection | GHSA-pf75-2v58-7mxg | High | rack-protection - one request makes CookieTossing reject, or drop the session of, every later request | >= 4.2.2 | FIX-RACK3 |
| rack-protection | GHSA-vvhm-j6m8-64cw | Low | rack-protection - a missing Referer is treated as same-origin, allowing a bypass of JsonCsrf, RemoteToken and RemoteReferrer | >= 4.2.2 | FIX-RACK3 |
| faraday | CVE-2026-54297 | High | Faraday - Uncontrolled recursion in NestedParamsEncoder allows stack exhaustion DoS via deeply nested query parameters | ~> 1.10.6, >= 2.14.3 | FIX-PATCH-OTHERS |
| oauth2 | CVE-2026-54603 | High | OAuth2::Client#request: Protocol-relative redirect Location overrides authority, leaking bearer Authorization to attacker host | >= 2.0.22 | FIX-PATCH-OTHERS |
| rubyzip | CVE-2026-85396 | High | path traversal vulnerability in pre-3.4.0 rubyzip gem | >= 3.4.0 | FIX-SELENIUM |
| websocket-extensions | CVE-2026-140011 | High | permessage-deflate-ruby: Memory exhaustion triggered by message decompression | >= 0.2.0 | FIX-WEBSOCKET |
| addressable | CVE-2026-126350 | Medium | Regular Expression Denial of Service in Addressable templates with certain exploded expressions | >= 2.9.1 | FIX-PARSE-PATCH |
| addressable | CVE-2026-126351 | Medium | Denial of service in Addressable URI path normalization | >= 2.9.1 | FIX-PARSE-PATCH |
| addressable | CVE-2026-126352 | Medium | Regular Expression Denial of Service in Addressable templates with multiple variables | >= 2.9.1 | FIX-PARSE-PATCH |
| addressable | CVE-2026-141526 | Medium | Addressable: Regular Expression Denial of Service in templates with exploded variables next to other variables | >= 2.10.0 | FIX-PARSE-PATCH |
| addressable | CVE-2026-141527 | Medium | Addressable: Regular Expression Denial of Service in templates with literal text between expressions | >= 2.10.0 | FIX-PARSE-PATCH |
| addressable | CVE-2026-141528 | Medium | Addressable: Regular Expression Denial of Service in templates with several variables | >= 2.10.0 | FIX-PARSE-PATCH |
| addressable | CVE-2026-141538 | Medium | Addressable URI userinfo setters store delimiters raw, so the serialized URI names a different host | >= 2.10.0 | FIX-PARSE-PATCH |
| addressable | CVE-2026-141539 | Medium | Addressable native IDNA backend truncates a host at a pct-encoded NUL when normalizing | >= 2.10.0 | FIX-PARSE-PATCH |
| addressable | GHSA-4w5q-wg7v-w6gp | Medium | Regular Expression Denial of Service in Addressable templates with several exploded variables | >= 2.9.1 | FIX-PARSE-PATCH |
| addressable | GHSA-8gmh-2hhj-2hv9 | Medium | Addressable URI normalization resolves some dotted path segments to the wrong path | >= 2.9.1 | FIX-PARSE-PATCH |
| addressable | GHSA-9crm-g4mf-wc5j | Medium | Addressable display_uri can show misleading hosts with invalid Punycode A-labels | >= 2.9.1 | FIX-PARSE-PATCH |
| addressable | CVE-2026-141524 | Low | Addressable::Template#match and #extract take variable names from the URI, so a URI can add or reassign variables | >= 2.10.0 | FIX-PARSE-PATCH |
| addressable | CVE-2026-141530 | Low | Addressable pure IDNA implementation skips the nameprep bidi rule, so hosts under different domains can display identically | >= 2.10.0 | FIX-PARSE-PATCH |
| addressable | CVE-2026-141531 | Low | Addressable display_uri shows a deceptive label boundary for a host label that decodes to U+3002 | >= 2.10.0 | FIX-PARSE-PATCH |
| addressable | CVE-2026-141532 | Low | Addressable URI#origin= takes the host from the userinfo | >= 2.10.0 | FIX-PARSE-PATCH |
| addressable | CVE-2026-141535 | Low | Addressable URI#hostname strips brackets from hosts that aren't IP literals | >= 2.10.0 | FIX-PARSE-PATCH |
| addressable | CVE-2026-141536 | Low | Addressable URI#request_uri returns control characters unencoded with possible HTTP request splitting | >= 2.10.0 | FIX-PARSE-PATCH |
| addressable | CVE-2026-141537 | Low | Addressable URI normalization takes quadratic time on long runs of combining marks | >= 2.10.0 | FIX-PARSE-PATCH |
| addressable | GHSA-539f-xcgw-2gjg | Low | Addressable display_uri can show misleading hosts containing bidi and invisible characters | >= 2.9.1 | FIX-PARSE-PATCH |
| loofah | CVE-2026-73490 | Medium | SVG `href` attribute bypasses local-reference restriction in Loofah | >= 2.25.2 | FIX-HTML-PATCH |
| loofah | GHSA-345x-3rq2-jfrm | Medium | SVG `<textPath>` and `<mpath>` bypass local-reference restriction in Loofah | >= 2.25.3 | FIX-HTML-PATCH |
| loofah | GHSA-h6v6-rg66-fqj4 | Medium | Mutation XSS in Loofah HTML5 scrubbers through unescaped attribute values | >= 2.25.3 | FIX-HTML-PATCH |
| loofah | GHSA-m3x9-938q-5767 | Medium | CSS url() sanitization bypass via escaped parentheses in Loofah | >= 2.25.3 | FIX-HTML-PATCH |
| loofah | GHSA-mf2j-8f84-cc9q | Medium | Regular expression denial of service in Loofah's SVG local-reference check | >= 2.25.3 | FIX-HTML-PATCH |
| loofah | CVE-2026-73491 | Unknown | Loofah `allowed_uri?` does not detect `javascript:` URIs split by named whitespace character references | >= 2.25.2 | FIX-HTML-PATCH |
| loofah | GHSA-5qhf-9phg-95m2 | Unknown | Loofah `allowed_uri?` does not detect `javascript:` URIs split by numeric character references without semicolons | >= 2.25.2 | FIX-HTML-PATCH |
| loofah | GHSA-p9wj-w8xq-vjx6 | Unknown | Loofah allowed_uri? treats javascript&#x3a alert(1) as safe | >= 2.25.3 | FIX-HTML-PATCH |
| actionview | GHSA-2p2f-4rq4-gjwc | Medium | Possible XSS vulnerability in Action View text helpers | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| actionview | GHSA-68p9-83h6-5wpj | Medium | Possible XSS vulnerability in Action View tag helpers | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| actionview | GHSA-rq8q-p985-fjq7 | Medium | Possible XSS vulnerability in Action View strip_tags | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| actionview | GHSA-v6rj-xm57-3p59 | Medium | Possible XSS vulnerability in Action View highlight helper | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| actionview | CVE-2026-33168 | Unknown | Rails has a possible XSS vulnerability in its Action View tag helpers | ~> 7.2.3, >= 7.2.3.1, ~> 8.0.4, >= 8.0.4.1, >= 8.1.2.1 | FIX-RAILS-PATCH |
| rails-html-sanitizer | GHSA-cpgf-5mjf-73p7 | Medium | Possible regular expression denial of service with certain configurations of rails-html-sanitizer | >= 1.7.2 | FIX-HTML-PATCH |
| rails-html-sanitizer | GHSA-h7wh-q2qr-458c | Medium | Possible XSS via shared scrubber state in concurrent rails-html-sanitizer calls | >= 1.7.2 | FIX-HTML-PATCH |
| rails-html-sanitizer | CVE-2026-73648 | Unknown | Possible XSS vulnerability with certain configurations of rails-html-sanitizer | >= 1.7.1 | FIX-HTML-PATCH |
| sinatra | CVE-2024-21510 | Medium | Sinatra vulnerable to Reliance on Untrusted Inputs in a Security Decision | >= 4.1.0 | FIX-RACK3 |
| sinatra | CVE-2025-61921 | Unknown | Sinatra is vulnerable to ReDoS through ETag header value generation | >= 4.2.0 | FIX-RACK3 |
| mail | CVE-2026-63435 | Medium | Email address spoofing via malformed RFC 2047 encoded-words in mail | >= 2.9.1 | FIX-PATCH-OTHERS |
| actionmailbox | GHSA-5957-c7qm-m469 | Low | Possible signature replay in Action Mailbox Mailgun ingress | ~> 8.0.5, >= 8.0.5.2, >= 8.1.4.1 | FIX-RAILS-PATCH |
| json | CVE-2026-54696 | Low | JSON generator heap buffer overflow when streaming to an IO | >= 2.19.9 | FIX-PATCH-OTHERS |
| crass | CVE-2026-116695 | Unknown | Incorrect tokenization of bad URLs enables CSS sanitizer bypass | >= 1.0.8 | FIX-PARSE-PATCH |
| crass | CVE-2026-61845 | Unknown | Large numeric exponents cause CPU and memory denial of service | >= 1.0.7 | FIX-PARSE-PATCH |
| crass | CVE-2026-61846 | Unknown | Deeply nested CSS blocks and functions can trigger a SystemStackError or excessive memory usage | >= 1.0.7 | FIX-PARSE-PATCH |
| crass | CVE-2026-61847 | Unknown | A large number of adjacent CSS comments can trigger a SystemStackError | >= 1.0.7 | FIX-PARSE-PATCH |
| crass | CVE-2026-61848 | Unknown | Non-ASCII characters cause superlinear CPU consumption | >= 1.0.7 | FIX-PARSE-PATCH |
| bcrypt | CVE-2026-33306 | Unknown | bcrypt-ruby has an Integer Overflow that Causes Zero Key-Strengthening Iterations at Cost=31 on JRuby | >= 3.1.22 | FIX-PATCH-OTHERS |

## 7. brakeman の仕分け（38 件 → 現在 23 件）

`config/brakeman.ignore` に残っている **23 件はすべて誤検知**。Brakeman の追跡が
実際のデータフローと合っていないもの（`\A`/`\z` 済みの正規表現、固定 SQL 断片の補間、
`Dir.mktmpdir` の値、許可リストで担保済みの `constantize`、`page_entries_info` が返す
安全な HTML、`react_component` の JSON props、テストコードの `eval` など）。

| 深刻度 | 種類 | 位置 | 分類 | 改修案 |
|--------|------|------|------|--------|
| High | Remote Code Execution | `app/controllers/admin2/listings/listing_fields_controller.rb:17` | 誤検知 | FIX-CF |
| High | Remote Code Execution | `app/controllers/admin2/listings/listing_fields_controller.rb:109` | 誤検知 | FIX-CF |
| High | Format Validation | `app/models/domain_setup.rb:41` | 誤検知 | — |
| High | SQL Injection | `app/models/person.rb:184` | 誤検知 | — |
| High | SQL Injection | `app/models/transaction.rb:134` | 誤検知 | — |
| High | Remote Code Execution | `app/services/admin/person_custom_fields_service.rb:86` | 誤検知 | FIX-CF |
| Medium | SQL Injection | `app/models/listing.rb:164` | 誤検知 | — |
| Medium | Command Injection | `app/models/listing_image.rb:246` | 誤検知 | FIX-SHELL |
| Medium | SQL Injection | `app/models/transaction.rb:142` | 誤検知 | — |
| Medium | SQL Injection | `app/models/transaction.rb:149` | 誤検知 | — |
| Medium | Cross-Site Scripting | `app/views/invitations/new.haml:3` | 誤検知 | — |
| Weak | Redirect | `app/controllers/communities_controller.rb:64` | 誤検知 | — |
| Weak | Cross-Site Scripting | `app/views/admin/community_listings/_table.haml:21` | 誤検知 | — |
| Weak | Cross-Site Scripting | `app/views/admin2/listings/manage_listings/index.haml:22` | 誤検知 | — |
| Weak | Cross-Site Scripting | `app/views/admin2/transactions_reviews/conversations/index.haml:25` | 誤検知 | — |
| Weak | Cross-Site Scripting | `app/views/admin2/transactions_reviews/manage_reviews/index.haml:21` | 誤検知 | — |
| Weak | Cross-Site Scripting | `app/views/admin2/transactions_reviews/manage_transactions/index.haml:25` | 誤検知 | — |
| Weak | Cross-Site Scripting | `app/views/admin2/users/invitations/index.haml:28` | 誤検知 | — |
| Weak | Cross-Site Scripting | `app/views/comments/create.js.erb:11` | 誤検知 | — |
| Weak | Cross-Site Scripting | `app/views/listings/show.haml:346` | 誤検知 | — |
| Weak | Cross-Site Scripting | `app/views/people/show.haml:103` | 誤検知 | — |
| Weak | Dangerous Eval | `features/step_definitions/admin_transaction_steps.rb:4` | 誤検知 | — |
| Weak | Dangerous Eval | `features/step_definitions/admin_transaction_steps.rb:28` | 誤検知 | — |

`FIX-CF` / `FIX-SHELL` は「警告は消せないがコードを堅くできる」提案として残している（§8）。

### 7.1 コード修正で消した 15 件（#157 / #192）

ignore から削除済み。コードは直っており、警告も出ていない（`brakeman -q -z` が 0 warnings）。

| 深刻度 | 種類 | 位置 | 改修案 | どう直したか |
|--------|------|------|--------|--------------|
| Medium | SQL Injection | `app/models/transaction.rb:122` | FIX-SQL-ORDER | `with_payment_conversation_latest` の中で並び順を確定させ、`desc` 以外は ASC に落とす（#157） |
| Medium | SQL Injection | `app/models/transaction.rb:359` | FIX-SQL-BIND | `where(person_id: person_id)` のバインドに変更（#157） |
| Weak | SQL Injection | `app/controllers/admin2/listings/categories_controller.rb:92` | FIX-SQL-UPDATE | 整数化した値を `where(id: id).update_all(sort_priority: ...)` のバインドで書く（#192。SQL 文字列を組み立てない） |
| Weak | SQL Injection | `app/services/transaction_service/store/transaction.rb:127` | FIX-SQL-BIND | `where.not(person_id: person_id)` のバインドに変更（#157） |
| Weak | Cross-Site Scripting | `app/views/admin2/dashboard/index.haml:11` | FIX-XSS | `t_html`（補間値をエスケープして `html_safe` を返すヘルパー）に統一（#192） |
| Weak | Cross-Site Scripting | `app/views/admin2/general/domains/_header.haml:4` | FIX-XSS | 同上（`t_html` / #192） |
| Weak | Cross-Site Scripting | `app/views/admin2/general/domains/_step_0.haml:12` | FIX-XSS | 同上（`t_html` / #192） |
| Weak | Cross-Site Scripting | `app/views/admin2/general/domains/_step_7.haml:5` | FIX-XSS | 同上（`t_html` / #192） |
| Weak | Cross-Site Scripting | `app/views/admin2/general/domains/_step_7.haml:11` | FIX-XSS | 同上（`t_html` / #192） |
| Weak | Cross-Site Scripting | `app/views/admin2/general/domains/_step_7.haml:16` | FIX-XSS | 同上（`t_html` / #192） |
| Weak | Cross-Site Scripting | `app/views/admin2/transactions_reviews/conversations/show.haml:19` | FIX-XSS | 同上（`t_html` / #192） |
| Weak | Cross-Site Scripting | `app/views/admin2/transactions_reviews/manage_transactions/show.haml:16` | FIX-XSS | 同上（`t_html` / #192） |
| Weak | Cross-Site Scripting | `app/views/community_mailer/_community_update_listing-v2.html.haml:10` | FIX-XSS | #157 で `h()` によりエスケープ済み。ignore だけが古く残っていたので削除し、#192 で `t_html` に統一 |
| Weak | Cross-Site Scripting | `app/views/community_memberships/_confirmation_form.haml:12` | FIX-XSS | #157 で `content_tag(:b, ...)` によりエスケープ済み。ignore だけが古く残っていたので削除し、#192 で `t_html` に統一 |
| Weak | Cross-Site Scripting | `app/views/community_memberships/_confirmation_form.haml:23` | FIX-XSS | #157 で `h()` によりエスケープ済み。ignore だけが古く残っていたので削除し、#192 で `t_html` に統一 |

- 15 件のうち 6 件（FIX-SQL-ORDER 1 / FIX-SQL-BIND 2 / FIX-XSS 3）は #157 で
  すでに修正済みだった。ignore のエントリだけが古く、警告とも一致しない状態（obsolete）で
  残っていたので、#192 で実測して削除した。
- 残り 9 件（FIX-XSS 8 / FIX-SQL-UPDATE 1）を #192 で修正した。
  XSS は「翻訳に埋め込む値はエスケープ済みの値を返すヘルパーを 1 つ作って全部そこを通す」形に
  寄せた（`TranslationHelper#t_html`）。個別に `h()` を足す対症療法はしない。

### 7.2 #192 で足した回帰 spec

| spec | 何を固定するか | 修正前の挙動 |
|------|----------------|--------------|
| `spec/helpers/translation_helper_spec.rb` | `t_html` が補間値をエスケープし、`html_safe` な値（`link_to`）はそのまま通し、`count:` は I18n にそのまま渡す | `t_html` が無い（`NoMethodError`） |
| `spec/views/admin2/general/domains/header_spec.rb` | コミュニティドメインの HTML をエスケープして出す | `<script>` がそのまま出力される |
| `spec/views/admin2/transactions_reviews/conversations/show_spec.rb` | 参加者の表示名の HTML をエスケープして出す | `<img src=x onerror=alert(1)>` がそのまま出力される |
| `spec/mailers/community_mailer_spec.rb`（`view helpers`） | メール本文のビューから `t_html` が使える（`helper :translation`） | `undefined method 't_html'` |
| `spec/requests/admin2_categories_spec.rb`（並び替え 2 例） | 並び順が `sort_priority` に書かれ、整数でない値は整数化されて断片は無視される | 挙動は同じ（SQL 組み立ての変更で壊れないことを固定） |
| `spec/views/community_memberships/confirmation_form_spec.rb` | 確認待ちメールの HTML をエスケープ（#157 で追加、`t_html` 経由でも維持） | — |


## 8. 別 Issue に分ける提案

| ID | 提案タイトル | 対象 | 完了条件 |
|----|-------------|------|---------|
| FIX-PASSENGER | Passenger を 6.2.2 以上に更新する（Critical 1 / High 1） | `Gemfile`、`ansible/`、本番イメージ | ステージングで起動確認、`bundler-audit` から passenger の勧告が消える |
| FIX-IMAGE-PROCESSING | image_processing を 2 系に更新する（Critical 2 件） | `Gemfile`、アップロード/サムネイル | 画像アップロード・メール添付画像の E2E が通る |
| FIX-WEBSOCKET | websocket-driver / websocket-extensions を更新する（Critical 1 件） | `Gemfile` | `spec/channels` と ActionCable の疎通確認、勧告が消える |
| FIX-RAILS-PATCH | Rails をパッチ版（8.1.4.1 以降）に更新する | `Gemfile`、`Gemfile.lock` | フルスイート緑、activestorage/actionpack/actionview/activesupport/actionmailbox の勧告が消える（`gem 'rails', '8.1.2'` の完全固定も外す） |
| FIX-RACK-PATCH | rack を 2.2.26 に更新する | `Gemfile` | フルスイート緑、rack の勧告が消える |
| FIX-HTML-PATCH | loofah / rails-html-sanitizer をパッチ更新する | `Gemfile` | サニタイズ関連 spec とフルスイートが緑 |
| FIX-PARSE-PATCH | nokogiri / crass / addressable を更新する | `Gemfile` | フルスイート緑、メール HTML 生成の確認 |
| FIX-PATCH-OTHERS | 実行時依存のパッチ更新をまとめて行う | `Gemfile` | concurrent-ruby / msgpack / json / bcrypt / mail / net-imap / faraday / oauth2 の勧告が消える（oauth2 は SNS ログインの実機確認） |
| FIX-RACK3 | Rack 3 へ移行し、sinatra / rack-protection を更新する | `Gemfile`、`activerecord-session_store`、`rack-attack` | Rack 3 で起動・フルスイート緑、sinatra 系の勧告が消える |
| FIX-SELENIUM | selenium-webdriver を 4.35 以上に更新し、rubyzip 3 系へ上げる | `Gemfile` | システムスペックが緑、rubyzip の勧告が消える |
| FIX-NPM | npm audit を CI に追加し、`client/` の 137 件を解消する | `client/`、CI | `npm audit --audit-level=high` が緑、CI にゲートを追加 |
| FIX-XSS | `t(...).html_safe` の補間値をエスケープする（11 件） | admin2 / mailer のビュー | 該当 11 件の警告が消え、表示が変わらないことを確認 |
| FIX-SQL-BIND | `where` の文字列補間をバインドに置き換える（2 件） | `app/models/transaction.rb`、`app/services/transaction_service/store/transaction.rb` | 警告が消え、既存 spec が緑 |
| FIX-SQL-UPDATE | カテゴリ並び替えの `update_all` を整数化 + バインドにする | `app/controllers/admin2/listings/categories_controller.rb` | 警告が消え、並び替えのシステムスペックが緑 |
| FIX-CF | `params[:field_type].constantize` を許可リストの Hash 参照にする（3 件） | `admin2/listings/listing_fields_controller.rb`、`app/services/admin/person_custom_fields_service.rb` | 警告が消え、カスタムフィールドの作成/編集 spec が緑 |
| FIX-SHELL | メール用画像合成のシェル呼び出しを `system(..., chdir:)` にする | `app/models/listing_image.rb` | 警告が消え、画像合成の spec が緑 |
| FIX-SQL-ORDER | 並び順の `Arel.sql` 補間をやめる | `app/models/transaction.rb` | 警告が消え、管理画面の並び替え spec が緑 |

**2026-12-12 の状況**: FIX-XSS / FIX-SQL-BIND / FIX-SQL-UPDATE / FIX-SQL-ORDER は #157 と
#192 で完了（§7.1。`brakeman -q -z` が 0 warnings）。残っているのは、コードを堅くする
提案だが警告自体は消せない FIX-CF / FIX-SHELL（§7 の誤検知）と、依存更新の FIX-* （§4 / §5）。

## 9. 運用

### 9.1 CI が赤くなったとき（新しい勧告が出た）

1. `bundle exec bundler-audit check --update` を手元で実行し、どの gem / 勧告か確認する。
2. **上げられるなら上げる**（`bundle update <gem> --conservative` → 関連 spec → フルスイート）。
   解消したら `.bundler-audit.yml` からその gem のブロックを削除する。
3. 上げられないなら `.bundler-audit.yml` に 1 行足し、**必ず理由と FIX-* をコメントで書く**。
4. §3 と §5 / §6 を更新する（この文書が正本）。

### 9.2 brakeman の警告が増えたとき

1. `bundle exec brakeman -q --no-pager` で内容を確認する。
2. 誤検知なら `config/brakeman.ignore` に `[誤検知]` と根拠（なぜ到達しないか）を書いて追加する。
3. 実リスクなら **まずコードを直す**。直せない事情があるときだけ `[別Issue/コード修正で消せる]` として
   FIX-* を添えて記録する。
4. 直した警告は `config/brakeman.ignore` から削除する。

### 9.3 定期的な突合

Dependabot の週次 PR と、この文書の「最終更新」を見て四半期に 1 回は全件を見直す。
見送り理由が古くなっていたら（例: 上流で制約が外れた）その回で解消する。

## 10. 制約・注意

- **ローカルの rspec はビューを描画する spec が落ちる**（この作業環境では webpack の `vendor-bundle` が
  未ビルドのため `Sprockets::FileNotFound` になる）。そのため gem 更新の検証は
  「モデル / サービス / コントローラ spec + 個別のスモークテスト」で行い、
  ビュー系は CI のフルスイートで確認する前提にしている。
- `css_parser` を 3.6.0 にした検証は、premailer を直接叩くスモークテスト（`to_inline_css` /
  `to_plain_text` が `@media` / `:hover` を保持したままインライン化できること）で行った。
  メーラの実配信は CI の `spec/mailers` で確認する。
- Brakeman の confidence は既定（Weak を含む）で回している。Weak を落とすと `-z` が効かなくなるため、
  Weak も「誤検知である根拠」を書いて ignore する方針にした。
- `bundler-audit` の設定は `ignore:` の配列しか持てない（gem 単位のキーが無い）。理由は YAML コメントで
  持たせているので、**整形ツールでコメントを消さない**こと。
