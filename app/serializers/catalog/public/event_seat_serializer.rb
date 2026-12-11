# frozen_string_literal: true

module Catalog
  module Public
    class EventSeatSerializer < ActiveModel::Serializer
      type :event_seat

      attributes :id, :seat_key, :section_key, :row_label, :seat_label, :x, :y, :status, :features
    end
  end
end
