# Sphinx が無い環境（SPHINX_HOST 未設定）ではインデックスを定義しない（Issue #208）。
# 定義すると差分インデックスのコールバックが有効になり、保存のたびに
# 失敗するジョブが積まれる。
if ListingIndexService::Search::SphinxConfig.indexing_enabled?
  ThinkingSphinx::Index.define :custom_field_value, :with => :active_record, :delta => ThinkingSphinx::Deltas::DelayedDelta do

    #Thinking Sphinx will automatically add the SQL command SET NAMES utf8 as
    # part of the indexing process if the database connection settings have
    # encoding set to utf8. This is default in Rails but with Heroku, we need to
    # be explicit.
    set_property :utf8? => true

    # attributes
    has listing_id
    has custom_field_id
    has numeric_value

  end
end
