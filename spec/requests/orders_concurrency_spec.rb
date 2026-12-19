require 'rails_helper'
require 'timeout'

RSpec.describe 'Order request concurrency', type: :request do
  self.use_transactional_tests = false

  before do
    @product = Product.create!(name: 'Concurrent notebook', unit_price_cents: 1250)
    @keys = []
    @workers = []
  end

  after do
    @workers.each do |worker|
      next unless worker.alive?
      worker.kill
      worker.join(2)
    end
    orders = Order.where(idempotency_key: @keys)
    OrderItem.where(order_id: orders.select(:id)).delete_all
    orders.delete_all
    Product.where(id: @product.id).delete_all
  end

  def next_key
    SecureRandom.uuid.tap { |key| @keys << key }
  end

  def order_body(quantity = 1)
    { 'items' => [{ 'product_id' => @product.id, 'quantity' => quantity }] }
  end

  def start_request(key, body, ready:, start:, lock_timeout: nil)
    @workers << Thread.new do
      Thread.current.report_on_exception = false
      ApplicationRecord.connection_pool.with_connection do |connection|
        if lock_timeout
          previous_timeout = connection.select_value('SHOW lock_timeout')
          connection.execute("SET lock_timeout = #{connection.quote(lock_timeout)}")
        end
        ready << connection.select_value('SELECT pg_backend_pid()').to_i
        Timeout.timeout(10) { start.pop }
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.post '/orders', params: JSON.generate(body), headers: {
          'CONTENT_TYPE' => 'application/json', 'Idempotency-Key' => key
        }
        { status: session.response.status, body: JSON.parse(session.response.body), headers: session.response.headers }
      ensure
        connection.execute("SET lock_timeout = #{connection.quote(previous_timeout)}") if previous_timeout
      end
    rescue StandardError => error
      error
    end
    @workers.last
  end

  def await_lock_waiters(connection, backend_ids)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    loop do
      connection.execute('SELECT pg_stat_clear_snapshot()')
      count = connection.select_value(<<~SQL).to_i
        SELECT COUNT(*) FROM pg_stat_activity
        WHERE pid IN (#{backend_ids.join(',')}) AND wait_event_type = 'Lock'
      SQL
      return if count == backend_ids.length
      raise 'Requests did not reach PostgreSQL lock contention' if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      sleep 0.01
    end
  end

  def start_cancellation(id, ready:, start:)
    @workers << Thread.new do
      Thread.current.report_on_exception = false
      ApplicationRecord.connection_pool.with_connection do |connection|
        ready << connection.select_value('SELECT pg_backend_pid()').to_i
        Timeout.timeout(10) { start.pop }
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.post "/orders/#{id}/cancel"
        { status: session.response.status, body: session.response.parsed_body }
      end
    rescue StandardError => error
      error
    end
    @workers.last
  end

  def request_results(workers)
    workers.map do |worker|
      raise 'Concurrent request exceeded its time limit' unless worker.join(10)
      result = worker.value
      raise result if result.is_a?(Exception)
      result
    end
  end

  # Hold a conflicting table lock until both independent HTTP requests have
  # reached the database. Releasing it lets PostgreSQL arbitrate the race.
  def race_requests(requests)
    ready = Queue.new
    start = Queue.new
    workers = []
    ApplicationRecord.connection_pool.with_connection do |connection|
      connection.transaction do
        connection.execute('LOCK TABLE orders IN SHARE MODE')
        workers = requests.map { |key, body| start_request(key, body, ready: ready, start: start) }
        backend_ids = workers.map { Timeout.timeout(10) { ready.pop } }
        workers.length.times { start << true }
        await_lock_waiters(connection, backend_ids)
        raise ActiveRecord::Rollback
      end
    end
    request_results(workers)
  end

  it 'creates one order for genuinely overlapping same-key requests' do
    key = next_key
    results = race_requests([[key, order_body], [key, order_body]])

    expect(results.map { |result| result.fetch(:status) }).to eq([201, 201])
    expect(results.first.fetch(:body)).to eq(results.last.fetch(:body))
    order = Order.find_by!(idempotency_key: key)
    expect(Order.where(idempotency_key: key).count).to eq(1)
    expect(order.order_items.count).to eq(1)
    expect(order.creation_response).to eq(results.first.fetch(:body))
  end

  it 'returns one success and one conflict for overlapping different intents using the same key' do
    key = next_key
    results = race_requests([[key, order_body(1)], [key, order_body(2)]])

    expect(results.map { |result| result.fetch(:status) }.sort).to eq([201, 409])
    winner = results.find { |result| result.fetch(:status) == 201 }
    loser = results.find { |result| result.fetch(:status) == 409 }
    expect(loser.fetch(:body).fetch('error').fetch('code')).to eq('idempotency_key_conflict')
    order = Order.find_by!(idempotency_key: key)
    expect(Order.where(idempotency_key: key).count).to eq(1)
    expect(order.order_items.count).to eq(1)
    expect(order.creation_response).to eq(winner.fetch(:body))
  end

  it 'allows different keys to create independent orders for the same product' do
    keys = [next_key, next_key]
    results = race_requests(keys.map { |key| [key, order_body] })

    expect(results.map { |result| result.fetch(:status) }).to eq([201, 201])
    expect(results.map { |result| result.fetch(:body).fetch('id') }.uniq.length).to eq(2)
    expect(Order.where(idempotency_key: keys).count).to eq(2)
  end

  it 'allows a waiting request to create the order after an uncommitted claim rolls back' do
    key = next_key
    ready = Queue.new
    start = Queue.new
    worker = nil
    ApplicationRecord.connection_pool.with_connection do |connection|
      connection.transaction do
        Order.create!(idempotency_key: key, request_fingerprint: '0' * 64)
        worker = start_request(key, order_body, ready: ready, start: start)
        backend_id = Timeout.timeout(10) { ready.pop }
        start << true
        await_lock_waiters(connection, [backend_id])
        raise ActiveRecord::Rollback
      end
    end

    result = request_results([worker]).first

    expect(result.fetch(:status)).to eq(201)
    order = Order.find_by!(idempotency_key: key)
    expect(Order.where(idempotency_key: key).count).to eq(1)
    expect(order.order_items.count).to eq(1)
    expect(order.creation_response).to eq(result.fetch(:body))
  end

  it 'handles a database-configured lock timeout and permits retrying the same key afterward' do
    key = next_key
    ready = Queue.new
    start = Queue.new
    result = nil
    ApplicationRecord.connection_pool.with_connection do |connection|
      connection.transaction do
        Order.create!(idempotency_key: key, request_fingerprint: '0' * 64)
        worker = start_request(key, order_body, ready: ready, start: start, lock_timeout: '1s')
        backend_id = Timeout.timeout(10) { ready.pop }
        start << true
        await_lock_waiters(connection, [backend_id])
        result = request_results([worker]).first
        raise ActiveRecord::Rollback
      end
    end

    expect(result.fetch(:status)).to eq(503)
    expect(result.fetch(:body).fetch('error').fetch('code')).to eq('temporarily_unavailable')
    expect(result.fetch(:headers)['Retry-After']).to match(/\A[1-9]\d*\z/)
    expect(Order.where(idempotency_key: key)).not_to exist

    ready = Queue.new
    start = Queue.new
    worker = start_request(key, order_body, ready: ready, start: start)
    Timeout.timeout(10) { ready.pop }
    start << true
    expect(request_results([worker]).first.fetch(:status)).to eq(201)
  end

  it 'returns the same persisted timestamp for genuinely overlapping cancellations of the same order' do
    order = Order::Operation::Create.call(
      params: { document: order_body, idempotency_key: next_key }
    )[:order]
    ready = Queue.new
    start = Queue.new
    workers = []
    ApplicationRecord.connection_pool.with_connection do |connection|
      connection.transaction do
        connection.execute('LOCK TABLE orders IN SHARE MODE')
        workers = 2.times.map { start_cancellation(order.id, ready: ready, start: start) }
        backend_ids = workers.map { Timeout.timeout(10) { ready.pop } }
        workers.length.times { start << true }
        await_lock_waiters(connection, backend_ids)
        raise ActiveRecord::Rollback
      end
    end

    results = request_results(workers)

    expect(order.reload.cancelled_at).to be_present
    body = { 'id' => order.id, 'cancelled_at' => order.cancelled_at.utc.iso8601(6) }
    expect(results).to eq([{ status: 200, body: body }, { status: 200, body: body }])
    expect(order.order_items.count).to eq(1)
  end

  it 'preserves the first timestamp when another cancellation waits for its commit' do
    order = Order::Operation::Create.call(
      params: { document: order_body, idempotency_key: next_key }
    )[:order]
    ready = Queue.new
    start = Queue.new
    worker = nil
    timestamps = nil
    ApplicationRecord.connection_pool.with_connection do |connection|
      connection.transaction do
        Order::Operation::Cancel.call(id: order.id)
        timestamps = order.reload.attributes.slice('cancelled_at', 'updated_at')
        worker = start_cancellation(order.id, ready: ready, start: start)
        backend_id = Timeout.timeout(10) { ready.pop }
        start << true
        await_lock_waiters(connection, [backend_id])
      end
    end

    body = { 'id' => order.id, 'cancelled_at' => timestamps.fetch('cancelled_at').utc.iso8601(6) }
    expect(request_results([worker])).to eq([{ status: 200, body: body }])
    expect(order.reload.attributes.slice('cancelled_at', 'updated_at')).to eq(timestamps)
  end
end
