require "base64"
require "openssl/hmac"
require "crypto/subtle"

module Fuel
  # Only tokens minted here are accepted. The fixed protected header is
  # part of the signed input, never a source of algorithm or key selection.
  class EventTokens
    HEADER = Base64.urlsafe_encode(%({"alg":"HS256","typ":"fuel-events+jwt"}), false)
    TTL    = 300

    record Grant, actor : String, binding : String, room : String, epoch : String, stream : String, expires : Time

    def initialize(@audience : String, @key : String)
    end

    def issue(actor, binding, room, stream, now = Time.utc)
      issued = now.to_unix_ms / 1000.0
      claims = {iss: "fuel", aud: @audience, scope: "events:read", sub: actor, binding: binding,
                room: room.id, epoch: room.epoch, stream: stream, iat: issued, exp: issued + TTL}
      input = "#{HEADER}.#{Base64.urlsafe_encode(claims.to_json, false)}"
      Fuel.json({access_token: "#{input}.#{signature(input)}", expires_in: TTL})
    end

    def verify(header : String, now = Time.utc) : Grant
      Fuel.check(header.bytesize <= 2048 && header.starts_with?("Bearer #{HEADER}."), "invalid_event_token")
      input, _, mac = header[7..].rpartition('.')
      Fuel.check(mac.bytesize == 43 && Crypto::Subtle.constant_time_compare(signature(input), mac), "invalid_event_token")
      claims = JSON.parse(Base64.decode_string(input[(HEADER.size + 1)..]))
      issued = claims["iat"].as_f
      expires = claims["exp"].as_f
      Fuel.check(claims["iss"] == "fuel" && claims["aud"] == @audience && claims["scope"] == "events:read" &&
                 issued <= now.to_unix_ms / 1000.0 && expires == issued + TTL, "invalid_event_token")
      limit = Time.unix_ms((expires * 1000).round.to_i64)
      Fuel.check(now < limit, "event_token_expired")
      Grant.new(claims["sub"].as_s, claims["binding"].as_s, claims["room"].as_s, claims["epoch"].as_s, claims["stream"].as_s, limit)
    end

    private def signature(input)
      Base64.urlsafe_encode(OpenSSL::HMAC.digest(:sha256, @key, input), false)
    end
  end
end
