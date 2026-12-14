# frozen_string_literal: true

# Runs a conformance scenario against the Ruby gem and prints what it observed.
#
#   bundle exec ruby ../conformance/runners/ruby/runner.rb normal < scenario.json
#
# The observation format is described in conformance/README.md.

require 'bundler/setup'
require 'json'
require 'logger'
require 'opentelemetry/sdk'

RUBY_DIR = File.expand_path('../../../ruby', __dir__)
$LOAD_PATH.unshift(File.join(RUBY_DIR, 'test'), File.join(RUBY_DIR, 'lib'))
require 'support/fake_firestore'

APP_SCOPE = 'conformance'
VALID_MODES = %w[normal uninstrumented double].freeze

# Raised for an API this gem's target library or specification does not support.
class Unsupported < StandardError; end

# One counter orders span starts, span ends and step boundaries.
class Clock
  def initialize
    @now = 0
    @lock = Mutex.new
  end

  def tick = @lock.synchronize { @now += 1 }
end

# Records every span the SDK starts and finishes, and every call of Span#finish,
# including calls the SDK ignores because the span has already ended.
class Recorder
  def initialize(clock)
    @clock = clock
    @started = {}
    @ended = {}
    @end_calls = Hash.new(0)
    @lock = Mutex.new
  end

  def on_start(span, _parent_context) = @lock.synchronize { @started[span.context.span_id] = [@clock.tick, span] }
  def on_finish(span) = @lock.synchronize { @ended[span.context.span_id] = @clock.tick }
  def count_end(span) = @lock.synchronize { @end_calls[span.context.span_id] += 1 }
  def force_flush(timeout: nil) = OpenTelemetry::SDK::Trace::Export::SUCCESS
  def shutdown(timeout: nil) = OpenTelemetry::SDK::Trace::Export::SUCCESS

  def spans
    @lock.synchronize do
      @started.map do |id, (start, span)|
        data = span.to_span_data
        {
          id: hex(id),
          name: data.name,
          kind: data.kind.to_s,
          foreign: data.instrumentation_scope.name == APP_SCOPE,
          parent: data.parent_span_id == OpenTelemetry::Trace::INVALID_SPAN_ID ? nil : hex(data.parent_span_id),
          links: (data.links || []).map { |link| hex(link.span_context.span_id) },
          status: { OpenTelemetry::Trace::Status::ERROR => 'error', OpenTelemetry::Trace::Status::OK => 'ok' }
            .fetch(data.status.code, 'unset'),
          events: (data.events || []).map { |e| { name: e.name, attributes: e.attributes.to_h } },
          attributes: data.attributes.to_h,
          start: start,
          end: @ended[id],
          end_calls: @end_calls[id]
        }
      end
    end
  end

  def hex(id) = id.unpack1('H*')
end

# Counts every call of Span#finish.
module CountFinish
  class << self
    attr_accessor :recorder
  end

  def finish(end_timestamp: nil)
    CountFinish.recorder&.count_end(self)
    super
  end
end
OpenTelemetry::SDK::Trace::Span.prepend(CountFinish)

# Logs the RPCs the fake receives and fails them on request. It is prepended
# before the instrumentation, so the instrumentation's patches wrap it.
module RpcLog
  RPCS = {
    get_documents: 'BatchGetDocuments', run_query: 'RunQuery', run_aggregate_query: 'RunAggregationQuery',
    list_documents: 'ListDocuments', list_collections: 'ListCollectionIds', partition_query: 'PartitionQuery',
    begin_transaction: 'BeginTransaction', commit: 'Commit', rollback: 'Rollback', batch_write: 'BatchWrite'
  }.freeze

  class << self
    attr_accessor :clock

    def calls = (@calls ||= [])
    def attempts = (@attempts ||= [])
    def failures = (@failures ||= {})
    def lock = (@lock ||= Mutex.new)
  end

  RPCS.each do |method_name, rpc|
    define_method(method_name) do |*args, **kwargs, &block|
      error = nil
      RpcLog.lock.synchronize do
        RpcLog.calls << rpc
        error = RpcLog.failures.delete(rpc)
        RpcLog.attempts << { rpc: rpc, at: RpcLog.clock&.tick, failed: !error.nil? }
      end
      raise error if error

      super(*args, **kwargs, &block)
    end
  end
end
Google::Cloud::Firestore::Service.prepend(RpcLog)

