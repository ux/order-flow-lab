class OrdersController < ApplicationController
  wrap_parameters false

  rescue_from StandardError, with: :unexpected_error
  rescue_from ActiveRecord::ConnectionNotEstablished, ActiveRecord::ConnectionFailed,
    ActiveRecord::LockWaitTimeout, ActiveRecord::QueryCanceled,
    ActiveRecord::Deadlocked, ActiveRecord::SerializationFailure,
    with: :temporarily_unavailable
  rescue_from ActionDispatch::Http::Parameters::ParseError, with: :malformed_json

  def create
    unless request.media_type == 'application/json'
      return render_error(status: 415, code: 'unsupported_media_type', message: 'Content-Type must be application/json')
    end

    result = Order::Operation::Create.call(
      params: { document: request.request_parameters, idempotency_key: request.headers['Idempotency-Key'] }
    )
    if result.success?
      response.set_header('Idempotency-Replayed', 'true') if result[:replayed]
      render json: result[:body], status: :created
    else
      render_error(**result[:error])
    end
  end

  def show
    order = Order.find_by(id: params[:id])
    return order_not_found unless order

    render_order(order)
  end

  def cancel
    order = Order::Operation::Cancel.call(id: params[:id])
    return order_not_found unless order

    render_order(order)
  end

  private

  def render_order(order)
    render json: { id: order.id, cancelled_at: order.cancelled_at&.utc&.iso8601(6) }
  end

  def order_not_found
    render_error(status: 404, code: 'order_not_found', message: 'Order not found')
  end

  def malformed_json(_error)
    render_error(status: 400, code: 'malformed_json', message: 'The request body must contain valid JSON')
  end

  def temporarily_unavailable(_error)
    response.set_header('Retry-After', '1')
    render_error(status: 503, code: 'temporarily_unavailable', message: 'Retry the same request')
  end

  def unexpected_error(error)
    if error.is_a?(ActiveRecord::StatementInvalid) &&
        (error.cause.is_a?(PG::TransactionTimeout) || error.cause.is_a?(PG::AdminShutdown))
      return temporarily_unavailable(error)
    end

    Rails.error.report(error)
    render_error(status: 500, code: 'internal_error', message: 'An unexpected error occurred; retry the same request')
  end

  def render_error(status:, code:, message:, details: nil)
    error = { code: code, message: message, request_id: request.request_id }
    error[:details] = details if details
    render json: { error: error }, status: status
  end
end
