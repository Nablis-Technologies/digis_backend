# frozen_string_literal: true

module Catalog
  module Inventory
    class ReleaseSeats < Core::BaseService
      RELEASE_STATUSES = %w[released expired].freeze

      def initialize(reservation_group_id:, status: "released", include_committed: false,
        reservation_ids: nil, at: Time.current)
        @reservation_group_id = reservation_group_id
        @status = status.to_s
        @include_committed = include_committed == true
        @reservation_ids = reservation_ids.nil? ? nil : Array(reservation_ids).compact.map(&:to_s).uniq
        @at = at.to_time
      end

      def call
        return failure(invalid_status) unless RELEASE_STATUSES.include?(@status)

        ActiveRecord::Base.transaction do
          event_date_ids = SeatReservationLock.acquire!(@reservation_group_id)
          ReservationGroupLock.acquire!(@reservation_group_id, event_date_ids:)
          reservations = reservation_rows
          return failure(group_mismatch) if reservation_ids_mismatch?(reservations)
          return success([]) if reservations.empty?
          return success(reservations) if reservations.all? { |reservation| released_to_target?(reservation) }

          eligible, ineligible = reservations.partition { |reservation| eligible_for_release?(reservation) }
          return failure(transition_conflict) if eligible.empty? || ineligible.any?(&:active?)
          return failure(expired) if @status == "expired" && eligible.any? { |reservation| reservation.expires_at > @at }

          now = @at
          Catalog::EventSeatReservation.where(id: eligible.map(&:id))
            .update_all(status: @status, released_at: now, updated_at: now)
          success(reservation_rows)
        end
      end

      private

      def reservation_rows
        scope = Catalog::EventSeatReservation.by_group(@reservation_group_id)
        scope = scope.where(id: @reservation_ids) if @reservation_ids
        scope.order(:event_date_id, :event_seat_id).lock.to_a
      end

      def reservation_ids_mismatch?(reservations)
        @reservation_ids && reservations.map { |reservation| reservation.id.to_s }.sort != @reservation_ids.sort
      end

      def eligible_for_release?(reservation)
        reservation.held? || (@include_committed && reservation.committed?)
      end

      def released_to_target?(reservation)
        reservation.status == @status
      end

      def transition_conflict
        business_error(:seat_reservation_transition_invalid, :conflict)
      end

      def expired
        business_error(:seat_reservation_not_expired, :conflict)
      end

      def invalid_status
        business_error(:seat_reservation_status_invalid, :unprocessable_entity)
      end

      def group_mismatch
        business_error(:seat_reservation_group_mismatch, :conflict)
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
