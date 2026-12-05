# frozen_string_literal: true

require_relative "test_helper"

# The shared 3.0 API vectors (spec fixtures/api_vectors.json): the same encode and decode results in every
# JDogo SDK.
class TestApiVectors < Minitest::Test
  include JDogoTestHelper

  KINDS = { "decode" => JDogo::ParseError, "limit" => JDogo::LimitError, "argument" => ArgumentError }.freeze

  def section(name)
    cases = fixture("api_vectors.json")[name]
    refute_empty cases, name
    cases
  end

  def value_of(c)
    return c["value"] unless c.key?("nest")

    (1..c["nest"]).reduce(1) { |v, _| [v] }
  end

  def test_encode
    section("encode").each do |c|
      text = JDogo.encode(c["value"], mode: c["mode"], time_deltas: c["timeDeltas"] == true)
      assert_equal c["expected"], text, c["name"]
      assert_same_value c["value"], JDogo.decode(text), "#{c['name']}: decode"
    end
  end

  def test_encode_errors
    section("encodeErrors").each do |c|
      assert_raises(KINDS.fetch(c["error"]), c["name"]) do
        JDogo.encode(value_of(c), mode: c["mode"], time_deltas: c["timeDeltas"] == true)
      end
    end
  end

  def test_decode
    section("decode").each do |c|
      assert_same_value c["expected"], JDogo.decode(c["text"]), c["name"]
    end
  end

  def test_decode_errors
    section("decodeErrors").each do |c|
      error = assert_raises(KINDS.fetch(c["error"]), c["name"]) { JDogo.decode(c["text"]) }
      assert_kind_of JDogo::Error, error, c["name"]
    end
  end

  def test_old_names_still_work_until_three_one
    assert_equal JDogo.encode({ "a" => 1 }, mode: :typed), JDogo.encode_typed({ "a" => 1 })
    assert_equal JDogo.decode("@id\n1\n2"), JDogo.read("@id\n1\n2")
  end

  def test_document_only_keeps_the_old_decode
    [JDogo.encode({ "a" => 1 }, mode: :typed), "@id,name\n1|Ana", "@"].each do |text|
      JDogo.decode(text)
      assert_raises(JDogo::ParseError, text) { JDogo.decode(text, document_only: true) }
    end
    assert_equal [{ "id" => 1 }], JDogo.decode("@id\n1", document_only: true)
  end
end
