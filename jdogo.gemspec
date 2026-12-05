# frozen_string_literal: true

require_relative "lib/jdogo/version"

Gem::Specification.new do |spec|
  spec.name = "jdogo"
  spec.version = JDogo::VERSION
  spec.authors = ["JDogo contributors"]
  spec.summary = "JDogo: a compact, lossless text format for JSON-like data in LLM prompts"
  spec.description = "Reads and writes JDogo (spec 2.3.1): compact, readable and typed documents, byte for byte " \
                     "the same as the Java, Python, TypeScript, Go, Dart, Swift, Rust, C# and PHP SDKs."
  spec.homepage = "https://github.com/jdogo-dev/jdogo-ruby"
  spec.license = "Apache-2.0"
  spec.required_ruby_version = ">= 3.1"

  spec.metadata = {
    "homepage_uri" => spec.homepage,
    "source_code_uri" => spec.homepage,
    "changelog_uri" => "#{spec.homepage}/blob/main/CHANGELOG.md",
    "rubygems_mfa_required" => "true"
  }

  spec.files = Dir["lib/**/*.rb"] + %w[README.md CHANGELOG.md LICENSE]
  spec.require_paths = ["lib"]
end
