# frozen_string_literal: true

require 'rake/testtask'
require 'rubocop/rake_task'

RuboCop::RakeTask.new

# Unit tests against the fake Firestore. No emulator needed.
Rake::TestTask.new do |t|
  t.libs << 'test' << 'lib'
  t.test_files = FileList['test/opentelemetry/**/*_test.rb']
  t.warning = false
end

# Integration tests against the real google-cloud-firestore on the emulator.
# They define the same constants as the fake, so they run in a separate process.
Rake::TestTask.new('test:integration') do |t|
  t.libs << 'lib'
  t.test_files = FileList['test/integration/**/*_test.rb']
  t.warning = false
end

task default: %i[test rubocop]
