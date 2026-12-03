# Generates fastlane match Encryption V2 fixtures with Ruby OpenSSL.
#
# Reproduces MatchDataEncryption#encrypt(version: 2) and EncryptionV2 from
# fastlane (match/lib/match/encryption/), MIT licensed, so the Dart cipher is
# checked against a file written by the reference implementation.
#
# Usage: ruby match_v2_gen.rb <passphrase> <plaintext-file> <out-file>
#        ruby match_v2_gen.rb --decrypt <passphrase> <in-file> <out-file>
require 'openssl'
require 'securerandom'

# Base64.encode64 and Base64.decode64 are pack('m') and unpack1('m'); the
# base64 gem is no longer a default gem on Ruby 3.4.

V2_PREFIX = 'match_encrypted_v2__'.freeze

def keyivgen(password, salt)
  # 32 key bytes, 12 IV bytes and 24 auth data bytes from one PBKDF2 run.
  keyiv = OpenSSL::KDF.pbkdf2_hmac(password, salt: salt, iterations: 10_000,
                                   length: 32 + 12 + 24, hash: 'sha256')
  [keyiv[0..31], keyiv[32..43], keyiv[44..67]]
end

def encrypt(data, password)
  salt = SecureRandom.random_bytes(8)
  cipher = OpenSSL::Cipher.new('aes-256-gcm').encrypt
  key, iv, auth_data = keyivgen(password, salt)
  cipher.key = key
  cipher.iv = iv
  cipher.auth_data = auth_data
  encrypted = cipher.update(data) + cipher.final
  [V2_PREFIX + salt + cipher.auth_tag + encrypted].pack('m')
end

def decrypt(file, password)
  stored = file.unpack1('m')
  raise 'not a v2 payload' unless stored.start_with?(V2_PREFIX)
  salt = stored[20..27]
  tag = stored[28..43]
  data = stored[44..-1]
  cipher = OpenSSL::Cipher.new('aes-256-gcm').decrypt
  key, iv, auth_data = keyivgen(password, salt)
  cipher.key = key
  cipher.iv = iv
  cipher.auth_tag = tag
  cipher.auth_data = auth_data
  cipher.update(data) + cipher.final
end

if ARGV[0] == '--decrypt'
  File.binwrite(ARGV[3], decrypt(File.binread(ARGV[2]), ARGV[1]))
else
  File.binwrite(ARGV[2], encrypt(File.binread(ARGV[1]), ARGV[0]))
end
