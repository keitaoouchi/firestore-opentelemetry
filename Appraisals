# frozen_string_literal: true

# The oldest supported google-cloud-firestore release (BulkWriter's internals,
# which the instrumentation patches, first shipped in 2.13.0) and the latest
# one. Renovate bumps the latest; see .github/renovate.json5.
%w[2.13.0 3.3.0].each do |version|
  appraise "google-cloud-firestore-#{version}" do
    gem 'google-cloud-firestore', "~> #{version}"
  end
end
