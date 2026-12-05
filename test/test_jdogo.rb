# frozen_string_literal: true

require_relative "test_helper"

class TestJDogo < Minitest::Test
  include JDogoTestHelper

  def test_quick_start
    rows = [{ "id" => 1, "name" => "Ana", "city" => "Paris" }, { "id" => 2, "name" => "Bo", "city" => "Oslo" }]
    text = JDogo.encode(rows)
    assert_equal "@id,name,city\n1,Ana,Paris\n2,Bo,Oslo", text
    assert_equal rows, JDogo.decode(text)
    assert_equal text, JDogo.dump(rows)
    assert_equal rows, JDogo.load(text)
    assert_equal "2.3.2", JDogo::SPEC_VERSION
    assert_equal "3.0.0", JDogo::VERSION
  end

  def test_ruby_values_are_accepted
    item = Struct.new(:sku, :qty, :price)
    order = { id: 7, items: [item.new("A-1", 2, 0.1), item.new("A-2", 1, 2.5)] }
    assert_equal "@=id,items[]{sku,qty,price}\n7,[A-1,2,.1;A-2,1,2.5]", JDogo.encode(order)

    with_as_json = Class.new do
      def as_json = { "kind" => :json, "n" => 2**70 }
    end
    assert_equal "{kind:json,n:1180591620717411303424}", JDogo.encode(with_as_json.new)
    assert_equal "{1:x,true:2.5}", JDogo.encode({ 1 => "x", true => Rational(5, 2) })
    assert_raises(JDogo::EncodeError) { JDogo.encode(Object.new) }
    assert_raises(JDogo::EncodeError) { JDogo.encode(Complex(1, 2)) }
  end

  def test_input_is_not_modified_and_values_are_reused
    rows = [{ "a" => 1 }, { "a" => 2 }].freeze
    assert_same rows, JDogo::Value.normalize(rows)
    sym = [{ a: 1 }].freeze
    assert_equal [{ "a" => 1 }], JDogo::Value.normalize(sym)
    assert_equal [{ a: 1 }], sym
  end

  def test_numbers
    {
      5.0 => "5", -0.0 => "0", 0.5 => ".5", -0.25 => "-.25", 1e21 => "1e+21", 1e-7 => "1e-7",
      1.5e300 => "1.5e+300", 123_456_789_012_345.0 => "123456789012345", 1e15 => "1000000000000000",
      0.000001 => ".000001", 5e-324 => "5e-324", 2**70 => "1180591620717411303424", 1e20 => "100000000000000000000",
      123.456 => "123.456", -1.5e-10 => "-1.5e-10", Float::NAN => "null", -Float::INFINITY => "null"
    }.each do |input, want|
      assert_equal want, JDogo.encode_value(input), input.to_s
    end
    assert_equal "[0.5,5.0,1.0E7,-0.0,1.0E-4,0.001,1.2345678E7]",
                 JDogo.encode_readable([0.5, 5.0, 1e7, -0.0, 1e-4, 0.001, 12_345_678.0])
    v = JDogo.decode("[1e-400,9223372036854775808,-9223372036854775808,007,-0,1E2,.5]")
    assert_equal [0.0, 2**63, -(2**63), 7, 0, 100.0, 0.5], v
    assert_kind_of Float, v[0]
    assert_kind_of Integer, v[3]
    assert_kind_of Float, v[5]
    err = assert_raises(JDogo::ParseError) { JDogo.decode("1e999") }
    assert_includes err.message, "number out of range"
  end

  def test_strings_round_trip
    ["", " x", "x ", "true", "~", "^", "@x", "007", "1e5", "a,b", "[x]", "{a:1}", "line\nbreak", "\b\f\x01",
     "é東😀", "a\\b", "\"q\"", "x=y", "$ref", "(x)", "a;b", "-", ".5", "null", "\u2028", "\u00a0x\u00a0"].each do |s|
      rows = [{ "v" => s }, { "v" => s }, { "v" => "other" }]
      [JDogo.encode(rows), JDogo.encode_readable(rows), JDogo.encode_value(rows), JDogo.encode_value(s),
       JDogo.encode(s)].each do |text|
        back = JDogo.decode(text)
        want = text == JDogo.encode_value(s) || text == JDogo.encode(s) ? s : rows
        assert_equal want, back, "#{s.inspect} written as #{text.inspect}"
      end
    end
  end

  def test_invalid_utf8_and_other_encodings
    assert_equal "a\uFFFDb", JDogo.encode_value("a\xFFb".b)
    assert_equal "a\uFFFDb", JDogo.encode_value("a\xFFb")
    assert_equal "é", JDogo.decode("é".encode("ISO-8859-1"))
    assert_equal "x\uFFFD", JDogo.decode("x\xC3")
    assert_equal "é", JDogo.decode("\"é\"".encode("UTF-16LE"))
    assert_raises(TypeError) { JDogo.decode(nil) }
  end

  def test_surrogate_escapes
    assert_equal "😀 \uFFFD x \uFFFD", JDogo.decode('"\ud83d\ude00 \ud83d x \udc00"')
    assert_equal "😀", JDogo.parse_json('"\ud83d\ude00"')
    assert_equal "\uFFFD!", JDogo.parse_json('"\ud83d!"')
  end

  def test_ditto_and_differences
    cities = %w[Berlin Paris Rome]
    rows = (0...7).map { |i| { "id" => 1000 + i, "city" => cities[i % 3] + ("x" * i), "n" => i >= 5 ? 7 : 42 } }
    want = "@id+,city,n\n1000,Berlin,42\n1,Parisx,^\n1,Romexx,^\n1,Berlinxxx,^\n1,Parisxxxx,^\n1,Romexxxxx,7\n" \
           "1,Berlinxxxxxx,7"
    assert_equal want, JDogo.encode(rows)
    assert_equal rows, JDogo.decode(want)
  end

  # Expected strings are the Java codec's own output: a letter before a prefix digit is one UTF-16 unit
  # (never half of 𝐀), the digit is any Unicode Nd ('٣', not '²'), a no-break space is not whitespace,
  # and a non-empty value costs at least one token.
  def test_column_choices_match_java
    [
      [%w[𝐀1 𝐀2 𝐀3], "@c\n𝐀1\n𝐀2\n𝐀3"],
      [%w[ab٣ ab٤ ab٥], "@c^ab\n٣\n٤\n٥"],
      [%w[xé²1 xé²2 xé²3], "@c\nxé²1\nxé²2\nxé²3"],
      [["é-", "é-", "é-\u00a0"], "@c^é-\n\"\"\n\"\"\n\u00a0"],
      [[" é_", " é_", " ", " "], "@c@\" é_\";\" \"\n0\n0\n1\n1"]
    ].each do |col, want|
      rows = col.map { |c| { "c" => c } }
      assert_equal want, JDogo.encode(rows), col.inspect
      assert_equal rows, JDogo.decode(want)
    end
  end

  def test_text_helpers
    assert_equal 4, JDogo::Text.len16("a😀b")
    assert_equal [0x61, 0xD83D, 0xDE00], JDogo::Text.units("a😀")
    assert_equal 1, JDogo::Text.token_estimate(" ")
    assert_equal 0, JDogo::Text.token_estimate("")
    assert_equal 2, JDogo::Text.token_estimate("😀")
    assert_equal "ORD-", JDogo::Text.snap_prefix(%w[ORD-1 ORD-2])
    assert_equal "", JDogo::Text.snap_prefix(["😀a", "😀b"])
    assert_equal "@x.io", JDogo::Text.snap_suffix(%w[a@x.io b@x.io], 0)
    assert_nil JDogo::Text.strip_affix("ab", "ab", "b")
    assert_equal "é", JDogo::Text.strip_affix("xéy", "x", "y")
  end

  def test_time_columns
    rows = [{ "t" => "2026-11-01T08:05:51Z" }, { "t" => "2026-11-01T08:06:01Z" }]
    text = JDogo.encode(rows, time_deltas: true)
    assert_equal "@t+t\n1793520351\n10", text
    assert_equal rows, JDogo.decode(text)
    assert_equal "0001-01-01T00:00:00.000Z", JDogo::TimeColumn.format(3, JDogo::TimeColumn::MIN_SECONDS * 1000)
    assert_nil JDogo::TimeColumn.format(0, JDogo::TimeColumn::MAX_SECONDS + 1)
    assert_nil JDogo::TimeColumn.parse("2026-02-29T00:00:00Z")
    assert_equal [0, 951_782_400], JDogo::TimeColumn.parse("2000-02-29T00:00:00Z")
  end

  def test_typed
    assert_equal "!JDOGO/2 @mode TYPED\nnull", JDogo.encode(nil, mode: :typed)
    assert_equal "!JDOGO/2 @doc\n[1,2]", JDogo.encode([1, 2], mode: :typed)
    assert_equal [1, 2], JDogo.decode("!JDOGO/2 @doc\r\n[1,2]")
    assert_nil JDogo.decode(JDogo.encode(nil, mode: :typed))
    assert_equal [{ "a" => 1, "b" => "x" }, { "a" => 2, "b" => nil }],
                 JDogo.decode("!JDOGO/2 @mode TYPED\n@fields a:int,b:str\n1|x\n2|~")
    assert_equal [nil, nil], JDogo.decode("!JDOGO/2 @mode TYPED\n@list nulls count=2")
    assert_equal [], JDogo.decode("!JDOGO/2 @mode TYPED\n@list empty")
    assert_equal [1, "a"], JDogo.decode("!JDOGO/2 @mode TYPED\n@type list\n[1,a]")
  end

  def test_legacy
    assert_equal({ "a" => 1, "b" => "x|y" }, JDogo.decode("@a,b\n1|x\\|y"))
    assert_equal [{ "a" => [1, 2], "b" => { "k" => true } }, nil],
                 JDogo.decode("@a,b\n[1,2]|{k=true}\nnull")
    assert_equal [], JDogo.decode("@empty[]")
    assert_raises(JDogo::LimitError) { JDogo.decode("@nulls[5]", max_collection: 4) }
    assert_equal({ "a" => 1, "b" => 2 }, JDogo.decode("@a,b\n1|2")) # 3.0: decode reads 1.x text, as in every SDK
  end

  def test_errors
    err = assert_raises(JDogo::ParseError) { JDogo.decode("@a,b\n1") }
    assert_match(/Invalid JDogo document at offset \d+/, err.message)
    assert_kind_of Integer, err.offset
    assert_raises(JDogo::LimitError) { JDogo.decode(("[" * 65) + ("]" * 65)) }
    assert_equal [[[1]]], JDogo.decode("[[[1]]]", max_depth: 3)
    assert_raises(JDogo::LimitError) { JDogo.decode("[[[[1]]]]", max_depth: 3) }
    assert_raises(JDogo::LimitError) { JDogo.decode("[1,2,3]", max_collection: 2) }
    assert_raises(JDogo::LimitError) { JDogo.decode("@a\n1\n2\n3", max_collection: 2) }
    deep = "x"
    65.times { deep = [deep] }
    assert_raises(JDogo::LimitError) { JDogo.encode(deep) }
    cyclic = []
    cyclic << cyclic
    assert_raises(JDogo::LimitError) { JDogo.encode(cyclic) }
    ["[1,,2]", "[1,]", "{a:}", "{a:1,}", "@a+\nx", "@a@x\n3", "\"\\x\"", "\"abc", "\"\\u12\"", "@=a",
     "@a+\n9223372036854775807\n1", "@a+t\n999999999999999"].each do |bad|
      assert_raises(JDogo::Error, bad) { JDogo.decode(bad) }
    end
  end

  def test_whitespace_bom_and_crlf
    assert_nil JDogo.decode("")
    assert_nil JDogo.decode(" \r\n\t")
    assert_equal [{ "a" => 1 }, { "a" => 2 }], JDogo.decode("\uFEFF@a\r\n1\r\n2\r\n")
  end

  def test_same_value_helper
    [[5, 5.0, true], [5, 5.5, false], [2**63, 9_223_372_036_854_775_808.0, true], [2**63, (2**63) - 1, false],
     [Float::NAN, Float::NAN, false], [Float::INFINITY, 2**63, false], ["1", 1, false], [nil, nil, true],
     [[1, "x"], [1.0, "x"], true], [{ "a" => 1, "b" => 2 }, { "b" => 2, "a" => 1 }, false],
     [{ a: 1 }, { "a" => 1 }, true], [true, 1, false]].each do |a, b, want|
      assert_equal want, JDogo.same_value?(a, b), "#{a.inspect} vs #{b.inspect}"
    end
  end

  def test_json_bridge
    text = '{"b":1,"a":[1.5,-0,18446744073709551616,1E400,"x\n"],"c":null,"d":true}'.sub('\n', "\\n")
    assert_raises(JDogo::ParseError) { JDogo.parse_json(text) }
    v = JDogo.parse_json('{"b":1,"a":[1.5,-0,18446744073709551616,"x\n\u0001",false],"c":null,"d":{}}'.sub('\n', "\\n"))
    assert_equal %w[b a c d], v.keys
    assert_equal 2**64, v["a"][2]
    assert_equal '{"b":1,"a":[1.5,0,18446744073709551616,"x\n\u0001",false],"c":null,"d":{}}'.sub('\n', "\\n"),
                 JDogo.generate_json(v)
    assert_equal "[null,null,1e+21]", JDogo.generate_json([Float::NAN, Float::INFINITY, 1e21])
    ["", "[1,]", "{\"a\" 1}", "01", "[1] x", "\"\t\"", "nul", "{1:2}", "\"\\q\""].each do |bad|
      assert_raises(JDogo::ParseError, bad) { JDogo.parse_json(bad) }
    end
  end

  def test_readable_options
    rows = (1..4).map { |i| { "n" => i, "name" => "user_#{i}x" } }
    assert_equal "@n,name^user_\n1,1x\n2,2x\n3,3x\n4,4x", JDogo.encode_readable(rows)
    assert_equal "@n,name\n1,user_1x\n2,user_2x\n3,user_3x\n4,user_4x",
                 JDogo.encode_readable(rows, question: "Who is user_2x?")
    sparse = (0...4).map { |i| { "id" => i, "k#{i}" => i, "z#{i}" => "v", "y#{i}" => 1, "w#{i}" => 2 } }
    assert JDogo.encode_readable(sparse).start_with?("@:id\n")
    assert JDogo.encode_readable(sparse, dense_rows: true).start_with?("@id,")
    assert_equal sparse, JDogo.decode(JDogo.encode_readable(sparse))
  end
end
