# frozen_string_literal: true

require_relative "test_helper"

# Every shared vector in jdogo-spec/fixtures that applies to the codec. A case one SDK fails is a bug in
# that SDK or in the spec, never something to skip. The fixtures come from the 'spec' git submodule, or
# from the directory JDOGO_SPEC_DIR names.
class TestConformance < Minitest::Test
  include JDogoTestHelper

  def test_encode_vectors
    vectors = fixture("conformance_encode_vectors.json")
    assert_operator vectors.size, :>=, 200
    variants = 0
    vectors.each do |vec|
      id = vec["id"]
      data = vec["data"]
      assert_equal vec["compact"], JDogo.encode(data), "#{id}: compact bytes differ"
      assert_same_value data, JDogo.decode(vec["compact"]), "#{id} (decode compact)"
      vec["variants"].each do |variant|
        variants += 1
        q = variant["question"]
        assert_equal variant["legible_keys"], JDogo.encode_readable(data, question: q),
                     "#{id}: readable bytes differ (question #{q.inspect})"
        assert_equal variant["dense"], JDogo.encode_readable(data, question: q, dense_rows: true),
                     "#{id}: dense bytes differ (question #{q.inspect})"
        assert_same_value data, JDogo.decode(variant["legible_keys"]), "#{id} (decode readable)"
      end
    end
    assert_operator variants, :>=, 250
  end

  def test_conformance_round_trip
    fixture("conformance_tests.json").each do |vec|
      id = vec["id"]
      data = vec["data"]
      assert_same_value data, JDogo.decode(JDogo.encode(data)), id
      assert_same_value data, JDogo.decode(JDogo.encode(data, mode: :typed)), "#{id} (typed)"
    end
  end

  def test_wire_vectors
    fixture("conformance_wire_vectors.json").each do |vec|
      assert_same_value vec["data"], JDogo.decode(vec["wire"]), vec["id"]
    end
  end

  def test_value_vectors
    f = fixture("value_vectors.json")
    f["standalone"].each do |c|
      got = JDogo.encode_value(c["value"])
      assert_equal c["standalone"], got, c["name"]
      assert_same_value c["value"], JDogo.decode(got), "#{c['name']} (read back)"
    end
    f["decode"].each do |c|
      assert_same_value c["expected"], JDogo.decode(c["text"]), c["name"]
    end
  end

  # special turns {"$num": "NaN"} and the like into the float JSON cannot hold.
  def special(v)
    case v
    when Array then v.map { |e| special(e) }
    when Hash
      if v.size == 1 && v.key?("$num")
        case v["$num"]
        when "NaN" then return Float::NAN
        when "Infinity" then return Float::INFINITY
        when "-Infinity" then return -Float::INFINITY
        end
      end
      v.transform_values { |e| special(e) }
    else v
    end
  end

  def test_number_vectors
    f = fixture("number_vectors.json")
    f["encode"].each do |c|
      assert_equal c["expected"], JDogo.encode(special(c["value"])), c["name"]
    end
    f["decode"].each do |c|
      name = c["name"]
      if c["error"]
        err = assert_raises(JDogo::Error, name) { JDogo.decode(c["text"]) }
        assert_includes err.message, c["error"], name
      elsif c["exact"]
        got = JDogo.decode(c["text"])
        assert_kind_of Integer, got, name
        assert_equal c["exact"], got.to_s, name
      else
        assert_same_value c["equals"], JDogo.decode(c["text"]), name
      end
    end
  end

  def test_read_vectors
    fixture("read_vectors.json")["cases"].each do |c|
      if c["expected"] == "error"
        assert_raises(JDogo::Error, c["name"]) { JDogo.decode(c["text"]) }
      else
        assert_same_value c["expected"], JDogo.decode(c["text"]), c["name"]
      end
    end
  end

  def test_time_vectors
    f = fixture("time_vectors.json")
    f["encode"].each do |c|
      name = c["name"]
      got = JDogo.encode(c["value"], time_deltas: true)
      assert_equal c["expected"], got, name
      assert_same_value c["value"], JDogo.decode(got), "#{name} (decode)"
      refute_includes JDogo.encode(c["value"]), "+t", "#{name}: time columns written without the option"
    end
    f["decode"].each do |c|
      assert_same_value c["expected"], JDogo.decode(c["text"]), c["name"]
    end
    f["invalid"].each do |c|
      err = assert_raises(JDogo::Error, c["name"]) { JDogo.decode(c["text"]) }
      assert_includes err.message, c["error"].to_s, c["name"]
    end
  end

  # Spec 2.3.1 section 7: values every writer must write so that they read back unchanged.
  def test_round_trip_vectors
    f = fixture("round_trip_vectors.json")
    assert_operator f["encode"].size, :>=, 13
    f["encode"].each do |c|
      name = c["name"]
      got = case c["mode"]
            when "compact" then JDogo.encode(c["value"])
            when "readable" then JDogo.encode_readable(c["value"])
            when "value" then JDogo.encode_value(c["value"])
            else flunk "#{name}: unknown mode #{c['mode']}"
            end
      assert_equal c["expected"], got, name
      assert_same_value c["value"], JDogo.decode(got), "#{name} (read back)"
    end
    f["decode"].each do |c|
      assert_same_value c["expected"], JDogo.decode(c["text"]), c["name"]
    end
  end

  # The shared reader edge cases (spec fixtures/read_edge_cases.json: 1.x text, escapes, every document
  # kind, CRLF, malformed input), then test/read_edge_cases_extra.json: cases where the spec leaves the
  # result open and this SDK reads as Python, TypeScript and Go do (typed text, 1.x details, 1e-400).
  def test_read_edge_cases
    extra = JDogo.parse_json(File.read(File.join(__dir__, "read_edge_cases_extra.json"), encoding: "UTF-8"))
    shared = fixture("read_edge_cases.json")["cases"]
    assert_equal 63, shared.size
    assert_equal 17, extra["cases"].size
    (shared + extra["cases"]).each do |c|
      if c["error"] == true
        assert_raises(JDogo::Error, c["name"]) { JDogo.decode(c["text"]) }
      else
        assert_same_value c["expected"], JDogo.decode(c["text"]), c["name"]
      end
    end
  end
end
