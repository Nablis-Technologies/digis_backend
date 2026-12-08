# frozen_string_literal: true

module Events
  module SeatMaps
    class UpdateDraft < Core::BaseService
      include CommandSupport

      def initialize(revision:, actor:, geometry:, idempotency_key:)
        @revision_id = revision&.id
        @actor = actor
        @raw_geometry = geometry
        @raw_idempotency_key = idempotency_key
        @operation = "update"
      end

      def call
        normalized_idempotency_key
        return missing_revision if @revision_id.blank?

        @geometry = normalized_geometry(@raw_geometry)
        return invalid_geometry unless @geometry
        ActiveRecord::Base.transaction do
          revision = Events::VenueSeatMapRevision.lock.find_by(id: @revision_id)
          return missing_revision unless revision
          return unauthorized unless can_manage_draft?(revision)

          Core::Database::AdvisoryLock.acquire!("events-venue-seat-map-update", revision.venue_id,
            idempotency_digest)
          digest = request_digest({ revision_id: revision.id, geometry: @geometry })
          key = audit_key(revision.id)
          replay = replay_result(key:, digest:)
          return replay if replay
          return conflict(:draft_required) unless revision.status == "draft"

          previous_geometry_digest = geometry_digest(revision.geometry)
          revision.update!(geometry: @geometry)
          record_audit!(
            key:, action: "events.venue_seat_map_revision.updated", revision:, digest:,
            changes: { geometry_digest: [ previous_geometry_digest, geometry_digest(@geometry) ] },
            metadata: { venue_id: revision.venue_id, version: revision.version }
          )
          success(revision)
        end
      rescue ArgumentError
        invalid_key
      rescue Core::Audit::Record::ReplayConflict
        conflict(:idempotency_conflict)
      rescue ActiveRecord::RecordInvalid => error
        invalid_record(error.record)
      end

      private

      def can_manage_draft?(revision)
        return false unless @actor
        return platform_admin? if revision.source_event_id.blank?

        event = Events::Event.find_by(id: revision.source_event_id)
        Events::AuthorizationResolver.can_manage_catalog?(@actor, event)
      end

      def geometry_digest(geometry)
        Core::KeyedDigest.digest(
          namespace: "events/venue-seat-map/geometry",
          value: ActiveSupport::JSON.encode(canonicalize(geometry))
        )
      end
    end
  end
end
