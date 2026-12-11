# frozen_string_literal: true

module Catalog
  module Public
    class SeatMapQuery < Core::BaseService
      DEFAULT_LIMIT = 100
      MAX_LIMIT = 500
      UUID_PATTERN = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

      Section = Data.define(:key, :label, :seat_count, :available_count, :unavailable_count) do
        def read_attribute_for_serialization(attribute)
          public_send(attribute)
        end
      end
      Seat = Data.define(:id, :seat_key, :section_key, :row_label, :seat_label, :x, :y, :status, :features, :updated_at) do
        def read_attribute_for_serialization(attribute)
          public_send(attribute)
        end
      end
      Result = Data.define(
        :event_date_id, :event_product_id, :map_id, :revision_id, :revision_version, :shapes,
        :seat_count, :sections, :seats, :next_cursor, :limit, :etag
      ) do
        def read_attribute_for_serialization(attribute)
          public_send(attribute)
        end
      end

      def initialize(event_date:, event_product:, section_key:, cursor:, limit:, at:)
        @event_date = event_date
        @event_product = event_product
        @section_key = section_key.presence
        @cursor = cursor.presence
        @requested_limit = limit
        @at = at.to_time
      end

      def call
        return failure(unavailable) unless public_event_date? && public_ticket_product?

        access = Catalog::ProductAccess.find_by(
          event_product_id: @event_product.id,
          event_date_id: @event_date.id,
          type: "venue",
          seating_mode: "assigned_seating"
        )
        return failure(unavailable) unless access

        map = Events::EventDateSeatMap.active.includes(:venue_seat_map_revision)
          .find_by(event_date_id: @event_date.id)
        return failure(unavailable) unless map&.venue_seat_map_revision&.published?
        return failure(unavailable) unless map.venue_seat_map_revision.venue_id == @event_date.venue_id

        section_keys = Catalog::SeatSectionProduct.where(product_access_id: access.id)
          .order(:section_key).pluck(:section_key)
        return failure(unavailable) if section_keys.empty?

        sections = eligible_sections(map, section_keys)
        return failure(unavailable) if sections.empty?
        return failure(section_unavailable) if @section_key && !sections.any? { |section| section.key == @section_key }

        limit = page_limit
        return failure(invalid_limit) unless limit

        seats, next_cursor = seat_page(map, limit)
        return failure(invalid_cursor) if seats == :invalid_cursor

        seat_count = sections.sum(&:seat_count)
        success(Result.new(
          event_date_id: @event_date.id,
          event_product_id: @event_product.id,
          map_id: map.id,
          revision_id: map.venue_seat_map_revision_id,
          revision_version: map.venue_seat_map_revision.version,
          shapes: map.venue_seat_map_revision.geometry.fetch("shapes"),
          seat_count:,
          sections: @section_key ? sections.select { |section| section.key == @section_key } : sections,
          seats:,
          next_cursor:,
          limit: @section_key ? limit : nil,
          etag: etag(map, sections, seats, section_keys, limit)
        ))
      end

      private

      def public_event_date?
        @event_date&.persisted? && @event_date.venue_id.present? && @event_date.status == "scheduled" &&
          @event_date.ends_at > @at && Events::Event.publicly_visible.exists?(id: @event_date.event_id)
      end

      def public_ticket_product?
        @event_product&.persisted? && @event_product.event_id == @event_date.event_id &&
          @event_product.type == "ticket" && @event_product.status == "active"
      end

      def eligible_sections(map, section_keys)
        geometry = map.venue_seat_map_revision.geometry
        geometry_sections = geometry.fetch("sections", []).index_by { |section| section["key"] }
        seat_scope = Events::EventSeat.where(event_date_seat_map_id: map.id, section_key: section_keys)
        counts = seat_scope
          .group(:section_key, :status).count
        reserved_counts = Catalog::EventSeatReservation.active.joins(:event_seat)
          .where(events_event_seats: { event_date_seat_map_id: map.id, section_key: section_keys })
          .group("events_event_seats.section_key").count

        section_keys.filter_map do |key|
          section = geometry_sections[key]
          next unless section

          seat_count = counts.fetch([ key, "available" ], 0) + counts.fetch([ key, "blocked" ], 0)
          available_count = [ counts.fetch([ key, "available" ], 0) - reserved_counts.fetch(key, 0), 0 ].max
          Section.new(
            key:, label: section.fetch("label"), seat_count:, available_count:,
            unavailable_count: seat_count - available_count
          )
        end
      end

      def seat_page(map, limit)
        return [ [], nil ] unless @section_key
        return [ :invalid_cursor, nil ] if @cursor && !valid_cursor?(map)

        scope = Events::EventSeat.where(event_date_seat_map_id: map.id, section_key: @section_key)
        scope = scope.where("id > ?", @cursor) if @cursor
        rows = scope.order(:id).limit(limit + 1).to_a
        has_more = rows.length > limit
        rows = rows.first(limit)
        reserved_ids = Catalog::EventSeatReservation.active.where(event_seat_id: rows.map(&:id))
          .pluck(:event_seat_id).map(&:to_s).to_set
        states = rows.map do |seat|
          Seat.new(
            id: seat.id,
            seat_key: seat.seat_key,
            section_key: seat.section_key,
            row_label: seat.row_label,
            seat_label: seat.seat_label,
            x: seat.x,
            y: seat.y,
            status: seat.status == "available" && !reserved_ids.include?(seat.id.to_s) ? "available" : "unavailable",
            features: seat.features,
            updated_at: seat.updated_at
          )
        end
        [ states, has_more ? rows.last&.id : nil ]
      end

      def valid_cursor?(map)
        @cursor.match?(UUID_PATTERN) && Events::EventSeat.exists?(
          id: @cursor, event_date_seat_map_id: map.id, section_key: @section_key
        )
      end

      def page_limit
        return DEFAULT_LIMIT if @requested_limit.blank?

        value = @requested_limit.is_a?(Integer) ? @requested_limit : Integer(@requested_limit, 10)
        return unless value.positive?

        [ value, MAX_LIMIT ].min
      rescue ArgumentError, TypeError
        nil
      end

      def etag(map, sections, seats, section_keys, limit)
        state = if @section_key
          seats.map { |seat| [ seat.id, seat.status, seat.updated_at&.utc&.iso8601(6) ] }
        else
          sections.map(&:to_h)
        end
        Digest::SHA256.hexdigest(ActiveSupport::JSON.encode([
          map.id, map.venue_seat_map_revision_id, @event_product.id, section_keys, @section_key,
          @cursor, limit, state
        ]))
      end

      def unavailable
        business_error(:seat_map_unavailable, :not_found)
      end

      def section_unavailable
        business_error(:seat_section_unavailable, :not_found)
      end

      def invalid_cursor
        business_error(:invalid_seat_cursor, :unprocessable_entity)
      end

      def invalid_limit
        business_error(:invalid_seat_page_size, :unprocessable_entity)
      end

      def business_error(key, status)
        Core::BusinessError.new(
          I18n.t("catalog.public.seat_map.errors.#{key}"),
          code: key.to_s,
          status:
        )
      end
    end
  end
end
