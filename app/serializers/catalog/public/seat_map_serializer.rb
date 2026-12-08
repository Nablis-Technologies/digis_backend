# frozen_string_literal: true

module Catalog
  module Public
    class SeatMapSerializer < ActiveModel::Serializer
      type :public_seat_map

      attributes :event_date_id, :event_product_id, :map_id, :revision,
                 :shapes, :seat_count, :sections, :seats, :next_cursor, :limit

      attribute :revision do
        { id: object.revision_id, version: object.revision_version }
      end

      attribute :sections do
        object.sections.map { |section| Catalog::Public::SeatSectionSerializer.new(section).attributes }
      end

      attribute :seats do
        object.seats.map { |seat| Catalog::Public::EventSeatSerializer.new(seat).attributes }
      end
    end
  end
end
