# frozen_string_literal: true

require "active_support/core_ext/object/blank"
require "bigdecimal/util"

module Weft
  # Registry of the wire types a `param` may declare. Each entry is
  # self-describing across every facet weft asks a type about, so adding one is
  # a single registration rather than a new branch in each consumer — the shape
  # `Weft::Presets` already proved for interaction presets.
  #
  # Weft's own six are registered at the bottom of this file, through the same
  # door an adopter's `:duration` will use. Public registration itself arrives
  # with the rest of the `register_*` surface.
  module Types
    # What weft asks a type, in the order a wire value meets them:
    #
    # * +coerce+        wire value → Ruby value, leniently. Never raises. For
    #                   the types ActiveModel defines, this is ActiveModel's
    #                   answer, but for an integer's longer reach (see the
    #                   parity spec).
    # * +valid+         may this value be represented at all? Consulted only
    #                   under `strict:`; a type without one constrains nothing.
    # * +strict_coerce+ optional. Only for a type whose two modes disagree
    #                   about a value rather than merely about refusing it.
    # * +refusal+       what this type wanted, in words, for the error message;
    #                   a callable when the words depend on what arrived.
    # * +classes+       what a declared `default:` may already be.
    # * +dom_segment+   optional. How a value of this type renders into a DOM
    #                   id, when the type has an opinion; nil defers to weft's
    #                   ordinary sanitisation.
    Type = Struct.new(:name, :coerce, :valid, :strict_coerce, :refusal, :classes, :dom_segment,
                      keyword_init: true) do
      def cast(value, strict:) = ((strict && strict_coerce) || coerce).call(value)
      def represents?(value) = valid.nil? || valid.call(value)
      def permits_default?(value) = classes.any? { |klass| value.is_a?(klass) }
      def id_segment(value) = dom_segment&.call(value)

      # Rails refuses bytes that aren't text anywhere in params, so a
      # collection is only as readable as everything inside it.
      def readable?(value)
        case value
        when ::String then value.valid_encoding?
        when ::Array then value.all? { |item| readable?(item) }
        when ::Hash then value.all? { |key, item| readable?(key) && readable?(item) }
        else true
        end
      end

      def refusal_for(value)
        return "is not valid UTF-8" unless readable?(value)
        return "is not a single value" if value.is_a?(Enumerable)

        refusal.respond_to?(:call) ? refusal.call(value) : refusal
      end
    end

    class << self
      def register(name, **facets)
        registry[name] = Type.new(name: name, **facets)
      end

      def lookup(name) = registry[name]
      def registered = registry.keys

      private

      def registry
        @registry ||= {}
      end
    end

    # A blank wire string is a cleared field, not a value — the only spelling of
    # absence a query string has. Returning nil hands the key back to the source
    # stack, which already knows what absence means. The rule is per-type
    # because ActiveModel's is: numerics take `presence` (whitespace counts),
    # booleans test for exactly "", and strings keep whatever arrived, since a
    # cleared text field is a legitimately empty string.
    BLANK = ->(v) { v.is_a?(::String) && v.blank? }
    EMPTY = ->(v) { v == "" }

    # What the numeric coercions can read *faithfully*. Narrower than
    # Kernel#Integer and Kernel#Float, which accept forms the coercions
    # then disagree with: `Integer("0x1f")` is 31 where `"0x1f".to_i` is 0, so
    # validating with one and coercing with the other would bless a value that
    # renders as garbage — the exact fabrication strictness exists to refuse.
    # `"1.5"` fails INTEGER_FORMAT on the same principle: `to_i` would silently
    # drop the fraction.
    INTEGER_FORMAT = /\A[+-]?\d+\z/
    DECIMAL_FORMAT = /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/

    # No integer read goes past a sign and 19 digits: `to_i` on a megabyte of
    # digits takes real time, and a query string is a stranger's. Lenient takes
    # ActiveModel 8.1.4's shape (a bounded prefix, then `to_i`, no range check)
    # with 19 digits where ActiveModel takes 16 bytes, and skips the leading
    # whitespace `to_i` skips, so padding never spends the budget. Strict
    # measures before it reads and checks the signed 64-bit range, so a value
    # it accepts is read whole.
    INTEGER_DIGITS = 19
    INTEGER_RANGE = (-(2**63))..((2**63) - 1)
    PAST_LEADING_SPACE = /[^ \t\n\v\f\r]/
    SIGN_BYTES = "+-".bytes.freeze

    # `.b` because a stranger's bytes need not be valid text.
    INTEGER_PREFIX = lambda do |value|
      return (value.to_i if value.respond_to?(:to_i)) unless value.is_a?(::String)

      start = value.b =~ PAST_LEADING_SPACE || value.bytesize
      sign = SIGN_BYTES.include?(value.getbyte(start)) ? 1 : 0
      value.byteslice(start, sign + INTEGER_DIGITS).to_i
    end
    # Strict measures the significant digits, so zero padding costs nothing.
    LEADING_ZEROS = /\A([+-]?)0+(?=\d)/
    INTEGER_SIGNIFICANT = ->(value) { value.strip.sub(LEADING_ZEROS, "\\1") }
    INTEGER_WHOLE = ->(value) { value.is_a?(::String) ? INTEGER_SIGNIFICANT.call(value).to_i : value.to_i }
    INTEGER_FITS = lambda do |value|
      return false if value.include?("\0")

      digits = INTEGER_SIGNIFICANT.call(value)
      digits.bytesize <= INTEGER_DIGITS + 1 && digits.match?(INTEGER_FORMAT) &&
        INTEGER_RANGE.cover?(digits.to_i)
    end

    # Canonical 8-4-4-4-12. Identity renders a uuid-typed value with its dashes
    # intact, which is safe *because the shape is fixed* — a segment of known
    # width cannot blur the boundary with the one beside it.
    UUID_FORMAT = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

    # Blank is absence, not malformation: the source stack answers it. A
    # non-String arrived from somewhere other than a query string and carries
    # its own type already, unless it is a collection (`?x[]=1`), which no
    # number is.
    NUMERIC_VALID = lambda do |value, pattern|
      return !value.is_a?(Enumerable) unless value.is_a?(::String)

      value.blank? || (!value.include?("\0") && value.strip.match?(pattern))
    end

    # ActiveModel's own shape: what has no `to_d` is read through `to_s`, and
    # what `to_d` raises on (a null byte) is 0, since lenient never raises.
    DECIMAL_READ = lambda do |value|
      (value.respond_to?(:to_d) ? value : value.to_s).to_d
    rescue ArgumentError
      BigDecimal(0)
    end

    # Booleans are where the two modes disagree most about a value rather than
    # merely about whether to refuse it. Strict reads a closed vocabulary
    # in both directions; lenient is ActiveModel's, where the false set is
    # closed and *everything else is true* — so "no" is false under strict and
    # true under lenient. Lenient is what a Rails developer already expects.
    BOOLEAN_TRUE = %w[true 1 t on yes y].freeze
    BOOLEAN_FALSE = %w[false 0 f off no n].freeze
    # ActiveModel::Type::Boolean::FALSE_VALUES, less the symbol entries a wire
    # value can never be, and less "" which is handled as absence above.
    LENIENT_FALSE = ["0", "f", "F", "false", "FALSE", "off", "OFF", false, 0].freeze

    BOOLEAN_WORD = ->(value) { value.is_a?(::String) ? value.strip.downcase : value }
  end
