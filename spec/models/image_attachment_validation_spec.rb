# frozen_string_literal: true

require 'rails_helper'

# 画像アップロードの許可形式（Issue #158）。
#
# 判定は Paperclip が実体から検出した Content-Type で行う。
# 検証の実行はモデル単位の宣言（validates_image_attachment）で、
# ここでは出品画像（ListingImage）とチャット添付（ChatAttachment）を通す。
# メッセージは本番の既定ロケール（ja）で確かめる。
RSpec.describe ImageAttachmentValidation, type: :model do
  def upload(fixture_name, content_type, filename)
    bytes = File.binread(Rails.root.join('spec/fixtures', fixture_name))
    upload_bytes(bytes, content_type, filename)
  end

  # Paperclip はアップロード元の path を読むため、実ファイルに書き出して渡す。
  def upload_bytes(bytes, content_type, filename)
    tempfile = Tempfile.new([File.basename(filename, '.*'), File.extname(filename)])
    tempfile.binmode
    tempfile.write(bytes)
    tempfile.flush
    Rack::Test::UploadedFile.new(tempfile.path, content_type, original_filename: filename)
  end

  # 本番の既定ロケール（ja）でメッセージを確かめる。Paperclip は
  # Content-Type のエラーを割り当て時に文字列化してコピーするため、
  # 代入そのものを ja ロケールで行う必要がある。
  around do |example|
    I18n.with_locale(:ja) { example.run }
  end

  describe '許可形式' do
    it 'PNG を受け付ける' do
      expect(ListingImage.new(image: upload('Bison_skull_pile.png', 'image/png', 'photo.png'))).to be_valid
    end

    it 'JPEG を受け付ける' do
      expect(ListingImage.new(image: upload('Australian_painted_lady.jpg', 'image/jpeg', 'photo.jpg'))).to be_valid
    end

    it '画像が無いレコードは検証に通る（添付は任意）' do
      expect(ListingImage.new).to be_valid
    end
  end

  describe '拒否する形式' do
    it 'テキストファイルを .jpg と偽っても拒否する' do
      image = ListingImage.new(image: upload('i_am_not_image.txt', 'image/jpeg', 'evil.jpg'))

      expect(image).not_to be_valid
      expect(image.errors[:image].join).to include('内容が拡張子・Content-Type と一致しません')
    end

    it 'HTML を .png と偽っても拒否する' do
      html = '<html><body><script>alert(document.cookie)</script></body></html>'
      image = ListingImage.new(image: upload_bytes(html, 'image/png', 'evil.png'))

      expect(image).not_to be_valid
      expect(image.errors[:image].join).to include('対応していないファイル形式')
    end

    it 'PNG の実体を .html として送っても拒否する（拡張子）' do
      image = ListingImage.new(image: upload('Bison_skull_pile.png', 'image/png', 'evil.html'))

      expect(image).not_to be_valid
      expect(image.errors[:image].join).to include('拡張子が許可されていません')
    end

    it 'SVG は拒否する' do
      svg = '<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>'
      image = ListingImage.new(image: upload_bytes(svg, 'image/svg+xml', 'icon.svg'))

      expect(image).not_to be_valid
    end

    it 'Content-Type を画像と偽っても実体が HTML なら拒否する（チャット添付）' do
      html = '<html><body>not an image</body></html>'
      attachment = ChatAttachment.new(image: upload_bytes(html, 'image/png', 'fake.png'))

      expect(attachment).not_to be_valid
    end
  end

  describe 'サイズ上限' do
    it '10MB を超える画像は拒否し、上限をメッセージに出す' do
      png = File.binread(Rails.root.join('spec/fixtures/Bison_skull_pile.png'))
      oversized = png + ("\0" * (10.megabytes + 1 - png.bytesize))
      image = ListingImage.new(image: upload_bytes(oversized, 'image/png', 'big.png'))

      expect(image).not_to be_valid
      expect(image.errors[:image].join).to include('大きすぎます（上限 10MB）')
    end

    it '上限内の画像は通る' do
      expect(ListingImage.new(image: upload('Bison_skull_pile.png', 'image/png', 'small.png'))).to be_valid
    end

    it 'チャット添付は 5MB が上限' do
      attachment = ChatAttachment.new
      attachment.image_file_name = 'photo.png'
      attachment.image_content_type = 'image/png'
      attachment.image_file_size = 6.megabytes

      expect(attachment).not_to be_valid
      expect(attachment.errors[:image].join).to include('大きすぎます（上限 5MB）')
    end
  end

  describe '偽装検出' do
    # 実体から検出した Content-Type ではなく宣言値が保存される場合があるため、
    # has_attached_file が自動で付ける spoof 検出が実体との突き合わせを担当する。
    it 'MediaTypeSpoofDetectionValidator が有効になっている' do
      expect(ListingImage.validators.map(&:class))
        .to include(Paperclip::Validators::MediaTypeSpoofDetectionValidator)
    end
  end

  describe '既存データの救済' do
    # StringIO / data URI 経由のアップロードは `data` のような拡張子なしの名前になる。
    # 画像の実体であれば受け付け、保存済みの既存レコードも壊さない。
    it '拡張子なしの名前でも画像の実体なら受け付ける' do
      image = ListingImage.new(image: upload('Bison_skull_pile.png', 'image/png', 'data'))

      expect(image).to be_valid
    end

    it '拡張子なしの画像を持つ既存レコードは保存できる' do
      image = ListingImage.create!
      image.update_columns(image_file_name: 'data', image_content_type: 'image/png', image_file_size: 70)
      image.reload
      image.position = 2

      expect(image.save).to be(true)
    end
  end
end
