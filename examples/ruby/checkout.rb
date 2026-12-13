# frozen_string_literal: true

# A checkout flow that exercises most of what the instrumentation traces, so that one trace
# in Grafana Tempo shows them together:
#
#   POST /checkout                        app span (server)
#   ├─ Query.Get                          read the cart, iterated lazily
#   ├─ Transaction.Run                    reserve stock (the first order is retried once)
#   │  ├─ Transaction.Get.Documents       read the products in the cart
#   │  ├─ Transaction.Commit              ABORTED, see `restock_at_the_same_time`
#   │  ├─ Transaction.Get.Documents       the retry
#   │  └─ Transaction.Commit
#   ├─ BulkWriter.Commit (x 4)            write order lines and ledger entries, on worker threads
#   ├─ AggregationQuery.Get               count and sum the customer's orders
#   └─ Batch.Commit                       empty the cart
#
# Run it with `docker compose up --build` from examples/; see examples/README.md.

require 'bundler/setup'
require 'securerandom'
require 'opentelemetry/sdk'
require 'opentelemetry/exporter/otlp'
require 'google/cloud/firestore'
require 'firestore-opentelemetry'

EMULATOR_HOST = ENV.fetch('FIRESTORE_EMULATOR_HOST', '127.0.0.1:8086')

# The emulator only accepts BatchWrite, which BulkWriter sends, from an "owner" caller.
# google-cloud-firestore sends no credentials to the emulator, so add the header it expects.
# Against real Firestore, delete this block.
require 'google/cloud/firestore/v1'
require 'grpc'

# Adds `Authorization: Bearer owner` to every RPC.
class EmulatorOwnerAuth < GRPC::ClientInterceptor
  %i[request_response client_streamer server_streamer bidi_streamer].each do |kind|
    define_method(kind) do |metadata:, **, &block|
      metadata['authorization'] = 'Bearer owner'
      block.call
    end
  end
end
Google::Cloud::Firestore::V1::Firestore::Client.configure { |c| c.interceptors = [EmulatorOwnerAuth.new] }

# The OTLP exporter reads OTEL_EXPORTER_OTLP_ENDPOINT (default http://localhost:4318),
# and the SDK reads OTEL_SERVICE_NAME.
OpenTelemetry::SDK.configure do |c|
  c.service_name = 'checkout' unless ENV['OTEL_SERVICE_NAME']
  c.use 'OpenTelemetry::Instrumentation::Firestore', peer_service: 'firestore'
end

TRACER = OpenTelemetry.tracer_provider.tracer('checkout-example')
FIRESTORE = OpenTelemetry::Instrumentation::Firestore
DB = Google::Cloud::Firestore.new(project_id: 'demo-checkout', emulator_host: EMULATOR_HOST)

CATALOG = {
  'espresso-beans' => { name: 'Espresso beans 1kg', price: 2800, stock: 40 },
  'pour-over-kettle' => { name: 'Pour-over kettle', price: 6400, stock: 8 },
  'paper-filters' => { name: 'Paper filters x100', price: 600, stock: 120 },
  'hand-grinder' => { name: 'Hand grinder', price: 9800, stock: 5 }
}.freeze

def seed(customer)
  TRACER.in_span('seed') do
    DB.batch do |batch|
      CATALOG.each { |id, product| batch.set(DB.doc("products/#{id}"), product) }
      { 'espresso-beans' => 2, 'pour-over-kettle' => 1, 'paper-filters' => 3 }.each do |id, qty|
        batch.set(DB.doc("carts/#{customer}/items/#{id}"), { product_id: id, quantity: qty })
      end
    end
  end
end

