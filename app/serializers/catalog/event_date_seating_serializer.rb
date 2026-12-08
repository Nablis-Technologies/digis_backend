# frozen_string_literal: true

module Catalog
  class EventDateSeatingSerializer < ActiveModel::Serializer
    attributes :event_date_id, :seating, :product_modes

    attribute :seating do
      map = object.seat_map
      next unless map

      revision = map.venue_seat_map_revision
      {
        status: map.status,
        id: map.id,
        seat_count: map.event_seats.size,
        revision: {
          id: revision.id,
          version: revision.version
        }
      }
    end

    attribute :product_modes do
      sections = object.seat_map&.venue_seat_map_revision&.geometry&.fetch("sections", []) || []
      object.product_modes.map do |mode|
        eligible_keys = mode[:section_keys]
        {
          product_access_id: mode[:product_access_id],
          event_product_id: mode[:event_product_id],
          seating_mode: mode[:seating_mode],
          section_keys: eligible_keys,
          eligible_sections: sections.select { |section| eligible_keys.include?(section["key"]) }
        }
      end
    end
  end
end
