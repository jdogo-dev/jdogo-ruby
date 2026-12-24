# frozen_string_literal: true

require_relative "test_helper"

# Compute cases the shared JSON vectors cannot hold (Infinity, NaN, Ruby-only inputs) and the safety limits.
class TestCompute < Minitest::Test
  C = JDogo::Compute

  def run_on(expr, values, field = "x") = C.run_compute(expr, values.map { |v| { field => v } })

  def test_non_finite_values_are_out_of_range
    [Float::INFINITY, -Float::INFINITY, Float::NAN].each do |bad|
      %w[sum(x) avg(x) min(x) max(x) median(x)].each do |expr|
        res = run_on(expr, [1, bad])
        refute res[:ok], "#{expr} over #{bad}"
        assert_includes res[:error], "out of range", expr
      end
      assert_match(/\Anot checked: /, C.verify_result("sum(x)", [{ "x" => 1 }, { "x" => bad }], 1))
    end
  end

  def test_exact_sums
    assert_equal 0.3, run_on("sum(x)", [0.1, 0.2])[:value]
    assert_equal 4.0, run_on("sum(x)", [1.5, 2.5])[:value]
    assert_equal (2**64) + 1, run_on("sum(x)", [2**64, 1])[:value]
    assert_equal "10000000000000000.5", run_on("sum(x)", [1e16, 0.5])[:value]
    assert_equal (10**308) * 2, run_on("sum(x)", [1e308, 1e308])[:value]
    assert_equal 0.2, run_on("avg(x)", [0.1, 0.2, 0.3])[:value]
    assert_equal (2**62) + 1, run_on("median(x)", [(2**62) + 1])[:value]
    assert_equal 9.223372036854776e+18, run_on("median(x)", [(2**63) - 1, (2**63) - 1])[:value]
    assert_equal 1.7e308, run_on("median(x)", [1.7e308, 1.7e308])[:value] # no overflow
  end

  def test_rounded_total_is_a_mismatch
    rows = [{ "x" => 2**53 }, { "x" => 1 }]
    assert_equal "passed", C.verify_result("sum(x)", rows, (2**53) + 1)
    assert_match(/\Amismatch: /, C.verify_result("sum(x)", rows, ((2**53) + 1).to_f))
    assert_equal "passed", C.verify_result("sum(x)", [{ "x" => 1e16 }, { "x" => 0.5 }], "10000000000000000.5")
  end

  def test_group_by_ranks_exact_totals
    rows = [{ "team" => "A", "v" => 100_000_000_000_000 }, { "team" => "A", "v" => 0.001 },
            { "team" => "A", "v" => -100_000_000_000_000 }, { "team" => "B", "v" => 0.0005 }]
    assert_equal "A", C.run_compute("top group by team with sum(v)", rows)[:value]
    assert_equal "B", C.run_compute("bottom group by team with sum(v)", rows)[:value]
    assert_equal 0.001, C.run_compute('sum(v) where team = "A"', rows)[:value]
    assert_equal "passed", C.verify_result('sum(v) where team = "A"', rows, 0.001)
    assert_match(/\Amismatch: /, C.verify_result('sum(v) where team = "A"', rows, 0))
  end

  def test_limits
    long_expr = "count where #{(['active = true'] * 600).join(' and ')}"
    assert_equal "Expression too long", C.run_compute(long_expr, [{ "active" => true }])[:error]
    deep = "count where #{'(' * 33}active = true#{')' * 33}"
    assert_equal "Expression nested too deeply", C.run_compute(deep, [{ "active" => true }])[:error]
    huge = Array.new(1_000_001, { "active" => true })
    assert_equal "Dataset exceeds maximum limit of 1,000,000 rows", C.run_compute("count", huge)[:error]
    assert_equal "Data must be a list of records", C.run_compute("count", 5)[:error]
  end

  def test_million_row_filtered_sum
    rows = Array.new(1_000_000) { |i| { "active" => true, "qty" => i % 7 } }
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    res = C.run_compute("sum(qty) where active = true", rows)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    assert_equal 1_000_000.times.sum { |i| i % 7 }, res[:value]
    assert_operator elapsed, :<, 15.0
  end

  def test_need_rows
    ["NEED_ROWS", "NEED_ROWS.", "`NEED_ROWS`", "The answer is NEED_ROWS for this dataset", "need_rows"].each do |t|
      assert C.need_rows?(t), t
      assert_nil C.parse_compute_answer(t)
    end
    refute C.need_rows?("count where status = 'ACTIVE'")
    refute C.need_rows?(nil)
    refute C.need_rows?("")
  end

  def test_group_by_query
    assert C.group_by_query?("group by team with count")
    assert C.group_by_query?("ratio(count where a = 1, count)")
    assert C.group_by_query?("median(x)")
    refute C.group_by_query?("count")
    refute C.group_by_query?("count where")
  end

  def test_prompts
    rows = [{ "status" => "SHIPPED" }]
    prompt = C.format_compute_prompt("How many shipped? Respond with only the number.", rows)
    assert prompt.start_with?(C::COMPUTE_INSTRUCTION)
    assert prompt.end_with?("Schema:\nTable: 1 rows\nColumns:\n- status (string): [\"SHIPPED\"]\n\n" \
                            "Question: How many shipped?")
    assert C.format_routing_prompt("How many?", rows).start_with?(C::COMPUTE_ROUTING_INSTRUCTION)
    assert_raises(ArgumentError) { C.format_compute_prompt("q", rows, view: :rows) }
  end

  def test_full_view_prompt
    rows = [{ "status" => "SHIPPED", "amount" => 10 }, { "status" => "OPEN", "amount" => nil }]
    prompt = C.format_compute_prompt("How many shipped? Respond with only the number.", rows, view: :full)
    assert_equal "#{C::COMPUTE_INSTRUCTION}\n\n" \
                 "Data is a CSV table of all 2 rows (the complete result; nothing was left out): the first line " \
                 "(after '@') names the columns, then one row per line. '~' is null.\n\n" \
                 "Data (2 rows):\n@status,amount\nSHIPPED,10\nOPEN,~\n\nQuestion: How many shipped?", prompt
    assert_equal prompt, C.format_compute_prompt("How many shipped?", rows, view: "full")
  end

  # The full view of the Python SDK, byte for byte (test/compute_full_view_vectors.json).
  def test_full_view_vectors
    path = File.expand_path("compute_full_view_vectors.json", __dir__)
    vectors = JDogo.parse_json(File.read(path, encoding: "UTF-8"))
    vectors["cases"].each do |c|
      got = C.format_compute_prompt(vectors["question"], c["data"], view: :full)
      assert_equal "#{C::COMPUTE_INSTRUCTION}\n\n#{c['prompt']}", got, c["name"]
    end
  end

  def test_python_text
    assert_equal(["1e-05", "0.0001", "1e+16", "1000000000000000.0", "-0.0", "2.5", "1.5e+300"],
                 [1e-5, 1e-4, 1e16, 1e15, -0.0, 2.5, 1.5e300].map { |f| C.py_float(f) })
    assert_equal "\"caf\\u00e9 \\ud83d\\ude00\"", C.json_string("café 😀")
    assert_equal "Non-numeric value in sum: True", run_on("sum(x)", [1, true])[:error]
  end

  def test_find_id_column
    assert_equal "order_id", C.find_id_column([{ "order_id" => 1 }, { "order_id" => 2 }])
    assert_nil C.find_id_column([{ "order_id" => 1 }, { "order_id" => 1 }])
    assert_raises(ArgumentError) { C.find_id_column([{ "a" => 1 }], "id") }
  end

  def test_rows_can_be_one_hash
    assert_equal 1, C.run_compute("count", { "a" => 1 })[:value]
  end
end
