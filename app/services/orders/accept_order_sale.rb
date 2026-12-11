# frozen_string_literal: true

module Orders
  # Commits the shared sale boundary after a source-specific command has
  # established provider verification or authorized cash receipt.
  class AcceptOrderSale < Core::BaseService
    class AcceptanceFailure < Core::Error
      attr_reader :business_error

      def initialize(error)
        @business_error = error.is_a?(Core::BusinessError) ? error :
          Core::BusinessError.new(error.message, code: "sale_acceptance_failed", status: :conflict)
        super(@business_error.message)
      end
    end

    def initialize(order:, payment: nil, manual_tender: nil, at: Time.current)
      @order_id = order.id
      @payment_id = payment&.id
      @manual_tender_id = manual_tender&.id
      @at = at.to_time.utc
      @invalid_source = [ payment, manual_tender ].count(&:present?) != 1
    end

    def call
      return failure(error(:sale_source_invalid)) if @invalid_source

      order_id = order_id_for_source
      return failure(error(:sale_source_invalid)) unless order_id == @order_id

      outcome = nil
      ActiveRecord::Base.transaction do
        CheckoutLock.acquire_for_order!(order_id:)
        order = Orders::Order.includes(:event).lock.find(order_id)
        event = Events::Event.lock.find(order.event_id)
        source = lock_source
        order.event = event

        if already_accepted?(source, order)
          post_accepted_sale!(source, order)
          outcome = success(source)
          next
        end

        raise AcceptanceFailure, error(:event_cancelled, status: :conflict) if event.status == "cancelled"
        raise AcceptanceFailure, error(:sale_not_pending, status: :conflict) unless order.pending_payment?
        raise AcceptanceFailure, error(:sale_source_conflict, status: :conflict) if other_source_accepted?(source)
        raise AcceptanceFailure, error(:sale_reservations_expired, status: :conflict) unless reservations_eligible?(source, order)

        accept_source!(source)
        order.update!(status: "paid", paid_at: at)
        confirm_paid_registrations!(source, order)
        commit_reservations!(order)
        commit_purchase_limits!(order)
        apply_promotion!(order)
        commit_subsidies!(order)

        fulfillment = Orders::FulfillOrder.call(order:, payment:, manual_tender:)
        raise AcceptanceFailure, fulfillment.error if fulfillment.failure?
        post_accepted_sale!(source, order)
        outcome = success(source)
      end
      outcome
    rescue AcceptanceFailure => exception
      failure(exception.business_error)
    rescue ActiveRecord::RecordInvalid => exception
      failure(
        Core::BusinessError.new(
          I18n.t("orders.payments.fulfillment.errors.fulfillment_failed"),
          code: "fulfillment_failed", status: :conflict,
          errors: exception.record.errors.to_hash
        )
      )
    rescue ActiveRecord::RecordNotFound
      failure(error(:sale_source_invalid, status: :not_found))
    end

    private

    attr_reader :order_id, :payment_id, :manual_tender_id, :at

    def payment
      @payment
    end

    def manual_tender
      @manual_tender
    end

    def order_id_for_source
      payment_id ? Orders::Payment.where(id: payment_id).pick(:order_id) :
        Orders::ManualTender.where(id: manual_tender_id).pick(:order_id)
    end

    def lock_source
      if payment_id
        @payment = Orders::Payment.lock.find(payment_id)
        raise AcceptanceFailure, error(:event_payment_required) if payment.billing_payment?
        raise AcceptanceFailure, error(:sale_source_invalid) unless payment.status == "succeeded"
      else
        @manual_tender = Orders::ManualTender.lock.find(manual_tender_id)
        raise AcceptanceFailure, error(:sale_source_invalid) unless manual_tender.status == "accepted"
      end
      payment || manual_tender
    end

    def already_accepted?(source, locked_order)
      return source.accepted_at.present? && locked_order.paid? if source.is_a?(Orders::Payment)

      locked_order.paid? && Orders::ManualTender.where(id: source.id, order_id: locked_order.id).exists?
    end

    def other_source_accepted?(source)
      accepted_payments = Orders::Payment.where(order_id:).where.not(accepted_at: nil)
      return accepted_payments.where.not(id: payment_id).exists? ||
        Orders::ManualTender.where(order_id:).exists? if source.is_a?(Orders::Payment)

      accepted_payments.exists? || Orders::ManualTender.where(order_id:).where.not(id: manual_tender_id).exists?
    end

    def reservations_eligible?(source, order)
      item_ids = Orders::OrderItem.where(order_id: order.id).pluck(:id)
      inventory = Catalog::InventoryReservation.where(order_item_id: item_ids).to_a
      venue = Catalog::VenueCapacityReservation.where(order_item_id: item_ids).to_a
      seats = Catalog::EventSeatReservation.where(order_item_id: item_ids).to_a
      return false unless seats.all? { |reservation| reservation.status == "held" && reservation.expires_at >= at }

      reservations = inventory + venue
      return true if reservations.empty?
      return reservations.all? { |reservation| reservation.status == "held" && reservation.expires_at >= at } if
        source.is_a?(Orders::ManualTender)

      reservations.all? do |reservation|
        reservation.status.in?(%w[held processing]) && source.settlement_grace_expires_at >= at &&
          reservation.expires_at >= at
      end
    end

    def accept_source!(source)
      unless source.is_a?(Orders::Payment)
        raise AcceptanceFailure, error(:sale_source_invalid) unless source.accepted_at.present?

        return
      end
      return if source.accepted_at.present?

      source.update!(accepted_at: at)
    end

    def confirm_paid_registrations!(source, order)
      items = Orders::OrderItem.includes(:gift_purchase, registration: :user)
        .where(order_id: order.id).order(:id).to_a
      items.each do |item|
        registration = item.registration
        next if item.gift_purchase || registration.nil?

        result = Ticketing::Registrations::ConfirmPaid.call(
          registration:, payment: payment, manual_tender: manual_tender, at:
        )
        raise AcceptanceFailure, result.error if result.failure?
      end
    end

    def commit_reservations!(order)
      item_ids = Orders::OrderItem.where(order_id: order.id).pluck(:id)
      group_ids = Catalog::InventoryReservation.where(order_item_id: item_ids).distinct.pluck(:reservation_group_id)
      group_ids |= Catalog::VenueCapacityReservation.where(order_item_id: item_ids).distinct.pluck(:reservation_group_id)
      group_ids |= Catalog::EventSeatReservation.where(order_item_id: item_ids).distinct.pluck(:reservation_group_id)
      group_ids.sort.each do |group_id|
        result = Catalog::Inventory::Commit.call(reservation_group_id: group_id)
        raise AcceptanceFailure, result.error if result.failure?
      end
    end

    def commit_purchase_limits!(order)
      items = Orders::OrderItem.includes(registration: :user).where(order_id: order.id).order(:id).to_a
      items.each do |item|
        registration = item.registration
        next unless registration
        next unless Ticketing::PurchaseLimitAllocation.where(
          registration_id: registration.id, status: %w[reserved committed]
        ).exists?

        result = Ticketing::PurchaseLimits::Commit.call(
          registration:, user: registration.user,
          idempotency_key: "orders-purchase-limit-#{item.id}", at:
        )
        raise AcceptanceFailure, result.error if result.failure?
      end
    end

    def apply_promotion!(order)
      redemption = Orders::PromotionRedemption.lock.find_by(order_id: order.id)
      return unless redemption
      return if redemption.applied?
      raise AcceptanceFailure, error(:promotion_reservation_invalid) unless redemption.reserved? && redemption.expires_at >= at

      redemption.update!(status: "applied", applied_at: at)
    end

    def commit_subsidies!(order)
      Commercial::SubsidyReservation.where(order_id: order.id).order(:id).lock.to_a.each do |reservation|
        result = Commercial::Subsidies::Commit.call(reservation:, at:)
        raise AcceptanceFailure, result.error if result.failure?
      end
    end

    def post_accepted_sale!(source, order)
      return if order.sales_channel == "resale"

      result = Finance::PostAcceptedSale.call(payment:, manual_tender:, at:)
      raise AcceptanceFailure, result.error if result.failure?
    end

    def error(key, status: :conflict)
      Core::BusinessError.new(
        I18n.t("orders.payments.fulfillment.errors.#{key}"), code: key.to_s, status:
      )
    end
  end
end
