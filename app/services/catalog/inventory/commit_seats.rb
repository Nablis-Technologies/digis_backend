# frozen_string_literal: true

module Catalog
  module Inventory
    class CommitSeats < Core::BaseService
      def initialize(reservation_group_id:, at: Time.current)
        @reservation_group_id = reservation_group_id
        @at = at.to_time
      end

      def call
        ActiveRecord::Base.transaction do
          event_date_ids = SeatReservationLock.acquire!(@reservation_group_id)
          ReservationGroupLock.acquire!(@reservation_group_id, event_date_ids:)
          reservations = reservation_rows
          return success([]) if reservations.empty?
          return success(reservations) if reservations.all?(&:committed?)
          return failure(transition_conflict) unless reservations.all?(&:held?)
          return failure(expired) unless reservations.all? { |reservation| reservation.expires_at > @at }

          now = @at
          Catalog::EventSeatReservation.by_group(@reservation_group_id).where(status: "held")
            .update_all(status: "committed", committed_at: now, updated_at: now)
          success(reservation_rows)
        end
      end

      private

      def reservation_rows
        Catalog::EventSeatReservation.by_group(@reservation_group_id).order(:event_date_id, :event_seat_id).lock.to_a
      end

      def transition_conflict
        business_error(:seat_reservation_transition_invalid, :conflict)
      end

      def expired
        business_error(:seat_reservation_expired, :conflict)
      end

      def business_error(key, status)
        Core::BusinessError.new(
          I18n.t("catalog.inventory.errors.#{key}"),
          code: key.to_s,
          status:
        )
      end
    end
  end
end
