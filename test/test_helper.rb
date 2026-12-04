# frozen_string_literal: true

if ENV["COVERAGE"]
  require "simplecov"
  SimpleCov.start do
    add_filter "/test/"
    enable_coverage :branch
  end
end

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "jdogo"
require "minitest/autorun"

module JDogoTestHelper
  SPEC_DIR = ENV.fetch("JDOGO_SPEC_DIR", File.expand_path("../spec", __dir__))

  # The shared fixtures, read with the library's own ordered, exact JSON reader.
  def fixture(name)
    path = File.join(SPEC_DIR, "fixtures", name)
    flunk "missing #{path} (run 'git submodule update --init' or set JDOGO_SPEC_DIR)" unless File.exist?(path)
    JDogo.parse_json(File.read(path, encoding: "UTF-8"))
  end

  def assert_same_value(want, got, msg = nil)
    assert JDogo.same_value?(want, got), lambda {
      "#{msg}\nwant #{JDogo.generate_json(want)[0, 300]}\ngot  #{JDogo.generate_json(got)[0, 300]}"
    }
  end
end
