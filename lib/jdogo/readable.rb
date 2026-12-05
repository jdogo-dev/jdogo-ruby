# frozen_string_literal: true

module JDogo
  # The readable encoder (Java DocCodec.encodeLegibleKeys, Python encode_readable, TypeScript
  # encodeReadable): full key names and values, no differences, dictionaries or ditto marks. Columns may
  # still hoist a shared prefix or suffix, and wide sparse rows use '@:' record lines (spec 2.3 rule
  # 3.2). Every reader decodes it.
  #
  # @api private
  class ReadableEncoder
    include Shared

    SPARSE_MIN_COLUMNS = 8
    SPARSE_MAX_FILL = 0.5
    PROMPT_MISSING_SHARE = 0.2
    PROMPT_HYBRID_MAX_GROWTH = 1.5
    UNIFORM_SAMPLE_ROWS = 64

    ISO_DATE_TIME = /\A\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:\d{2})?)?\z/
    HYBRID_NAME = /\A[A-Za-z_][A-Za-z0-9_.-]*\z/
    NUMBER_TOKEN = /\A-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?\z/
    BARE_NUMBER = /\A[0-9.+-]*[0-9][0-9.+-]*\z/
    HYBRID_UNSAFE = /[\x00-\x20,="\\]/
    IDENTIFIER_NAMES = %w[id key uuid ref sku].freeze
    IDENTIFIER_SUFFIXES = %w[_id _key _uuid _ref].freeze

    def initialize(nest:, question:)
      @nest = nest
      @question = question
      @saw_nested = false
    end

    attr_reader :saw_nested

    # ---------------------------------------------------------------- entry point

    def self.encode(v, question, dense_rows)
      nested = new(nest: true, question: question)
      res = nested.readable_with(v)
      if res.nil? || nested.saw_nested
        flat = new(nest: false, question: question).readable_with(v)
        res = flat if flat && (res.nil? || Text.len16(flat) <= Text.len16(res))
      end
      rows = v.is_a?(Array) && v.all?(Hash) ? v : nil
      if rows && rows.size >= 2 && (res.nil? || (!dense_rows && res.start_with?("@") && wide_sparse?(rows)))
        hybrid = encode_hybrid(rows)
        return hybrid if hybrid
      end
      if !dense_rows && res&.start_with?("@") && !res.start_with?("@:") && rows && missing_column?(rows)
        hybrid = encode_hybrid(rows)
        return hybrid if hybrid && Text.len16(hybrid) <= PROMPT_HYBRID_MAX_GROWTH * Text.len16(res)
      end
      res || readable_inline(v, false, true)
    end

    # ---------------------------------------------------------------- values

    def self.readable_inline(v, in_wrap, top)
      b = +""
      append_readable(b, v, in_wrap, top)
      b
    end

    def self.append_readable(b, v, in_wrap, top)
      case v
      when Float then b << Num.java_double(v)
      when Array
        b << "["
        v.each_with_index do |e, i|
          b << "," if i.positive?
          append_readable(b, e, in_wrap, false)
        end
        b << "]"
      when Hash
        b << "{"
        first = true
        v.each_pair do |k, x|
          b << "," unless first
          first = false
          b << Text.write_key(k) << ":"
          append_readable(b, x, in_wrap, false)
        end
        b << "}"
      else # null, booleans, integers and strings are written as in compact documents
        Encoder.append_inline(b, v, in_wrap, top)
      end
    end

    # java_type names a value's type as Jackson would parse it, so equality follows Java's
    # Objects.equals.
    def self.java_type(v)
      case v
      when nil then :null
      when true, false then :bool
      when Integer then :int
      when Float then :float
      when String then :str
      when Array then :list
      when Hash then :map
      end
    end

    # java_equals is java.util.Objects.equals for parsed JSON: 1 and 1.0 differ, NaN equals NaN, 0.0 and
    # -0.0 differ, and objects compare by keys regardless of order.
    def self.java_equals(a, b)
      return false if java_type(a) != java_type(b)

      case a
      when Float
        return b.nan? if a.nan?

        a == b && Num.neg_zero?(a) == Num.neg_zero?(b)
      when Array
        a.size == b.size && a.each_index.all? { |i| java_equals(a[i], b[i]) }
      when Hash
        a.size == b.size && a.all? { |k, v| b.key?(k) && java_equals(v, b[k]) }
      else
        a == b
      end
    end

    # ---------------------------------------------------------------- shape

    # key_shape returns [keys, uniform, ok]: the column order and whether every row has exactly those
    # keys in that order.
    def key_shape(maps)
      return [[], true, true] if maps.empty?

      first = maps[0].keys
      return [first, true, true] if maps.all? { |m| m.size == first.size && m.keys == first }

      keys, ok = column_order(maps)
      [keys, false, ok]
    end

    def readable_fields(maps)
      keys, uniform, ok = key_shape(maps)
      return nil unless ok

      readable_fields_shape(maps, keys, uniform)
    end

    def readable_fields_shape(maps, keys, uniform)
      return nil if keys.empty?

      n = maps.size
      # uniform rows: column forms come from a sample, then are checked
      rows = uniform && n > UNIFORM_SAMPLE_ROWS ? maps[0, UNIFORM_SAMPLE_ROWS] : maps
      out = keys.each_with_index.map do |k, i|
        col = []
        absent = []
        rows.each do |m|
          v = m.fetch(k, ABSENT)
          absent << ABSENT.equal?(v)
          col << (ABSENT.equal?(v) ? nil : v)
        end
        f = readable_field(k, col, absent, i.zero?)
        maps.drop(rows.size).each do |m|
          v = m[k]
          if f.kind == :const && !ReadableEncoder.java_equals(f.const_val, v)
            f.kind = :any
            f.const_val = nil
            break
          end
          next unless f.kind == :affix && !(v.is_a?(String) && v.start_with?(f.prefix) && v.end_with?(f.suffix))

          f.kind = :any
          f.prefix = ""
          f.suffix = ""
          break
        end
        f
      end
      collapse_guard(out, keys, maps, false)
      out
    end

    def readable_field(name, vals, absent, is_first)
      has_absent = false
      has_null = false
      complex = false
      seen = false
      present = []
      non_null = []
      vals.each_with_index do |v, i|
        if absent[i]
          has_absent = true
          next
        elsif v.nil?
          has_null = true
        elsif !seen
          seen = true
          complex = v.is_a?(Array) || v.is_a?(Hash)
        end
        present << v
        non_null << v unless v.nil?
      end
      f = Field.new(name)
      if !complex && @nest
        optimize_readable(f, vals, is_first) if !has_absent && vals.size >= 2
        return f
      end
      if @nest && !non_null.empty?
        if all_objects?(non_null)
          sub = readable_fields(non_null)
          if sub && !sub.empty?
            f.kind = :obj
            f.sub = sub
            f.wrapped = has_absent || has_null
            @saw_nested = true
            return f
          end
        elsif (items = object_items(non_null)) && !items[0].empty?
          sub = readable_fields(items[0])
          if sub && !sub.empty?
            f.kind = :arr
            f.sub = sub
            f.wrapped = items[1] || cell_count(sub) <= 1
            @saw_nested = true
            return f
          end
        end
      end
      optimize_readable(f, present, is_first) if !has_absent && present.size >= 2
      f
    end

    # object_items collects [items, null_item] from lists whose items are all objects or null; nil
    # otherwise.
    def object_items(vals)
      items = []
      null_item = false
      vals.each do |v|
        return nil unless v.is_a?(Array)

        v.each do |e|
          if e.nil? then null_item = true
          elsif e.is_a?(Hash) then items << e
          else return nil
          end
        end
      end
      [items, null_item]
    end

    # ---------------------------------------------------------------- prefixes and suffixes

    def self.readable_tokens(s) = s.empty? ? 0 : Text.token_estimate(s)

    def self.readable_string_cost(s)
      return 1 if s.empty?

      cost = readable_tokens(s)
      cost += 2 if Text.needs_quote_raw?(s, false)
      cost
    end

    def self.identifier_column?(name, vals, is_first)
      lower = name.downcase
      return true if IDENTIFIER_NAMES.include?(lower) || IDENTIFIER_SUFFIXES.any? { |s| lower.end_with?(s) }
      return false if !is_first || vals.empty?

      vals.uniq.size == vals.size
    end

    # quoted_by_question?: whether the question quotes one of the values as a whole word; such columns
    # stay verbatim so a model can match them.
    def self.quoted_by_question?(vals, question)
      return false if question.nil? || question.empty?

      seen = {}
      vals.each do |s|
        next if Text.len16(s) < 2 || seen[s]

        seen[s] = true
        from = 0
        while from <= question.length
          at = question.index(s, from)
          break unless at

          stop = at + s.length
          left_ok = at.zero? || !Text.letter_or_digit?(question[at - 1].ord)
          right_ok = stop == question.length || !Text.letter_or_digit?(question[stop].ord)
          return true if left_ok && right_ok

          from = at + 1
        end
        break if seen.size > 2000
      end
      false
    end

    # stripping_leaves_bare_numbers?: whether removing the affixes leaves a bare number in at least half
    # the values. Models then read the column as numbers, so the affix is not hoisted.
    def self.stripping_leaves_bare_numbers?(vals, pfx, sfx)
      need = Text.len16(pfx) + Text.len16(sfx)
      numeric = vals.count { |s| Text.len16(s) >= need && BARE_NUMBER.match?(Text.middle(s, pfx, sfx)) }
      !vals.empty? && numeric * 2 >= vals.size
    end

    def optimize_readable(f, vals, is_first)
      f.trim_integral = true
      first = vals[0]
      if vals.drop(1).all? { |v| ReadableEncoder.java_equals(first, v) }
        f.kind = :const
        f.const_val = first
        return
      end
      return unless vals.all?(String)

      strs = vals
      ident = ReadableEncoder.identifier_column?(f.name, strs, is_first) ||
              ReadableEncoder.quoted_by_question?(strs, @question) || strs.all? { |s| ISO_DATE_TIME.match?(s) }
      return if ident || strs.size < 3

      pfx = Text.snap_prefix(strs)
      sfx = Text.snap_suffix(strs, Text.len16(pfx))
      if (!pfx.empty? || !sfx.empty?) && ReadableEncoder.stripping_leaves_bare_numbers?(strs, pfx, sfx)
        if !sfx.empty? && !ReadableEncoder.stripping_leaves_bare_numbers?(strs, "", sfx)
          pfx = ""
        elsif !pfx.empty? && !sfx.empty? && !ReadableEncoder.stripping_leaves_bare_numbers?(strs, pfx, "")
          sfx = ""
        else
          pfx = ""
          sfx = ""
        end
      end
      return if Text.len16(pfx) < 2 && Text.len16(sfx) < 2

      cost = 0
      cost += ReadableEncoder.readable_tokens(Text.write_affix(pfx)) + 1 unless pfx.empty?
      cost += ReadableEncoder.readable_tokens(Text.write_affix(sfx)) + 1 unless sfx.empty?
      plain = 0
      strs.each do |s|
        plain += ReadableEncoder.readable_string_cost(s)
        cost += ReadableEncoder.readable_string_cost(Text.middle(s, pfx, sfx))
      end
      return unless cost < plain * 0.95

      f.kind = :affix
      f.prefix = pfx
      f.suffix = sfx
    end

    # ---------------------------------------------------------------- writers

    def self.write_specs(b, fields)
      fields.each_with_index do |f, i|
        b << "," if i.positive?
        b << Text.write_key(f.name)
        case f.kind
        when :obj, :arr
          b << "[]" if f.kind == :arr
          b << "?" if f.wrapped
          b << "{"
          write_specs(b, f.sub)
          b << "}"
        when :const
          b << "="
          append_readable(b, f.const_val, false, false)
        when :affix
          b << "^" << Text.write_affix(f.prefix) unless f.prefix.empty?
          b << "$" << Text.write_affix(f.suffix) unless f.suffix.empty?
        end
      end
    end

    def self.write_leaf(f, v, in_wrap)
      if f.kind == :affix
        return "~" unless v.is_a?(String)
        return Text.write_raw_string(v, in_wrap) if f.prefix.bytesize + f.suffix.bytesize > v.bytesize

        mid = Text.middle(v, f.prefix, f.suffix)
        # spec 2.3.1 rule 7.2: readers take a leading '~' as null and a lone '^' as a ditto
        return Text.quote(mid) if mid.start_with?("~", "^")

        return Text.write_raw_string(mid, in_wrap)
      end
      return v.to_i.to_s if v.is_a?(Float) && f.trim_integral && Num.whole_under_1e15?(v) && !Num.neg_zero?(v)

      readable_inline(v, in_wrap, false)
    end

    def self.write_fields(b, fields, m, started, in_wrap)
      fields.each do |f|
        next if f.kind == :const

        v = m.is_a?(Hash) ? m.fetch(f.name, ABSENT) : ABSENT
        if f.kind == :obj && !f.wrapped
          started = write_fields(b, f.sub, v, started, in_wrap)
          next
        end
        b << "," if started
        started = true
        next if ABSENT.equal?(v)

        case f.kind
        when :obj
          if v.nil?
            b << "~"
          else
            b << "("
            write_fields(b, f.sub, v, false, true)
            b << ")"
          end
        when :arr
          if v.nil?
            b << "~"
            next
          end
          b << "["
          v.each_with_index do |e, i|
            b << ";" if i.positive?
            if !f.wrapped
              write_fields(b, f.sub, e, false, in_wrap)
            elsif e.nil?
              b << "~"
            else
              b << "("
              write_fields(b, f.sub, e, false, true)
              b << ")"
            end
          end
          b << "]"
        else
          b << write_leaf(f, v, in_wrap)
        end
      end
      started
    end

    def self.table(lead, fields, rows, keys, uniform)
      b = +lead
      write_specs(b, fields)
      flat = fields.none? { |f| f.kind == :obj || f.kind == :arr }
      if flat && keys.nil? && uniform
        cells = fields.reject { |f| f.kind == :const }
        rows.each do |m|
          b << "\n"
          cells.each_with_index do |f, i|
            b << "," if i.positive?
            b << write_leaf(f, m[f.name], false)
          end
        end
        return b
      end
      rows.each_with_index do |m, r|
        b << "\n"
        mark = b.bytesize
        started = false
        if keys
          b << Text.write_raw_string(keys[r], false)
          started = true
        end
        write_fields(b, fields, m, started, false)
        return nil if b.bytesize == mark
      end
      b
    end

    def self.matrix(rows)
      b = +"@[]"
      rows.each do |row|
        return nil if row.empty?

        b << "\n"
        row.each_with_index do |x, i|
          return nil if x.is_a?(Array) || x.is_a?(Hash)

          b << "," if i.positive?
          append_readable(b, x, false, false)
        end
      end
      b
    end

    def table_for(lead, maps, keys)
      shape, uniform, ok = key_shape(maps)
      return nil if !ok || shape.empty?

      fields = readable_fields_shape(maps, shape, uniform)
      return nil if fields.nil? || cell_count(fields).zero?

      ReadableEncoder.table(lead, fields, maps, keys, uniform)
    end

    def readable_with(v)
      case v
      when Array
        return nil if v.empty?
        return table_for("@", v, nil) if all_objects?(v)
        return ReadableEncoder.matrix(v) if v.size >= 2 && v.all?(Array)

        nil
      when Hash
        return nil if v.empty?

        if v.size >= 2 && all_objects?(v.values)
          res = table_for("@{}", v.values, v.keys)
          return res if res
        end
        table_for("@=", [v], nil)
      end
    end

    # ---------------------------------------------------------------- record lines ('@:')

    def self.hybrid_scalar?(v)
      v.nil? || v == true || v == false || v.is_a?(String) || v.is_a?(Integer) || v.is_a?(Float)
    end

    def self.write_hybrid_scalar(v)
      case v
      when nil then "~"
      when true then "true"
      when false then "false"
      when Integer then v.to_s
      when Float
        return "null" if v.nan? || v.infinite?
        return v.to_i.to_s if Num.whole_under_1e15?(v)

        Num.java_double(v) # spec 2.3.1 rule 7.4: with the leading zero, which the record reader needs
      else
        bare = !v.empty? && !%w[~ true false].include?(v) && !NUMBER_TOKEN.match?(v) &&
               !v.start_with?("{", "[") && !HYBRID_UNSAFE.match?(v)
        bare ? v : Text.quote(v)
      end
    end

    # wide_sparse?: a list of objects whose union of keys is wide (8 or more) and mostly (over 50%)
    # absent.
    def self.wide_sparse?(rows)
      return false if rows.size < 2

      keys = {}
      present = 0
      rows.each do |r|
        r.each_key { |k| keys[k] = true }
        present += r.size
      end
      return false if keys.size < SPARSE_MIN_COLUMNS

      present < SPARSE_MAX_FILL * keys.size * rows.size
    end

    # missing_column?: 5 or more objects, 3 or more field names, one missing from at least 20% of the
    # rows.
    def self.missing_column?(rows)
      return false if rows.size < 5

      counts = Hash.new(0)
      rows.each { |r| r.each_key { |k| counts[k] += 1 } }
      return false if counts.size < 3

      counts.each_value.any? { |c| rows.size - c >= PROMPT_MISSING_SHARE * rows.size }
    end

    # encode_hybrid writes '@:' and the leading fields every row has, then one row per line: those as
    # CSV, every other field as ' name=value'.
    def self.encode_hybrid(rows)
      dense = nil
      rows.each do |m|
        prefix = []
        m.each_pair do |k, v|
          return nil unless HYBRID_NAME.match?(k)
          next if dense && prefix.size >= dense.size
          break if dense && dense[prefix.size] != k
          break unless hybrid_scalar?(v)

          prefix << k
        end
        if dense.nil?
          dense = prefix
        elsif prefix.size < dense.size
          dense = dense[0, prefix.size]
        end
      end
      rows.each do |m|
        return nil if dense.empty? && m.empty?
        return nil unless m.each_key.all? { |k| HYBRID_NAME.match?(k) }
      end
      b = +"@:"
      b << dense.join(",")
      rows.each do |m|
        b << "\n"
        m.each_pair.with_index do |(k, val), i|
          if i < dense.size
            b << "," if i.positive?
            b << write_hybrid_scalar(val)
            next
          end
          b << " " if i.positive?
          b << k << "="
          if hybrid_scalar?(val)
            b << write_hybrid_scalar(val)
          else
            append_readable(b, val, false, false)
          end
        end
      end
      b
    end
  end
end
