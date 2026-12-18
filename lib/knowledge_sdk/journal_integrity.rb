# frozen_string_literal: true

require "digest"
require "openssl"

module KnowledgeSDK
  # Only the explicit local driver passes a checksum object. Neither a missing
  # key nor a string from a Vault can select this profile.
  module JournalIntegrity
    class LocalChecksum
      def initialize(scope)
        @scope = scope.freeze
      end

      def tag(bytes)
        Digest::SHA256.hexdigest(@scope + "\0" + bytes.b)
      end
    end

    def self.valid?(key)
      (key.is_a?(String) && key.bytesize >= 32) || key.instance_of?(LocalChecksum)
    end

    def self.tag(key, bytes)
      return key.tag(bytes) if key.instance_of?(LocalChecksum)

      OpenSSL::HMAC.hexdigest("SHA256", key, bytes)
    end
  end
end
