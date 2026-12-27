module ListingIndexService::Search

  # Sphinx（ThinkingSphinx）を使うかどうかの唯一の判定（Issue #208）。
  #
  # 本番（compose.production.yaml）には searchd を置いていない。それでも
  # ThinkingSphinx を呼んでいたため、検索のたびに接続エラーになり、
  # `[SphinxAdapter] Sphinx unavailable` の警告ログだけが増えていた
  # （7 日で 631 行）。
  #
  # そこで「Sphinx を使うか」は接続先（SPHINX_HOST）の有無だけで決める。
  # config/thinking_sphinx.yml の address も同じ ENV を見ている。
  #
  # - SPHINX_HOST あり: Sphinx 検索とインデックス定義を有効にする
  # - SPHINX_HOST なし（既定）: Sphinx には一切触れず、検索は DB 経路
  #   （DatabaseSearchHelper）のみで完結する
  #
  # 判断の理由と、将来 Sphinx を入れる条件は
  # documents/plans/dev/20261228_issue208_sphinx_search_engine.md。
  module SphinxConfig
    module_function

    # Sphinx に接続する設定があるか。
    #
    # @return [Boolean]
    def enabled?
      ENV['SPHINX_HOST'].to_s.strip.present?
    end

    # ThinkingSphinx のインデックス定義（= 差分インデックス用の
    # DelayedDelta コールバック）を有効にするか。
    #
    # Sphinx が無い環境でインデックスを定義すると、出品やカスタムフィールドの
    # 保存のたびに差分インデックスのジョブが積まれ、worker が失敗し続ける。
    # インデックスも Sphinx の有無に従わせる。
    #
    # @return [Boolean]
    def indexing_enabled?
      enabled? && APP_CONFIG.use_thinking_sphinx_indexing.to_s.casecmp('true').zero?
    end
  end
end
