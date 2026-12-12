# frozen_string_literal: true

# Issue #189: 決済なし（process=none）の既存出品を決済あり（preauthorize）へ移行する。
#
# 出品の transaction_process_id は listing_shape からコピーされていたため、
# 単一 shape（order_type, process=none）の marketplace では全出品が決済なしに
# なっていた。出品フォームで決済あり/なしを選べるようにしたが（#189）、既存
# 出品はコードでは自動移行せず、このタスクで明示的に移行する。
#
# 既定はドライラン（対象の出力のみ）で、適用は `COMMIT=1`
# （`lamprey:normalize_listing_titles` と同じ流儀）。
#
#   bin/rails "lamprey:migrate_listing_payment_process"                     # ドライラン
#   COMMUNITY_ID=6 bin/rails "lamprey:migrate_listing_payment_process"      # 対象 community を限定
#   COMMIT=1 bin/rails "lamprey:migrate_listing_payment_process"            # 適用
#
# 既存取引（transactions）は payment_process を取引ごとに持つため、listing の
# process を変えても過去の取引の記録・状態遷移は変わらない。一方、移行後は
# 出品者の入金設定が無いと購入が失敗するため、適用前に出品者の決済設定を
# 確認すること。`update_columns` を使い `updated_at` は動かさない（並び順・
# キャッシュに影響させない）。
module LampreyListingPaymentProcess
  module_function

  def run(apply:, community_id: nil)
    puts "[lamprey:migrate_listing_payment_process] mode=#{apply ? 'commit' : 'dry-run'}"

    communities = Community.order(:id)
    communities = communities.where(id: community_id) if community_id.present?

    totals = { candidates: 0, migrated: 0, skipped: 0, failed: 0 }
    communities.find_each do |community|
      result = migrate_community(community, apply: apply)
      totals.each_key { |key| totals[key] += result[key] }
    end

    puts "対象 #{totals[:candidates]} 件 / 移行 #{totals[:migrated]} 件 / 対象外 #{totals[:skipped]} 件 / 失敗 #{totals[:failed]} 件"
    if apply
      puts "適用しました: #{totals[:migrated]} 件"
    else
      puts "ドライラン: DB は変更していません。適用するには COMMIT=1 を付けて再実行してください。"
    end
  end

  # @param community [Community]
  # @param apply [Boolean] true なら実際に書き換える（COMMIT=1）
  # @return [Hash] 集計（candidates / migrated / skipped / failed）
  def migrate_community(community, apply:)
    result = { candidates: 0, migrated: 0, skipped: 0, failed: 0 }
    processes = community.transaction_processes.to_a
    none_ids = processes.select { |p| p.process.to_s == 'none' }.map(&:id)

    if none_ids.empty?
      puts "community=#{community.id}: process=none のレコードが無いため対象外"
      return result
    end

    # 向き（author_is_seller）ごとの移行先。出品者が seller の marketplace では
    # author_is_seller=true の preauthorize に移行する。
    preauthorize_by_direction = processes
      .select { |p| p.process.to_s == 'preauthorize' }
      .index_by(&:author_is_seller)

    if preauthorize_by_direction.empty?
      puts "community=#{community.id}: preauthorize process が無いため対象外（管理画面で決済プロセスを作成する）"
      return result
    end

    process_by_id = processes.index_by(&:id)
    community.listings.where(deleted: false, transaction_process_id: none_ids).order(:id).each do |listing|
      result[:candidates] += 1
      current = process_by_id[listing.transaction_process_id]
      target = preauthorize_by_direction[current&.author_is_seller]

      if target.nil?
        result[:skipped] += 1
        puts "  [skip] ##{listing.id} #{listing.title}: 向きの合う preauthorize が無い（author_is_seller=#{current&.author_is_seller.inspect}）"
        next
      end

      puts "  ##{listing.id} #{listing.title} (#{current.process} -> #{target.process})"
      next unless apply

      begin
        listing.update_columns(transaction_process_id: target.id)
        result[:migrated] += 1
      rescue StandardError => e
        result[:failed] += 1
        puts "  [error] ##{listing.id}: #{e.class}: #{e.message}"
      end
    end

    result
  end
end

namespace :lamprey do
  desc '決済なしの出品を決済あり（preauthorize）へ移行する（COMMIT=1 で適用）'
  task migrate_listing_payment_process: :environment do
    LampreyListingPaymentProcess.run(
      apply: ENV['COMMIT'].to_s == '1',
      community_id: ENV['COMMUNITY_ID'].presence
    )
  end
end
