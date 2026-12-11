# frozen_string_literal: true

module Catalog
  class EventSeatPolicy < Core::ApplicationPolicy
    def update?
      date_id = Events::EventDateSeatMap.where(id: record.event_date_seat_map_id).pick(:event_date_id)
      event = Events::Event.joins(:event_dates).where(events_event_dates: { id: date_id }).first
      Events::AuthorizationResolver.can_manage_catalog?(user, event)
    end
  end
end
