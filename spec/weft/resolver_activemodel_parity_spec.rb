# frozen_string_literal: true

require "active_model"

# Weft's lenient mode makes a promise a reader can hold in one sentence:
# turning strictness off puts you in ActiveModel::Type's semantics, except
# that an integer reads up to 19 digits (below).
# That promise is only worth making if something checks it, and checking it
# against a table copied out of Rails would only pin what we believed on the
# day we copied it. So this compares against the real ActiveModel, which the
# Gemfile carries for test purposes only — weft's runtime pulls in nothing.
#
# When Rails changes a casting rule, this goes red and the change becomes a
# decision instead of a surprise.
#
# ⚑ The promise covers the types ActiveModel defines. `:uuid` is weft's own,
# with no ActiveModel counterpart, so it defines its own lenient behavior —
# as any registered type would.
pairings = {
  integer: ActiveModel::Type::Integer,
  float: ActiveModel::Type::Float,
  decimal: ActiveModel::Type::Decimal,
  boolean: ActiveModel::Type::Boolean,
  string: ActiveModel::Type::String
}.freeze

# Wire-shaped inputs: what a query string, a form body, or a checkbox can
# actually deliver. Includes every case where the two schemes are known to
# disagree with each other (blank handling, "no", casing, hex), because those
# are exactly the ones a remembered table gets wrong.
inputs = ["", " ", "\t", "0", "1", "42", "-7", "1.5", "1e5", "0x1f", "wombat",
          "9999999999999999", "-999999999999999", " \v\f42", "\0 42", "1_000", "+5", "- 5",
          "true", "false", "True", "FALSE", "t", "f", "T", "F",
          "on", "off", "On", "OFF", "yes", "no", "y", "n", "Off", "False"].freeze

# Past 16 bytes, weft parts from ActiveModel on purpose. ActiveModel 8.1.4+
# reads only the first 16 bytes of an integer string, padding included; weft
# skips leading whitespace and reads a sign and at most 19 digits, and never
# more, so an oversized string costs nothing to read. Lenient checks no range:
# 19 nines is past 64 bits. These are weft's own answers, pinned on every row.
long_integers = {
  "99999999999999999" => 99_999_999_999_999_999,
  "1234567890123456789" => 1_234_567_890_123_456_789,
  "-9223372036854775808" => -9_223_372_036_854_775_808,
  "+1234567890123456789" => 1_234_567_890_123_456_789,
  "   1234567890123456789" => 1_234_567_890_123_456_789,
  "12345678901234567890-slug" => 1_234_567_890_123_456_789,
  ("9" * 20) => 9_999_999_999_999_999_999,
  ("1" * 40) => 1_111_111_111_111_111_111,
  ("1" * 4_000_000) => 1_111_111_111_111_111_111
}.freeze

active_model_limits_integers = ActiveModel.gem_version >= Gem::Version.new("8.1.4")

RSpec.describe Weft::Resolver do
  def lenient(type, input)
    klass = Class.new(Weft::Component) do
      def self.name = "ParityProbe"
      param :probe, type: type, strict: false
    end
    described_class.resolution(klass, { "probe" => input }).coerced[:probe]
  end

  pairings.each do |weft_type, active_model_type|
    describe ":#{weft_type}" do
      inputs.each do |input|
        it "agrees with ActiveModel for #{input.inspect}" do
          expect(lenient(weft_type, input)).to eq(active_model_type.new.cast(input))
        end
      end
    end
  end

  # `?v[]=1` and `?v[a]=1` arrive as collections. ActiveModel's Float raises
  # on one, and lenient never raises, so weft's float reads it as absent.
  describe "a collection where a number was declared" do
    [["1"], { "a" => "1" }].each do |input|
      { integer: ActiveModel::Type::Integer, decimal: ActiveModel::Type::Decimal }.each do |type, active_model_type|
        it "agrees with ActiveModel's #{type} for #{input.inspect}" do
          expect(lenient(type, input)).to eq(active_model_type.new.cast(input))
        end
      end

      it "reads #{input.inspect} as absent for a float" do
        expect(lenient(:float, input)).to be_nil
      end
    end
  end

  describe ":integer past 16 bytes" do
    long_integers.each do |input, expected|
      label = input.length > 30 ? "#{input[0, 4]}... (#{input.bytesize} bytes)" : input
      it "reads a sign and at most 19 digits of #{label.inspect}" do
        expect(lenient(:integer, input)).to eq(expected)
      end

      next unless active_model_limits_integers

      it "reads more of #{label.inspect} than ActiveModel's 16 bytes" do
        expect(ActiveModel::Type::Integer.new.cast(input)).not_to eq(lenient(:integer, input))
      end
    end
  end
end
