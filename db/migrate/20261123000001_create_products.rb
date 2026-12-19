class CreateProducts < ActiveRecord::Migration[8.1]
  def change
    create_table :products do |t|
      t.string :name, null: false
      t.bigint :unit_price_cents, null: false
      t.string :currency, null: false, default: 'USD', limit: 3
      t.boolean :active, null: false, default: true

      t.timestamps
    end

    add_check_constraint :products,
      'unit_price_cents BETWEEN 0 AND 1000000000',
      name: 'products_unit_price_cents_bounds'
    add_check_constraint :products, "currency = 'USD'",
      name: 'products_currency_usd'
  end
end
