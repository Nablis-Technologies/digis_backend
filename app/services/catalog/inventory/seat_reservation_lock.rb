# frozen_string_literal: true

module Catalog
  module Inventory
    class SeatReservationLock
      def self.acquire!(reservation_group_id)
        event_date_ids = Catalog::EventSeatReservation.by_group(reservation_group_id)
          .active.distinct.order(:event_date_id).pluck(:event_date_id)
        Events::EventDateSeatMap.lock_inventory!(event_date_ids) if event_date_ids.any?
        event_date_ids
      end
    end
  end
end
