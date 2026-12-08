# frozen_string_literal: true

module Catalog
  module Inventory
    # Extends held seats through the current payment attempt's bounded settlement
    # grace. It never changes seat identity or extends committed/released rows.
    class ExtendSeats < Core::BaseService
      def initialize(reservation_group_ids:, expires_at:, at: Time.current)
        @reservation_group_ids = Array(reservation_group_ids).compact.map(&:to_s).uniq.sort
        @expires_at = expires_at.to_time.utc
        @at = at.to_time.utc
      rescue ArgumentError, NoMethodError
        @initialization_error = true
      end

      def call
        return failure(invalid_extension) if @initialization_error || @reservation_group_ids.empty? ||
          @expires_at <= @at

        ActiveRecord::Base.transaction do
          event_date_ids = Catalog::EventSeatReservation.by_group(@reservation_group_ids)
            .active.distinct.order(:event_date_id).pluck(:event_date_id)
          Events::EventDateSeatMap.lock_inventory!(event_date_ids) if event_date_ids.any?
          @reservation_group_ids.each do |group_id|
            Catalog::Inventory::ReservationGroupLock.acquire!(group_id, event_date_ids:)
          end

          reservations = Catalog::EventSeatReservation.by_group(@reservation_group_ids)
            .order(:reservation_group_id, :event_date_id, :event_seat_id).lock.to_a
          return success(reservations) if reservations.empty?
          return failure(invalid_extension) unless reservations.all?(&:held?)

          ids = reservations.select { |reservation| reservation.expires_at < @expires_at }.map(&:id)
          Catalog::EventSeatReservation.where(id: ids, status: "held").update_all(
            expires_at: @expires_at, updated_at: @at
          ) if ids.any?
          success(Catalog::EventSeatReservation.where(id: reservations.map(&:id))
            .order(:reservation_group_id, :event_date_id, :event_seat_id).to_a)
        end
      rescue ActiveRecord::RecordInvalid
        failure(invalid_extension)
      end

      private

      def invalid_extension
        Core::BusinessError.new(
          I18n.t("catalog.inventory.errors.seat_reservation_extension_invalid"),
          code: "seat_reservation_extension_invalid",
          status: :conflict
        )
      end
    end
  end
end
