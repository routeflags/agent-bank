# frozen_string_literal: true

require 'rails_helper'

# ランディングページの画像アップロード（ActiveStorage）の許可形式（Issue #158）。
#
# ActiveStorage はモデル検証を持たず、blob の content_type をそのまま配信する。
# 判定は宣言値ではなく実体（Marcel のマジックバイト検出）で行う。
RSpec.describe CustomLandingPage::AssetValidator do
  def uploaded(bytes, content_type, filename)
    tempfile = Tempfile.new([File.basename(filename, '.*'), File.extname(filename)])
    tempfile.binmode
    tempfile.write(bytes)
    tempfile.flush
    ActionDispatch::Http::UploadedFile.new(tempfile: tempfile, type: content_type, filename: filename)
  end

  def fixture_bytes(name)
    File.binread(Rails.root.join('spec/fixtures', name))
  end

  # 本番の既定ロケール（ja）でメッセージを確かめる。
  around do |example|
    I18n.with_locale(:ja) { example.run }
  end

  it 'PNG を受け付ける' do
    expect(described_class.validate!(uploaded(fixture_bytes('Bison_skull_pile.png'), 'image/png', 'photo.png'))).to be(true)
  end

  it 'JPEG を受け付ける' do
    expect(described_class.validate!(uploaded(fixture_bytes('Australian_painted_lady.jpg'), 'image/jpeg', 'photo.jpg'))).to be(true)
  end

  it 'HTML を .png と偽っても拒否する' do
    html = '<!DOCTYPE html><html><body><script>alert(1)</script></body></html>'

    expect { described_class.validate!(uploaded(html, 'image/png', 'evil.png')) }
      .to raise_error(described_class::InvalidFileError, /読み取れません/)
  end

  it 'SVG を拒否する' do
    svg = '<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>'

    expect { described_class.validate!(uploaded(svg, 'image/svg+xml', 'evil.svg')) }
      .to raise_error(described_class::InvalidFileError, /JPG \/ PNG \/ GIF \/ WebP/)
  end

  it '画像でも許可されていない拡張子は拒否する' do
    expect { described_class.validate!(uploaded(fixture_bytes('Bison_skull_pile.png'), 'image/png', 'evil.php')) }
      .to raise_error(described_class::InvalidFileError, /JPG \/ PNG \/ GIF \/ WebP/)
  end

  it '10MB を超える画像は拒否する' do
    png = fixture_bytes('Bison_skull_pile.png')
    oversized = png + ("\0" * (10.megabytes + 1 - png.bytesize))

    expect { described_class.validate!(uploaded(oversized, 'image/png', 'big.png')) }
      .to raise_error(described_class::InvalidFileError, /大きすぎます/)
  end
end
