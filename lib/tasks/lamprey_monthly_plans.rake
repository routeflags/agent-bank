# 月額プランの運用タスク（Issue #179）。
#
# 使い方:
#   bin/rails 'lamprey:plans:seed_defaults[1]'      # 仮の初期プランを作る
#   bin/rails 'lamprey:plans:dunning[1]'            # 3 日経過分を停止
#   CONFIRM=1 bin/rails 'lamprey:plans:credit_invoice[in_xxx,1]'
#
# seed_defaults の金額・付与率は「叩き台」であり、正式な付与率は管理画面で
# 決めること（仮値であることをコードにも残す）。
namespace :lamprey do
  namespace :plans do
    desc "仮の月額プランを作成する（price/付与率は仮値）"
    task :seed_defaults, %i[community_id] => :environment do |_t, args|
      community_id = args[:community_id].to_s.strip
      # 未指定なら、コミュニティが 1 つだけのときはそれを使う（本番は 1 つ）。
      # 複数あるときに推測すると、別のコミュニティにプランを作って
      # 管理画面に出ない事故になる（Issue #194）。
      if community_id.empty?
        ids = Community.order(:id).pluck(:id)
        if ids.size == 1
          community_id = ids.first.to_s
        else
          abort "[lamprey:plans:seed_defaults] community_id を指定してください（候補: #{ids.join(', ')}）"
        end
      end

      # 存在しない community_id を弾く。`find_or_initialize_by` は検証が無いと
      # そのまま外部キーを書き、カタログから引けなくなる（Issue #194）。
      unless Community.exists?(id: community_id.to_i)
        abort "[lamprey:plans:seed_defaults] community_id=#{community_id} は存在しません" \
              "（候補: #{Community.order(:id).pluck(:id).join(', ')}）"
      end

      # 仮値（正式な付与率は管理画面で決める）。
      defaults = [
        { name: "ライト", price_cents: 1_000, credit_rate_percent: 110 },
        { name: "スタンダード", price_cents: 3_000, credit_rate_percent: 120 },
        { name: "プロ", price_cents: 10_000, credit_rate_percent: 130 }
      ]

      defaults.each_with_index do |attrs, index|
        plan = MonthlyPlan.find_or_initialize_by(
          community_id: community_id.to_i,
          name: attrs[:name]
        )
        plan.assign_attributes(
          price_cents: attrs[:price_cents],
          credit_rate_percent: attrs[:credit_rate_percent],
          position: index + 1,
          active: true
        )
        plan.save!
        puts "[lamprey:plans] plan #{plan.id} #{plan.name} " \
             "#{plan.price_cents}円 -> #{plan.monthly_credit_cents}"
      end
      puts "[lamprey:plans] Stripe の Price ID は管理画面で入力してください"
    end

    desc "支払い失敗から 3 日経過した月額プランを停止する"
    task :dunning, %i[community_id] => :environment do |_t, args|
      community_id = args[:community_id].to_s.strip
      result = MonthlyPlanDunningJob
               .new(community_id.empty? ? nil : community_id.to_i)
               .perform
      puts "[lamprey:plans:dunning] suspended=#{result[:suspended]} " \
           "failed=#{result[:failed]}"
    end

    desc "請求書を指定して手動で付与する（Webhook が漏れたときの復旧）"
    task :credit_invoice, %i[invoice_id community_id] => :environment do |_t, args|
      invoice_id = args[:invoice_id].to_s.strip
      community_id = args[:community_id].to_s.strip
      if invoice_id.empty? || community_id.empty?
        abort "[lamprey:plans:credit_invoice] invoice_id と community_id を指定"
      end

      community = Community.find(community_id.to_i)
      invoice = StripeService::API::StripeAPIWrapper.with_stripe_payment_config(
        community
      ) { Stripe::Invoice.retrieve(invoice_id) }

      if invoice.nil?
        abort "[lamprey:plans:credit_invoice] Stripe が未設定です"
      end

      # 冪等なので何度実行しても二重付与にならない。
      result = StripeService::MonthlyPlanCredit.call(invoice)
      puts "[lamprey:plans:credit_invoice] status=#{result.status} " \
           "amount=#{result.amount_cents} credit=#{result.credit_cents}"
    end
  end
end
