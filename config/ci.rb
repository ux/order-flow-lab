# Run using bin/ci with PostgreSQL already running.
CI.run do
  step 'Setup', 'bin/setup --skip-server'
  step 'RSpec', 'bundle exec rspec'
end
