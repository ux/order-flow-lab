class CreateOrders < ActiveRecord::Migration[8.1]
  def change
    create_table :orders, id: :uuid, default: -> { 'gen_random_uuid()' } do |t|
      t.string :idempotency_key, null: false, limit: 128, collation: 'C'
      t.string :request_fingerprint, null: false, limit: 64
      t.string :currency, null: false, default: 'USD', limit: 3
      t.jsonb :creation_response

      t.timestamps
    end

    add_index :orders, :idempotency_key, unique: true

    add_check_constraint :orders,
      "char_length(idempotency_key) BETWEEN 1 AND 128 AND idempotency_key !~ '[^A-Za-z0-9_-]'",
      name: 'orders_idempotency_key_format'
    add_check_constraint :orders,
      "request_fingerprint ~ '^[0-9a-f]{64}$'",
      name: 'orders_request_fingerprint_format'
    add_check_constraint :orders, "currency = 'USD'",
      name: 'orders_currency_usd'
  end
end