# Executes the steps of one scenario.
class Runner
  def initialize(scenario, mode)
    raise ArgumentError, "unknown mode: #{mode.inspect}" unless VALID_MODES.include?(mode)

    @scenario = scenario
    @clock = Clock.new
    RpcLog.lock.synchronize do
      RpcLog.clock = @clock
      RpcLog.calls.clear
      RpcLog.attempts.clear
      RpcLog.failures.clear
    end
    @recorder = Recorder.new(@clock)
    CountFinish.recorder = @recorder
    OpenTelemetry::SDK.configure do |c|
      c.logger = Logger.new(File::NULL)
      c.add_span_processor(@recorder)
    end
    @tracer = OpenTelemetry.tracer_provider.tracer(APP_SCOPE)
    require 'firestore-opentelemetry'
    instrumentation = OpenTelemetry::Instrumentation::Firestore::Instrumentation.instance
    instrumentation.install({}) unless mode == 'uninstrumented'
    instrumentation.install({}) if mode == 'double'
    @db = Google::Cloud::Firestore::Client.new
    @handles = {}
    @steps = []
  end

  def run
    run_steps(@scenario.fetch('steps'), '')
    @handles.clear
    rpcs, rpc_attempts = RpcLog.lock.synchronize { [RpcLog.calls.dup, RpcLog.attempts.dup] }
    { language: 'ruby', spans: @recorder.spans, steps: @steps, rpcs: rpcs, rpc_attempts: rpc_attempts }
  rescue Unsupported => e
    { unsupported: true, reason: e.message }
  end

  private

  def run_steps(steps, prefix)
    steps.each_with_index { |step, index| run_step(step, "#{prefix}#{index}") }
  end

  def run_step(step, id)
    record = { id: id, do: step['do'], error: nil, result: nil }
    @steps << record
    record[:start] = @clock.tick
    record[:before] = current
    begin
      record[:result] = perform(step, id, record)
    rescue Unsupported
      raise
    rescue StandardError => e
      record[:error] = { type: e.class.name }
    end
    record[:after] = current
    record[:end] = @clock.tick
  end

  def current
    context = OpenTelemetry::Trace.current_span.context
    context.valid? ? context.span_id.unpack1('H*') : nil
  end

  def app_span(name, &)
    return yield if name.nil?

    @tracer.in_span(name, &)
  end

  def data = { n: 1 }

  def perform(step, id, record) # rubocop:disable Metrics
    path = step['path']
    case step['do']
    when 'app_span'
      app_span(step['name']) { run_steps(step['steps'], "#{id}.") }
      nil
    when 'fail_next'
      RpcLog.lock.synchronize { RpcLog.failures[step['rpc']] = Google::Cloud::Error.new('injected by the scenario') }
      nil
    when 'doc.get' then { exists: !@db.doc(path).get.nil? }
    when 'doc.create' then @db.doc(path).create(data); nil
    when 'doc.set' then @db.doc(path).set(data); nil
    when 'doc.update' then @db.doc(path).update(data); nil
    when 'doc.delete' then @db.doc(path).delete; nil
    when 'col.add' then @db.col(path).add(data); nil
    when 'query.get' then @db.col(path).get.map { |d| d[:path] }
    when 'query.each'
      paths = []
      @db.col(path).get do |doc|
        (record[:user_code] ||= []) << { form: 'block', current: current }
        app_span(step['user_span']) { paths << doc[:path] }
      end
      paths
    when 'query.open'
      @handles[step['as']] = @db.col(path).get
      nil
    when 'drop'
      @handles.delete(step['handle'])
      nil
    when 'read', 'close'
      raise Unsupported, step['do']
    when 'aggregate.get' then @db.col(path).aggregate_query.get.to_a
    when 'batch.commit'
      @db.batch { |b| step['paths'].each { |p| b.set(p, data) } }
      nil
    when 'transaction' then transaction(step['steps'])
    when 'bulk'
      bulk(step['writes'], record)
      nil
    else raise Unsupported, step['do']
    end
  end

  def transaction(steps)
    @db.transaction do |tx|
      steps.map do |step|
        case step['do']
        when 'tx.get' then !tx.get(step['path']).nil?
        when 'tx.set' then tx.set(step['path'], data); nil
        when 'tx.fail' then raise ArgumentError, 'raised by the scenario'
        else raise Unsupported, step['do']
        end
      end
    end
  end

  def bulk(writes, record)
    writer = @db.bulk_writer
    record[:writes] = []
    error = nil
    begin
      writes.each do |write|
        app_span(write['app_span']) do
          at = @clock.tick
          before = current
          writer.set(write['path'], data)
          record[:writes] << { current: before, path: write['path'], at: at }
        end
      end
    rescue StandardError => e
      error = e
      raise
    ensure
      begin
        writer&.close
      rescue StandardError
        raise unless error
      end
    end
  end
end

mode = ARGV.fetch(0, 'normal')
puts JSON.generate(Runner.new(JSON.parse($stdin.read), mode).run)
