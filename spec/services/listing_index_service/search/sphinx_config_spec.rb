# frozen_string_literal: true

require 'rails_helper'

# Issue #208: Sphinx（ThinkingSphinx）を使うかどうかは SPHINX_HOST だけで決める。
describe ListingIndexService::Search::SphinxConfig do
  around do |example|
    original = ENV['SPHINX_HOST']
    example.run
  ensure
    ENV['SPHINX_HOST'] = original
  end

  describe '.enabled?' do
    it 'SPHINX_HOST が未設定なら false（Sphinx を呼ばない）' do
      ENV.delete('SPHINX_HOST')

      expect(described_class.enabled?).to be false
    end

    it 'SPHINX_HOST が空文字なら false（.env に空で置かれている場合）' do
      ENV['SPHINX_HOST'] = ''

      expect(described_class.enabled?).to be false
    end

    it 'SPHINX_HOST が設定されていれば true' do
      ENV['SPHINX_HOST'] = '127.0.0.1'

      expect(described_class.enabled?).to be true
    end
  end

  describe '.indexing_enabled?' do
    it 'SPHINX_HOST が未設定なら false（use_thinking_sphinx_indexing が true でも）' do
      ENV.delete('SPHINX_HOST')

      expect(described_class.indexing_enabled?).to be false
    end

    it 'SPHINX_HOST が有り use_thinking_sphinx_indexing が true なら true' do
      ENV['SPHINX_HOST'] = '127.0.0.1'
      allow(APP_CONFIG).to receive(:use_thinking_sphinx_indexing).and_return(true)

      expect(described_class.indexing_enabled?).to be true
    end

    it 'use_thinking_sphinx_indexing が false なら false' do
      ENV['SPHINX_HOST'] = '127.0.0.1'
      allow(APP_CONFIG).to receive(:use_thinking_sphinx_indexing).and_return('false')

      expect(described_class.indexing_enabled?).to be false
    end
  end
end
