# typed: strict
# frozen_string_literal: true

module Solana::Ruby::Kit
  module Keys
    extend T::Sig

    # Mirrors the private `isSmallOrderPointEncoding` in @solana/keys
    # (`small-order.ts`). An Ed25519 public key or signature `R` that is a point
    # of small order lets trivially forged signatures verify against any data;
    # the Solana runtime rejects them, so `verify_signature` does too.
    module SmallOrder
      extend T::Sig
      extend self

      P = T.let((1 << 255) - 19, Integer)

      # The y-coordinates of the eight small-order points (the x sign bit picks
      # between each pair, so it is masked off before the lookup). The two large
      # ones are parsed from Strings because Sorbet rejects bignum literals.
      SMALL_ORDER_Y_COORDINATES = T.let(
        [
          0,
          1,
          P - 1,
          Integer('2707385501144840649318225287225658788936804267575313519463743609750303402022'),
          Integer('55188659117513257062467267217118295137698188065244968500265048394206261417927')
        ].freeze,
        T::Array[Integer]
      )

      # True when +bytes+ (a 32-byte binary String) encodes a point of small
      # order, canonically or not (a y-coordinate >= p is reduced mod p first).
      # Any other length returns false.
      sig { params(bytes: String).returns(T::Boolean) }
      def small_order_point_encoding?(bytes)
        bytes = bytes.b
        return false unless bytes.bytesize == 32

        last = bytes.getbyte(31).to_i & 0x7f
        y    = (bytes.byteslice(0, 31).to_s + last.chr).reverse.unpack1('H*').to_i(16)
        SMALL_ORDER_Y_COORDINATES.include?(y % P)
      end
    end
  end
end
