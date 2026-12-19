class CreateOrderItems < ActiveRecord::Migration[8.1]
  def change
    create_table :order_items do |t|
      t.references :order, type: :uuid, null: false, index: false, foreign_key: true
      t.references :product, null: false, foreign_key: true
      t.integer :quantity, null: false
      t.string :product_name, null: false
      t.bigint :unit_price_cents, null: false

      t.timestamps
    end

    add_index :order_items, [ :order_id, :product_id ], unique: true

    add_check_constraint :order_items, 'quantity BETWEEN 1 AND 1000',
      name: 'order_items_quantity_bounds'
    add_check_constraint :order_items,
      'unit_price_cents BETWEEN 0 AND 1000000000',
      name: 'order_items_unit_price_cents_bounds'
  end
end
