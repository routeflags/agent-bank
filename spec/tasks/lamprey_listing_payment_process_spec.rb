# frozen_string_literal: true

require "rails_helper"

# 決済なし出品の移行タスクのスペック（Issue #189）。
#
# 固定すること:
#   * 既定はドライラン（DB を変えない）
#   * COMMIT=1 で同じ向きの preauthorize に移行する
#   * preauthorize process が無い community は触らない
RSpec.describe "lamprey:migrate_listing_payment_process", type: :task do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("lamprey:migrate_listing_payment_process")
  end

  let(:community) { FactoryBot.create(:community) }
  let!(:none_process) do
    FactoryBot.create(
      :transaction_process,
      community_id: community.id,
      process: :none,
      author_is_seller: true
    )
  end
  let(:author) { FactoryBot.create(:person, community_id: community.id) }
  let!(:target) do
    FactoryBot.create(:listing, community_id: community.id, author: author,
                                transaction_process_id: none_process.id)
  end

  after do
    ENV.delete("COMMIT")
    ENV.delete("COMMUNITY_ID")
  end

  def run_task
    task = Rake::Task["lamprey:migrate_listing_payment_process"]
    task.reenable
    task.invoke
  end

  it "ドライランでは DB を変更しない" do
    FactoryBot.create(
      :transaction_process,
      community_id: community.id,
      process: :preauthorize,
      author_is_seller: true
    )
    ENV["COMMUNITY_ID"] = community.id.to_s

    expect { run_task }.to output(/dry-run/).to_stdout
    expect { run_task }.to output(/##{target.id} .*\(none -> preauthorize\)/).to_stdout
    expect(target.reload.transaction_process_id).to eq(none_process.id)
  end

  it "COMMIT=1 で同じ向きの preauthorize に移行する" do
    preauthorize = FactoryBot.create(
      :transaction_process,
      community_id: community.id,
      process: :preauthorize,
      author_is_seller: true
    )
    ENV["COMMUNITY_ID"] = community.id.to_s
    ENV["COMMIT"] = "1"

    expect { run_task }.to output(/preauthorize/).to_stdout
    expect(target.reload.transaction_process_id).to eq(preauthorize.id)
  end

  it "preauthorize process が無い community は触らない" do
    ENV["COMMUNITY_ID"] = community.id.to_s
    ENV["COMMIT"] = "1"

    expect { run_task }.to output(/preauthorize process が無い/).to_stdout
    expect(target.reload.transaction_process_id).to eq(none_process.id)
  end
end
