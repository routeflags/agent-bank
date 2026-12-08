module TwoFactorHelper

  # The QR code for an otpauth:// provisioning URI, as an SVG element that can be
  # embedded in the page.
  #
  # RQRCode's `standalone: false` drops the surrounding <svg> element and
  # `standalone: true` prefixes an XML declaration, which is not valid inside an
  # HTML document. This returns the <svg> element without the declaration.
  def two_factor_qr_code_svg(provisioning_uri, module_size: 4)
    svg = RQRCode::QRCode.new(provisioning_uri).as_svg(module_size: module_size, viewbox: true)
    svg.sub(/\A<\?xml[^>]*\?>/, '').html_safe
  end
end
