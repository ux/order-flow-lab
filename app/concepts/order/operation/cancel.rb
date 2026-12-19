class Order
  module Operation
    class Cancel
      def self.call(id:)
        order = Order.where(id: id)
        now = Time.current
        changed = order.where(cancelled_at: nil).update_all(cancelled_at: now, updated_at: now)
        changed.positive? || order.exists?
      end
    end
  end
end
