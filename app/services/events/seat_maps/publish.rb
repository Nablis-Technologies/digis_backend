# frozen_string_literal: true

module Events
  module SeatMaps
    class Publish < Core::BaseService
      include CommandSupport

      def initialize(revision:, actor:, idempotency_key:)
        @revision_id = revision&.id
        @actor = actor
        @raw_idempotency_key = idempotency_key
        @operation = "publish"
      end

      def call
        normalized_idempotency_key
        return missing_revision if @revision_id.blank?

        ActiveRecord::Base.transaction do
          revision = Events::VenueSeatMapRevision.lock.find_by(id: @revision_id)
          return missing_revision unless revision
          return unauthorized unless can_manage_draft?(revision)

          Core::Database::AdvisoryLock.acquire!("events-venue-seat-map-publish", revision.venue_id,
            idempotency_digest)
          digest = request_digest({ revision_id: revision.id })
          key = audit_key(revision.id)
          replay = replay_result(key:, digest:)
          return replay if replay
          return conflict(:already_published) unless revision.status == "draft"

          previous_status = revision.status
          revision.update!(status: "published", published_at: Time.current)
          record_audit!(
            key:, action: "events.venue_seat_map_revision.published", revision:, digest:,
            changes: { status: [ previous_status, revision.status ] },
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
    end
  end
end
