# frozen_string_literal: true

require 'rake/testtask'

# 偽の Firestore を使う単体テスト。エミュレータ不要。
Rake::TestTask.new do |t|
  t.libs << 'test' << 'lib'
  t.test_files = FileList['test/opentelemetry/**/*_test.rb']
  t.warning = false
end

# 本物の google-cloud-firestore をエミュレータに当てる統合テスト。
# 偽物と同じ定数を定義するため、単体テストとは別プロセスで動かす。
Rake::TestTask.new('test:integration') do |t|
  t.libs << 'lib'
  t.test_files = FileList['test/integration/**/*_test.rb']
  t.warning = false
end

task default: :test
