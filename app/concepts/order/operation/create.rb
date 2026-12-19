require 'digest'

class Order
  module Operation
    class Create
      Result = Data.define(:successful, :values) do
        def success?
          successful
        end

        def failure?
          !success?
        end

        def [](key)
          values[key]
        end
      end

      def self.call(params: {})
        new.call(params: params)
      end

      def call(params: {})
        params = params.stringify_keys
        contract = Order::Contract::Create.new(
          document: params['document'], idempotency_key: params['idempotency_key']
        )
        unless contract.valid?
          return Result.new(successful: false, values: { error: input_error(contract.errors.messages) })
        end

        items = contract.document.fetch('items')
        request_fingerprint = fingerprint(items)
        with_creation_transaction do
          create_or_replay(idempotency_key: contract.idempotency_key, items: items, fingerprint: request_fingerprint)
        end
      end

      private

      def create_or_replay(idempotency_key:, items:, fingerprint:)
        order, claimed = claim_order(idempotency_key, fingerprint)
        unless claimed
          if order.request_fingerprint != fingerprint
            error = { status: 409, code: 'idempotency_key_conflict', message: 'The idempotency key was used for different order items' }
            return Result.new(successful: false, values: { error: error })
          end
          raise 'Committed order has no creation response' unless order.creation_response.is_a?(Hash)

          return Result.new(successful: true, values: { order: order, body: order.creation_response, replayed: true })
        end

        products = load_products(items)
        details = unavailable_products(items, products)
        unless details.empty?
          return Result.new(successful: false, values: { error: validation_error(details) })
        end

        body = persist_order(order: order, items: items, products: products)

        Result.new(successful: true, values: { order: order, body: body })
      end

      def with_creation_transaction
        Order.with_connection do |connection|
          isolation = :read_committed
          if connection.transaction_open?
            # Savepoints inherit the outer transaction's isolation.
            outer_isolation = connection.select_value('SHOW transaction_isolation')
            unless outer_isolation == 'read committed'
              raise ActiveRecord::TransactionIsolationError, "Order creation requires READ COMMITTED, got #{outer_isolation}"
            end
            isolation = nil
          end

          result = nil
          connection.transaction(requires_new: true, isolation: isolation) do
            result = yield
            raise ActiveRecord::Rollback unless result.success?
          end
          result
        end
      end

      def input_error(messages)
        if messages.key?(:idempotency_key)
          { status: 400, code: 'invalid_idempotency_key', message: 'A valid Idempotency-Key header is required' }
        elsif messages.key?(:document)
          { status: 400, code: 'invalid_request', message: 'The request must be an object containing only items' }
        else
          details = messages.flat_map { |path, codes| codes.map { |code| { path: "/#{path}", code: code } } }
          validation_error(details)
        end
      end

      def validation_error(details)
        { status: 422, code: 'validation_failed', message: 'Order is invalid', details: details }
      end

      def fingerprint(items)
        Digest::SHA256.hexdigest(
          JSON.generate(['POST /orders:v1', items.map { |item| item.values_at('product_id', 'quantity') }.sort])
        )
      end

      def claim_order(idempotency_key, fingerprint)
        claim = Order.insert_all(
          [{ idempotency_key: idempotency_key, request_fingerprint: fingerprint }],
          unique_by: :index_orders_on_idempotency_key
        )
        # A separate READ COMMITTED statement sees the concurrent winner.
        [Order.find_by!(idempotency_key: idempotency_key), claim.any?]
      end

      def load_products(items)
        # This single statement defines the catalog snapshot; no product locks.
        Product.where(id: items.map { |item| item.fetch('product_id') }).index_by(&:id)
      end

      def unavailable_products(items, products)
        items.each_with_index.filter_map do |item, index|
          product = products[item.fetch('product_id')]
          { path: "/items/#{index}/product_id", code: 'unavailable_product' } unless product&.active?
        end
      end

      def persist_order(order:, items:, products:)
        snapshots = items.sort_by { |item| item.fetch('product_id') }.map do |item|
          product = products.fetch(item.fetch('product_id'))
          order.order_items.create!(
            product: product, quantity: item.fetch('quantity'),
            product_name: product.name, unit_price_cents: product.unit_price_cents
          )
        end
        body = creation_response(order, snapshots)
        order.update!(creation_response: body)
        body
      end

      def creation_response(order, snapshots)
        response_items = snapshots.map do |snapshot|
          {
            'product_id' => snapshot.product_id, 'name' => snapshot.product_name,
            'quantity' => snapshot.quantity, 'unit_price_cents' => snapshot.unit_price_cents,
            'line_total_cents' => snapshot.quantity * snapshot.unit_price_cents
          }
        end
        {
          'id' => order.id, 'currency' => order.currency, 'items' => response_items,
          'total_cents' => response_items.sum { |item| item.fetch('line_total_cents') },
          'created_at' => order.created_at.utc.iso8601(6)
        }
      end
    end
  end
end
