class Order
  module Contract
    class Create
      include ActiveModel::Model

      attr_accessor :document, :idempotency_key

      validate :valid_request

      def valid_request
        unless idempotency_key.is_a?(String) && idempotency_key.match?(/\A[A-Za-z0-9_-]{1,128}\z/)
          errors.add(:idempotency_key, 'invalid_format')
        end

        unless document.is_a?(Hash) && document.keys == ['items']
          errors.add(:document, 'invalid_fields')
          return
        end

        items = document.fetch('items')
        unless items.is_a?(Array) && items.length.between?(1, 100)
          errors.add(:items, 'out_of_range')
          return
        end

        seen = {}
        items.each_with_index do |item, index|
          unless item.is_a?(Hash) && item.keys.sort == %w[product_id quantity]
            errors.add(:"items/#{index}", 'invalid_fields')
            next
          end

          product_id, quantity = item.values_at('product_id', 'quantity')
          if !product_id.is_a?(Integer) || !product_id.between?(1, (2**53) - 1)
            errors.add(:"items/#{index}/product_id", 'out_of_range')
          elsif seen[product_id]
            errors.add(:"items/#{index}/product_id", 'duplicate_product')
          else
            seen[product_id] = true
          end
          unless quantity.is_a?(Integer) && quantity.between?(1, 1000)
            errors.add(:"items/#{index}/quantity", 'out_of_range')
          end
        end
      end
    end
  end
end
