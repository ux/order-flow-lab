require 'rails_helper'

RSpec.describe 'POST /orders/:id/cancel', type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:product) { Product.create!(name: 'Notebook', unit_price_cents: 1250) }
  let(:key) { SecureRandom.uuid }
  let(:body) { { 'items' => [{ 'product_id' => product.id, 'quantity' => 2 }] } }
  let(:order) do
    result = Order::Operation::Create.call(params: { document: body, idempotency_key: key })
    result[:order]
  end

  it 'cancels without a body, content type, or idempotency key and preserves the order data' do
    original = order.attributes.except('cancelled_at', 'updated_at')
    items = order.order_items.map(&:attributes)

    post "/orders/#{order.id}/cancel"

    expect(response).to have_http_status(:ok)
    expect(order.reload.cancelled_at).to be_present
    expect(response.parsed_body).to eq('id' => order.id, 'cancelled_at' => order.cancelled_at.utc.iso8601(6))
    expect(order.attributes.except('cancelled_at', 'updated_at')).to eq(original)
    expect(order.order_items.reload.map(&:attributes)).to eq(items)
  end

  it 'returns the original cancellation timestamp on repeat without changing either timestamp' do
    post "/orders/#{order.id}/cancel"
    timestamps = order.reload.attributes.slice('cancelled_at', 'updated_at')

    travel 1.hour do
      post "/orders/#{order.id}/cancel"
    end

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq('id' => order.id, 'cancelled_at' => timestamps.fetch('cancelled_at').utc.iso8601(6))
    expect(order.reload.attributes.slice('cancelled_at', 'updated_at')).to eq(timestamps)
  end

  [SecureRandom.uuid, 'not-a-uuid'].each do |id|
    it "returns 404 for missing or malformed ID #{id}" do
      post "/orders/#{id}/cancel"

      expect(response).to have_http_status(:not_found)
      expect(JSON.parse(response.body).fetch('error')).to include(
        'code' => 'order_not_found', 'message' => 'Order not found',
        'request_id' => a_string_matching(/\S/)
      )
    end
  end

  it 'continues replaying the original creation response after cancellation' do
    original = order.creation_response
    post "/orders/#{order.id}/cancel"

    expect do
      post '/orders', params: JSON.generate(body), headers: {
        'CONTENT_TYPE' => 'application/json', 'Idempotency-Key' => key
      }
    end.not_to change { [Order.count, OrderItem.count] }

    expect(response).to have_http_status(:created)
    expect(JSON.parse(response.body)).to eq(original)
    expect(order.reload.cancelled_at).to be_present
  end

  it 'returns a retryable 503 for transient database failures' do
    allow(Order::Operation::Cancel).to receive(:call).and_raise(ActiveRecord::LockWaitTimeout)

    post "/orders/#{order.id}/cancel"

    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers['Retry-After']).to eq('1')
    expect(JSON.parse(response.body).fetch('error')).to include(
      'code' => 'temporarily_unavailable', 'message' => 'Retry the same request'
    )
  end

  it 'reports unexpected failures and returns a sanitized 500' do
    error = StandardError.new('Private cancellation failure')
    allow(Order::Operation::Cancel).to receive(:call).and_raise(error)
    expect(Rails.error).to receive(:report).with(error)

    post "/orders/#{order.id}/cancel"

    expect(response).to have_http_status(:internal_server_error)
    expect(JSON.parse(response.body).fetch('error').fetch('code')).to eq('internal_error')
    expect(response.body).not_to include(error.message)
  end
end
