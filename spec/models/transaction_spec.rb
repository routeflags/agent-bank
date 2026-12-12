# frozen_string_literal: true

require 'spec_helper'

# 取引一覧の並び順の組み立て（Issue #157）。
#
# 並べ替えの方向は `Arel.sql` に文字列として入るため、呼び出し側の whitelist に
# 任せず scope 自身で確定させる。
describe Transaction do
  describe '.with_payment_conversation_latest' do
    it 'desc は DESC、asc は ASC で並べる' do
      expect(Transaction.with_payment_conversation_latest('desc').to_sql).to match(/DESC\s*\z/)
      expect(Transaction.with_payment_conversation_latest('ASC').to_sql).to match(/ASC\s*\z/)
    end

    it '未知の値は ASC に落とし、SQL 断片として解釈させない' do
      sql = Transaction.with_payment_conversation_latest('desc; DROP TABLE people --').to_sql

      expect(sql).to match(/ASC\s*\z/)
      expect(sql).not_to include('DROP')
    end
  end
end
