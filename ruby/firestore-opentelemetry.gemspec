# frozen_string_literal: true

require_relative 'lib/opentelemetry/instrumentation/firestore/version'

Gem::Specification.new do |spec|
  spec.name        = 'firestore-opentelemetry'
  spec.version     = OpenTelemetry::Instrumentation::Firestore::VERSION
  spec.authors     = ['Keita Oouchi']

  spec.summary     = 'OpenTelemetry instrumentation for google-cloud-firestore'
  spec.description = 'Emits operation and RPC spans for google-cloud-firestore, ' \
                     'aligned with the span names and attributes of the official Java and Node.js clients.'
  spec.homepage    = 'https://github.com/keitaoouchi/firestore-opentelemetry-ruby'
  spec.license     = 'Apache-2.0'

  spec.files = Dir.glob('lib/**/*.rb') + Dir.glob('*.md') + ['LICENSE']
  spec.require_paths = ['lib']
  spec.required_ruby_version = '>= 3.3'

  spec.add_dependency 'opentelemetry-api', '~> 1.4'
  spec.add_dependency 'opentelemetry-instrumentation-base', '~> 0.23'

  # The homepage is the read-only mirror of ruby/; development and issues are in the monorepo.
  spec.metadata['source_code_uri'] = spec.homepage
  spec.metadata['bug_tracker_uri'] = 'https://github.com/keitaoouchi/firestore-opentelemetry/issues'
  spec.metadata['changelog_uri'] = "#{spec.homepage}/blob/v#{spec.version}/CHANGELOG.md"
  spec.metadata['rubygems_mfa_required'] = 'true'
end
