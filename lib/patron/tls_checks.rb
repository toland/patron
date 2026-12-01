# frozen_string_literal: true

module Patron
  # What the TLS attributes of Session and Request are given is checked when it is assigned, so that
  # a path where PEM text goes (or the other way around) raises right there rather than as a libcurl
  # error from the first request. Each method returns the value it was given
  #
  # @api private
  module TLSChecks
    PEM_CERTIFICATE = /-----BEGIN (TRUSTED |X509 )?CERTIFICATE-----/n
    PEM_ANYTHING = /-----BEGIN /n
    # Anything but printable ASCII and whitespace, which PEM without a certificate in it would be
    BINARY = /[^\t\n\r\x20-\x7e]/n
    CA_ALTERNATIVES = "for a path to a PEM file use cert_bundle_path, for a directory of hashed " \
                      "certificates cert_directory_path, for an OpenSSL::X509::Store cert_store"
    private_constant :PEM_CERTIFICATE, :PEM_ANYTHING, :BINARY, :CA_ALTERNATIVES

    module_function

    # @param value [String, nil] the PEM text of one or more CA certificates
    # @raise [TypeError] for anything but a String, a Pathname or nil
    # @raise [ArgumentError] for a Pathname, or a String without a PEM certificate in it
    def cert_bundle(value)
      return value if value.nil?
      check_not_a_store(:cert_bundle, value)
      if value.respond_to?(:to_path)
        raise ArgumentError, "cert_bundle takes the PEM text of CA certificates, not a path - " \
                             "give #{value.to_path.inspect} to cert_bundle_path"
      end
      unless value.is_a?(String)
        raise TypeError, "cert_bundle takes the PEM text of one or more CA certificates " \
                         "(-----BEGIN CERTIFICATE-----...) as a String, not #{value.class}; #{CA_ALTERNATIVES}"
      end

      bytes = value.b
      return value if bytes.match?(PEM_CERTIFICATE)

      if existing_path?(value, :directory?)
        raise ArgumentError, "cert_bundle takes the PEM text of CA certificates, not a path - " \
                             "give the directory #{value.inspect} to cert_directory_path"
      elsif existing_path?(value, :file?)
        raise ArgumentError, "cert_bundle takes the PEM text of CA certificates, not a path - " \
                             "give #{value.inspect} to cert_bundle_path"
      elsif bytes.match?(BINARY)
        raise ArgumentError, "cert_bundle takes PEM, the only form libcurl takes CA certificates in, and this looks " \
                             "like DER or other binary data - convert a DER certificate with " \
                             "OpenSSL::X509::Certificate.new(der).to_pem"
      else
        raise ArgumentError, "cert_bundle takes the PEM text of one or more CA certificates " \
                             "(-----BEGIN CERTIFICATE-----...), and there is no certificate in this; #{CA_ALTERNATIVES}"
      end
    end

    # @param name [Symbol] :cert_bundle_path or :cert_directory_path
    # @param value [String, Pathname, nil]
    # @raise [TypeError] for an OpenSSL::X509::Store
    # @raise [ArgumentError] for PEM text instead of a path
    def ca_path(name, value)
      return value if value.nil?
      check_not_a_store(name, value)
      if value.to_s.b.match?(PEM_ANYTHING)
        what = name == :cert_directory_path ? "a directory of hashed CA certificates" : "a PEM file of CA certificates"
        raise ArgumentError, "#{name} takes the path to #{what}, not PEM text - give the PEM text to cert_bundle"
      end
      value
    end

    # @param name [Symbol] :client_cert or :client_key
    # @param value [String, nil] the certificate or key itself
    # @param cert_type [String, Symbol, nil] the ssl_cert_type assigned so far
    # @raise [ArgumentError] for a Pathname, or for a String that names an existing file (unless the
    #   certificate is a PKCS#12 one, whose bytes could conceivably do that)
    def client_credential(name, value, cert_type)
      return value if value.nil?

      path = if value.respond_to?(:to_path)
        value.to_path
      elsif existing_path?(value, :file?) && !(name == :client_cert && cert_type.to_s.casecmp?("P12"))
        value
      end
      return value unless path

      if name == :client_cert
        raise ArgumentError, "client_cert takes the client certificate itself (PEM text, or PKCS#12 bytes " \
                             "with ssl_cert_type \"P12\"), not a path to it - give #{path.inspect} to ssl_cert"
      else
        raise ArgumentError, "client_key takes the private key itself (PEM text), not a path to it - " \
                             "give #{path.inspect} to ssl_key"
      end
    end

    def check_not_a_store(name, value)
      return unless defined?(OpenSSL::X509::Store) && value.is_a?(OpenSSL::X509::Store)
      raise TypeError, "#{name} takes what libcurl takes, not an OpenSSL::X509::Store - give that to cert_store="
    end

    # A one-line String short enough to be a path, naming something that is there
    def existing_path?(value, kind)
      value.is_a?(String) && value.bytesize < 4096 && !value.b.match?(/[\0\n]/n) && File.public_send(kind, value)
    end
  end
end
