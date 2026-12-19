require 'rails_helper'

RSpec.describe 'Health endpoint', type: :request do
  it 'returns HTTP 200 when the application boots' do
    get '/up'

    expect(response).to have_http_status(:ok)
  end
end
