# frozen_string_literal: true

module JDogo
  # Number spellings. Float#to_s gives the shortest digits that read back as the same float, in its
  # own layout ('1.0e-07'); the ECMAScript and Java spellings are built from those digits.
  #
  # @api private
  module Num
    module_function

    INT64_MIN = -(2**63)
    INT64_MAX = (2**63) - 1

    def int64?(x) = x >= INT64_MIN && x <= INT64_MAX

    # neg_zero?: -0.0.
    def neg_zero?(x) = x.zero? && (1.0 / x).negative?

    # shortest_digits returns the shortest decimal digits that read back as |x|, and the exponent n with
    # |x| = 0.d1d2... x 10^n. x must be finite and not zero.
    def shortest_digits(x)
      mant, exp = x.abs.to_s.split("e")
      ip, fp = mant.split(".")
      digits = ip + fp.to_s
      n = ip.length + exp.to_i
      stripped = digits.sub(/\A0+/, "")
      n -= digits.length - stripped.length
      [stripped.sub(/0+\z/, ""), n]
    end

    # es_number spells a finite float as ECMAScript's Number.prototype.toString does: a plain decimal
    # when 1e-7 <= |x| < 1e21, otherwise d.ddde+N / d.ddde-N (spec 2.3 rule 1.3).
    def es_number(x)
      return "0" if x.zero?

      # Fast path: Float#to_s writes '123.456' or '0.0001' (shortest digits, no exponent) for most
      # numbers, which is also the ECMAScript spelling; a whole number only drops its '.0'.
      s = x.to_s
      unless s.include?("e")
        return s.end_with?(".0") ? s[0...-2] : s
      end

      ds, n = shortest_digits(x)
      k = ds.length
      sign = x.negative? ? "-" : ""
      if k <= n && n <= 21
        return sign + ds + ("0" * (n - k))
      elsif n.positive? && n <= 21
        return "#{sign}#{ds[0, n]}.#{ds[n..]}"
      elsif n > -6 && n <= 0
        return "#{sign}0.#{'0' * -n}#{ds}"
      end

      e = n - 1
      out = sign + ds[0]
      out += ".#{ds[1..]}" if k > 1
      e >= 0 ? "#{out}e+#{e}" : "#{out}e-#{-e}"
    end

    # java_double spells a float as Java's Double.toString does: a plain decimal with at least one
    # fraction digit when 1e-3 <= |x| < 1e7, otherwise d.dddE<exp>. The readable encoder writes floats
    # this way.
    def java_double(x)
      return "null" if x.nan? || x.infinite?
      return neg_zero?(x) ? "-0.0" : "0.0" if x.zero?

      ds, n = shortest_digits(x)
      ds = "0" if ds.empty?
      sign = x.negative? ? "-" : ""
      a = x.abs
      if a >= 1e-3 && a < 1e7
        return "#{sign}0.#{'0' * -n}#{ds}" if n <= 0
        return "#{sign}#{ds}#{'0' * (n - ds.length)}.0" if n >= ds.length

        return "#{sign}#{ds[0, n]}.#{ds[n..]}"
      end
      frac = ds[1..]
      frac = "0" if frac.empty?
      "#{sign}#{ds[0]}.#{frac}E#{n - 1}"
    end

    # whole_under_1e15?: a finite float with no fraction and magnitude below 10^15, which writers spell
    # as an integer (spec 2.3 rule 1.1).
    def whole_under_1e15?(x) = x.finite? && x.abs < 1e15 && x == x.truncate

    # drop_leading_zero writes '0.5' as '.5' and '-0.5' as '-.5' (spec 2.1 rule 5.6).
    def drop_leading_zero(s)
      return s[1..] if s.start_with?("0.")
      return "-#{s[2..]}" if s.start_with?("-0.")

      s
    end

    # compact_float is a float in a compact document: NaN and infinities as null (spec 2.1 rule 5.4),
    # whole numbers below 10^15 as integers with -0 as 0, anything else in ECMAScript spelling without
    # the leading zero.
    def compact_float(x)
      return "null" if x.nan? || x.infinite?
      return x.to_i.to_s if whole_under_1e15?(x)

      drop_leading_zero(es_number(x))
    end

    INTEGER_TOKEN = /\A-?[0-9]+\z/

    # parse_float reads a token already checked to be a decimal number; nil when it is too large for a
    # 64-bit float. Very small numbers read as 0.0, as in every SDK.
    def parse_float(tok)
      verbose = $VERBOSE
      $VERBOSE = nil # Float() warns about numbers out of range; the caller reports them
      f = Float(tok)
      f.infinite? ? nil : f
    ensure
      $VERBOSE = verbose
    end
  end
end
