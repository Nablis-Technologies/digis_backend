# frozen_string_literal: true

module Orders
  # Serializes a verified success under order → payment → reservation locks.
  # The first eligible current success commits the order; every superseded,
  # late, or losing success remains succeeded evidence and creates a full
  # reversal without reacquiring released capacity.
  class AcceptPayment < Core::BaseService
    def initialize(payment:, payment_event: nil, at: Time.current)
      @payment = payment
      @payment_event = payment_event
      @now = at.to_time.utc
    end

    def call
      return failure(payment_error(:event_payment_required, status: :unprocessable_entity)) if @payment.billing_payment?

      order_id = Orders::Payment.where(id: @payment.id).pick(:order_id)
      raise ActiveRecord::RecordNotFound unless order_id

      ActiveRecord::Base.transaction do
        CheckoutLock.acquire_for_order!(order_id:)
        order = Orders::Order.includes(:event).lock.find(order_id)
        event = Events::Event.lock.find(order.event_id)
        payment = Orders::Payment.lock.find(@payment.id)
        order.event = event
        payment.order = order

        payment.update!(status: "succeeded", succeeded_at: payment.succeeded_at || now)
        if payment.accepted?
          acceptance = Orders::AcceptOrderSale.call(order:, payment:, at: now)
          raise AcceptanceFailure, acceptance.error if acceptance.failure?
          return success(payment.reload)
        end

        reason = rejection_reason(payment, order)
        if reason
          reverse = Orders::CreatePaymentReversal.call(payment:, reason_code: reason)
          raise AcceptanceFailure, reverse.error if reverse.failure?
          return success(payment)
        end

        acceptance = Orders::AcceptOrderSale.call(order:, payment:, at: now)
        raise AcceptanceFailure, acceptance.error if acceptance.failure?

        success(payment.reload)
      end
    rescue AcceptanceFailure => error
      failure(error.business_error)
    rescue ActiveRecord::RecordInvalid => error
      failure(
        Core::BusinessError.new(
          I18n.t("orders.payments.fulfillment.errors.fulfillment_failed"),
          code: "fulfillment_failed", status: :conflict,
          errors: error.record.errors.to_hash
        )
      )
    end

    private

    def payment_error(key, status: :unprocessable_entity)
      Core::BusinessError.new(I18n.t("orders.payments.errors.#{key}"), code: key.to_s, status:)
    end

    attr_reader :payment, :payment_event, :now

    def rejection_reason(locked_payment, locked_order)
      return "superseded_attempt" if locked_payment.superseded_at.present?
      return "event_cancelled" if locked_order.event.status == "cancelled"
      return "late_payment" if locked_order.closed?
      return "duplicate_payment" if Orders::Payment.where(order_id: locked_order.id).where.not(id: locked_payment.id).where.not(accepted_at: nil).exists?
      return "duplicate_payment" unless locked_order.pending_payment?
      return "late_payment" unless reservations_eligible?(locked_payment, locked_order)

      nil
    end

    def reservations_eligible?(locked_payment, locked_order)
      item_ids = Orders::OrderItem.where(order_id: locked_order.id).pluck(:id)
      inventory = Catalog::InventoryReservation.where(order_item_id: item_ids).to_a
      venue = Catalog::VenueCapacityReservation.where(order_item_id: item_ids).to_a
      seats = Catalog::EventSeatReservation.where(order_item_id: item_ids).to_a
      reservations = inventory + venue
      return false unless seats.all? do |reservation|
        reservation.status == "held" && reservation.expires_at >= now
      end
      return true if reservations.empty?

      reservations.all? do |reservation|
        if reservation.status == "held"
          locked_payment.settlement_grace_expires_at >= now && reservation.expires_at >= now
        elsif reservation.status == "processing"
          locked_payment.settlement_grace_expires_at >= now && reservation.expires_at >= now
        else
          false
        end
      end
    end

    class AcceptanceFailure < Core::Error
      attr_reader :business_error

      def initialize(error)
        @business_error = error.is_a?(Core::BusinessError) ? error :
          Core::BusinessError.new(error.message, code: "payment_acceptance_failed", status: :conflict)
        super(@business_error.message)
      end
    end
  end
end
