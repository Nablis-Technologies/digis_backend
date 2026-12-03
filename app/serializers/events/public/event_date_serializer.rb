# frozen_string_literal: true

module Events
  module Public
    # Schedule projection with a deliberately small venue summary.
    class EventDateSerializer < ActiveModel::Serializer
      attributes :id, :name, :doors_at, :starts_at, :ends_at, :status, :venue, :series_id, :attendance_format

      def series_id
        match = object.source_key.to_s.match(/\Arecurrence-([0-9a-f-]{36})-\d+\z/i)
        match&.captures&.first
      end

      def venue
        return unless object.venue

        Events::Public::VenueSummarySerializer.new(object.venue).attributes
      end

      def attendance_format
        has_venue = object.venue.present?
        has_stream = object.has_attribute?(:has_event_stream) && object[:has_event_stream]
        return "hybrid" if has_venue && has_stream
        return "in_person" if has_venue
        return "online" if has_stream

        "unspecified"
      end
    end
  end
end
