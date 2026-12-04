# frozen_string_literal: true

require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.libs << "lib" << "test"
  t.test_files = FileList["test/test_*.rb"]
  t.warning = true
end

begin
  require "rubocop/rake_task"
  RuboCop::RakeTask.new
rescue LoadError
  desc "RuboCop is not installed"
  task(:rubocop) { abort "rubocop is not installed: run 'bundle install'" }
end

task default: %i[test rubocop]
