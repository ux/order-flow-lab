require 'rails_helper'

RSpec.describe Order::Operation::Create do
  let(:product) { Product.create!(name: 'Notebook', unit_price_cents: 1250) }
  let(:key) { SecureRandom.uuid }
  let(:input) do
    {
      params: { document: { 'items' => [{ 'product_id' => product.id, 'quantity' => 1 }] }, idempotency_key: key }
    }
  end

  it 'rejects a numeric idempotency key rather than validating its string representation' do
    input.fetch(:params)[:idempotency_key] = 123
    result = nil

    expect { result = described_class.call(**input) }.not_to change { [Order.count, OrderItem.count] }

    expect(result).to be_failure
    expect(result[:error]).to include(status: 400, code: 'invalid_idempotency_key')
  end

  it 'returns a validation failure when called without params' do
    result = described_class.call

    expect(result).to be_failure
    expect(result[:error]).to include(status: 400, code: 'invalid_idempotency_key')
  end

  it 'returns independent results when the operation instance is reused' do
    operation = described_class.new
    invalid = operation.call
    created = operation.call(**input)
    replayed = operation.call(**input)

    expect(invalid).to be_failure
    expect(invalid[:error]).to include(status: 400, code: 'invalid_idempotency_key')
    expect(invalid[:order]).to be_nil
    expect(created).to be_success
    expect(created).not_to be_failure
    expect(created[:error]).to be_nil
    expect(created[:order].idempotency_key).to eq(key)
    expect(created[:body]).to eq(created[:order].creation_response)
    expect(created[:replayed]).to be_nil
    expect(replayed).to be_success
    expect(replayed[:replayed]).to be(true)
    expect(replayed[:order].id).to eq(created[:order].id)
    expect(replayed[:body]).to eq(created[:body])
  end

  it 'validates string-keyed operation params without coercing nested values' do
    result = described_class.call(params: {
      'document' => { 'items' => [{ 'product_id' => 1, 'quantity' => '1' }] },
      'idempotency_key' => key
    })

    expect(result).to be_failure
    expect(result[:error]).to include(status: 422, details: [
      { path: '/items/0/quantity', code: 'out_of_range' }
    ])
  end

  [
    [nil, {}, 'invalid_idempotency_key', 'A valid Idempotency-Key header is required'],
    ['valid-key', {}, 'invalid_request', 'The request must be an object containing only items']
  ].each do |idempotency_key, document, code, message|
    it "prioritizes #{code} over other validation errors" do
      result = described_class.call(params: { document: document, idempotency_key: idempotency_key })

      expect(result).to be_failure
      expect(result[:error]).to eq(status: 400, code: code, message: message)
      expect(result[:order]).to be_nil
    end
  end

  it 'preserves all validation error paths and codes in submitted order' do
    result = described_class.call(params: {
      document: { 'items' => [
        { 'product_id' => '1', 'quantity' => 0 },
        { 'product_id' => 1, 'quantity' => 1 },
        { 'product_id' => 1, 'quantity' => 1.0 },
        { 'product_id' => 2 }
      ] }, idempotency_key: key
    })

    expect(result).to be_failure
    expect(result[:error]).to eq(
      status: 422, code: 'validation_failed', message: 'Order is invalid', details: [
        { path: '/items/0/product_id', code: 'out_of_range' },
        { path: '/items/0/quantity', code: 'out_of_range' },
        { path: '/items/2/product_id', code: 'duplicate_product' },
        { path: '/items/2/quantity', code: 'out_of_range' },
        { path: '/items/3', code: 'invalid_fields' }
      ]
    )
    expect(result[:order]).to be_nil
  end

  it 'uses a single catalog snapshot even when the catalog changes before persistence' do
    changing_operation = Class.new(described_class) do
      private

      def load_products(items)
        super.tap do |products|
          Product.where(id: products.keys).update_all(name: 'Changed', unit_price_cents: 9999, active: false)
        end
      end
    end
    operation_input = input
    catalog_reads = []
    subscriber = lambda do |_name, _start, _finish, _id, payload|
      catalog_reads << payload.fetch(:sql) if payload.fetch(:sql).match?(/SELECT.*FROM "products"/)
    end
    result = nil

    ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
      result = changing_operation.call(**operation_input)
    end

    expect(result).to be_success
    expect(result).not_to be_failure
    expect(catalog_reads.length).to eq(1)
    expect(result[:body].fetch('items')).to eq([
      { 'product_id' => product.id, 'name' => 'Notebook', 'quantity' => 1,
        'unit_price_cents' => 1250, 'line_total_cents' => 1250 }
    ])
    expect(result[:order].reload.creation_response).to eq(result[:body])
    expect(product.reload).to have_attributes(name: 'Changed', unit_price_cents: 9999, active: false)
  end

  it 'rolls back all writes when persistence raises after writing the response' do
    failing_operation = Class.new(described_class) do
      def persist_order(**options)
        super
        raise 'Simulated persistence failure'
      end
    end

    expect do
      expect { failing_operation.call(**input) }.to raise_error('Simulated persistence failure')
    end.not_to change { [Order.count, OrderItem.count] }

    expect(Order.where(idempotency_key: key)).not_to exist
  end

  context 'inside a caller-owned transaction' do
    self.use_transactional_tests = false

    let(:product) { @nested_product = Product.create!(name: 'Notebook', unit_price_cents: 1250) }

    after do
      orders = Order.where(idempotency_key: key)
      OrderItem.where(order_id: orders.select(:id)).delete_all
      orders.delete_all
      @nested_product&.destroy!
    end

    it 'does not commit an unavailable product claim with an explicit read committed caller' do
      product.update!(active: false)

      Order.transaction(isolation: :read_committed) do
        result = described_class.call(**input)

        expect(result).to be_failure
        expect(result[:error].fetch(:details)).to eq([
          { path: '/items/0/product_id', code: 'unavailable_product' }
        ])
      end

      expect(Order.where(idempotency_key: key)).not_to exist
      product.update!(active: true)
      expect(described_class.call(**input)).to be_success
    end

    it 'rolls back a late failure while a default read committed caller commits' do
      failing_operation = Class.new(described_class) do
        def create_or_replay(**options)
          result = super
          error = { status: 422, code: 'validation_failed', message: 'Late business failure' }
          Order::Operation::Create::Result.new(successful: false, values: result.values.merge(error: error))
        end
      end
      operation_input = input

      Order.transaction do
        product.update!(name: 'Renamed notebook')
        result = failing_operation.call(**operation_input)

        expect(result).to be_failure
        expect(result[:error].fetch(:message)).to eq('Late business failure')
      end

      expect(product.reload.name).to eq('Renamed notebook')
      expect(Order.where(idempotency_key: key)).not_to exist
      expect(OrderItem.where(product: product)).not_to exist
    end

    it 'rolls back a successful order when the caller rolls back' do
      operation_input = input

      Order.transaction(isolation: :read_committed) do
        expect(described_class.call(**operation_input)).to be_success
        expect(Order.find_by!(idempotency_key: key).order_items.count).to eq(1)
        raise ActiveRecord::Rollback
      end

      expect(Order.where(idempotency_key: key)).not_to exist
      expect(OrderItem.where(product: product)).not_to exist
      expect(described_class.call(**input)).to be_success
    end

    it 'rejects a caller running at repeatable read before claiming the key' do
      operation_input = input

      Order.transaction(isolation: :repeatable_read) do
        expect { described_class.call(**operation_input) }.to raise_error(
          ActiveRecord::TransactionIsolationError, 'Order creation requires READ COMMITTED, got repeatable read'
        )
        expect(Order.where(idempotency_key: key)).not_to exist
      end
    end
  end
end
