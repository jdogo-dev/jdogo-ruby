# frozen_string_literal: true

module JDogo
  # Time columns (spec 2.2, '+t' and '+t3'): canonical UTC timestamps stored as differences in seconds
  # or milliseconds. Integer calendar arithmetic (proleptic Gregorian, UTC), identical in every SDK, so a
  # timestamp always comes back as the exact same string.
  #
  # @api private
  module TimeColumn
    module_function

    SECONDS = 0 # '+t':  YYYY-MM-DDTHH:MM:SSZ
    MILLIS = 3  # '+t3': YYYY-MM-DDTHH:MM:SS.sssZ
    DAYS_IN_MONTH = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31].freeze
    SHAPE = /\A(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{3}))?Z\z/

    # Ruby's Integer division already rounds down, as these formulas need.
    def days_from_civil(y, m, d)
      y -= 1 if m <= 2
      era = y / 400
      yoe = y - (era * 400)
      mp = m > 2 ? m - 3 : m + 9
      doy = (((153 * mp) + 2) / 5) + d - 1
      doe = (yoe * 365) + (yoe / 4) - (yoe / 100) + doy
      (era * 146_097) + doe - 719_468
    end

    def civil_from_days(z)
      z += 719_468
      era = z / 146_097
      doe = z - (era * 146_097)
      yoe = (doe - (doe / 1460) + (doe / 36_524) - (doe / 146_096)) / 365
      doy = doe - ((365 * yoe) + (yoe / 4) - (yoe / 100))
      mp = ((5 * doy) + 2) / 153
      d = doy - (((153 * mp) + 2) / 5) + 1
      m = mp < 10 ? mp + 3 : mp - 9
      y = yoe + (era * 400)
      y += 1 if m <= 2
      [y, m, d]
    end

    MIN_SECONDS = days_from_civil(1, 1, 1) * 86_400
    MAX_SECONDS = (days_from_civil(9999, 12, 31) * 86_400) + 86_399

    # parse reads a canonical UTC timestamp: [unit, value] with seconds since 1970 for
    # 'YYYY-MM-DDTHH:MM:SSZ' (unit 0) or milliseconds for 'YYYY-MM-DDTHH:MM:SS.sssZ' (unit 3); nil for
    # anything else, including dates that do not exist, leap seconds and the year 0000.
    def parse(s)
      return nil unless s.bytesize == 20 || s.bytesize == 24

      md = SHAPE.match(s)
      return nil unless md

      y, mo, d, h, mi, sec = (1..6).map { |i| md[i].to_i }
      return nil if y < 1 || mo < 1 || mo > 12 || h > 23 || mi > 59 || sec > 59

      dim = DAYS_IN_MONTH[mo - 1]
      dim = 29 if mo == 2 && (y % 4).zero? && (y % 100 != 0 || (y % 400).zero?)
      return nil if d < 1 || d > dim

      seconds = (days_from_civil(y, mo, d) * 86_400) + (h * 3600) + (mi * 60) + sec
      md[7] ? [MILLIS, (seconds * 1000) + md[7].to_i] : [SECONDS, seconds]
    end

    # format writes a '+t' (unit 0) or '+t3' (unit 3) value back as its canonical string; nil outside
    # the years 0001 to 9999.
    def format(unit, value)
      seconds = value
      millis = 0
      seconds, millis = value.divmod(1000) if unit == MILLIS
      return nil if seconds < MIN_SECONDS || seconds > MAX_SECONDS

      days, rem = seconds.divmod(86_400)
      y, m, d = civil_from_days(days)
      out = Kernel.format("%04d-%02d-%02dT%02d:%02d:%02d", y, m, d, rem / 3600, rem / 60 % 60, rem % 60)
      unit == MILLIS ? "#{out}.#{Kernel.format('%03d', millis)}Z" : "#{out}Z"
    end

    # column returns [unit, values] when every value is a canonical timestamp of the same precision.
    def column(vals)
      return nil if vals.empty?

      unit = nil
      values = vals.map do |v|
        return nil unless v.is_a?(String)

        u, t = parse(v)
        return nil if u.nil? || (unit && u != unit)

        unit = u
        t
      end
      [unit, values]
    end
  end
end
