# frozen_string_literal: true

require "json"

module Orders
  # Persists an authorized cashier's immutable cash evidence and accepts the
  # pending walk-up order atomically with inventory, fulfillment, and finance.
  class AcceptManualTender < Core::BaseService
    class Abort < Core::Error
      attr_reader :business_error

      def initialize(business_error)
        @business_error = business_error
        super(business_error.message)
      end
    end

    def initialize(order:, actor:, tendered_minor:, receipt_reference:, idempotency_key:, at: Time.current)
      @order_id = order.id
      @actor_id = actor&.id
      @tendered_minor = tendered_minor
      @receipt_reference = receipt_reference.to_s.strip.presence
      @raw_idempotency_key = idempotency_key
      @at = at.to_time.utc
    rescue ArgumentError, NoMethodError => exception
      @initialization_error = exception
    end

    def call
      return failure(error(:manual_tender_invalid, status: :bad_request)) if @initialization_error
      return failure(error(:manual_tender_forbidden, status: :forbidden)) unless actor_id
      return failure(error(:manual_tender_invalid, status: :bad_request)) unless tendered_minor.is_a?(Integer) && tendered_minor.positive?
      return failure(error(:manual_tender_invalid, status: :bad_request)) if receipt_reference.to_s.length > 120

      @idempotency_key = Core::IdempotencyKey.new(raw_idempotency_key)
      @idempotency_digest = Core::KeyedDigest.digest(
        namespace: "orders-manual-tender/#{order_id}/#{actor_id}", value: idempotency_key.to_s
      )
      @request_digest = request_digest
      result = nil
      ActiveRecord::Base.transaction do
        CheckoutLock.acquire_for_order!(order_id:)
        order = Orders::Order.includes(:event).lock.find(order_id)
        event = Events::Event.lock.find(order.event_id)
        order.event = event
        raise Abort, error(:manual_tender_forbidden, status: :forbidden) unless
          Events::AuthorizationResolver.can_accept_box_office_sale?(actor, event)

        existing = Orders::ManualTender.lock.find_by(idempotency_key_digest: idempotency_digest)
        if existing
          raise Abort, error(:idempotency_conflict, status: :conflict) unless existing.request_digest == request_digest

          result = existing
          next
        end

        validate_order!(order)
        raise Abort, error(:cash_underpayment) if tendered_minor < order.total_minor

        tender = Orders::ManualTender.create!(
          order:,
          accepted_by: actor,
          status: "accepted",
          tendered_minor:,
          amount_due_minor: order.total_minor,
          received_minor: order.total_minor,
          change_minor: tendered_minor - order.total_minor,
          currency: order.charge_currency,
          receipt_reference:,
          idempotency_key_digest: idempotency_digest,
          request_digest:,
          accepted_at: at
        )
        acceptance = Orders::AcceptOrderSale.call(order:, manual_tender: tender, at:)
        raise Abort, acceptance.error if acceptance.failure?

        audit = Core::Audit::Record.call(
          audit_key: "orders-manual-tender-accept-#{idempotency_digest}",
          action: "orders.manual_tender.accepted",
          auditable_type: tender.class.name,
          auditable_id: tender.id,
          actor_type: actor.class.name,
          actor_id: actor.id,
          audited_changes: {
            order_status: [ "pending_payment", "fulfilled" ],
            amount_due_minor: tender.amount_due_minor,
            tendered_minor: tender.tendered_minor,
            change_minor: tender.change_minor
          },
          metadata: { order_id: order.id, currency: tender.currency, request_digest: }
        )
        raise Abort, audit.error if audit.failure?
        result = tender
      end
      success(result)
    rescue Abort => exception
      failure(exception.business_error)
    rescue ArgumentError
      failure(error(:invalid_idempotency_key, status: :bad_request))
    rescue ActiveRecord::RecordNotFound
      failure(error(:sale_source_invalid, status: :not_found))
    rescue ActiveRecord::RecordInvalid => exception
      failure(error(:manual_tender_invalid, errors: exception.record.errors.to_hash))
    rescue ActiveRecord::RecordNotUnique
      replay_after_conflict
    end

    private

    attr_reader :order_id, :actor_id, :tendered_minor, :receipt_reference, :raw_idempotency_key,
                :idempotency_key, :idempotency_digest, :request_digest, :at

    def actor
      @actor ||= Core::User.find(actor_id)
    end

    def validate_order!(order)
      raise Abort, error(:sale_source_invalid, status: :conflict) unless
        order.sales_channel == "walk_up" && order.status == "pending_payment" && order.total_minor.positive?
      raise Abort, error(:sale_source_conflict, status: :conflict) if
        order.payments.exists? || Orders::ManualTender.exists?(order_id: order.id)
    end

    def request_digest
      Core::KeyedDigest.digest(
        namespace: "orders-manual-tender-request",
        value: JSON.generate(
          order_id:, actor_id:, tendered_minor:, receipt_reference:, currency: order_currency
        )
      )
    end

    def order_currency
      @order_currency ||= Orders::Order.where(id: order_id).pick(:charge_currency)
    end

    def replay_after_conflict
      existing = Orders::ManualTender.find_by(idempotency_key_digest:)
      return failure(error(:idempotency_conflict, status: :conflict)) unless existing
      return failure(error(:idempotency_conflict, status: :conflict)) unless existing.request_digest == request_digest

      success(existing)
    end

    def error(key, status: :unprocessable_entity, errors: nil)
      Core::BusinessError.new(
        I18n.t("orders.manual_tenders.errors.#{key}"), code: key.to_s, status:, errors:
      )
    end
  end
end
