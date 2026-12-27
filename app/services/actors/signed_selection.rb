# frozen_string_literal: true

# What the writers of the AI access share: the token that binds a form to what it was
# drawn from. The browser gets the MAC alone. Under the lock of the organisation the actor
# signs the facts of that moment again; another token means that somebody else has changed
# the access since.
#
# `purpose` keeps the token of one form from being taken for that of another.
module Actors
  module SignedSelection
    def self.sign(purpose, facts)
      key = Rails.application.key_generator.generate_key(purpose, 32)
      OpenSSL::HMAC.hexdigest('SHA256', key, facts.to_json)
    end

    private

    # The token comes from the request, so it can be anything.
    def signed_like?(expected, given)
      given.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(expected, given)
    end
  end
end
