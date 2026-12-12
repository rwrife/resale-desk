#!/usr/bin/env ruby
require 'json'
require 'base64'

key_file = ENV['ASC_KEY_FILE'] || File.join(ENV.fetch('RUNNER_TEMP'), 'asc-api-key.p8')
key_id = ENV.fetch('ASC_KEY_ID')
issuer_id = ENV.fetch('ASC_ISSUER_ID')
abort 'App Store Connect API key file is missing' unless File.file?(key_file)

def b64url(data)
  Base64.urlsafe_encode64(data, padding: false)
end

def der_int(der, offset)
  raise 'malformed App Store Connect signature' unless der.getbyte(offset) == 0x02

  length = der.getbyte(offset + 1)
  body = der.byteslice(offset + 2, length)
  body = body[1..] if body.getbyte(0) == 0x00
  [body.rjust(32, "\x00".b), offset + 2 + length]
end

header = b64url(JSON.generate('alg' => 'ES256', 'kid' => key_id, 'typ' => 'JWT'))
now = Time.now.to_i
payload = b64url(JSON.generate(
  'aud' => 'appstoreconnect-v1',
  'iss' => issuer_id,
  'iat' => now,
  'exp' => now + 600
))
input = "#{header}.#{payload}"
signature_der = IO.popen(['openssl', 'dgst', '-sha256', '-sign', key_file], 'r+b') do |io|
  io.write(input)
  io.close_write
  io.read
end
abort 'Could not sign App Store Connect API token' if signature_der.nil? || signature_der.empty?

offset = 2
r, offset = der_int(signature_der, offset)
s, = der_int(signature_der, offset)
print "#{input}.#{b64url((r + s).b)}"
