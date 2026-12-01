# frozen_string_literal: true

require "test_helper"

module Orders
  class ReconcilePaymentEventRecoveryTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    test "publishes one bounded recovery request for a stale Chapa success" do
      event = payment_event(
        provider: "chapa",
        event_type: "payment.success",
        payload: { "status" => "success", "chapa_reference" => "chapa-ref" }
      )
      event.update_columns(updated_at: 10.minutes.ago)

      assert_idempotent(
        -> { ReconcilePaymentEventRecovery.call(at: Time.current) },
        counter: -> { Core::OutboxEvent.where(aggregate: event, event_type: "orders.payment_event.recovery_requested").count }
      )
      assert_equal 1, Core::OutboxEvent.where(
        aggregate: event, event_type: "orders.payment_event.recovery_requested"
      ).count
      assert_equal "received", event.reload.status

      recovery = Core::OutboxEvent.find_by!(aggregate: event, event_type: "orders.payment_event.recovery_requested")
      assert_enqueued_with(job: Orders::ProcessPaymentEventJob, args: [ event.id ]) do
        dispatched = Core::Outbox::Dispatch.call(event_id: recovery.id)
        assert dispatched.success?
      end
    end

    test "does not recover fresh, terminal, non-success, or non-Chapa events" do
      fresh = payment_event(received_at: 1.minute.ago)
      ignored = payment_event(status: "ignored")
      declined = payment_event(event_type: "payment.failed", payload: { "status" => "failed" })
      other_provider = payment_event(provider: "other")

      result = ReconcilePaymentEventRecovery.call(at: Time.current)

      assert result.success?, result.error&.message
      recovery_counts = Core::OutboxEvent.where(
        aggregate_type: "Orders::PaymentEvent",
        aggregate_id: [ fresh, ignored, declined, other_provider ].map(&:id),
        event_type: "orders.payment_event.recovery_requested"
      ).group(:aggregate_id).count
      [ fresh, ignored, declined, other_provider ].each do |event|
        assert_equal 0, recovery_counts.fetch(event.id, 0)
      end
    end

    test "marks a stale event for operator review after its one recovery is exhausted" do
      event = payment_event
      event.update_columns(updated_at: 10.minutes.ago)

      ReconcilePaymentEventRecovery.call(at: Time.current)
      event.update_columns(updated_at: 10.minutes.ago)
      result = ReconcilePaymentEventRecovery.call(at: Time.current)

      assert result.success?, result.error&.message
      assert_equal "automatic_recovery_exhausted", event.reload.last_error
      assert_equal 1, Core::OutboxEvent.where(
        aggregate: event, event_type: "orders.payment_event.recovery_requested"
      ).count
    end

    private

    def payment_event(provider: "chapa", event_type: "payment.success", status: "received",
      payload: { "status" => "success" }, received_at: 10.minutes.ago)
      Orders::PaymentEvent.create!(
        provider:,
        provider_event_id: "#{provider}-#{SecureRandom.uuid}",
        event_type:,
        status:,
        payload:,
        payload_digest: Digest::SHA256.hexdigest(SecureRandom.hex),
        received_at:
      )
    end
  end
end
