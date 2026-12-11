# frozen_string_literal: true

module Events
  module SeatMaps
    class CreateDraft < Core::BaseService
      include CommandSupport

      def initialize(event_date:, actor:, geometry:, idempotency_key:)
        @event_date = event_date
        @actor = actor
        @raw_geometry = geometry
        @raw_idempotency_key = idempotency_key
        @operation = "create"
      end

      def call
        normalized_idempotency_key
        event_date_id = @event_date&.id
        return missing_event_date if event_date_id.blank?

        @geometry = normalized_geometry(@raw_geometry)
        return invalid_geometry unless @geometry
        ActiveRecord::Base.transaction do
          event_date = Events::EventDate.lock.find_by(id: event_date_id)
          return missing_event_date unless event_date&.venue_id

          event = Events::Event.find(event_date.event_id)
          return unauthorized unless Events::AuthorizationResolver.can_manage_catalog?(@actor, event)

          Core::Database::AdvisoryLock.acquire!("events-venue-seat-map-create", event_date.venue_id,
            idempotency_digest)
          digest = request_digest(event_date_id:, venue_id: event_date.venue_id, geometry: @geometry)
          key = audit_key("#{event_date.venue_id}-#{event_date.id}")
          replay = replay_result(key:, digest:)
          return replay if replay

          venue = Events::Venue.lock.find(event_date.venue_id)
          revision = Events::VenueSeatMapRevision.create!(
            venue:,
            source_event: event,
            created_by: @actor,
            version: venue.venue_seat_map_revisions.maximum(:version).to_i + 1,
            status: "draft",
            geometry: @geometry
          )
          record_audit!(
            key:, action: "events.venue_seat_map_revision.created", revision:, digest:,
            changes: { version: revision.version, status: [ nil, "draft" ] },
            metadata: { event_id: event.id, event_date_id:, venue_id: venue.id }
          )
          success(revision)
        end
      rescue ArgumentError
        invalid_key
      rescue Core::Audit::Record::ReplayConflict
        conflict(:idempotency_conflict)
      rescue ActiveRecord::RecordInvalid => error
        invalid_record(error.record)
      rescue ActiveRecord::RecordNotFound
        missing_event_date
      end

      private

      def request_digest(event_date_id:, venue_id:, geometry:)
        super({ event_date_id:, venue_id:, geometry: })
      end
    end
  end
end
