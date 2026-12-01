# frozen_string_literal: true

require 'openssl'
require 'tmpdir'
require 'fileutils'

# A second CA, and a server certificate it signed for localhost and 127.0.0.1, for a server the
# test CA (certs/cacert.pem) does not vouch for. Made afresh for each run rather than kept as
# fixtures: nothing about them needs to stay put
module OtherCA
  DIR = Dir.mktmpdir('patron-other-ca')
  CA_FILE = File.join(DIR, 'other_ca.pem')
  CERT_FILE = File.join(DIR, 'other_server.pem')
  KEY_FILE = File.join(DIR, 'other_server_key.pem')

  def self.generate
    now = Time.now
    ca_key = OpenSSL::PKey::EC.generate('prime256v1')
    ca = certificate('Patron Other Test CA', ca_key, now) do |cert, ef|
      cert.issuer = cert.subject
      cert.add_extension(ef.create_extension('basicConstraints', 'CA:TRUE', true))
      cert.add_extension(ef.create_extension('keyUsage', 'keyCertSign,cRLSign', true))
    end
    ca.sign(ca_key, OpenSSL::Digest::SHA256.new)

    key = OpenSSL::PKey::EC.generate('prime256v1')
    server = certificate('localhost', key, now, issuer: ca) do |cert, ef|
      cert.issuer = ca.subject
      cert.add_extension(ef.create_extension('basicConstraints', 'CA:FALSE', true))
      cert.add_extension(ef.create_extension('subjectAltName', 'DNS:localhost,IP:127.0.0.1'))
      cert.add_extension(ef.create_extension('extendedKeyUsage', 'serverAuth'))
    end
    server.sign(ca_key, OpenSSL::Digest::SHA256.new)

    File.write(CA_FILE, ca.to_pem)
    File.write(CERT_FILE, server.to_pem)
    File.write(KEY_FILE, key.private_to_pem)
  end

  def self.certificate(cn, key, now, issuer: nil)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = OpenSSL::BN.rand(64)
    cert.subject = OpenSSL::X509::Name.parse("/O=Patron Test Certificate/CN=#{cn}")
    cert.public_key = key
    cert.not_before = now - 3600
    cert.not_after = now + 86_400
    ef = OpenSSL::X509::ExtensionFactory.new(issuer || cert, cert)
    yield cert, ef
    cert
  end

  generate
  main_pid = Process.pid
  at_exit { FileUtils.rm_rf(DIR) if Process.pid == main_pid }
end
