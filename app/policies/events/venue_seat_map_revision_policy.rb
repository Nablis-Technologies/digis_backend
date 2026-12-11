# frozen_string_literal: true

module Events
  class VenueSeatMapRevisionPolicy < Core::ApplicationPolicy
    def manage?
      record.venue_id.present? && Events::AuthorizationResolver.can_manage_catalog?(user, record.event)
    end
  end
end
