# frozen_string_literal: true

require_relative "test_helper"

# The shared compute vectors (spec fixtures/compute_vectors.json): the same results, checks, schema cards and
# answer parsing in every JDogo SDK, compared as tests/test_compute_conformance.py does in jdogo-python.
class TestComputeConformance < Minitest::Test
  include JDogoTestHelper

  C = JDogo::Compute

  def vectors = @vectors ||= fixture("compute_vectors.json")

  # A result as an exact decimal: an Integer, the digits of a String, or a Float as the decimal it prints as.
  def exact(v) = v.is_a?(Float) ? Rational(v.to_s) : Rational(v)

  def check_eval(v)
    name = v["name"]
    expr = v["expression"]
    exp = v["expected"]
    res = C.run_compute(expr, v["data"], with_refs: v["with_refs"] == true)
    assert_equal exp["ok"], res[:ok], "[#{name}] ok on #{expr}: #{res[:error]}"
    unless exp["ok"]
      refute_nil res[:error], "[#{name}] expected an error on #{expr}"
      if exp["error_contains"]
        assert_includes res[:error].downcase, exp["error_contains"].downcase, "[#{name}] error message"
      end
      return
    end

    got = res[:value]
    if exp.key?("exact_value")
      assert_equal Rational(exp["exact_value"]), exact(got), "[#{name}] exact value on #{expr}: got #{got.inspect}"
    elsif exp["value"].nil?
      assert_nil got, "[#{name}] value on #{expr}"
    elsif exp["value"].is_a?(Numeric)
      assert_kind_of Numeric, got, "[#{name}] value on #{expr}"
      assert_in_delta exp["value"], got, 5e-6, "[#{name}] value on #{expr}"
    else
      assert_equal exp["value"], got, "[#{name}] value on #{expr}"
    end
    assert_equal exp["matched_rows"], res[:matched_rows], "[#{name}] matched_rows" if exp.key?("matched_rows")
    assert_equal exp["row_refs"], res[:row_refs], "[#{name}] row_refs" if exp.key?("row_refs")
    return unless exp.key?("row_refs_capped")

    assert_equal exp["row_refs_capped"], res[:row_refs_capped], "[#{name}] row_refs_capped"
  end

  def test_all_compute_vectors
    assert_equal 210, vectors.length
    vectors.each do |v|
      name = v["name"]
      case v["type"]
      when "eval" then check_eval(v)
      when "check"
        status = C.verify_result(v["expression"], v["data"], v["value"])
        assert status.start_with?(v["expected"]["check_status"]), "[#{name}] check gave #{status.inspect}"
      when "schema_card"
        assert_equal v["expected_card"], C.generate_schema_card(v["data"]), "[#{name}] schema card"
      when "compute_question"
        assert_equal v["expected_question"], C.question_for_compute(v["question"]), "[#{name}] question cleanup"
      when "parse_answer"
        got = C.parse_compute_answer(v["text"])
        v["expected_expression"].nil? ? assert_nil(got, name) : assert_equal(v["expected_expression"], got, name)
      else flunk "[#{name}] unknown case type #{v['type']}"
      end
    end
  end

  def test_instructions_match_spec_fixture
    cases = fixture("instruction_vectors.json")["cases"].to_h { |c| [c["constant"], c["text"]] }
    assert_equal cases["COMPUTE_ROUTING_INSTRUCTION"], C::COMPUTE_ROUTING_INSTRUCTION
    assert_equal cases["COMPUTE_INSTRUCTION"], C::COMPUTE_INSTRUCTION
  end
end
