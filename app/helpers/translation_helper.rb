module TranslationHelper
  class NewTranslationOrFallback

    def initialize(new_translation = nil)
      @new_translation = new_translation
    end

    def or_fallback_to(tr_key, **kwargs)
      @new_translation || I18n.translate(tr_key, **kwargs)
    end
  end

  # Uses translations key or a fallback, if the first given key is translated in the current language
  #
  # Usage:
  #
  # # yml:
  # build_a_vehicle_with_four_wheels: Build a vehicle with four wheels.
  # build_a_car: Build a car.
  # build_a_vehicle_that_flies: Build a vehicle that flies.
  # build_an_airplane: ~
  # count_apples: "There are #{count} appels"
  # apples:
  #   one: "#{count} apple"
  #   other:
  #
  # # haml:
  #
  # use_new_translation("build_a_car").or_fallback_to("build_a_vehicle_with_four_wheels")
  # => "Build a car."
  #
  # use_new_translation("build_an_airplane").or_fallback_to("build_a_vehicle_that_flies")
  # => "Build a vehicle that flies."
  #
  # use_new_translation("apples", count: "1").or_fallback_to("count_apples", count: 1)
  # => "1 apple"
  #
  # use_new_translation("apples", count: "5").or_fallback_to("count_apples", count: 5)
  # => "There are 5 apples"
  #
  def use_new_translation(tr_key, **kwargs)
    kwargs.merge(
      # Throw error, if not found
      # Disable fallbacks (no idea why the value needs to be `true`
      # instead of `false`. Feels counter intuitive)
      throw: true,
      fallback: true
    )
    translation =
      I18n.translate(tr_key, **kwargs)

    NewTranslationOrFallback.new(translation)
  rescue StandardError
    NewTranslationOrFallback.new
  end

  # HTML を含む翻訳に値を埋め込むための唯一の入口。
  #
  # `t(...).html_safe` を直接呼ぶと、補間値（利用者の表示名・メールアドレス・管理者が
  # 設定したドメインなど）がエスケープされないまま HTML として出力される。
  # 補間値を含む翻訳を HTML として出すときは、値のエスケープを 1 箇所に寄せるため
  # 必ずこのメソッドを通す（Issue #192）。
  #
  # - 補間値はエスケープしてから埋め込む。`link_to` などの `html_safe` な値は意図した
  #   マークアップなのでそのまま通す（`ERB::Util.html_escape` は素通しする）。
  # - 翻訳文字列そのものは locale 側で管理するマークアップを含む前提で `html_safe` を
  #   返す。
  # - `count:` など補間以外の I18n オプションはそのまま I18n に渡す。
  def t_html(key, **options)
    values = options.transform_values do |value|
      value.is_a?(Integer) || value.is_a?(Symbol) ? value : ERB::Util.html_escape(value)
    end
    translate(key, **values).html_safe
  end
end
