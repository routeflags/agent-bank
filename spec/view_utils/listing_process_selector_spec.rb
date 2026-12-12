require_relative "../../app/view_utils/listing_process_selector"
require 'active_support'
require 'active_support/core_ext/object/blank'
require 'ostruct'

# 決済あり / なしの選択（Issue #189）。
# 特に「保存し直しで preauthorize が none に戻らない」ことを固定する。
describe ListingProcessSelector do
  # 本番相当（community 6）の transaction_processes
  let(:processes) do
    [
      OpenStruct.new(id: 17, process: :none, author_is_seller: true),
      OpenStruct.new(id: 19, process: :preauthorize, author_is_seller: true),
      OpenStruct.new(id: 18, process: :none, author_is_seller: false),
      OpenStruct.new(id: 20, process: :preauthorize, author_is_seller: false)
    ]
  end
  let(:payment_types) { :stripe }
  let(:community) do
    OpenStruct.new(active_payment_types: payment_types, transaction_processes: processes)
  end
  # shape 14（order_type）は process=none(17) を持つ
  let(:shape_process_id) { 17 }
  let(:selector) do
    described_class.new(community: community, default_process_id: shape_process_id)
  end

  describe "#default_id" do
    it "決済設定が有効なら preauthorize を既定にする" do
      expect(selector.default_id).to eq(19)
    end

    context "決済設定が無い場合" do
      let(:payment_types) { nil }

      it "shape の process をそのまま使う（決済できない出品を作らない）" do
        expect(selector.default_id).to eq(17)
      end
    end

    context "shape の向きが author_is_seller=false の場合" do
      let(:shape_process_id) { 18 }

      it "同じ向きの preauthorize を選ぶ" do
        expect(selector.default_id).to eq(20)
      end
    end

    context "shape の process が community に無い場合" do
      let(:shape_process_id) { 99 }

      it "shape の process をそのまま使う" do
        expect(selector.default_id).to eq(99)
      end
    end
  end

  describe "#resolve" do
    it "選択が無い新規出品は既定（preauthorize）を使う" do
      expect(selector.resolve).to eq(19)
    end

    it "決済ありを選ぶと preauthorize になる" do
      expect(selector.resolve(online_payments: "1")).to eq(19)
      expect(selector.resolve(online_payments: true)).to eq(19)
    end

    it "決済なしを選ぶと none になる" do
      expect(selector.resolve(online_payments: "0", current_process_id: 19)).to eq(17)
    end

    it "選択が無い編集では保存済みの process を維持する" do
      expect(selector.resolve(current_process_id: 19)).to eq(19)
      expect(selector.resolve(current_process_id: 17)).to eq(17)
    end

    it "決済ありの出品を保存し直しても preauthorize のままになる" do
      # フォームが選択値を送らない経路（API 等）でも none に戻らない
      expect(selector.resolve(online_payments: "1", current_process_id: 19)).to eq(19)
      expect(selector.resolve(online_payments: nil, current_process_id: 19)).to eq(19)
    end

    context "決済設定が無い場合" do
      let(:payment_types) { nil }

      it "決済ありを要求されても preauthorize にしない" do
        expect(selector.resolve(online_payments: "1")).to eq(17)
      end
    end

    context "preauthorize process が無い場合" do
      let(:processes) { [OpenStruct.new(id: 17, process: :none, author_is_seller: true)] }

      it "shape の process にフォールバックする" do
        expect(selector.resolve(online_payments: "1")).to eq(17)
        expect(selector.default_id).to eq(17)
      end
    end
  end

  describe "#selectable?" do
    it "決済設定と両方の process があるとき選択肢を出す" do
      expect(selector.selectable?).to eq(true)
    end

    context "決済設定が無い場合" do
      let(:payment_types) { nil }

      it "選択肢を出さない" do
        expect(selector.selectable?).to eq(false)
      end
    end

    context "none process が無い場合" do
      let(:processes) { [OpenStruct.new(id: 19, process: :preauthorize, author_is_seller: true)] }

      it "選択肢を出さない（決済なしを選べない）" do
        expect(selector.selectable?).to eq(false)
      end
    end
  end
end
