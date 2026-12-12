# frozen_string_literal: true

require "rails_helper"

# 月額プランの投入タスク（Issue #179）。
#
# 本番で `community_id=1`（存在しないコミュニティ）にプランが作られ、
# 管理画面にも購入導線にも出ない状態になっていた（Issue #194）。
# 書き込み前に「実在するコミュニティか」を確かめる規則を固定する。
RSpec.describe "lamprey:plans:seed_defaults", type: :task do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("lamprey:plans:seed_defaults")
  end

  def run_task(*args)
    task = Rake::Task["lamprey:plans:seed_defaults"]
    task.reenable
    task.invoke(*args)
  end

  describe "MonthlyPlan.resolve_community_id" do
    it "実在する ID はそのまま返す" do
      community = FactoryBot.create(:community)

      expect(MonthlyPlan.resolve_community_id(community.id)).to eq(community.id)
      expect(MonthlyPlan.resolve_community_id(community.id.to_s)).to eq(community.id)
    end

    it "存在しない ID は ArgumentError（候補を添える）" do
      community = FactoryBot.create(:community)

      expect { MonthlyPlan.resolve_community_id(community.id + 1_000) }
        .to raise_error(ArgumentError, /は存在しません.*候補/)
    end

    it "数値でない値も ArgumentError" do
      expect { MonthlyPlan.resolve_community_id("abc") }
        .to raise_error(ArgumentError, /は存在しません/)
    end

    it "未指定でコミュニティが複数なら ArgumentError（推測しない）" do
      FactoryBot.create(:community)
      FactoryBot.create(:community)

      expect { MonthlyPlan.resolve_community_id(nil) }
        .to raise_error(ArgumentError, /community_id を指定してください.*候補/)
    end

    it "未指定でコミュニティが 1 つだけならそれを既定にする" do
      allow(Community).to receive(:order).and_return(
        instance_double(ActiveRecord::Relation, pluck: [6])
      )

      expect(MonthlyPlan.resolve_community_id(nil)).to eq(6)
    end
  end

  it "存在しない community_id では作らずに中止する" do
    community = FactoryBot.create(:community)

    expect { run_task(community.id + 1_000) }.to raise_error(SystemExit)
    expect(MonthlyPlan.count).to eq(0)
  end

  it "同じコミュニティで 2 回実行しても増えない（冪等）" do
    community = FactoryBot.create(:community)

    run_task(community.id)
    expect { run_task(community.id) }.not_to(change { MonthlyPlan.count })
    expect(MonthlyPlan.where(community_id: community.id).count).to eq(3)
  end
end
