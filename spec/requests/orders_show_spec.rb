require 'rails_helper'

RSpec.describe 'GET /orders/:id', type: :request do
  let(:order) do
    product = Product.create!(name: 'Notebook', unit_price_cents: 1250)
    document = { 'items' => [{ 'product_id' => product.id, 'quantity' => 2 }] }
    Order::Operation::Create.call(params: { document: document, idempotency_key: SecureRandom.uuid })[:order]
  end

  it 'returns the ID and a null cancellation timestamp for an active order' do
    get "/orders/#{order.id}"

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('application/json')
    expect(response.parsed_body).to eq('id' => order.id, 'cancelled_at' => nil)
  end

  it 'returns the stored cancellation timestamp in ISO 8601 format' do
    post "/orders/#{order.id}/cancel"
    get "/orders/#{order.id}"

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.keys).to contain_exactly('id', 'cancelled_at')
    expect(response.parsed_body.fetch('id')).to eq(order.id)
    expect(Time.iso8601(response.parsed_body.fetch('cancelled_at'))).to eq(order.reload.cancelled_at)
  end

  shared_examples 'an order lookup that returns 404' do
    it 'returns the existing order not found error' do
      get "/orders/#{id}"

      expect(response).to have_http_status(:not_found)
      expect(response.media_type).to eq('application/json')
      expect(response.parsed_body).to eq('error' => {
        'code' => 'order_not_found', 'message' => 'Order not found',
        'request_id' => response.headers.fetch('X-Request-Id')
      })
    end
  end

  context 'with a missing order' do
    let(:id) { SecureRandom.uuid }

    include_examples 'an order lookup that returns 404'
  end

  context 'with a malformed ID' do
    let(:id) { 'not-a-uuid' }

    include_examples 'an order lookup that returns 404'
  end

  context 'with a suffix appended to an existing ID' do
    let(:id) { "#{order.id}.json" }

    include_examples 'an order lookup that returns 404'
  end
end
