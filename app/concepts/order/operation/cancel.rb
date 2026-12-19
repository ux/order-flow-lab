class Order
  module Operation
    class Cancel
      def self.call(id:)
        order = Order.where(id: id)
        now = Time.current
        order.where(cancelled_at: nil).update_all(cancelled_at: now, updated_at: now)
        order.take
      end
    end
  end
end
