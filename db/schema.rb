# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_11_24_000001) do
  # These are extensions that must be enabled in order to support this database
  enable_extension 'pg_catalog.plpgsql'

  create_table 'order_items', force: :cascade do |t|
    t.uuid 'order_id', null: false
    t.bigint 'product_id', null: false
    t.integer 'quantity', null: false
    t.string 'product_name', null: false
    t.bigint 'unit_price_cents', null: false
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.index ['order_id', 'product_id'], name: 'index_order_items_on_order_id_and_product_id', unique: true
    t.index ['product_id'], name: 'index_order_items_on_product_id'
    t.check_constraint 'quantity >= 1 AND quantity <= 1000', name: 'order_items_quantity_bounds'
    t.check_constraint 'unit_price_cents >= 0 AND unit_price_cents <= 1000000000', name: 'order_items_unit_price_cents_bounds'
  end

  create_table 'orders', id: :uuid, default: -> { 'gen_random_uuid()' }, force: :cascade do |t|
    t.string 'idempotency_key', limit: 128, null: false, collation: 'C'
    t.string 'request_fingerprint', limit: 64, null: false
    t.string 'currency', limit: 3, default: 'USD', null: false
    t.jsonb 'creation_response'
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.datetime 'cancelled_at'
    t.index ['idempotency_key'], name: 'index_orders_on_idempotency_key', unique: true
    t.check_constraint "char_length(idempotency_key::text) >= 1 AND char_length(idempotency_key::text) <= 128 AND idempotency_key::text !~ '[^A-Za-z0-9_-]'::text", name: 'orders_idempotency_key_format'
    t.check_constraint "currency::text = 'USD'::text", name: 'orders_currency_usd'
    t.check_constraint "request_fingerprint::text ~ '^[0-9a-f]{64}$'::text", name: 'orders_request_fingerprint_format'
  end

  create_table 'products', force: :cascade do |t|
    t.string 'name', null: false
    t.bigint 'unit_price_cents', null: false
    t.string 'currency', limit: 3, default: 'USD', null: false
    t.boolean 'active', default: true, null: false
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.check_constraint "currency::text = 'USD'::text", name: 'products_currency_usd'
    t.check_constraint 'unit_price_cents >= 0 AND unit_price_cents <= 1000000000', name: 'products_unit_price_cents_bounds'
  end

  add_foreign_key 'order_items', 'orders'
  add_foreign_key 'order_items', 'products'
end
