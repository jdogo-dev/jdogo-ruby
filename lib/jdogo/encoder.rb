# frozen_string_literal: true

module JDogo
  # One column of a table header, while a table is written or read.
  #
  # Kinds: :any, :obj (nested object: name{...} or name?{...} wrapped), :arr (list of objects:
  # name[]{...} or name[]?{...}), :const (name=value), :dict (name@a;b;c), :affix (name^prefix$suffix,
  # with '+' when the middle is an integer difference), :delta (name+), :time (name+t / name+t3).
  #
  # @api private
  class Field
    attr_accessor :name, :kind, :sub, :wrapped, :const_val, :dict, :dict_index, :prefix, :suffix, :delta,
                  :time_unit, :trim_integral, :prev, :has_prev, :prev_val,
                  # Copy sizes (spec 2.3.2 rule 8.1), in bytes: the text as written of the constant, each
                  # dictionary entry, the prefix plus suffix, and the cell that a '^' repeats.
                  :const_size, :dict_sizes, :affix_size, :prev_size

    def initialize(name)
      @name = name
      @kind = :any
      @sub = nil
      @wrapped = false
      @const_val = nil
      @dict = nil
      @dict_index = nil
      @prefix = ""
      @suffix = ""
      @delta = false
      @time_unit = TimeColumn::SECONDS
      @trim_integral = false # readable encoder: whole floats in this column are written as integers
      @const_size = 0
      @dict_sizes = nil
      @affix_size = 0
      reset
    end

    def reset
      @prev = 0
      @has_prev = false
      @prev_val = nil
      @prev_size = 0
    end

    # next_diff returns the difference from the previous running value (the value itself on the first
    # row).
    def next_diff(cur)
      diff = @has_prev ? cur - @prev : cur
      @prev = cur
      @has_prev = true
      diff
    end
  end

  # Helpers shared by both encoders.
  #
  # @api private
  module Shared
    module_function

    ABSENT = Object.new.freeze

    def cell_count(fields)
      fields.sum do |f|
        if f.kind == :const then 0
        elsif f.kind == :obj && !f.wrapped then cell_count(f.sub)
        else 1
        end
      end
    end

    # column_order returns one column order that keeps every row's own key order, as the Java codec
    # does: a topological sort of "a comes before b" taken from each row, ties broken by first
    # appearance. The second result is false when rows disagree.
    def column_order(maps)
      first = maps[0].keys
      return [first, true] if maps.all? { |m| m.size == first.size && m.keys == first }

      first_seen = {}
      succ = {}
      indeg = {}
      seen = []
      maps.each do |m|
        prev = nil
        has_prev = false
        m.each_key do |k|
          unless first_seen.key?(k)
            first_seen[k] = first_seen.size
            indeg[k] = 0
            seen << k
          end
          if has_prev
            nx = (succ[prev] ||= {})
            unless nx[k]
              nx[k] = true
              indeg[k] += 1
            end
          end
          prev = k
          has_prev = true
        end
      end
      ready = seen.select { |k| indeg[k].zero? }
      order = []
      until ready.empty?
        best = 0
        (1...ready.size).each { |i| best = i if first_seen[ready[i]] < first_seen[ready[best]] }
        k = ready.delete_at(best)
        order << k
        s = succ[k]
        next unless s

        seen.each do |nx|
          next unless s[nx]

          indeg[nx] -= 1
          ready << nx if indeg[nx].zero?
        end
      end
      [order, order.size == seen.size]
    end

    def all_objects?(vals) = vals.all?(Hash)

    # scalar_text is a value's text as Java's String.valueOf writes it; nil for null, absent, lists and
    # objects.
    def scalar_text(v)
      case v
      when String then v
      when true then "true"
      when false then "false"
      when Integer then v.to_s
      when Float then Num.java_double(v)
      end
    end

    COLLAPSE_THRESHOLD = 0.5
    COLLAPSE_SAMPLE_ROWS = 256

    # collapse_guard (Java applyCollapseGuard, spec 2.3 rule 2.2): a hoisted prefix or suffix must not
    # leave a column printing the same cells as another column in half the rows or more (user_77 -> 77
    # next to id 77); models misread such columns. It tries prefix and suffix, then suffix only, then
    # prefix only, and otherwise writes the values plainly. The compact encoder skips difference columns.
    def collapse_guard(fields, keys, maps, compact)
      n_rows = [maps.size, COLLAPSE_SAMPLE_ROWS].min
      return if n_rows < 2 || fields.size < 2
      return unless fields.any? { |f| f.kind == :affix && !(compact && f.delta) }

      raw = keys.map { |k| (0...n_rows).map { |r| scalar_text(maps[r][k]) } }
      limit = (n_rows * COLLAPSE_THRESHOLD).ceil
      compared = lambda do |g|
        next false if compact && g.kind == :affix && g.delta

        g.kind == :any || g.kind == :affix
      end
      collides = lambda do |k, pfx, sfx|
        fields.each_with_index do |g, j|
          next if j == k || !compared.call(g)

          hits = 0
          n_rows.times do |r|
            c = raw[k][r]
            next if c.nil?

            mine = Text.strip_affix(c, pfx, sfx)
            next if mine.nil?

            theirs = raw[j][r]
            theirs = Text.strip_affix(theirs, g.prefix, g.suffix) if g.kind == :affix && theirs
            next unless theirs && mine == theirs

            hits += 1
            return true if hits >= limit
          end
        end
        false
      end
      fields.each_with_index do |f, k|
        next if f.kind != :affix || (compact && f.delta)

        candidates = [[f.prefix, f.suffix]]
        candidates.push(["", f.suffix], [f.prefix, ""]) if !f.prefix.empty? && !f.suffix.empty?
        chosen = candidates.find { |pfx, sfx| !collides.call(k, pfx, sfx) }
        if chosen
          f.prefix, f.suffix = chosen
        else
          f.kind = :any
          f.prefix = ""
          f.suffix = ""
        end
      end
    end
  end

  # The compact encoder: the lossless document format, byte for byte the same as the Java, Python and
  # TypeScript SDKs write it (spec 2.3).
  #
  # @api private
  class Encoder
    include Shared

    def initialize(nest:, time_deltas:)
      @nest = nest
      @time_deltas = time_deltas
      @saw_nested = false
    end

    attr_reader :saw_nested

    # encode_compact picks the shortest of the nested table, the flat table and the inline value, as
    # every SDK does (lengths in UTF-16 units). v must be in the value model.
    def self.encode_compact(v, time_deltas)
      nested = new(nest: true, time_deltas: time_deltas)
      best = nested.encode_with(v)
      if best && nested.saw_nested
        flat = new(nest: false, time_deltas: time_deltas).encode_with(v)
        best = flat if flat && Text.len16(flat) < Text.len16(best)
      end
      if best.nil? || Text.len16(best) < 256
        inline = write_inline(v, false, true)
        best = inline if best.nil? || Text.len16(inline) <= Text.len16(best)
      end
      best
    end

    # ---------------------------------------------------------------- inline values

    def self.write_inline(v, in_wrap, top)
      b = +""
      append_inline(b, v, in_wrap, top)
      b
    end

    def self.append_inline(b, v, in_wrap, top)
      case v
      when nil then b << "~"
      when true then b << "true"
      when false then b << "false"
      when Integer then b << v.to_s
      when Float then b << Num.compact_float(v)
      when String then b << Text.write_string(v, in_wrap, top)
      when Array
        b << "["
        v.each_with_index do |e, i|
          b << "," if i.positive?
          append_inline(b, e, in_wrap, false)
        end
        b << "]"
      when Hash
        b << "{"
        first = true
        v.each_pair do |k, x|
          b << "," unless first
          first = false
          b << Text.write_key(k) << ":"
          append_inline(b, x, in_wrap, false)
        end
        b << "}"
      end
    end

    # ---------------------------------------------------------------- equality as the Java codec sees it

    # same_value: same type and same value. 0 and 0.0 differ, as do 0.0 and -0.0; NaN equals nothing.
    def self.same_value(a, b)
      case a
      when Float then b.is_a?(Float) && a == b && Num.neg_zero?(a) == Num.neg_zero?(b)
      when Integer then b.is_a?(Integer) && a == b
      when String then b.is_a?(String) && a == b
      when Array, Hash then false
      else a.equal?(b)
      end
    end

    # deep_same: same_value for lists and objects too, with keys in the same order.
    def self.deep_same(a, b)
      case a
      when Array
        b.is_a?(Array) && a.size == b.size && a.each_index.all? { |i| deep_same(a[i], b[i]) }
      when Hash
        b.is_a?(Hash) && a.size == b.size && a.keys == b.keys && a.all? { |k, v| deep_same(v, b[k]) }
      else
        same_value(a, b)
      end
    end

    # ---------------------------------------------------------------- schema builder

    def build_fields(maps)
      keys, ok = column_order(maps)
      return nil if !ok || keys.empty?

      fields = keys.map do |k|
        f = Field.new(k)
        present = []
        non_null = []
        has_absent = false
        has_null = false
        maps.each do |m|
          v = m.fetch(k, ABSENT)
          if ABSENT.equal?(v)
            has_absent = true
          else
            present << v
            if v.nil?
              has_null = true
            else
              non_null << v
            end
          end
        end
        handled = @nest && !non_null.empty? && build_nested(f, non_null, has_absent || has_null)
        optimize_leaf(f, present) if !handled && !has_absent && maps.size >= 2
        f
      end
      collapse_guard(fields, keys, maps, true)
      fields
    end

    # build_nested makes f a nested object or list-of-objects column when every non-null value allows it.
    def build_nested(f, non_null, absent_or_null)
      if all_objects?(non_null)
        sub = build_fields(non_null)
        return false unless sub && cell_count(sub).positive?

        f.kind = :obj
        f.sub = sub
        f.wrapped = absent_or_null
        @saw_nested = true
        return true
      end
      items = []
      null_item = false
      non_null.each do |v|
        return false unless v.is_a?(Array)

        v.each do |e|
          if e.nil? then null_item = true
          elsif e.is_a?(Hash) then items << e
          else return false
          end
        end
      end
      return false if items.empty?

      sub = build_fields(items)
      return false unless sub && cell_count(sub).positive?

      # Items with one cell or less are wrapped as (..), or an empty object would vanish.
      f.kind = :arr
      f.sub = sub
      f.wrapped = null_item || cell_count(sub) <= 1
      @saw_nested = true
      true
    end

    # ---------------------------------------------------------------- column forms (Java optimizeLeaf)

    def self.digit_cost(x) = (x.to_s.length + 2) / 3

    def self.string_cost(s)
      return 1 if s.empty?

      cost = Text.token_estimate(s)
      cost += 2 if Text.needs_quote_raw?(s, false)
      cost
    end

    CANONICAL_INT = /\A(?:0|[1-9][0-9]{0,16})\z/

    # optimize_leaf chooses a column form exactly as the Java codec does; vals holds every row's value.
    def optimize_leaf(f, vals)
      first = vals[0]
      if vals.all? { |v| Encoder.deep_same(v, first) }
        f.kind = :const
        f.const_val = first
        return
      end
      if @time_deltas && (tc = TimeColumn.column(vals))
        f.kind = :time
        f.time_unit = tc[0]
        f.delta = true
        return
      end
      if vals.all?(Integer)
        optimize_integers(f, vals)
        return
      end
      optimize_strings(f, vals) if vals.all?(String)
    end

    def optimize_integers(f, ints)
      return if ints.size < 4 || !ints.all? { |x| Num.int64?(x) }

      plain = 0
      dc = 0
      prev = 0
      i = 0
      while i < ints.size
        x = ints[i]
        d = x - prev
        return unless Num.int64?(d) # a difference beyond 64 bits

        plain += Encoder.digit_cost(x)
        dc += Encoder.digit_cost(d)
        prev = x
        i += 1
      end
      return unless dc <= plain * 0.85

      f.kind = :delta
      f.delta = true
    end

    def optimize_strings(f, strs)
      n = strs.size
      index = {}
      strs.each { |s| index[s] = index.size unless index.key?(s) }
      distinct = index.keys
      pfx = Text.snap_prefix(strs)
      sfx = Text.snap_suffix(strs, Text.len16(pfx))
      can_dict = n >= 4 && distinct.size <= 99 && distinct.size * 2 <= n
      can_affix = n >= 3 && (Text.len16(pfx) >= 2 || Text.len16(sfx) >= 2)
      return if !can_dict && !can_affix

      plain = strs.sum { |s| Encoder.string_cost(s) }
      best_cost = plain * 0.95
      best = nil
      if can_dict
        dc = n + distinct.sum { |k| Encoder.string_cost(k) + 1 }
        if dc < best_cost
          best_cost = dc.to_f
          best = :dict
        end
      end
      prefix_delta = false
      if can_affix
        pc = 0
        pc += Text.token_estimate(Text.write_affix(pfx)) + 1 unless pfx.empty?
        pc += Text.token_estimate(Text.write_affix(sfx)) + 1 unless sfx.empty?
        all_ints = !pfx.empty? && sfx.empty?
        inner = strs.map do |s|
          m = Text.middle(s, pfx, sfx)
          pc += Encoder.string_cost(m)
          all_ints &&= CANONICAL_INT.match?(m)
          m
        end
        pd = Float::INFINITY
        if all_ints
          cost = Text.token_estimate(Text.write_affix(pfx)) + 2
          prev = 0
          inner.each do |x|
            cur = x.to_i
            cost += Encoder.digit_cost(cur - prev)
            prev = cur
          end
          pd = cost.to_f
        end
        if pd < pc && pd < best_cost
          best = :affix
          prefix_delta = true
        elsif pc < best_cost
          best = :affix
        end
      end
      case best
      when :dict
        f.kind = :dict
        f.dict = distinct
        f.dict_index = index
      when :affix
        f.kind = :affix
        f.prefix = pfx
        f.suffix = sfx
        f.delta = prefix_delta
      end
    end

    # ---------------------------------------------------------------- table writer

    def self.write_header_specs(b, fields)
      fields.each_with_index do |f, i|
        b << "," if i.positive?
        b << Text.write_key(f.name)
        case f.kind
        when :const
          b << "="
          append_inline(b, f.const_val, false, false)
        when :obj
          b << "?" if f.wrapped
          b << "{"
          write_header_specs(b, f.sub)
          b << "}"
        when :arr
          b << "[]"
          b << "?" if f.wrapped
          b << "{"
          write_header_specs(b, f.sub)
          b << "}"
        when :dict
          b << "@" << f.dict.map { |d| Text.write_raw_string(d, false) }.join(";")
        when :affix
          b << "^" << Text.write_affix(f.prefix) unless f.prefix.empty?
          b << "$" << Text.write_affix(f.suffix) unless f.suffix.empty?
          b << "+" if f.delta
        when :delta
          b << "+"
        when :time
          b << (f.time_unit == TimeColumn::MILLIS ? "+t3" : "+t")
        end
      end
    end

    # write_fields writes one row's cells; started says whether a cell has been written on this line.
    # It returns the new started.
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
          v.each_with_index do |item, i|
            b << ";" if i.positive?
            if !f.wrapped
              write_fields(b, f.sub, item, false, in_wrap)
            elsif item.nil?
              b << "~"
            else
              b << "("
              write_fields(b, f.sub, item, false, true)
              b << ")"
            end
          end
          b << "]"
        else
          if !in_wrap && f.kind == :any && !f.prev_val.nil? && same_value(v, f.prev_val) && ditto_shorter?(v)
            b << "^"
          else
            b << write_leaf(f, v, in_wrap)
            f.prev_val = v
          end
        end
      end
      started
    end

    # ditto_shorter?: whether the ditto mark '^' is worth writing for a repeated value. Never for
    # booleans (tokenizers merge ",true" into one token while ",^," splits). Integers, and whole floats
    # written as integers, from two digits (spec 2.3 rule 2.5); other numbers always.
    def self.ditto_shorter?(v)
      case v
      when String then Text.len16(v) > 1 || Text.needs_quote_value?(v, false, false)
      when Integer then v <= -10 || v >= 10
      when Float
        return false if v.nan? || v.infinite?
        return v <= -10 || v >= 10 if Num.whole_under_1e15?(v)

        true
      else false
      end
    end

    def self.write_leaf(f, v, in_wrap)
      case f.kind
      when :dict then f.dict_index[v].to_s
      when :affix
        mid = Text.middle(v, f.prefix, f.suffix)
        return f.next_diff(mid.to_i).to_s if f.delta
        # readers take a leading '~' as null and a lone '^' as a ditto
        return Text.quote(mid) if mid.start_with?("~", "^")

        Text.write_raw_string(mid, in_wrap)
      when :delta then f.next_diff(v).to_s
      when :time then f.next_diff(TimeColumn.parse(v)[1]).to_s # checked when the column form was chosen
      else write_inline(v, in_wrap, false)
      end
    end

    def self.reset_fields(fields)
      fields&.each do |f|
        f.reset
        reset_fields(f.sub)
      end
    end

    def self.encode_table(lead, fields, maps, keys)
      reset_fields(fields)
      b = +lead
      write_header_specs(b, fields)
      maps.each_with_index do |m, i|
        b << "\n"
        mark = b.bytesize
        started = false
        if keys
          b << Text.write_raw_string(keys[i], false)
          started = true
        end
        write_fields(b, fields, m, started, false)
        return nil if b.bytesize == mark # a blank row would be ambiguous, as in Java
      end
      b
    end

    def self.encode_matrix(rows)
      # Every row non-empty and scalar only, or the matrix form would lose data.
      return nil if rows.any? { |row| row.empty? || row.any? { |x| x.is_a?(Array) || x.is_a?(Hash) } }

      b = +"@[]"
      rows.each do |row|
        b << "\n"
        row.each_with_index do |cell, i|
          b << "," if i.positive?
          append_inline(b, cell, false, false)
        end
      end
      b
    end

    def encode_with(v)
      case v
      when Array
        return nil if v.empty?

        if all_objects?(v)
          fields = build_fields(v)
          return nil if fields.nil? || cell_count(fields).zero?

          return Encoder.encode_table("@", fields, v, nil)
        end
        return Encoder.encode_matrix(v) if v.size >= 2 && v.all?(Array)

        nil
      when Hash
        return nil if v.empty?

        if v.size >= 2 && all_objects?(v.values)
          fields = build_fields(v.values)
          return Encoder.encode_table("@{}", fields, v.values, v.keys) if fields && cell_count(fields).positive?
        end
        one = [v]
        fields = build_fields(one)
        return nil if fields.nil? || cell_count(fields).zero?

        Encoder.encode_table("@=", fields, one, nil)
      end
    end
  end
end
