# frozen_string_literal: true

# The Ruby side of the cross-language codec benchmark in the jdogo hub (scripts/bench_codecs.py). Every
# SDK's bench program does the same:
#
#   ruby tools/bench.rb <conformance_encode_vectors.json> <out.json>
#
# It reads the 206 shared values, checks that its compact output equals the shared bytes, then times one
# pass over all values for each operation: compact encode, decode of the compact documents, readable
# encode, and Ruby's standard JSON encode and decode as a baseline. Each time is the median of 11
# batches of at least 200 ms, after 1 s of warm-up. It writes nanoseconds per pass.

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "jdogo"
require "json"

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

def median(&op)
  stop = now + 1_000_000_000
  op.call while now < stop
  start = now
  op.call
  per = [1, 200_000_000 / [now - start, 1000].max].max
  batches = Array.new(11) do
    start = now
    per.times(&op)
    (now - start).to_f / per
  end
  batches.sort[5]
end

unless ARGV.size == 2
  warn "usage: ruby tools/bench.rb <conformance_encode_vectors.json> <out.json>"
  exit 2
end
raw = File.read(ARGV[0], encoding: "UTF-8")
vectors = JDogo.parse_json(raw)
values = vectors.map { |v| v["data"] }
compact = vectors.map { |v| v["compact"] }
plain = JSON.parse(raw, max_nesting: false).map { |v| v["data"] } # the same values as the json gem reads them
json_texts = plain.map { |v| JSON.generate(v, max_nesting: false) }
mismatches = values.each_index.count { |i| JDogo.encode(values[i]) != compact[i] }

results = {
  "sdk" => "ruby",
  "values" => values.size,
  "mismatches" => mismatches,
  "ns" => {
    "encode" => median { values.each { |v| JDogo.encode(v) } },
    "decode" => median { compact.each { |c| JDogo.decode(c) } },
    "readable" => median { values.each { |v| JDogo.encode_readable(v) } },
    "json_encode" => median { plain.each { |v| JSON.generate(v, max_nesting: false) } },
    "json_decode" => median { json_texts.each { |t| JSON.parse(t, max_nesting: false) } }
  }
}
File.write(ARGV[1], JSON.generate(results))
