# frozen_string_literal: true

require "rails_helper"

# 月額プランの投入タスク（Issue #179）。
#
# 本番で community_id=1（存在しないコミュニティ）にプランが作られ、
# 管理画面にも購入導線にも出ない状態になっていた（Issue #194）。
# タスクは「実在するコミュニティ」にしか作らないことを固定する。
RSpec.describe "lamprey:plans:seed_defaults", type: :task do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("lamprey:plans:seed_defaults")
  end

  def run_task(*args)
    task = Rake::Task["lamprey:plans:seed_defaults"]
    task.reenable
    task.invoke(*args)
  end

  it "コミュニティが 1 つだけなら引数なしでそこに作る" do
    community = FactoryBot.create(:community)

    expect { run_task }
      .to change { MonthlyPlan.where(community_id: community.id).count }
      .from(0).to(3)
  end

  it "存在しない community_id では作らずに中止する" do
    community = FactoryBot.create(:community)

    expect { run_task(community.id + 1_000) }.to raise_error(SystemExit)
    expect(MonthlyPlan.count).to eq(0)
  end

  it "同じコミュニティで 2 回実行しても増えない（冪等）" do
    community = FactoryBot.create(:community)

    run_task(community.id)
    expect { run_task(community.id) }.not_to change { MonthlyPlan.count }
    expect(MonthlyPlan.where(community_id: community.id).count).to eq(3)
  end
end
