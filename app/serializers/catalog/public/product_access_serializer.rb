# frozen_string_literal: true

module Catalog
  module Public
    class ProductAccessSerializer < ActiveModel::Serializer
      attributes :event_date_id, :seating_mode, :seat_map_url

      attribute :seat_map_url do
        next unless object.seating_mode == "assigned_seating"

        event_slug = instance_options.fetch(:event_slug)
        "/public/events/#{event_slug}/event_dates/#{object.event_date_id}/seating?" \
          "event_product_id=#{object.event_product_id}"
      end
    end
  end
end
