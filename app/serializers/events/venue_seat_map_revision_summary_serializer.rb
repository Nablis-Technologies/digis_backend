# frozen_string_literal: true

module Events
  class VenueSeatMapRevisionSummarySerializer < ActiveModel::Serializer
    type :venue_seat_map_revision

    attributes :id, :venue_id, :version, :status, :published_at, :created_at, :updated_at
  end
end
