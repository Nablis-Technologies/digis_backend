# frozen_string_literal: true

module Catalog
  class EventDateSeatingPolicy < Core::ApplicationPolicy
    def configure?
      record.venue_id.present? && Events::AuthorizationResolver.can_manage_catalog?(user, record.event)
    end
  end
end
