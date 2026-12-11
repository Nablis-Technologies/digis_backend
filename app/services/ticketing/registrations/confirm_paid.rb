# frozen_string_literal: true

module Ticketing
  module Registrations
    # Confirms a registration only after its linked event payment is accepted.
    # Paid ticket issuance remains owned by the order-item fulfillment outbox.
    class ConfirmPaid < Core::BaseService
      def initialize(registration:, payment: nil, manual_tender: nil, at: Time.current)
        @registration_id = registration.id
        @payment_id = payment&.id
        @manual_tender_id = manual_tender&.id
        @invalid_source = [ payment, manual_tender ].count(&:present?) != 1
        @at = at.to_time.utc
      end

      def call
        Registration.transaction do
          registration = Registration.lock.find(@registration_id)
          next success(registration) if registration.confirmed?
          next failure(error(:registration_not_confirmable)) unless registration.pending_payment?
          next failure(error(:event_payment_required)) if @invalid_source
          next failure(error(:event_payment_required)) unless payment_is_for_registration?

          registration.update!(status: "confirmed", confirmed_at: @at, next_action_snapshot: nil)
          source_label = @manual_tender_id ? "manual_tender" : "payment"
          source_id = @manual_tender_id || @payment_id
          audit = Core::Audit::Record.call(
            action: @manual_tender_id ? "ticketing.registration.cash_confirmed" : "ticketing.registration.paid_confirmed",
            auditable_type: "Ticketing::Registration",
            auditable_id: registration.id,
            audited_changes: {
              status: [ "pending_payment", "confirmed" ],
              confirmed_at: @at.iso8601
            },
            metadata: { payment_id: @payment_id, manual_tender_id: @manual_tender_id,
                        source: @manual_tender_id ? "manual_cash" : "accepted_payment" },
            audit_key: "ticketing-registration-#{source_label}-confirmed-#{source_id}-#{registration.id}"
          )
          raise audit.error if audit.failure?
          success(registration)
        end
      rescue ActiveRecord::RecordInvalid => exception
        failure(error(:invalid_registration, message: exception.message))
      end

      private

      def payment_is_for_registration?
        order_id = if @payment_id
          Orders::Payment.where(id: @payment_id).pick(:order_id)
        else
          Orders::ManualTender.where(id: @manual_tender_id, status: "accepted").pick(:order_id)
        end
        return false unless order_id

        Orders::OrderItem.where(
          registration_id: @registration_id,
          order_id:
        ).exists?
      end

      def error(key, message: nil)
        Core::BusinessError.new(
          message || I18n.t("ticketing.registration_workflows.errors.#{key}"),
          code: key.to_s,
          status: :conflict
        )
      end
    end
  end
end
