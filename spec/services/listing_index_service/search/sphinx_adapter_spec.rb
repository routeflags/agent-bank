# frozen_string_literal: true

require 'rails_helper'

# Issue #208: Sphinx が未設定なら Sphinx を呼ばず DB 検索だけで返し、警告も出さない。
describe ListingIndexService::Search::SphinxAdapter do
  let!(:community) { FactoryBot.create(:community) }
  let!(:listing_shape) { FactoryBot.create(:listing_shape, community_id: community.id) }

  let!(:matching_listing) do
    FactoryBot.create(:listing,
                      community_id: community.id,
                      listing_shape_id: listing_shape.id,
                      title: '文章校正ペルソナ',
                      description: '文章を直します')
  end

  let!(:other_listing) do
    FactoryBot.create(:listing,
                      community_id: community.id,
                      listing_shape_id: listing_shape.id,
                      title: '画像生成ペルソナ',
                      description: '画像を作ります')
  end

  let(:search) do
    {
      keywords: '文章',
      fields: [],
      per_page: 20,
      page: 1,
      include_closed: false
    }
  end

  def listing_ids(result)
    result.data[:listings].map { |l| l[:id] }
  end

  def run_search(search_params = search)
    described_class.new.search(community_id: community.id,
                               search: search_params,
                               includes: [])
  end

  around do |example|
    original = ENV['SPHINX_HOST']
    example.run
  ensure
    ENV['SPHINX_HOST'] = original
  end

  context 'Sphinx が未設定（SPHINX_HOST なし）のとき' do
    before { ENV.delete('SPHINX_HOST') }

    it 'Sphinx を呼ばず、キーワードを DB 検索（LIKE）で絞って返す' do
      expect(Listing).not_to receive(:search)

      expect(listing_ids(run_search)).to eq([matching_listing.id])
    end

    it '警告ログを出さない' do
      expect(Rails.logger).not_to receive(:warn).with(/\[SphinxAdapter\]/)

      run_search
    end

    it 'DB 検索と検索エンジンの両方が要る組み合わせでもエラーにせず DB で返す' do
      result = run_search(search.merge(author_id: matching_listing.author_id,
                                       include_closed: true))

      expect(listing_ids(result)).to eq([matching_listing.id])
    end
  end

  context 'Sphinx が設定されている（SPHINX_HOST あり）とき' do
    before { ENV['SPHINX_HOST'] = '127.0.0.1' }

    it '接続できれば Sphinx の結果を返す' do
      sphinx_result = [other_listing]
      allow(sphinx_result).to receive(:total_entries).and_return(1)
      expect(Listing).to receive(:search).and_return(sphinx_result)
      expect(Rails.logger).not_to receive(:warn).with(/\[SphinxAdapter\]/)

      expect(listing_ids(run_search)).to eq([other_listing.id])
    end

    it '接続できないときは警告を出して DB 検索にフォールバックする' do
      allow(Listing).to receive(:search)
        .and_raise(ThinkingSphinx::ConnectionError.new('Searchd unavailable'))
      expect(Rails.logger).to receive(:warn).with(/\[SphinxAdapter\] Sphinx unavailable/)

      expect(listing_ids(run_search)).to eq([matching_listing.id])
    end
  end
end
