# frozen_string_literal: true

module Catalog
  module Public
    class SeatSectionSerializer < ActiveModel::Serializer
      attributes :key, :label, :seat_count, :available_count, :unavailable_count
    end
  end
end
