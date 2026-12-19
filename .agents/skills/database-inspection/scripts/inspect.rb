require 'json'

settings = %w[
  server_version
  transaction_isolation
  lock_timeout
  statement_timeout
  idle_in_transaction_session_timeout
  transaction_timeout
]

connection = ActiveRecord::Base.connection

result = settings.to_h do |setting|
  [setting, connection.select_value("SHOW #{setting}")]
end

puts JSON.pretty_generate(result)
