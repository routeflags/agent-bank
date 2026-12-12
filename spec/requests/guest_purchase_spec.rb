# frozen_string_literal: true

require 'spec_helper'

# ゲスト購入の経路が無いことの確認（Issue #152）。
#
# このマーケットプレイスにはゲスト購入が無い。取引の入口（有償・無償とも）は
# `ApplicationController#ensure_logged_in` でログインを要求するため、未ログインの
# まま取引を作ることはできない。ここではその前提を固定し、将来「ログイン不要の
# 購入導線」が入ったときに気づけるようにする（ログインを挟む導線の追加自体は
# 仕様変更なので、このテストを更新するときに検討する）。
describe 'ゲスト購入（未ログインでの取引開始）', type: :request do
  before do
    @domain = 'guest-checkout.custom.org'
    @community = FactoryBot.create(:community, domain: @domain, use_domain: true,
                                               settings: { 'locales' => ['ja'] })
    @seller = FactoryBot.create(:person, community_id: @community.id,
                                         member_of: @community)
    @listing = FactoryBot.create(:listing, community_id: @community.id,
                                           author: @seller,
                                           listing_shape_id: 123)
  end

  def login_required_redirect?
    response.status == 302 && response.location.to_s.include?('/login')
  end

  it '有償の購入開始（GET .../initiate）はログインを要求し、取引を作らない' do
    expect do
      get "http://#{@domain}/ja/listings/#{@listing.id}/initiate",
          params: { listing_id: @listing.id }
    end.not_to(change { Transaction.count })

    expect(login_required_redirect?).to eq true
  end

  it '購入の確定（POST .../initiated）もログインを要求する' do
    expect do
      post "http://#{@domain}/ja/listings/#{@listing.id}/initiated",
           params: { listing_id: @listing.id }
    end.not_to(change { Transaction.count })

    expect(login_required_redirect?).to eq true
  end

  it '無償の問い合わせ（POST .../create_contact）もログインを要求する' do
    expect do
      post "http://#{@domain}/ja/listings/#{@listing.id}/create_contact",
           params: { listing_conversation: { content: 'hello' } }
    end.not_to(change { Transaction.count })

    expect(login_required_redirect?).to eq true
  end
end
