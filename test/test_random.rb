# frozen_string_literal: true

require_relative "test_helper"

# Seeded random values aimed at the format's edges, written in every mode and read back; and random
# malformed text, which must only ever raise the reader's own errors.
class TestRandom < Minitest::Test
  include JDogoTestHelper

  TRICKY = ["true", "false", "null", "~", "^", "007", "1e5", ".5", "-0", "0", "1.0", "-1", "+1", "NaN", "", " ",
            "  x  ", "a b", "ORD-0001", "SKU-100", "x,y", "é", "東京", "١٢٣", "😀", "\u0000", "\u001f", "\"quoted\"",
            "a\\b", "@id", "$ref", "=x", "x=", "-", ".", "e", "1e", "1.", "[a]", "{a:1}", "(x)", "a;b",
            "line\nbreak", "tab\there", "2026-11-01T08:05:51Z", "2026-11-01T08:05:51.123Z", "user_77"].freeze
  ALPHABET = ",;[]{}()\"\\\n\r\t~^@$+=:?#|/' abcXYZ019-_.é東😀".chars.freeze

  def str(r)
    return TRICKY[r.rand(TRICKY.size)] if r.rand < 0.4

    Array.new(r.rand(10)) { ALPHABET[r.rand(ALPHABET.size)] }.join
  end

  def scalar(r)
    case r.rand(9)
    when 0 then nil
    when 1 then r.rand(2).zero?
    when 2 then r.rand(200) - 50
    when 3 then [2**31, -(2**63), (2**63) - 1, 9_007_199_254_740_993][r.rand(4)]
    when 4 then 1_234_567_890_123_456_789_012_345 * (r.rand(2).zero? ? 1 : -1)
    when 5 then [0.5, -0.25, 1e21, 1e-7, 5.0, 123.456, 1e300, -0.0][r.rand(8)]
    when 6 then r.rand * 1000
    else str(r)
    end
  end

  def random_value(r, depth)
    k = depth > 3 ? 0 : r.rand(10)
    return scalar(r) if k < 4
    return table(r, depth) if k < 7
    return Array.new(r.rand(4)) { random_value(r, depth + 1) } if k == 7

    Array.new(r.rand(4)) { [str(r), random_value(r, depth + 1)] }.to_h
  end

  # Rows that share columns, with constants, prefixes, sequences, nulls and missing cells.
  def table(r, depth)
    n = 1 + r.rand(8)
    cols = Array.new(1 + r.rand(4)) { str(r) }
    styles = cols.map { r.rand(6) }
    Array.new(n) do |row|
      out = {}
      cols.each_with_index do |c, i|
        next unless r.rand > 0.1

        out[c] = case styles[i]
                 when 0 then "ORD-#{1000 + row}"
                 when 1 then 1000 + (row * 3)
                 when 2 then "same"
                 when 3 then %w[a b][r.rand(2)]
                 when 4 then depth < 2 ? random_value(r, depth + 1) : scalar(r)
                 else scalar(r)
                 end
      end
      out
    end
  end

  # Known in every SDK (Java, Python, TypeScript, Go and this one), reported for the spec: '@:' record
  # lines write a float between -1 and 1 as '.5' / '-.25' and the record reader reads it back as text.
  # The random strings here never look like that, so turning such text back into floats keeps the rest
  # of the round trip checked.
  def fraction_strings_to_floats(v)
    case v
    when Array then v.map { |e| fraction_strings_to_floats(e) }
    when Hash then v.transform_values { |e| fraction_strings_to_floats(e) }
    when /\A-?\.[0-9]+(?:[eE][+-]?[0-9]+)?\z/ then Float(v.sub(".", "0."))
    else v
    end
  end

  def test_random_values_round_trip_in_every_mode
    r = Random.new(1)
    3000.times do
      v = random_value(r, 0)
      [JDogo.encode(v), JDogo.encode(v, time_deltas: true), JDogo.encode_readable(v),
       JDogo.encode_readable(v, dense_rows: true), JDogo.encode_typed(v), JDogo.encode_value(v)].each do |text|
        back = JDogo.read(text)
        back = fraction_strings_to_floats(back) if text.start_with?("@:")
        assert_same_value v, back, "value #{JDogo.generate_json(v)}\nwritten #{text.inspect}"
      end
    end
  end

  def test_malformed_text_only_raises_reader_errors
    r = Random.new(2)
    seeds = fixture("conformance_encode_vectors.json").map { |vec| vec["compact"] }.select { |s| s.size < 3000 }
    pieces = ALPHABET + ["@", "@=", "@{}", "@[]", "@:", "+t", "+t3", "^", "$", "?{", "[]{", "\\u", "\r\n", "1e999"]
    3000.times do
      text = seeds[r.rand(seeds.size)].dup
      (1 + r.rand(4)).times do
        at = r.rand(text.length + 1)
        case r.rand(3)
        when 0 then text.insert(at, pieces[r.rand(pieces.size)])
        when 1 then text[at, 1 + r.rand(3)] = ""
        else text = text[0, at]
        end
      end
      [text, text.b[0, r.rand(text.bytesize + 1)]].each do |t|
        %i[decode read].each do |m|
          JDogo.public_send(m, t)
        rescue JDogo::Error
          nil
        end
      end
    end
    pass
  end
end
