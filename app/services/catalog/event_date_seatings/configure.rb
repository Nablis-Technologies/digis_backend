# frozen_string_literal: true

module Catalog
  module EventDateSeatings
    class Configure < Core::BaseService
      include CommandSupport

      ProductMode = Data.define(:product_access_id, :seating_mode, :section_keys)
      Snapshot = Data.define(:event_date_id, :seat_map, :product_modes) do
        def read_attribute_for_serialization(attribute)
          public_send(attribute)
        end
      end
      MODES = Catalog::ProductAccess::SEATING_MODES
      MODE_KEYS = %w[product_access_id seating_mode section_keys].freeze

      def initialize(event_date:, revision:, product_modes:, actor:, idempotency_key:)
        @event_date_id = event_date&.id
        @revision = revision
        @actor = actor
        @raw_product_modes = product_modes
        @raw_idempotency_key = idempotency_key
      end

      def call
        @idempotency_key = begin
          Core::IdempotencyKey.new(@raw_idempotency_key).to_s
        rescue ArgumentError
          return failure(invalid_idempotency_key)
        end
        @product_modes, input_error = normalize_product_modes
        return failure(input_error) if input_error
        return failure(not_found) if @event_date_id.blank?

        ActiveRecord::Base.transaction do
          event_date_hint = Events::EventDate.find_by(id: @event_date_id)
          return failure(not_found) unless event_date_hint

          requested_access_ids = @product_modes.map(&:product_access_id)
          access_scope = ticket_venue_accesses(@event_date_id)
          initial_product_ids = access_scope.pluck(:event_product_id)
          requested_product_ids = Catalog::ProductAccess.where(id: requested_access_ids).pluck(:event_product_id)
          Catalog::ProductSeatingLock.acquire!(product_ids: initial_product_ids + requested_product_ids)
          Events::EventDateSeatMap.lock_inventory!([ @event_date_id ])

          event_date = Events::EventDate.includes(:event, :venue).lock.find_by(id: @event_date_id)
          return failure(not_found) unless event_date
          return failure(unauthorized) unless Events::AuthorizationResolver.can_manage_catalog?(@actor, event_date.event)

          accesses = ticket_venue_accesses(@event_date_id).includes(:event_product).order(:id).lock.to_a
          active_map = Events::EventDateSeatMap.active.lock.find_by(event_date_id: @event_date_id)
          lock_seats(active_map)

          digest = request_digest(event_date_id: @event_date_id, revision_id: revision_id,
                                  product_modes: normalized_modes_payload)
          key = audit_key
          replay = replay_result(key:, digest:, event_date:, accesses:, active_map:)
          return replay if replay

          error = validate_complete_product_mode_set(accesses)
          return failure(error) if error

          revision, error = resolve_revision(event_date)
          return failure(error) if error

          error = validate_modes_for_configuration(accesses, revision, active_map)
          return failure(error) if error

          eligibility_error = validate_section_eligibility(event_date, revision)
          return failure(eligibility_error) if eligibility_error

          desired_modes = desired_modes_payload(accesses)
          previous_modes = current_modes_payload(accesses)
          changed = configuration_changed?(active_map, revision, desired_modes, previous_modes)
          if active_map&.seat_inventory_frozen_at? && changed
            return failure(seat_inventory_frozen)
          end

          apply_map_configuration!(event_date, active_map, revision, accesses) if changed
          record_configuration!(
            event_date:, revision:, previous_revision_id: active_map&.venue_seat_map_revision_id,
            digest:, previous_modes:, desired_modes:
          )

          final_map = Events::EventDateSeatMap.active.includes(:venue_seat_map_revision, :event_seats)
            .find_by(event_date_id: @event_date_id)
          final_accesses = ticket_venue_accesses(@event_date_id).order(:id).to_a
          success(build_snapshot(final_map, final_accesses))
        end
      rescue Core::Audit::Record::ReplayConflict
        failure(idempotency_conflict)
      rescue ActiveRecord::RecordInvalid => error
        failure(invalid_record(error.record))
      rescue Core::Error => error
        failure(storage_error(error))
    end

      private

      def normalize_product_modes
        return [ nil, invalid(:product_modes) ] unless @raw_product_modes.is_a?(Array)

        rows = @raw_product_modes.map do |raw|
          source = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h
          attributes = source.stringify_keys
          return [ nil, invalid(:product_mode) ] unless attributes.keys.sort == MODE_KEYS.sort

          id = attributes["product_access_id"].to_s
          mode = attributes["seating_mode"].to_s
          section_keys = attributes["section_keys"]
          return [ nil, invalid(:product_mode) ] if id.blank? || !MODES.include?(mode) || !section_keys.is_a?(Array)
          return [ nil, invalid(:product_mode) ] unless section_keys.all? { |key| key.is_a?(String) && key.present? }

          section_keys = section_keys.uniq.sort
          return [ nil, invalid(:product_mode) ] if section_keys.length != attributes["section_keys"].length
          return [ nil, invalid(:product_mode) ] if mode == "general_admission" && section_keys.any?
          return [ nil, invalid(:product_mode) ] if mode == "assigned_seating" && section_keys.empty?

          ProductMode.new(product_access_id: id, seating_mode: mode, section_keys:)
        end
        return [ nil, invalid(:duplicate_product_access) ] unless rows.map(&:product_access_id).uniq.length == rows.length

        [ rows.sort_by(&:product_access_id), nil ]
      rescue NoMethodError, TypeError
        [ nil, invalid(:product_modes) ]
      end

      def ticket_venue_accesses(event_date_id)
        Catalog::ProductAccess.joins(:event_product)
          .where(event_date_id:, type: "venue", catalog_event_products: { type: "ticket" })
          .where.not(catalog_event_products: { status: "retired" })
      end

      def validate_complete_product_mode_set(accesses)
        expected_ids = accesses.map { |access| access.id.to_s }.sort
        requested_ids = @product_modes.map(&:product_access_id).sort
        return unless expected_ids != requested_ids

        business_error(:product_mode_set_incomplete, :unprocessable_entity)
      end

      def resolve_revision(event_date)
        return [ nil, nil ] if revision_id.nil?
        return [ nil, invalid(:invalid_revision) ] unless @revision.is_a?(Events::VenueSeatMapRevision)

        revision = Events::VenueSeatMapRevision.lock.find_by(id: revision_id)
        return [ nil, invalid(:invalid_revision) ] unless revision&.published? && revision.venue_id == event_date.venue_id
        return [ nil, invalid(:invalid_revision) ] unless revision.valid?

        [ revision, nil ]
      end

      def validate_modes_for_configuration(accesses, revision, active_map)
        modes_by_id = @product_modes.index_by(&:product_access_id)
        accesses.each do |access|
          mode = modes_by_id.fetch(access.id.to_s).seating_mode
          if mode == "assigned_seating" && revision.nil?
            return business_error(:map_required, :unprocessable_entity)
          end
          if mode == "assigned_seating" && access.event_product.status == "active" &&
             access.seating_mode != "assigned_seating"
            return business_error(:assigned_mode_draft_only, :unprocessable_entity)
          end
        end
        nil
      end

      def validate_section_eligibility(event_date, revision)
        seat_sections = Array(revision&.geometry&.fetch("seats", [])).filter_map { |seat| seat["section_key"] }.uniq
        modes_by_id = @product_modes.to_h { |mode| [ mode.product_access_id, mode.seating_mode ] }
        @product_modes.each do |mode|
          return business_error(:invalid_revision, :unprocessable_entity) unless
            (mode.section_keys - seat_sections).empty?
        end

        mappings = @product_modes.flat_map do |mode|
          mode.section_keys.map do |section_key|
            Catalog::SeatSectionProduct.new(product_access_id: mode.product_access_id, section_key:)
          end
        end
        result = Catalog::SeatSectionEligibility.call(
          event_date:, mappings:, section_keys: seat_sections, seating_modes: modes_by_id
        )
        return unless result.failure?

        Core::BusinessError.new(result.error.message, code: result.error.code, status: :unprocessable_entity)
      end

      def configuration_changed?(active_map, revision, desired_modes, previous_modes)
        active_map&.venue_seat_map_revision_id != revision&.id || desired_modes != previous_modes
      end

      def apply_map_configuration!(event_date, active_map, revision, accesses)
        if revision
          if active_map.nil? || active_map.venue_seat_map_revision_id != revision.id
            Events::EventDateSeatMap.replace_snapshot!(event_date:, revision:)
          end
        end

        modes_by_id = @product_modes.index_by(&:product_access_id)
        accesses.each do |access|
          target_mode = modes_by_id.fetch(access.id.to_s).seating_mode
          access.update!(seating_mode: target_mode) if access.seating_mode != target_mode
        end

        access_ids = accesses.map(&:id)
        Catalog::SeatSectionProduct.where(product_access_id: access_ids).order(:id).lock.load
        Catalog::SeatSectionProduct.where(product_access_id: access_ids).delete_all
        now = Time.current
        mappings = @product_modes.flat_map do |mode|
          mode.section_keys.map do |section_key|
            {
              product_access_id: mode.product_access_id,
              section_key:,
              created_at: now,
              updated_at: now
            }
          end
        end
        Catalog::SeatSectionProduct.insert_all!(mappings) if mappings.any?

        Events::EventDateSeatMap.archive_snapshot!(event_date:) if revision.nil? && active_map
      end

      def replay_result(key:, digest:, event_date:, accesses:, active_map:)
        audit = Core::AuditLog.find_by(audit_key: key)
        return unless audit

        metadata = audit.metadata.deep_stringify_keys
        return failure(idempotency_conflict) unless metadata["request_digest"] == digest &&
          audit.auditable_type == "Events::EventDate" && audit.auditable_id == event_date.id

        success(build_snapshot(active_map, accesses))
      end

      def record_configuration!(event_date:, revision:, previous_revision_id:, digest:, previous_modes:, desired_modes:)
        result = Core::Audit::Record.call(
          audit_key: audit_key,
          action: "catalog.event_date_seating.configured",
          auditable_type: "Events::EventDate",
          auditable_id: event_date.id,
          actor_type: @actor.class.name,
          actor_id: @actor.id,
          audited_changes: {
            configuration_digest: [ configuration_digest(revision_id: previous_revision_id,
                                                           product_modes: previous_modes),
                                    configuration_digest(revision_id: revision&.id, product_modes: desired_modes) ]
          },
          metadata: { request_digest: digest, revision_id: revision&.id, product_mode_count: desired_modes.length }
        )
        raise result.error if result.failure?
      end

      def current_modes_payload(accesses)
        mappings = Catalog::SeatSectionProduct.where(product_access_id: accesses.map(&:id))
          .order(:product_access_id, :section_key).pluck(:product_access_id, :section_key)
          .group_by { |access_id, _key| access_id.to_s }
        accesses.map do |access|
          {
            product_access_id: access.id.to_s,
            event_product_id: access.event_product_id,
            seating_mode: access.seating_mode,
            section_keys: Array(mappings[access.id.to_s]).map(&:last).sort
          }
        end.sort_by { |mode| mode[:product_access_id] }
      end

      def normalized_modes_payload
        @product_modes.map do |mode|
          { product_access_id: mode.product_access_id, seating_mode: mode.seating_mode,
            section_keys: mode.section_keys }
        end
      end

      def desired_modes_payload(accesses)
        accesses_by_id = accesses.index_by { |access| access.id.to_s }
        @product_modes.map do |mode|
          {
            product_access_id: mode.product_access_id,
            event_product_id: accesses_by_id.fetch(mode.product_access_id).event_product_id,
            seating_mode: mode.seating_mode,
            section_keys: mode.section_keys
          }
        end
      end

      def build_snapshot(map, accesses)
        map&.association(:venue_seat_map_revision)&.load_target if map
        modes_by_id = current_modes_payload(accesses)
        Snapshot.new(event_date_id: @event_date_id, seat_map: map, product_modes: modes_by_id)
      end

      def lock_seats(map)
        map&.event_seats&.order(:id)&.lock&.load
      end

      def revision_id
        @revision&.id
      end
    end
  end
end