# Another request restocks one of the products while checkout reserves it. Both transactions
# read the product and then write it, so they contend for its lock. The restock started first,
# and Firestore aborts the checkout's commit (the emulator does so after a lock timeout of about
# two seconds). google-cloud-firestore then retries the whole transaction, and Transaction.Run
# gets an "Initiate transaction retry" event.
def restock_at_the_same_time(product_id)
  read = Queue.new
  thread = Thread.new do
    signaled = false
    TRACER.in_span('POST /admin/restock', kind: :server, attributes: { 'app.product_id' => product_id }) do
      restock(DB.doc("products/#{product_id}"), 10) do
        signaled = true
        read << true
      end
    end
  ensure
    read << false unless signaled
  end
  ready = read.pop # wait until the restock holds the product, then let checkout read it too
  thread.join unless ready
  thread
end

def restock(ref, quantity)
  DB.transaction do |tx|
    stock = tx.get(ref)[:stock]
    yield
    sleep 0.3
    tx.update(ref, { stock: stock + quantity })
  end
end

# One POST /checkout request. Each step is one Firestore operation, so each method below
# shows up as one operation span with its RPC span under it.
class Checkout
  def initialize(customer)
    @customer = customer
    @order_id = "ord-#{SecureRandom.hex(3)}"
  end

  def call(contend: false)
    attributes = { 'app.customer_id' => @customer, 'app.order_id' => @order_id }
    TRACER.in_span('POST /checkout', kind: :server, attributes: attributes) do |span|
      # Every Firestore span in this block gets these attributes, including the spans that
      # BulkWriter starts on its own threads.
      FIRESTORE.with_attributes(attributes) do
        items = load_cart
        restocker = restock_at_the_same_time(items.first[:product_id]) if contend
        lines = reserve_stock(items)
        restocker&.join
        write_ledger(lines)
        span.set_attribute('app.customer.orders', order_count)
        clear_cart(items)
      end
    end
    @order_id
  end

  private

  # Query.Get. The query runs when its results are iterated, and the span covers that.
  def load_cart
    DB.col("carts/#{@customer}/items").order(:product_id).get.map(&:data)
  end

  # Transaction.Run, with Transaction.Get.Documents and Transaction.Commit inside.
  def reserve_stock(items)
    DB.transaction do |tx|
      products = tx.get_all(items.map { |item| product_ref(item) }).to_h { |snap| [snap.document_id, snap.data] }
      lines = items.map do |item|
        product = products.fetch(item[:product_id])
        tx.update(product_ref(item), { stock: product[:stock] - item[:quantity] })
        item.merge(amount: product[:price] * item[:quantity])
      end
      tx.create(DB.doc("orders/#{@order_id}"),
                { customer: @customer, status: 'reserved', total: lines.sum { |line| line[:amount] } })
      lines
    end
  end

  # BulkWriter.Commit, once per batch. BulkWriter sends batches from its own threads; each
  # BulkWriter.Commit span is a child of the span that enqueued the batch's first write.
  def write_ledger(lines)
    writer = DB.bulk_writer
    lines.each_with_index do |line, i|
      writer.create(DB.doc("orders/#{@order_id}/lines/#{i}"), line)
      24.times do |n|
        writer.create(DB.doc("ledger/#{@order_id}-#{i}-#{n}"), line.merge(order_id: @order_id, unit: n))
      end
    end
    writer.close
  end

  # AggregationQuery.Get. Both aggregations come back from one RunAggregationQuery.
  def order_count
    DB.col('orders').where(:customer, :==, @customer).aggregate_query
      .add_count(aggregate_alias: 'orders').add_sum(:total, aggregate_alias: 'spent')
      .get.first.get('orders')
  end

  # Batch.Commit
  def clear_cart(items)
    DB.batch do |batch|
      items.each { |item| batch.delete(DB.doc("carts/#{@customer}/items/#{item[:product_id]}")) }
      batch.update(DB.doc("orders/#{@order_id}"), { status: 'placed' })
    end
  end

  def product_ref(item) = DB.doc("products/#{item[:product_id]}")
end

customers = %w[alice bob carol]
customers.each { |customer| seed(customer) }
customers.each_with_index do |customer, i|
  order_id = Checkout.new(customer).call(contend: i.zero?)
  puts "placed #{order_id} for #{customer}"
end

OpenTelemetry.tracer_provider.shutdown
