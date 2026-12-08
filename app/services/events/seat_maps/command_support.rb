# frozen_string_literal: true

module Events
  module SeatMaps
    module CommandSupport
      private

      def normalized_idempotency_key
        @normalized_idempotency_key ||= Core::IdempotencyKey.new(@raw_idempotency_key)
      end

      def platform_admin?
        @actor&.has_role?("SUPER_ADMIN") || @actor&.has_role?("ADMIN") || @actor&.has_role?("CORE_ADMIN")
      end

      def idempotency_digest
        @idempotency_digest ||= Core::KeyedDigest.digest(
          namespace: "events/venue-seat-map/#{@operation}/idempotency",
          value: normalized_idempotency_key.to_s
        )
      end

      def request_digest(value)
        Core::KeyedDigest.digest(
          namespace: "events/venue-seat-map/#{@operation}/request",
          value: ActiveSupport::JSON.encode(canonicalize(value))
        )
      end

      def audit_key(scope_id)
        "events-venue-seat-map-#{@operation}-#{scope_id}-#{idempotency_digest}"
      end

      def replay_result(key:, digest:)
        audit = Core::AuditLog.find_by(audit_key: key)
        return unless audit

        metadata = audit.metadata.deep_stringify_keys
        return conflict(:idempotency_conflict) unless metadata["request_digest"] == digest
        return conflict(:idempotency_conflict) unless audit.auditable_type == Events::VenueSeatMapRevision.name

        revision = Events::VenueSeatMapRevision.find_by(id: audit.auditable_id)
        return success(revision) if revision

        conflict(:idempotency_replay_missing)
      end

      def record_audit!(key:, action:, revision:, digest:, changes:, metadata: {})
        result = Core::Audit::Record.call(
          audit_key: key,
          action:,
          auditable_type: revision.class.name,
          auditable_id: revision.id,
          actor_type: @actor.class.name,
          actor_id: @actor.id,
          audited_changes: changes,
          metadata: metadata.merge(request_digest: digest)
        )
        raise result.error if result.failure?

        result.value
      end

      def conflict(key)
        failure(Core::BusinessError.new(
          I18n.t("events.venue_seat_map.errors.#{key}"),
          code: key.to_s,
          status: :conflict
        ))
      end

      def invalid_key
        failure(Core::BusinessError.new(
          I18n.t("events.venue_seat_map.errors.invalid_idempotency_key"),
          code: "invalid_idempotency_key",
          status: :bad_request
        ))
      end

      def normalized_geometry(value)
        source = value.respond_to?(:to_unsafe_h) ? value.to_unsafe_h : value
        source.deep_stringify_keys if source.is_a?(Hash)
      end

      def invalid_geometry
        failure(Core::BusinessError.new(
          I18n.t("events.venue_seat_map.errors.invalid_geometry"),
          code: "invalid_geometry",
          status: :unprocessable_entity
        ))
      end

      def invalid_record(record)
        failure(Core::BusinessError.new(
          I18n.t("events.venue_seat_map.errors.invalid"),
          code: "invalid_venue_seat_map_revision",
          status: :unprocessable_entity,
          errors: record.errors.to_hash
        ))
      end

      def unauthorized
        failure(Core::BusinessError.new(
          I18n.t("events.venue_seat_map.errors.unauthorized"),
          code: "unauthorized",
          status: :forbidden
        ))
      end

      def missing_event_date
        failure(Core::BusinessError.new(
          I18n.t("events.venue_seat_map.errors.event_date_not_found"),
          code: "event_date_not_found",
          status: :not_found
        ))
      end

      def missing_revision
        failure(Core::BusinessError.new(
          I18n.t("events.venue_seat_map.errors.revision_not_found"),
          code: "revision_not_found",
          status: :not_found
        ))
      end

      def canonicalize(value)
        case value
        when Hash
          value.stringify_keys.sort.to_h { |key, nested| [ key, canonicalize(nested) ] }
        when Array
          value.map { |nested| canonicalize(nested) }
        else
          value.respond_to?(:as_json) ? value.as_json : value
        end
      end
    end
  end
end
