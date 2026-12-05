# frozen_string_literal: true

require "strscan"

module JDogo
  # Base class of every error this library raises.
  class Error < StandardError; end

  # Raised for text that is not a valid JDogo document (or JSON text that is not valid JSON).
  class ParseError < Error
    # Byte offset in the text, after a byte-order mark and trailing line endings are removed.
    attr_reader :offset

    def initialize(offset, msg)
      @offset = offset
      super("Invalid JDogo document at offset #{offset}: #{msg}")
    end
  end

  # Raised when a document nests deeper or holds more items than the reader allows, or a value to
  # encode nests deeper than any reader would accept.
  class LimitError < Error; end

  # Raised for a value the encoders cannot write (an object with neither as_json nor to_h).
  class EncodeError < Error; end

  # The value model and its JSON bridge.
  #
  #   nil            null
  #   true, false    booleans
  #   String         text (UTF-8)
  #   Integer        an integer of any size, kept exactly
  #   Float          any other number
  #   Array          a list
  #   Hash           an object with String keys, in order
  #
  # @api private
  module Value
    module_function

    # Bounds parse_json and generate_json; the encoders apply MAX_DEPTH.
    MAX_JSON_DEPTH = 1000

    # normalize converts an encoder input to the value model. It returns the input itself when it
    # already is one, and a converted copy otherwise: Symbols become Strings, Hash keys Strings, objects
    # with as_json or to_h their result, invalid UTF-8 is replaced.
    def normalize(v, depth = 0, limit = MAX_DEPTH)
      case v
      when String then Text.valid_text(v)
      when nil, true, false, Integer, Float then v
      when Array then normalize_array(v, depth, limit)
      when Hash then normalize_hash(v, depth, limit)
      when Symbol then Text.valid_text(v.to_s)
      when Numeric then normalize_number(v)
      when Time
        require "time"
        v.iso8601(3) # as Rails writes it: 2026-01-02T03:04:05.000Z
      else
        return v.iso8601(3) if defined?(DateTime) && v.is_a?(DateTime)
        return v.iso8601 if defined?(Date) && v.is_a?(Date)

        if v.respond_to?(:as_json)
          normalize(v.as_json, depth, limit)
        elsif v.respond_to?(:to_h)
          normalize(v.to_h, depth, limit)
        else
          raise EncodeError, "cannot encode #{v.class}"
        end
      end
    end

    # Other Numerics are written as floats. A BigDecimal that a float cannot hold exactly is refused
    # rather than rounded (BigDecimal("12345678901234567.891") would become 12345678901234568).
    def normalize_number(v)
      f = Float(v)
      if defined?(BigDecimal) && v.is_a?(BigDecimal) && v.finite? && BigDecimal(f.to_s) != v
        raise EncodeError, "cannot encode the BigDecimal #{v.to_s("F")} exactly: a JDogo number is a float, " \
                           "which would round it; convert it to a String, or to a Float if rounding is acceptable"
      end
      f
    rescue EncodeError
      raise
    rescue StandardError => e
      raise EncodeError, "cannot encode #{v.class}: #{e.message}"
    end

    def check_depth(depth, limit)
      # the encoders never write text that a reader would reject
      raise LimitError, "Maximum recursion depth exceeded: #{depth + 1} > #{limit}" if depth >= limit
    end

    def normalize_array(v, depth, limit)
      check_depth(depth, limit)
      out = v
      v.each_with_index do |e, i|
        n = normalize(e, depth + 1, limit)
        next if n.equal?(e)

        out = v.dup if out.equal?(v)
        out[i] = n
      end
      out.instance_of?(Array) ? out : Array.new(out)
    end

    def normalize_hash(v, depth, limit)
      check_depth(depth, limit)
      out = nil
      index = 0
      v.each_pair do |k, x|
        nk = k.is_a?(String) ? Text.valid_text(k) : Text.valid_text(k.to_s)
        nx = normalize(x, depth + 1, limit)
        if out
          out[nk] = nx
        elsif !nk.equal?(k) || !nx.equal?(x)
          out = {}
          v.each_pair.with_index do |(k2, x2), j|
            break if j == index

            out[k2] = x2
          end
          out[nk] = nx
        end
        index += 1
      end
      out ||= v
      out.instance_of?(Hash) && !out.compare_by_identity? ? out : {}.merge!(out)
    end

    # ---------------------------------------------------------------- JSON bridge

    # parse_json reads JSON text into the value model: object keys in order, integers of any size kept
    # exactly, other numbers as Float. A lone surrogate escape becomes U+FFFD.
    def parse_json(text, max_depth: MAX_JSON_DEPTH)
      JsonReader.new(Text.valid_text(text), max_depth).read
    end

    # generate_json writes a value as compact JSON, object keys in order. NaN and infinities are written
    # as null, as JSON.stringify writes them.
    def generate_json(v)
      out = +""
      write_json(out, normalize(v, 0, MAX_JSON_DEPTH))
      out
    end

    JSON_ESCAPE_RE = /["\\\x00-\x1f]/

    def json_string(s)
      return "\"#{s}\"" unless JSON_ESCAPE_RE.match?(s)

      "\"#{s.gsub(JSON_ESCAPE_RE, Text::QUOTE_MAP)}\""
    end

    def write_json(out, v)
      case v
      when nil then out << "null"
      when true then out << "true"
      when false then out << "false"
      when String then out << json_string(v)
      when Integer then out << v.to_s
      when Float then out << (v.nan? || v.infinite? ? "null" : Num.es_number(v))
      when Array
        out << "["
        v.each_with_index do |e, i|
          out << "," if i.positive?
          write_json(out, e)
        end
        out << "]"
      when Hash
        out << "{"
        first = true
        v.each_pair do |k, x|
          out << "," unless first
          first = false
          out << json_string(k) << ":"
          write_json(out, x)
        end
        out << "}"
      end
    end

    # A strict JSON reader (RFC 8259) that keeps key order and exact integers.
    class JsonReader
      WS = /[ \t\n\r]*/
      NUMBER = /-?(?:0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?/
      PLAIN = /[^"\\\x00-\x1f]*/
      ESCAPES = { '"' => '"', "\\" => "\\", "/" => "/", "b" => "\b", "f" => "\f", "n" => "\n", "r" => "\r",
                  "t" => "\t" }.freeze

      def initialize(text, max_depth)
        @ss = StringScanner.new(text)
        @max_depth = max_depth
      end

      def read
        v = value(0)
        @ss.skip(WS)
        fail!("unexpected data after the JSON value") unless @ss.eos?
        v
      end

      private

      def fail!(msg) = raise(ParseError.new(@ss.pos, msg))

      def value(depth)
        fail!("JSON nested deeper than #{@max_depth} levels") if depth > @max_depth
        @ss.skip(WS)
        case @ss.peek(1)
        when "{" then object(depth)
        when "[" then array(depth)
        when '"' then string
        when "t" then literal("true", true)
        when "f" then literal("false", false)
        when "n" then literal("null", nil)
        else number
        end
      end

      def literal(word, v)
        fail!("invalid literal") unless @ss.skip(word)
        v
      end

      def number
        tok = @ss.scan(NUMBER) or fail!("unexpected character")
        return Integer(tok, 10) unless @ss[1] || @ss[2]

        Num.parse_float(tok) or fail!("number out of range: #{tok[0, 40]}")
      end

      def array(depth)
        @ss.pos += 1
        out = []
        @ss.skip(WS)
        return out if @ss.skip(/\]/)

        loop do
          out << value(depth + 1)
          @ss.skip(WS)
          next if @ss.skip(/,/)
          return out if @ss.skip(/\]/)

          fail!("expected ',' or ']'")
        end
      end

      def object(depth)
        @ss.pos += 1
        out = {}
        @ss.skip(WS)
        return out if @ss.skip(/\}/)

        loop do
          @ss.skip(WS)
          fail!("expected a string key") unless @ss.peek(1) == '"'
          k = string
          @ss.skip(WS)
          fail!("expected ':'") unless @ss.skip(/:/)
          out[k] = value(depth + 1)
          @ss.skip(WS)
          next if @ss.skip(/,/)
          return out if @ss.skip(/\}/)

          fail!("expected ',' or '}'")
        end
      end

      def string
        @ss.pos += 1
        out = +""
        loop do
          out << @ss.scan(PLAIN)
          c = @ss.getch
          case c
          when '"' then return out
          when "\\"
            e = @ss.getch
            if e == "u"
              out << unicode_escape
            elsif (r = ESCAPES[e])
              out << r
            else
              fail!("invalid escape")
            end
          else
            fail!(c.nil? ? "unterminated string" : "control character in string")
          end
        end
      end

      def hex4
        h = @ss.scan(/\h{4}/) or fail!("invalid unicode escape")
        h.to_i(16)
      end

      def unicode_escape
        r = hex4
        if r >= 0xD800 && r < 0xDC00 && @ss.match?(/\\u\h{4}/)
          save = @ss.pos
          @ss.pos += 2
          lo = hex4
          return (0x10000 + ((r - 0xD800) << 10) + (lo - 0xDC00)).chr(Text::UTF8) if lo >= 0xDC00 && lo <= 0xDFFF

          @ss.pos = save
        end
        return Text::REPLACEMENT if r >= 0xD800 && r <= 0xDFFF

        r.chr(Text::UTF8)
      end
    end

    # ---------------------------------------------------------------- equality

    # equal? reports whether a and b are the same JSON value: numbers are compared by value (5 and 5.0
    # are equal, as spec 2.1 rule 5.2 says), objects by their keys in order and their values.
    def same_json?(a, b)
      equal_values(normalize(a, 0, MAX_JSON_DEPTH), normalize(b, 0, MAX_JSON_DEPTH))
    rescue Error
      false
    end

    def equal_values(a, b)
      case a
      when Array
        b.is_a?(Array) && a.size == b.size && a.each_index.all? { |i| equal_values(a[i], b[i]) }
      when Hash
        b.is_a?(Hash) && a.size == b.size && a.keys == b.keys && a.all? { |k, v| equal_values(v, b[k]) }
      when Integer, Float
        b.is_a?(Numeric) && a == b
      when String
        b.is_a?(String) && a == b
      else
        a.equal?(b)
      end
    end
  end
end