end

# Weft's own types, registered through the public door so it is exercised by
# the gem before anyone else relies on it.

# A declared scalar refuses a collection: `?x[]=a` and `?x[k]=v` let a caller
# choose the SHAPE, not merely the value, and `to_s` would render `["a", "b"]`
# into the page. Filtering stops undeclared keys; only this stops a declared one
# arriving as something it never promised to be.
Weft::Types.register :string,
                     coerce: :to_s.to_proc,
                     valid: ->(v) { !v.is_a?(Enumerable) },
                     refusal: "is not a single value",
                     classes: [String]

Weft::Types.register :integer,
                     coerce: ->(v) { Weft::Types::INTEGER_PREFIX.call(v) unless Weft::Types::BLANK.call(v) },
                     strict_coerce: ->(v) { Weft::Types::INTEGER_WHOLE.call(v) unless Weft::Types::BLANK.call(v) },
                     valid: lambda { |v|
                       next !v.is_a?(Enumerable) unless v.is_a?(String)

                       v.blank? || Weft::Types::INTEGER_FITS.call(v)
                     },
                     refusal: lambda { |v|
                       if v.is_a?(String) && !v.include?("\0") && v.strip.match?(Weft::Types::INTEGER_FORMAT)
                         "does not fit in a 64-bit integer"
                       else
                         "is not a whole number"
                       end
                     },
                     classes: [Integer]

Weft::Types.register :float,
                     # ActiveModel's float raises on what has no `to_f`; lenient reads it as absent.
                     coerce: ->(v) { v.to_f if v.respond_to?(:to_f) && !Weft::Types::BLANK.call(v) },
                     valid: ->(v) { Weft::Types::NUMERIC_VALID.call(v, Weft::Types::DECIMAL_FORMAT) },
                     refusal: "is not a number",
                     classes: [Float]

Weft::Types.register :decimal,
                     coerce: ->(v) { Weft::Types::DECIMAL_READ.call(v) unless Weft::Types::BLANK.call(v) },
                     valid: ->(v) { Weft::Types::NUMERIC_VALID.call(v, Weft::Types::DECIMAL_FORMAT) },
                     refusal: "is not a number",
                     classes: [BigDecimal]

Weft::Types.register :boolean,
                     coerce: lambda { |v|
                       !Weft::Types::LENIENT_FALSE.include?(v) unless Weft::Types::EMPTY.call(v)
                     },
                     strict_coerce: lambda { |v|
                       word = Weft::Types::BOOLEAN_WORD.call(v)
                       Weft::Types::BOOLEAN_TRUE.include?(word) || v == true unless Weft::Types::BLANK.call(v)
                     },
                     valid: lambda { |v|
                       next false if v.is_a?(String) && v.include?("\0")

                       word = Weft::Types::BOOLEAN_WORD.call(v)
                       [true, false].include?(word) || Weft::Types::BLANK.call(v) ||
                         Weft::Types::BOOLEAN_TRUE.include?(word) || Weft::Types::BOOLEAN_FALSE.include?(word)
                     },
                     refusal: "is not true or false",
                     classes: [TrueClass, FalseClass]

# Downcased because a UUID is case-insensitive: the same record handed back in
# either case must be the same component, not two. Its dom_segment is the whole
# reason that facet exists — a uuid keeps its dashes in a DOM id, where every
# other type's value is sanitised dash-free so the separator marks a boundary
# and nothing else. A fixed width is what makes that safe.
Weft::Types.register :uuid,
                     coerce: ->(v) { v.to_s.downcase unless Weft::Types::BLANK.call(v) },
                     valid: lambda { |v|
                       Weft::Types::BLANK.call(v) || v.to_s.match?(Weft::Types::UUID_FORMAT)
                     },
                     refusal: "is not a uuid",
                     classes: [String],
                     dom_segment: lambda { |v|
                       v.to_s.downcase if v.to_s.match?(Weft::Types::UUID_FORMAT)
                     }
