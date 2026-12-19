require 'rails_helper'

RSpec.describe 'POST /orders', type: :request do
  let(:product) { Product.create!(name: 'Notebook', unit_price_cents: 1250) }
  let(:key) { SecureRandom.uuid }

  def submit_order(body, idempotency_key: key, content_type: 'application/json')
    headers = { 'CONTENT_TYPE' => content_type }
    headers['Idempotency-Key'] = idempotency_key unless idempotency_key.nil?
    post '/orders', params: body.is_a?(String) ? body : JSON.generate(body), headers: headers
  end

  def valid_body(quantity: 2)
    { 'items' => [{ 'product_id' => product.id, 'quantity' => quantity }] }
  end

  def json_body
    JSON.parse(response.body)
  end

  def expect_error(status, code)
    expect(response).to have_http_status(status)
    expect(response.media_type).to eq('application/json')
    expect(json_body.fetch('error')).to include(
      'code' => code,
      'message' => a_string_matching(/\S/),
      'request_id' => a_string_matching(/\S/)
    )
  end

  it 'creates an order with a UUID, integer totals, and persisted price/name snapshots' do
    second_product = Product.create!(name: 'Pen', unit_price_cents: 375)
    body = { 'items' => [
      { 'product_id' => second_product.id, 'quantity' => 3 },
      { 'product_id' => product.id, 'quantity' => 2 }
    ] }

    expect { submit_order(body) }.to change(Order, :count).by(1).and change(OrderItem, :count).by(2)

    expect(response).to have_http_status(:created)
    result = json_body
    order = Order.find(result.fetch('id'))
    expect(result.fetch('id')).to match(/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/)
    expect(result.fetch('created_at')).to match(/Z\z/)
    expect(Time.iso8601(result.fetch('created_at'))).to be_within(1.second).of(order.created_at)
    expect(result).to include('currency' => 'USD', 'total_cents' => 3625)
    expected_items = [
      { 'product_id' => product.id, 'name' => 'Notebook', 'quantity' => 2, 'unit_price_cents' => 1250, 'line_total_cents' => 2500 },
      { 'product_id' => second_product.id, 'name' => 'Pen', 'quantity' => 3, 'unit_price_cents' => 375, 'line_total_cents' => 1125 }
    ].sort_by { |item| item.fetch('product_id') }
    expect(result.fetch('items')).to eq(expected_items)
    expect(order.idempotency_key).to eq(key)
    expect(order.creation_response).to eq(result)
    expect(order.order_items.order(:product_id).pluck(:product_id, :quantity, :product_name, :unit_price_cents)).to eq(
      expected_items.map { |item| item.values_at('product_id', 'quantity', 'name', 'unit_price_cents') }
    )
  end

  it 'replays the same successful response without creating more rows' do
    submit_order(valid_body)
    original = json_body

    expect { submit_order(valid_body) }.not_to change { [Order.count, OrderItem.count] }

    expect(response).to have_http_status(:created)
    expect(json_body).to eq(original)
  end

  it 'replays after the catalog name, price, and active flag change' do
    submit_order(valid_body)
    original = json_body
    product.update!(name: 'Renamed notebook', unit_price_cents: 9999, active: false)

    submit_order(valid_body)

    expect(response).to have_http_status(:created)
    expect(json_body).to eq(original)
  end

  it 'treats reordered items and JSON member order as the same intent' do
    other = Product.create!(name: 'Pen', unit_price_cents: 100)
    items = [
      { 'product_id' => product.id, 'quantity' => 2 },
      { 'product_id' => other.id, 'quantity' => 1 }
    ]
    submit_order("{\"items\":#{JSON.generate(items)}}")
    original = json_body
    reordered = items.reverse.map { |item| { 'quantity' => item.fetch('quantity'), 'product_id' => item.fetch('product_id') } }

    expect { submit_order({ 'items' => reordered }) }.not_to change(Order, :count)

    expect(response).to have_http_status(:created)
    expect(json_body).to eq(original)
  end

  it 'rejects reuse of a successful key for different valid input' do
    submit_order(valid_body(quantity: 1))
    original = json_body

    expect { submit_order(valid_body(quantity: 3)) }.not_to change { [Order.count, OrderItem.count] }

    expect_error(:conflict, 'idempotency_key_conflict')
    expect(Order.find(original.fetch('id')).creation_response).to eq(original)
  end

  it 'creates distinct orders for distinct keys with the same input' do
    submit_order(valid_body)
    first_id = json_body.fetch('id')

    expect { submit_order(valid_body, idempotency_key: SecureRandom.uuid) }.to change(Order, :count).by(1)

    expect(response).to have_http_status(:created)
    expect(json_body.fetch('id')).not_to eq(first_id)
  end

  it 'treats differently cased keys as distinct' do
    submit_order(valid_body, idempotency_key: 'case-sensitive-key')
    first_id = json_body.fetch('id')

    submit_order(valid_body, idempotency_key: 'CASE-SENSITIVE-KEY')

    expect(response).to have_http_status(:created)
    expect(json_body.fetch('id')).not_to eq(first_id)
  end

  it 'accepts a 128-character key' do
    submit_order(valid_body, idempotency_key: 'k' * 128)
    expect(response).to have_http_status(:created)
  end

  [0, 1_000_000_000].each do |price|
    it "accepts price #{price} and quantity 1000 without floating-point arithmetic" do
      product.update!(unit_price_cents: price)
      submit_order(valid_body(quantity: 1000))

      expect(response).to have_http_status(:created)
      expect(json_body.fetch('total_cents')).to eq(price * 1000)
      expect(json_body.fetch('items').first.fetch('line_total_cents')).to eq(price * 1000)
    end
  end

  it 'rejects malformed JSON without consuming the key' do
    expect { submit_order('{"items":') }.not_to change(Order, :count)
    expect_error(:bad_request, 'malformed_json')

    submit_order(valid_body)
    expect(response).to have_http_status(:created)
  end

  [nil, '', 'bad key', 'bad/key', 'k' * 129, 'clé', "bad\nkey"].each do |invalid_key|
    it "rejects invalid idempotency key #{invalid_key.inspect}" do
      expect { submit_order(valid_body, idempotency_key: invalid_key) }.not_to change(Order, :count)
      expect_error(:bad_request, 'invalid_idempotency_key')
    end
  end

  [[], nil, true, 12, 'text'].each do |envelope|
    it "rejects a non-object envelope #{envelope.inspect}" do
      submit_order(JSON.generate(envelope))
      expect_error(:bad_request, 'invalid_request')
    end
  end

  it 'rejects a missing items member' do
    submit_order({})
    expect_error(:bad_request, 'invalid_request')
  end

  it 'rejects unknown top-level fields, including caller-supplied prices or currency' do
    submit_order(valid_body.merge('total_cents' => 1, 'currency' => 'EUR'))
    expect_error(:bad_request, 'invalid_request')
  end

  it 'rejects unsupported content types' do
    submit_order(valid_body, content_type: 'text/plain')
    expect_error(:unsupported_media_type, 'unsupported_media_type')
  end

  it 'accepts application/json with a charset parameter' do
    submit_order(valid_body, content_type: 'application/json; charset=utf-8')
    expect(response).to have_http_status(:created)
  end

  it 'accepts Rails normalization of null array entries' do
    body = valid_body
    body.fetch('items').unshift(nil)

    submit_order(body)

    expect(response).to have_http_status(:created)
    expect(json_body.fetch('items').length).to eq(1)
    expect(json_body.fetch('total_cents')).to eq(2500)
  end

  [nil, {}, 'items', [], [nil], [true], [[]], [{}]].each do |items|
    it "rejects invalid items #{items.inspect}" do
      submit_order({ 'items' => items })
      expect_error(:unprocessable_content, 'validation_failed')
    end
  end

  [nil, true, false, '1', 1.0, 0, -1, 1001].each do |quantity|
    it "rejects invalid quantity #{quantity.inspect}" do
      submit_order(valid_body(quantity: quantity))
      expect_error(:unprocessable_content, 'validation_failed')
    end
  end

  [nil, true, false, '1', 1.0, 0, -1, 9_007_199_254_740_992].each do |product_id|
    it "rejects invalid product ID #{product_id.inspect}" do
      submit_order({ 'items' => [{ 'product_id' => product_id, 'quantity' => 1 }] })
      expect_error(:unprocessable_content, 'validation_failed')
    end
  end

  it 'rejects an item with a missing quantity' do
    submit_order({ 'items' => [{ 'product_id' => product.id }] })
    expect_error(:unprocessable_content, 'validation_failed')
  end

  it 'rejects unknown item fields and caller-supplied unit prices' do
    submit_order({ 'items' => [{ 'product_id' => product.id, 'quantity' => 1, 'unit_price_cents' => 1 }] })
    expect_error(:unprocessable_content, 'validation_failed')
  end

  it 'rejects duplicate product lines rather than merging them' do
    body = valid_body
    body.fetch('items') << body.fetch('items').first.dup
    submit_order(body)
    expect_error(:unprocessable_content, 'validation_failed')
  end

  it 'rejects more than 100 lines before creating an order' do
    submit_order({ 'items' => Array.new(101) { |index| { 'product_id' => index + 1, 'quantity' => 1 } } })
    expect_error(:unprocessable_content, 'validation_failed')
    expect(Order.where(idempotency_key: key)).not_to exist
  end

  it 'accepts exactly 100 distinct products' do
    products = Array.new(100) { |index| Product.create!(name: "Product #{index}", unit_price_cents: 1) }
    submit_order({ 'items' => products.map { |entry| { 'product_id' => entry.id, 'quantity' => 1 } } })

    expect(response).to have_http_status(:created)
    expect(json_body.fetch('items').size).to eq(100)
    expect(json_body.fetch('total_cents')).to eq(100)
  end

  it 'rolls back a request containing both an available and a missing product' do
    missing_id = Product.maximum(:id).to_i + 10_000
    body = valid_body
    body.fetch('items') << { 'product_id' => missing_id, 'quantity' => 1 }

    expect { submit_order(body) }.not_to change { [Order.count, OrderItem.count] }

    expect_error(:unprocessable_content, 'validation_failed')
    expect(Order.where(idempotency_key: key)).not_to exist
    submit_order(valid_body)
    expect(response).to have_http_status(:created)
  end

  it 'allows a previously failed key to succeed after a product is activated' do
    product.update!(active: false)
    submit_order(valid_body)
    expect_error(:unprocessable_content, 'validation_failed')
    expect(Order.where(idempotency_key: key)).not_to exist

    product.update!(active: true)
    submit_order(valid_body)

    expect(response).to have_http_status(:created)
  end

  it 'reports unavailable products at their submitted position rather than sorted position' do
    available = product
    missing_id = available.id + 10_000
    submit_order({ 'items' => [
      { 'product_id' => missing_id, 'quantity' => 1 },
      { 'product_id' => available.id, 'quantity' => 1 }
    ] })

    expect_error(:unprocessable_content, 'validation_failed')
    expect(json_body.fetch('error').fetch('details')).to eq([
      { 'path' => '/items/0/product_id', 'code' => 'unavailable_product' }
    ])
  end

  it 'reports unexpected failures and returns a sanitized error' do
    error = StandardError.new('Sensitive internal failure')
    allow(Order::Operation::Create).to receive(:call).and_raise(error)
    expect(Rails.error).to receive(:report).with(error)

    submit_order(valid_body)

    expect_error(:internal_server_error, 'internal_error')
    expect(response.body).not_to include('Sensitive internal failure')
  end

  [
    ['25P04', PG::TransactionTimeout, 503, 'temporarily_unavailable'],
    ['57P01', PG::AdminShutdown, 503, 'temporarily_unavailable'],
    ['42601', PG::SyntaxError, 500, 'internal_error']
  ].each do |state, pg_class, status, code|
    it "classifies a PostgreSQL #{state} result without replacing its original exception" do
      raised_error = nil
      allow(Order::Operation::Create).to receive(:call) do
        begin
          Order.transaction(requires_new: true) do
            Order.connection.execute("DO $$ BEGIN RAISE EXCEPTION USING ERRCODE = '#{state}', MESSAGE = 'Sensitive database failure'; END $$")
          end
        rescue ActiveRecord::StatementInvalid => error
          raised_error = error
          raise
        end
      end
      if status == 500
        expect(Rails.error).to receive(:report) { |error| expect(error).to equal(raised_error) }
      else
        expect(Rails.error).not_to receive(:report)
      end

      submit_order(valid_body)

      expect_error(status, code)
      expect(raised_error).to be_a(ActiveRecord::StatementInvalid)
      expect(raised_error.cause).to be_a(pg_class)
      expect(raised_error.cause.result.error_field(PG::Result::PG_DIAG_SQLSTATE)).to eq(state)
      expect(response.headers['Retry-After']).to eq(status == 503 ? '1' : nil)
      expect(response.body).not_to include('Sensitive database failure')
      expect(Order.where(idempotency_key: key)).not_to exist
    end
  end

  it 'keeps statement errors without a PostgreSQL cause as unexpected failures' do
    error = ActiveRecord::StatementInvalid.new('Sensitive statement failure')
    allow(Order::Operation::Create).to receive(:call).and_raise(error)
    expect(Rails.error).to receive(:report).with(error)

    submit_order(valid_body)

    expect_error(:internal_server_error, 'internal_error')
    expect(response.headers['Retry-After']).to be_nil
    expect(response.body).not_to include('Sensitive statement failure')
  end
end
