# frozen_string_literal: true

require "ipaddr"
require "open-uri"

# 外部プロバイダーが返す画像 URL を検証してから取得する（Issue #157）。
#
# `Person#picture_from_url` は OmniAuth（Facebook / Google / LinkedIn）の認証結果に
# 含まれるプロフィール画像 URL をそのまま `URI.open` に渡していた。URL は
# プロバイダーの応答に由来するため利用者が直接は指定できないが、検証が無いと
#
# - `file:///etc/passwd` などスキーム次第でローカルファイルを読める
# - `http://169.254.169.254/...` など内部ネットワークへ到達できる（SSRF）
#
# という穴が残る。ここでは「http(s) で、解決先がすべて公開アドレス」の URL だけを
# 通す。判定は取得の直前に自分で行う（呼び出し側の検証に依存しない）。
module RemoteImageFetcher
  # 取得してはいけない URL だと判断したときに投げる。
  class UnsafeUrlError < StandardError; end

  ALLOWED_SCHEMES = %w[http https].freeze

  # 到達させないアドレス帯（ループバック・プライベート・リンクローカル・CGNAT・
  # マルチキャスト・予約）。クラウドのメタデータ（169.254.169.254）もここに含まれる。
  BLOCKED_NETWORKS = %w[
    0.0.0.0/8
    10.0.0.0/8
    100.64.0.0/10
    127.0.0.0/8
    169.254.0.0/16
    172.16.0.0/12
    192.0.0.0/24
    192.168.0.0/16
    198.18.0.0/15
    224.0.0.0/4
    240.0.0.0/4
    ::/128
    ::1/128
    fc00::/7
    fe80::/10
    ff00::/8
  ].map { |cidr| IPAddr.new(cidr) }.freeze

  # 取得を諦める大きさ。アバター画像には十分大きく、ディスクを埋め尽くさない値。
  MAX_BYTES = 10 * 1024 * 1024

  # 応答が返らないまま登録処理を止めないための待ち時間。
  OPEN_TIMEOUT = 5
  READ_TIMEOUT = 10

  module_function

  # 検証済みの URL を開く。検証を通らなければ `UnsafeUrlError` を投げる。
  #
  # @param url [String]
  # @return [IO] open-uri が返す IO（一時ファイル）
  def open(url)
    uri = validate(url)

    uri.open(open_timeout: OPEN_TIMEOUT,
             read_timeout: READ_TIMEOUT,
             progress_proc: method(:reject_oversized))
  end

  # URL を検証して URI を返す（取得はしない）。
  #
  # @param url [String]
  # @return [URI::HTTP]
  # @raise [UnsafeUrlError]
  def validate(url)
    uri = parse(url)

    unless ALLOWED_SCHEMES.include?(uri.scheme)
      raise UnsafeUrlError, "unsupported scheme: #{uri.scheme.inspect}"
    end

    unless uri.host.present? && public_host?(uri.host)
      raise UnsafeUrlError, "host is not publicly routable: #{uri.host.inspect}"
    end

    uri
  end

  # @api private
  def parse(url)
    text = url.to_s.strip
    raise UnsafeUrlError, "url is blank" if text.empty?

    uri = URI.parse(text)
    raise UnsafeUrlError, "userinfo is not allowed" if uri.userinfo

    uri
  rescue URI::InvalidURIError => e
    raise UnsafeUrlError, "invalid url: #{e.message}"
  end

  # ホスト名を解決し、返ってきたアドレスがすべて公開アドレスなら true。
  # 解決できないホストは通さない（fail closed）。
  #
  # @api private
  def public_host?(host)
    addresses = resolve(host)
    addresses.any? && addresses.none? { |address| blocked_address?(address) }
  end

  # @api private
  def resolve(host)
    Addrinfo.getaddrinfo(host, 80, nil, :STREAM).map(&:ip_address).uniq
  rescue SocketError
    []
  end

  # @api private
  def blocked_address?(address)
    ip = IPAddr.new(address)
    ip = ip.native if ip.ipv4_mapped?
    BLOCKED_NETWORKS.any? { |network| network.include?(ip) }
  rescue IPAddr::Error
    true
  end

  # @api private
  def reject_oversized(size)
    raise UnsafeUrlError, "image is too large (#{size} bytes)" if size > MAX_BYTES
  end
end
