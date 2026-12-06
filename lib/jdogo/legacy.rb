# frozen_string_literal: true

module JDogo
  # Readers for older layouts. JDogo 1.x text ('|'-separated rows) and the old typed layout
  # ('!JDOGO/2 @mode TYPED') must still load (spec 2.1 rule 10.3). This library reads them and never
  # writes them.
  #
  # @api private
  class Legacy
    TYPED_DOC_MARKER = "!JDOGO/2 @doc"
    TYPED_V1_HEADER = "!JDOGO/2 @mode TYPED"

    V1_OBJECT = /\{[^{}:"]*=/ # 1.x object literal: {key=value}
    V1_NUMBER = /\A-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?\z/
    # Unicode white space, as Go's strings.TrimSpace and strings.Fields see it.
    SPACE = "[\\t\\n\\v\\f\\r \\u0085\\u00A0\\u1680\\u2000-\\u200A\\u2028\\u2029\\u202F\\u205F\\u3000]"
    TRIM_RE = /\A#{SPACE}+|#{SPACE}+\z/o
    FIELDS_RE = /#{SPACE}+/o
    ATOI = /\A[+-]?[0-9]+\z/

    def self.trim_space(s) = s.gsub(TRIM_RE, "")

    # looks_v1?: a marker only the 1.x format writes: a '@' header with '|'-separated rows, a
    # {key=value} object, or the headers '@', '@empty[]' and '@nulls[n]'.
    def self.looks_v1?(text)
      s = text.sub(/\A[﻿ \t\r\n]+/, "")
      return false unless s.start_with?("@")

      first, rest = s.split("\n", 2)
      rest ||= ""
      first = first.delete_suffix("\r")
      return true if first == "@" || first.start_with?("@empty[]", "@nulls[")

      rest.include?("|") || V1_OBJECT.match?(rest)
    end

    def initialize(max_depth, max_collection, max_expansion = MAX_EXPANSION)
      @max_depth = max_depth
      @max_collection = max_collection
      @max_expansion = max_expansion
    end

    def check_size(n)
      return if n <= @max_collection

      raise LimitError, "Collection size #{n} exceeds the maximum of #{@max_collection}"
    end

    # non_empty_lines splits on line endings and drops empty lines, as the 1.x readers do.
    def self.non_empty_lines(s) = s.split(/\r?\n/, -1).reject(&:empty?)

    # decode_v1 reads JDogo 1.x compact text.
    def decode_v1(text)
      s = Legacy.trim_space(text)
      return nil if s.empty? || s == "null" || s == "~"
      return [] if s == "@empty[]"
      return nulls(s[7...-1]) if s.start_with?("@nulls[") && s.end_with?("]")
      return scalar_or_list(s) unless s.start_with?("@")

      lines = Legacy.non_empty_lines(s)
      unless lines.drop(1).any? { |l| l.include?("|") }
        begin
          return Decoder.decode(s, @max_depth, @max_collection, @max_expansion)
        rescue Error
          nil # read as 1.x below
        end
      end
      names = Legacy.split_escaped(lines[0][1..], ",").map { |n| Legacy.trim_space(n) }
      rows(names, lines.drop(1))
    end

    def nulls(count)
      c = Legacy.trim_space(count)
      return [] unless ATOI.match?(c)

      n = c.to_i
      return [] if n.negative? || n > Num::INT64_MAX

      check_size(n)
      Array.new(n)
    end

    def scalar_or_list(s)
      return unescape(s, 1) unless s.start_with?("[") && s.end_with?("]")

      inner = Legacy.trim_space(s[1...-1])
      return [] if inner.empty?

      parts = Legacy.split_escaped(inner, ",")
      check_size(parts.size)
      parts.map { |p| unescape(Legacy.trim_space(p), 1) }
    end

    # rows reads '|'-separated rows under the given field names: one row is an object, several a list.
    def rows(names, lines)
      check_size(lines.size)
      out = lines.map do |line|
        next nil if line == "null"

        cells = Legacy.split_escaped(line, "|")
        names.each_with_index.to_h { |name, i| [name, unescape(cells[i] || "~", 1)] }
      end
      case out.size
      when 0 then []
      when 1 then out[0]
      else out
      end
    end

    # unescape reads one 1.x cell.
    def unescape(tok, depth)
      raise LimitError, "Maximum recursion depth exceeded: #{depth} > #{@max_depth}" if depth > @max_depth

      case tok
      when "", "~", "null" then return nil
      when '""' then return ""
      when "true" then return true
      when "false" then return false
      end
      if V1_NUMBER.match?(tok)
        return Integer(tok, 10) if Num::INTEGER_TOKEN.match?(tok)

        return Num.parse_float(tok) || raise(ParseError.new(0, "number out of range: #{tok[0, 40]}"))
      end
      if tok.start_with?("[") && tok.end_with?("]")
        inner = Legacy.trim_space(tok[1...-1])
        return [] if inner.empty?

        return Legacy.split_escaped(inner, ",").map { |p| unescape(Legacy.trim_space(p), depth + 1) }
      end
      if tok.start_with?("{") && tok.end_with?("}")
        inner = Legacy.trim_space(tok[1...-1])
        out = {}
        return out if inner.empty?

        Legacy.split_escaped(inner, ",").each do |p|
          k, val = p.split("=", 2)
          if val.nil?
            out[Legacy.trim_space(p)] = nil
          else
            out[Legacy.trim_space(k)] = unescape(Legacy.trim_space(val), depth + 1)
          end
        end
        return out
      end
      # '\|', '\\', '\,' and any other escaped character stand for themselves
      tok.gsub(/\\(.)/m) do
        case Regexp.last_match(1)
        when "n" then "\n"
        when "r" then "\r"
        else Regexp.last_match(1)
        end
      end
    end

    # split_escaped splits on delim outside brackets and braces, keeping backslash escapes in the parts.
    def self.split_escaped(s, delim)
      parts = []
      d = delim.ord
      start = 0
      bracket = 0
      brace = 0
      i = 0
      n = s.bytesize
      while i < n
        c = s.getbyte(i)
        case c
        when 92 then i += 1 # '\\'
        when 91 then bracket += 1
        when 93 then bracket = [0, bracket - 1].max
        when 123 then brace += 1
        when 125 then brace = [0, brace - 1].max
        else
          if c == d && bracket.zero? && brace.zero?
            parts << s.byteslice(start, i - start)
            start = i + 1
          end
        end
        i += 1
      end
      parts << s.byteslice(start, [n - start, 0].max)
    end

    # ---------------------------------------------------------------- typed

    # decode_typed reads typed JDogo: '!JDOGO/2 @doc' and a document, as every SDK writes it, or the
    # older '!JDOGO/2 @mode TYPED' layout.
    def decode_typed(text)
      marker = ["#{TYPED_DOC_MARKER}\n", "#{TYPED_DOC_MARKER}\r\n"].find { |m| text.start_with?(m) }
      return Decoder.decode(text.byteslice(marker.bytesize..), @max_depth, @max_collection, @max_expansion) if marker

      s = Legacy.trim_space(text)
      s = Legacy.trim_space(s.delete_prefix(TYPED_V1_HEADER)) if s.start_with?(TYPED_V1_HEADER)
      return nil if s.empty? || s == "null" || s == "~"
      return [] if s.start_with?("@list empty")

      if s.start_with?("@list nulls")
        _, count = s.split("count=", 2)
        words = count.to_s.split(FIELDS_RE).reject(&:empty?)
        return words.empty? ? [] : nulls(words[0])
      end
      lines = Legacy.non_empty_lines(s)
      return scalar_or_list(Legacy.trim_space(lines.drop(1).join("\n"))) if lines[0].start_with?("@type ")
      return unescape(s, 1) unless lines[0].start_with?("@fields ")

      specs = Legacy.split_escaped(Legacy.trim_space(lines[0].delete_prefix("@fields ")), ",")
      names = specs.map { |spec| Legacy.trim_space(Legacy.trim_space(spec).split(":", 2)[0].to_s) }
      rows(names, lines.drop(1))
    end
  end
end
