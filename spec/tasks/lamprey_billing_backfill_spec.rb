# frozen_string_literal: true

require "rails_helper"

# 過去の `usage_records.cost_cents` のバックフィル（Issue #196）。
#
# #94 以前は `to_i` 切り捨てで 1 実行 1 セント未満が 0 に潰れていた。
# 既定は dry-run で、`APPLY=1` のときだけ書き換える。
RSpec.describe "lamprey:billing:backfill_cost_cents", type: :task do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("lamprey:billing:backfill_cost_cents")
  end

  after { ENV.delete("APPLY") }

  let(:community) { FactoryBot.create(:community) }
  let(:provider) { FactoryBot.create(:ai_provider, name: "OpenAI") }
  let(:model) do
    FactoryBot.create(:ai_model, ai_provider: provider, model_id: "gpt-4.1",
                                 cost_per_1k_input: 0.002, cost_per_1k_output: 0.008)
  end

  # 100,000 in + 50,000 out = 0.20 + 0.40 = 0.60 USD = 60 セント
  def legacy_record(created_at: Time.zone.parse("2026-10-01 09:00"))
    record = UsageRecord.create!(ai_model: model, input_tokens: 100_000,
                                 output_tokens: 50_000, created_at: created_at)
    # 旧実装（`to_i` 切り捨て）で 0 に潰れていた行を再現する。
    record.update_columns(cost_cents: 0)
    record
  end

  def run_task(from = "2026-10-01", to = "2026-10-31")
    task = Rake::Task["lamprey:billing:backfill_cost_cents"]
    task.reenable
    task.invoke(from, to)
  end

  it "既定は dry-run で書き換えない" do
    record = legacy_record

    expect { run_task }.to output(/dry-run/).to_stdout
    expect(record.reload.cost_cents.to_f).to eq(0.0)
  end

  it "APPLY=1 で再計算し、根拠を metadata に残す" do
    record = legacy_record
    updated_at_before = record.updated_at

    ENV["APPLY"] = "1"
    run_task

    record.reload
    # MariaDB の json 列は Rails から見ると :text なので、読み出しは文字列。
    metadata = record.metadata.is_a?(String) ? JSON.parse(record.metadata) : record.metadata

    expect(record.cost_cents.to_f).to eq(60.0)
    expect(metadata["cost_recomputed_at"]).to be_present
    expect(metadata["cost_recomputed_from"]).to eq(
      "cost_per_1k_input" => "0.002", "cost_per_1k_output" => "0.008"
    )
    expect(metadata["cost_cents_before_recompute"]).to eq("0.0")
    # 行の生成時刻は保つ（updated_at は触らない）。
    expect(record.updated_at.to_i).to eq(updated_at_before.to_i)
  end

  it "期間外の行は対象にしない" do
    outside = legacy_record(created_at: Time.zone.parse("2026-09-01 09:00"))

    ENV["APPLY"] = "1"
    run_task("2026-10-01", "2026-10-31")

    expect(outside.reload.cost_cents.to_f).to eq(0.0)
  end

  it "単価が未設定のモデルはスキップし、保存値を 0 に潰さない" do
    record = legacy_record
    model.update_columns(cost_per_1k_input: nil, cost_per_1k_output: nil)
    record.update_columns(cost_cents: 7)

    ENV["APPLY"] = "1"
    expect { run_task }.to output(/スキップ/).to_stdout

    expect(record.reload.cost_cents.to_f).to eq(7.0)
  end
end
