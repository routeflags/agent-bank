module ParamUtils

  # 一覧系 `per_page` の上限（Issue #161 / #167）。
  #
  # 利用者が `?per_page=` で指定できるページサイズは 1〜この値まで。UI が実際に
  # 送る最大値（プロフィールの「すべてのレビューを表示」ボタンが 200 を送る。
  # `app/assets/javascripts/kassi.js`）に合わせてあり、通常の既定値（30〜100）
  # を変えずに上限だけを抑えられる。
  MAX_PER_PAGE = 200

  module_function

  def throw_if_any_empty(params)
    fields = params.reduce([]) do |fields, (name, value)|
      fields.push(name.to_s) if is_empty?(value)
      fields
    end

    unless (fields.empty?)
      loc = caller_locations(1, 1).first
      raise(ArgumentError, "Missing mandatory #{fields.length < 2 ? 'argument' : 'arguments'} for #{loc.label} in #{loc.path}: #{fields.join(', ')}")
    end
  end


  def is_empty?(value)
    value.to_s.empty?
  end

  # 利用者指定の 1 ページあたりの件数を安全な範囲に丸める。
  #
  # 未指定・数値でない値は `default`、0 以下は 1、`max` を超える値は `max`。
  # 既定値も 1〜`max` に収めるため、戻り値は常にこの範囲に収まる。「その人の
  # 出品を全部出す」のように既定値そのものが大きい箇所は、その値を `max` にも
  # 渡す（既定値を保ったまま利用者指定だけを抑えられる）。
  #
  # @param value [String, Integer, nil] リクエストパラメータの値
  # @param default [Integer] 未指定・数値でないときの件数
  # @param max [Integer] 上限
  # @return [Integer] 1〜max の件数
  def per_page(value, default:, max: MAX_PER_PAGE)
    number = Integer(value.to_s, exception: false) || default
    number.clamp(1, max)
  end

  # 利用者指定のページ番号を 1 以上に丸める。
  #
  # 未指定・数値でない値は 1 ページ目。上限は設けない（ページを大きくしても
  # 1 ページあたりの件数は `per_page` の上限で抑えられる）。
  #
  # @param value [String, Integer, nil] リクエストパラメータの値
  # @return [Integer] 1 以上のページ番号
  def page_number(value)
    number = Integer(value.to_s, exception: false)
    return 1 if number.nil?

    [number, 1].max
  end
end
