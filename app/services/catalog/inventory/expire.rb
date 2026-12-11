# frozen_string_literal: true

module Catalog
  module Inventory
    # Batch expiry for timed-out reservation groups. Processes groups in
    # batches of BATCH_SIZE, acquiring the advisory lock per group so
    # concurrent workers never double-expire. Validates all rows are still
    # active and still past their expires_at before mutating counters.
    class Expire < Core::BaseService
      BATCH_SIZE = 100

      def initialize(now: Time.current)
        @now = now.to_time.utc
      end

      def call
        now = @now
        candidate_group_ids(now).each_slice(BATCH_SIZE).sum do |group_ids|
          group_ids.sum { |group_id| expire_group(group_id, now:) }
        end.then { |count| success(count) }
      rescue Core::Error => e
        failure(e)
      rescue ActiveRecord::RecordInvalid => e
        failure(Core::Error.new(e.record.errors.full_messages.join(", ")))
      end

      private

      def candidate_group_ids(now)
        inventory_groups = Catalog::InventoryReservation.active
          .where("expires_at < ?", now)
          .distinct
          .pluck(:reservation_group_id)
        venue_groups = Catalog::VenueCapacityReservation.active
          .where("expires_at < ?", now)
          .distinct
          .pluck(:reservation_group_id)
        seat_groups = Catalog::EventSeatReservation.where(status: "held")
          .where("expires_at < ?", now)
          .distinct
          .pluck(:reservation_group_id)

        (inventory_groups + venue_groups + seat_groups).uniq.sort
      end

      def expire_group(group_id, now:)
        ActiveRecord::Base.transaction do
          next 0 if protect_checkout_reservation?(group_id, now:)

          event_date_ids = SeatReservationLock.acquire!(group_id)
          group = ReservationGroupLock.acquire!(group_id, event_date_ids:)
          reservations = group.reservations
          seat_reservations = Catalog::EventSeatReservation.by_group(group_id)
            .order(:event_date_id, :event_seat_id).lock.to_a
          next 0 if reservations.empty? && seat_reservations.empty?
          next 0 if reservations.all? { |reservation| reservation.released? || reservation.expired? } &&
            seat_reservations.all? { |reservation| reservation.released? || reservation.expired? }

          if reservations.any? && !reservations.all?(&:active?)
            raise Core::Error, I18n.t(
              "catalog.inventory.errors.reservation_group_invalid_transition", target: "expired"
            )
          end
          if seat_reservations.any? && !seat_reservations.all?(&:held?)
            next 0
          end
          next 0 unless reservations.all? { |reservation| reservation.expires_at.present? && reservation.expires_at < now } &&
            seat_reservations.all? { |reservation| reservation.expires_at.present? && reservation.expires_at < now }

          inventory_quantities = inventory_quantities(group.inventory_reservations)
          venue_quantities = venue_quantities(group.venue_reservations)
          group.validate_held_counters!(inventory_quantities, venue_quantities)

          inventories = group.inventories.index_by(&:id)
          inventory_quantities.each do |inventory_id, quantity|
            inventory = inventories.fetch(inventory_id)
            inventory.update!(held_count: inventory.held_count - quantity)
          end
          dates = group.event_dates.index_by(&:id)
          venue_quantities.each do |event_date_id, quantity|
            event_date = dates.fetch(event_date_id)
            event_date.update!(held_venue_count: event_date.held_venue_count - quantity)
          end

          reservations.each do |reservation|
            reservation.update!(status: "expired", released_at: now)
          end

          seat_result = ReleaseSeats.call(reservation_group_id: group_id, status: "expired", at: now)
          raise seat_result.error if seat_result.failure?

          reservations.size + seat_reservations.size
        end
      end

      def protect_checkout_reservation?(group_id, now:)
        order_item_id = Catalog::EventSeatReservation.by_group(group_id).pick(:order_item_id) ||
          Catalog::InventoryReservation.by_group(group_id).pick(:order_item_id) ||
          Catalog::VenueCapacityReservation.by_group(group_id).pick(:order_item_id)
        return false unless order_item_id

        order_item = Orders::OrderItem.includes(:order).find_by(id: order_item_id)
        return false unless order_item

        order = order_item.order
        Orders::CheckoutLock.acquire!(buyer_user_id: order.buyer_user_id, event_id: order.event_id)
        order.lock!
        return true unless order.status.in?(%w[draft pending_payment])

        order.payments
          .where(superseded_at: nil, status: Orders::Payment::RELEASE_BLOCKING_STATUSES)
          .order(:id)
          .lock
          .any? { |payment| payment.accepted_at.present? || payment.settlement_grace_expires_at >= now }
      end

      def inventory_quantities(reservations)
        reservations.each_with_object(Hash.new(0)) do |reservation, totals|
          totals[reservation.product_inventory_id] += reservation.quantity
        end
      end

      def venue_quantities(reservations)
        reservations.each_with_object(Hash.new(0)) do |reservation, totals|
          totals[reservation.event_date_id] += reservation.quantity_people
        end
      end
    end
  end
end
