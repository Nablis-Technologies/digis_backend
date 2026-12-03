# frozen_string_literal: true

module Orders
  # Re-enqueues one stale Chapa success inbox event when its original worker
  # was pruned. A deterministic outbox key caps recovery at one attempt.
  class ReconcilePaymentEventRecovery < Core::BaseService
    EVENT_TYPE = "orders.payment_event.recovery_requested"
    SUCCESS_STATUSES = %w[success succeeded paid completed].freeze
    STALE_AFTER = 5.minutes
    BATCH_LIMIT = 100

    def initialize(at: Time.current, limit: BATCH_LIMIT)
      @at = at.to_time
      @limit = limit.to_i.clamp(1, BATCH_LIMIT)
    end

    def call
      recovered = stale_event_ids.count { |event_id| recover(event_id) == :recovered }
      success(recovered)
    end

    private

    attr_reader :at, :limit

    def stale_event_ids
      Orders::PaymentEvent.where(provider: "chapa", status: %w[received processing])
        .where("orders_payment_events.updated_at <= ?", at - STALE_AFTER)
        .where(
          "LOWER(orders_payment_events.payload ->> 'status') IN (?) " \
          "OR orders_payment_events.event_type ~* ?",
          SUCCESS_STATUSES, "success|succeed|paid|completed"
        )
        .order(:updated_at, :id).limit(limit).pluck(:id)
    end

    def recover(event_id)
      Orders::PaymentEvent.transaction do
        event = Orders::PaymentEvent.where(id: event_id).lock("FOR UPDATE SKIP LOCKED").first
        next unless event && stale?(event)

        recovery_outbox = Core::OutboxEvent.find_by(
          aggregate: event, event_type: EVENT_TYPE
        )
        if recovery_outbox
          flag_exhausted_recovery!(event)
          next :exhausted
        end

        publication = Core::Outbox::Publish.call(
          topic: "orders",
          event_type: EVENT_TYPE,
          aggregate: event,
          payload: { payment_event_id: event.id, recovery_attempt: 1 },
          idempotency_key: "orders-payment-event-recovery-#{event.id}"
        )
        raise publication.error if publication.failure?

        event.update!(last_error: "automatic_recovery_requested")
        :recovered
      end
    end

    def stale?(event)
      event.provider == "chapa" && event.status.in?(%w[received processing]) &&
        event.updated_at <= at - STALE_AFTER && success_event?(event)
    end

    def success_event?(event)
      SUCCESS_STATUSES.include?(event.payload["status"].to_s.downcase) ||
        event.event_type.match?(/success|succeed|paid|completed/i)
    end

    def flag_exhausted_recovery!(event)
      return if event.last_error == "automatic_recovery_exhausted"

      event.update!(last_error: "automatic_recovery_exhausted")
      Rails.logger.error(
        "Payment event automatic recovery exhausted " \
        "payment_event_id=#{event.id} provider=#{event.provider} status=#{event.status}"
      )
    end
  end
end
