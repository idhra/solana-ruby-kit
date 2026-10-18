# typed: strict
# frozen_string_literal: true

require 'net/http'
require 'openssl'
require 'socket'
require 'time'

module Solana::Ruby::Kit
  module Rpc
    # Decides whether a failed JSON-RPC POST is retried, and how long to wait first.
    # Ruby-only: upstream's `createHttpTransport` has no retry.
    #
    # Errors are classified by whether the request could have reached the node:
    #
    # - Connect-phase errors (`CONNECT_ERRORS`) are retried for every method — the
    #   request bytes never left the machine, so nothing can have been executed twice.
    # - In-flight errors (`IN_FLIGHT_ERRORS`) and HTTP 429/502/503/504 are retried
    #   only for methods not listed in `non_idempotent`: the node may already have
    #   acted on the request.
    # - JSON-RPC error objects (`RpcError`) are never retried — the node answered.
    #
    # Backoff is full-jitter exponential: before retry n (1-based) the transport
    # waits `rand * min(base_delay * 2**(n - 1), max_delay)`. A `Retry-After` header
    # overrides it, capped at `max_delay`.
    class RetryPolicy
      extend T::Sig

      CONNECT_ERRORS = T.let(
        [Errno::ENETUNREACH, Errno::EHOSTUNREACH, Errno::ECONNREFUSED, Net::OpenTimeout, SocketError].freeze,
        T::Array[T.class_of(Exception)]
      )

      IN_FLIGHT_ERRORS = T.let(
        [Errno::ECONNRESET, Errno::EPIPE, EOFError, Net::ReadTimeout, Net::WriteTimeout, OpenSSL::SSL::SSLError].freeze,
        T::Array[T.class_of(Exception)]
      )

      RETRYABLE_HTTP_STATUSES = T.let([429, 502, 503, 504].freeze, T::Array[Integer])

      DEFAULT_NON_IDEMPOTENT = T.let(['requestAirdrop'].freeze, T::Array[String])

      sig { returns(Integer) }
      attr_reader :max_attempts

      sig { returns(Float) }
      attr_reader :base_delay

      sig { returns(Float) }
      attr_reader :max_delay

      sig { returns(T::Array[String]) }
      attr_reader :non_idempotent

      # Called before each retry's sleep as `on_retry.call(method, attempt, error, wait)`,
      # where `attempt` is the 1-based number of the attempt that just failed.
      sig { returns(T.nilable(T.any(Proc, Method))) }
      attr_reader :on_retry

      # A policy that never retries.
      sig { returns(RetryPolicy) }
      def self.none
        new(max_attempts: 1)
      end

      sig do
        params(
          max_attempts:   Integer,
          base_delay:     Numeric,
          max_delay:      Numeric,
          non_idempotent: T::Array[String],
          on_retry:       T.nilable(T.any(Proc, Method)),
          random:         Random
        ).void
      end
      def initialize(
        max_attempts:   5,
        base_delay:     0.25,
        max_delay:      8.0,
        non_idempotent: DEFAULT_NON_IDEMPOTENT,
        on_retry:       nil,
        random:         Random.new
      )
        raise ArgumentError, 'max_attempts must be at least 1' if max_attempts < 1

        @max_attempts   = T.let(max_attempts, Integer)
        @base_delay     = T.let(base_delay.to_f, Float)
        @max_delay      = T.let(max_delay.to_f, Float)
        @non_idempotent = T.let(non_idempotent.dup.freeze, T::Array[String])
        @on_retry       = T.let(on_retry, T.nilable(T.any(Proc, Method)))
        @random         = T.let(random, Random)
      end

      # Whether attempt number `attempt` (1-based) of `method`, having failed with
      # `error`, should be followed by another.
      sig { params(method: String, error: Exception, attempt: Integer).returns(T::Boolean) }
      def retry?(method, error, attempt)
        attempt < @max_attempts && retryable?(method, error)
      end

      # Whether `error` is retryable for `method` at all, ignoring the attempt budget.
      sig { params(method: String, error: Exception).returns(T::Boolean) }
      def retryable?(method, error)
        return true if connect_error?(error)
        return false unless idempotent?(method)

        case error
        when HttpTransportError then RETRYABLE_HTTP_STATUSES.include?(error.status_code)
        else IN_FLIGHT_ERRORS.any? { |klass| error.is_a?(klass) }
        end
      end

      sig { params(method: String).returns(T::Boolean) }
      def idempotent?(method)
        !@non_idempotent.include?(method)
      end

      # Seconds to wait after attempt number `attempt` (1-based) failed.
      # `retry_after` is the raw `Retry-After` header value, if any: delta-seconds
      # or an HTTP-date. An unparseable value falls back to the backoff.
      sig { params(attempt: Integer, retry_after: T.nilable(String)).returns(Float) }
      def delay(attempt, retry_after: nil)
        server_wait = parse_retry_after(retry_after)
        return [server_wait, @max_delay].min if server_wait

        @random.rand(1.0) * [@base_delay * (2.0**(attempt - 1)), @max_delay].min
      end

      private

      sig { params(error: Exception).returns(T::Boolean) }
      def connect_error?(error)
        CONNECT_ERRORS.any? { |klass| error.is_a?(klass) }
      end

      sig { params(value: T.nilable(String)).returns(T.nilable(Float)) }
      def parse_retry_after(value)
        return nil if value.nil?

        stripped = value.strip
        return [stripped.to_f, 0.0].max if stripped.match?(/\A\d+(\.\d+)?\z/)

        [Time.httpdate(stripped) - Time.now, 0.0].max
      rescue ArgumentError
        nil
      end
    end
  end
end
