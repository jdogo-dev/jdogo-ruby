# frozen_string_literal: true

# The Ruby side of the cross-language fuzzers in the jdogo hub (scripts/fuzz_codecs.py,
# scripts/fuzz_malformed.py). It speaks the same protocol as the other bridges:
#
#   ruby tools/fuzzbridge.rb encode in.json out.json   in: JSON array of JSON texts;  out: [{ok, text | error}]
#   ruby tools/fuzzbridge.rb timeencode ...            the same, with spec 2.2 time columns turned on
#   ruby tools/fuzzbridge.rb reencode ...              in: documents; decode each and encode it again
#   ruby tools/fuzzbridge.rb decode in.json out.json   in: JSON array of documents (or null); out: [{ok, json | error}]
#   ruby tools/fuzzbridge.rb typedencode / typeddecode the same, for typed JDogo
#   ruby tools/fuzzbridge.rb legacydecode              decode with the default reader (1.x fallback)
#
# Each result also carries "ms", the time the call took, and errorType, the class of a failure.

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "jdogo"

MODES = %w[encode timeencode reencode typedencode decode typeddecode legacydecode].freeze

def run(mode, item)
  return failure(ArgumentError.new("no input")) if item.nil?

  case mode
  when "encode", "timeencode", "typedencode", "reencode"
    v = mode == "reencode" ? JDogo.decode(item, document_only: true) : JDogo.parse_json(item)
    text = case mode
           when "timeencode" then JDogo.encode(v, time_deltas: true)
           when "typedencode" then JDogo.encode(v, mode: :typed)
           else JDogo.encode(v)
           end
    { "ok" => true, "text" => text }
  else
    v = JDogo.decode(item, document_only: mode == "decode") # "decode": the document reader, as in the other bridges
    { "ok" => true, "json" => JDogo.generate_json(v) }
  end
rescue StandardError, SystemStackError => e # anything but a JDogo::Error is a finding, reported like any other failure
  failure(e)
end

def failure(err)
  type = err.class.name.split("::").last
  { "ok" => false, "error" => "#{type}: #{err.message.lines.first.to_s.chomp}", "errorType" => type }
end

unless ARGV.size == 3 && MODES.include?(ARGV[0])
  warn "usage: ruby tools/fuzzbridge.rb <#{MODES.join('|')}> in.json out.json"
  exit 2
end
mode, in_file, out_file = ARGV
items = JDogo.parse_json(File.read(in_file, encoding: "UTF-8"))
out = items.map do |item|
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC, :microsecond)
  r = run(mode, item)
  r["ms"] = (Process.clock_gettime(Process::CLOCK_MONOTONIC, :microsecond) - start) / 1000.0
  r
end
File.write(out_file, JDogo.generate_json(out))
