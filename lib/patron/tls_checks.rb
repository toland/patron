# typed: true
# frozen_string_literal: true

require 'patron/error'

module Patron
  # What the TLS attributes of Session and Request are given is checked when it is assigned, so that
  # a path where PEM text goes (or the other way around) raises right there rather than as a libcurl
  # error from the first request. Each of those methods returns the value it was given.
  # #verify_connection is the cert_store's check of every connection, called by the extension
  #
  # @api private
  module TLSChecks
    PEM_CERTIFICATE = /-----BEGIN (TRUSTED |X509 )?CERTIFICATE-----/n
    PEM_ANYTHING = /-----BEGIN /n
    # Anything but printable ASCII and whitespace, which PEM without a certificate in it would be
    BINARY = /[^\t\n\r\x20-\x7e]/n
    CA_ALTERNATIVES = "for a path to a PEM file use cert_bundle_path, for a directory of hashed " \
                      "certificates cert_directory_path, for an OpenSSL::X509::Store cert_store" #: String
    private_constant :PEM_CERTIFICATE, :PEM_ANYTHING, :BINARY, :CA_ALTERNATIVES

    module_function

    # @param value [String, nil] the PEM text of one or more CA certificates
    # @raise [TypeError] for anything but a String, a Pathname or nil
    # @raise [ArgumentError] for a Pathname, or a String without a PEM certificate in it
    #: (untyped value) -> String?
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
    # @raise [TypeError] for anything but a String, a Pathname or nil, an OpenSSL::X509::Store among them
    # @raise [ArgumentError] for PEM text instead of a path
    #: (Symbol name, untyped value) -> (String | Pathname)?
    def ca_path(name, value)
      return value if value.nil?
      check_not_a_store(name, value)
      what = name == :cert_directory_path ? "a directory of hashed CA certificates" : "a PEM file of CA certificates"
      unless value.is_a?(String) || value.respond_to?(:to_path)
        raise TypeError, "#{name} takes the path to #{what} as a String or a Pathname, not #{value.class}"
      end
      if value.to_s.b.match?(PEM_ANYTHING)
        raise ArgumentError, "#{name} takes the path to #{what}, not PEM text - give the PEM text to cert_bundle"
      end
      value
    end

    # @param name [Symbol] :client_cert or :client_key
    # @param value [String, nil] the certificate or key itself
    # @raise [ArgumentError] for a Pathname, or for a String that names an existing file (PKCS#12 bytes
    #   never do, having NUL bytes in them)
    # @raise [TypeError] for anything else that is not a String
    #: (Symbol name, untyped value) -> String?
    def client_credential(name, value)
      return value if value.nil?

      path = if value.respond_to?(:to_path)
        value.to_path
      elsif existing_path?(value, :file?)
        value
      end
      unless path || value.is_a?(String)
        what = name == :client_cert ? "client certificate (PEM text, or PKCS#12 bytes)" : "private key (PEM text)"
        raise TypeError, "#{name} takes the #{what} itself as a String, not #{value.class}"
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

    # @param value [OpenSSL::X509::Store, nil]
    # @raise [TypeError] for anything but a store
    #: (untyped value) -> OpenSSL::X509::Store?
    def cert_store(value)
      return value if value.nil? || store?(value)
      raise TypeError, "cert_store must be an OpenSSL::X509::Store, not #{value.class} - " \
                       "give a path to cert_bundle_path or cert_directory_path"
    end

    #: (untyped value) -> bool?
    def store?(value)
      defined?(OpenSSL::X509::Store) && value.is_a?(OpenSSL::X509::Store)
    end

    # Called by the extension once a connection of a request with a cert_store is up, before the
    # request goes out on it: every connection, a redirect's next hop included. libcurl has verified
    # nothing, so the store has to vouch for the certificates the server presented, and the server's
    # own has to be issued for the host. Raises to have the transfer aborted
    #
    # @param store [OpenSSL::X509::Store]
    # @param scheme [String, nil] of the URL this connection is for
    # @param host [String, nil] the host name or IP address that URL names
    # @param port [String, nil]
    # @param certificates [Array<String>] PEM, the server's own first, as libcurl reported them
    # @param verify_hostname [Boolean] false to skip the host name check
    # @raise [CertificateVerificationError]
    #: (OpenSSL::X509::Store store, String? scheme, String? host, String? port, Array[String] certificates,
    #|  bool verify_hostname) -> nil
    def verify_connection(store, scheme, host, port, certificates, verify_hostname)
      return if scheme&.casecmp?("http") # no TLS on this one

      server = "#{host}:#{port}"
      if host.nil? || !scheme&.casecmp?("https")
        raise CertificateVerificationError, "cert_store can not verify a connection to #{scheme.inspect}://#{server}"
      end
      if certificates.empty?
        raise CertificateVerificationError, "libcurl did not report the certificates of #{server} " \
                                            "(#{Patron.libcurl_version}), so cert_store can not verify them"
      end

      chain = certificates.map { |pem| OpenSSL::X509::Certificate.new(pem) }
      server_certificate = chain.fetch(0)
      context = OpenSSL::X509::StoreContext.new(store, server_certificate, chain.drop(1))
      context.purpose = OpenSSL::X509::PURPOSE_SSL_SERVER
      unless context.verify
        raise CertificateVerificationError, "SSL certificate of #{server} failed verification against cert_store: " \
                                            "#{context.error_string} (#{context.error})"
      end

      name = host.delete_prefix("[").delete_suffix("]")
      if verify_hostname != false && !OpenSSL::SSL.verify_certificate_identity(server_certificate, name)
        raise CertificateVerificationError, "SSL certificate of #{server} is not issued for #{name} " \
                                            "(#{server_certificate.subject}) - verify_hostname = false accepts it"
      end
      nil
    rescue CertificateVerificationError
      raise
    rescue StandardError => e
      raise CertificateVerificationError, "cert_store could not verify the certificates of #{server}: #{e.class}: #{e.message}"
    end

    #: (Symbol name, untyped value) -> void
    def check_not_a_store(name, value)
      return unless store?(value)
      raise TypeError, "#{name} takes what libcurl takes, not an OpenSSL::X509::Store - give that to cert_store="
    end

    # A one-line String short enough to be a path, naming something that is there
    #: (untyped value, Symbol kind) -> bool?
    def existing_path?(value, kind)
      value.is_a?(String) && value.bytesize < 4096 && !value.b.match?(/[\0\n]/n) && File.public_send(kind, value)
    end
  end
end
