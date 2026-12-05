# frozen_string_literal: true

require_relative "test_helper"
require "bigdecimal"
require "date"

# Spec 2.3.2 section 8: the expansion limit (expansion_vectors.json), the public limits, and the values
# the encoder now writes or refuses (Time, Date, BigDecimal).
class TestExpansion < Minitest::Test
  SPEC_DIR = ENV.fetch("JDOGO_SPEC_DIR", File.expand_path("../spec", __dir__))

  def cases
    JDogo.parse_json(File.read(File.join(SPEC_DIR, "fixtures", "expansion_vectors.json")))["cases"]
  end

  def text_of(c)
    rep = c["repeat"]
    rep ? c["text"] + ("\n#{rep["line"]}" * rep["count"]) : c["text"]
  end

  def test_every_expansion_vector
    assert_operator cases.size, :>=, 30
    cases.each do |c|
      limit = c.dig("options", "maxExpansion") || JDogo::MAX_EXPANSION
      if c.key?("expected")
        assert JDogo.same_value?(c["expected"], JDogo.decode(text_of(c), max_expansion: limit)), c["name"]
      else
        e = assert_raises(JDogo::LimitError, c["name"]) { JDogo.decode(text_of(c), max_expansion: limit) }
        assert_includes e.message, "expansion", c["name"]
      end
    end
  end

  def test_collection_limit_can_be_raised
    big = "@a#{"\n1" * 150_000}"
    assert_raises(JDogo::LimitError) { JDogo.decode(big) }
    assert_equal 150_000, JDogo.decode(big, max_collection: 200_000).size
  end

  def test_time_and_date_are_iso_8601
    t = Time.utc(2026, 1, 2, 3, 4, 5)
    assert_equal({ "t" => "2026-01-02T03:04:05.000Z", "d" => "2026-01-02" },
                 JDogo.decode(JDogo.encode({ t: t, d: Date.new(2026, 1, 2) })))
  end

  def test_big_decimal_is_never_rounded
    assert_equal({ "x" => 19.99 }, JDogo.decode(JDogo.encode({ x: BigDecimal("19.99") })))
    e = assert_raises(JDogo::EncodeError) { JDogo.encode({ x: BigDecimal("12345678901234567.891") }) }
    assert_includes e.message, "12345678901234567.891"
  end
end
