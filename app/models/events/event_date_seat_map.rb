# frozen_string_literal: true

module Events
  class EventDateSeatMap < Events::ApplicationRecord
    self.table_name = "events_event_date_seat_maps"

    STATUSES = %w[active archived].freeze

    belongs_to :event_date, class_name: "Events::EventDate",
               inverse_of: :event_date_seat_maps
    belongs_to :venue_seat_map_revision, class_name: "Events::VenueSeatMapRevision",
               inverse_of: :event_date_seat_maps
    has_many :event_seats, class_name: "Events::EventSeat",
             inverse_of: :event_date_seat_map,
             dependent: :restrict_with_exception

    validates :status, inclusion: { in: STATUSES }
    validates :event_date_id, uniqueness: { scope: :status }, if: -> { status == "active" }
    validate :revision_must_be_published
    validate :snapshot_state_requires_catalog_command
    before_validation :lock_inventory_for_invariant_change, if: :inventory_invariant_changed?
    before_update :protect_frozen_snapshot
    before_destroy :prevent_direct_destruction, prepend: true

    scope :active, -> { where(status: "active") }

    # Hold creation must already own the date lock and run in the same transaction.
    def freeze_inventory!(at:)
      at = self.class.type_for_attribute("seat_inventory_frozen_at").cast(at)
      raise ArgumentError, I18n.t("events.event_date_seat_map.errors.freeze_timestamp_required") unless at

      self.class.lock_inventory!([ event_date_id ])
      self.class.where(id: id, seat_inventory_frozen_at: nil).update_all(seat_inventory_frozen_at: at)
      reload
    end

    def self.lock_inventory!(event_date_ids)
      keys = event_date_ids.uniq.sort.map { |id| [ "event-date-seat-inventory", id ] }
      Core::Database::AdvisoryLock.acquire_all!(*keys)
    end

    def self.replace_snapshot!(event_date:, revision:)
      transaction(requires_new: true) do
        lock_inventory!([ event_date.id ])
        unless revision&.published?
          raise Core::Error, I18n.t("events.event_date_seat_map.errors.revision_must_be_published")
        end
        unless revision.valid?
          raise Core::Error, I18n.t("events.event_date_seat_map.errors.revision_invalid")
        end
        unless event_date.venue_id == revision.venue_id
          raise Core::Error, I18n.t("events.event_date_seat_map.errors.venue_mismatch")
        end
        existing = active.lock.find_by(event_date_id: event_date.id)
        if existing
          if existing.seat_inventory_frozen_at?
            raise Core::Error, I18n.t("events.event_date_seat_map.errors.frozen_immutable")
          end

          existing.event_seats.order(:id).lock.load
          existing.update_columns(venue_seat_map_revision_id: revision.id, updated_at: Time.current)
          existing.reload
          Events::EventSeat.where(event_date_seat_map_id: existing.id).delete_all
        else
          existing = create!(event_date:, venue_seat_map_revision: revision)
        end
        insert_revision_seats!(existing, revision)
        existing
      end
    end

    def self.insert_revision_seats!(map, revision)
      now = Time.current
      rows = revision.geometry.fetch("seats").map do |seat|
        {
          event_date_seat_map_id: map.id,
          seat_key: seat.fetch("key"),
          section_key: seat.fetch("section_key"),
          row_label: seat.fetch("row"),
          seat_label: seat.fetch("label"),
          x: seat.fetch("x"),
          y: seat.fetch("y"),
          features: seat.fetch("features", {}),
          status: "available",
          created_at: now,
          updated_at: now
        }
      end
      Events::EventSeat.insert_all!(rows) if rows.any?
    end
    private_class_method :insert_revision_seats!

    def self.archive_snapshot!(event_date:)
      transaction(requires_new: true) do
        lock_inventory!([ event_date.id ])
        existing = active.lock.find_by(event_date_id: event_date.id)
        next unless existing
        raise Core::Error, I18n.t("events.event_date_seat_map.errors.frozen_immutable") if
          existing.seat_inventory_frozen_at?

        existing.event_seats.order(:id).lock.load
        where(id: existing.id).update_all(status: "archived", updated_at: Time.current)
        existing.reload
      end
    end

    def self.ransackable_attributes(_auth_object = nil)
      %w[id event_date_id venue_seat_map_revision_id status created_at updated_at]
    end

    def self.ransackable_associations(_auth_object = nil)
      %w[event_date venue_seat_map_revision event_seats]
    end

    private

    def protect_frozen_snapshot
      changed = changes_to_save.keys - [ "updated_at" ]
      return if changed.empty?

      self.class.lock_inventory!([ event_date_id_in_database, event_date_id ].compact)
      self.class.where(id: id).lock.load
      event_seats.order(:id).lock.pluck(:id)
      return unless seat_inventory_frozen_at_in_database.present?

      errors.add(:base, I18n.t("events.event_date_seat_map.errors.frozen_immutable"))
      throw :abort
    end

    def inventory_invariant_changed?
      persisted? && (will_save_change_to_status? || will_save_change_to_event_date_id?)
    end

    def lock_inventory_for_invariant_change
      return unless self.class.connection.transaction_open?

      self.class.lock_inventory!([ event_date_id, event_date_id_in_database ].compact)
    end

    def snapshot_state_requires_catalog_command
      return if new_record?

      changed = changes_to_save.keys & %w[status event_date_id venue_seat_map_revision_id]
      return if changed.empty?

      errors.add(:base, I18n.t("events.event_date_seat_map.errors.configuration_command_required"))
    end

    def prevent_direct_destruction
      self.class.lock_inventory!([ event_date_id ].compact)
      errors.add(:base, I18n.t("events.event_date_seat_map.errors.direct_destroy_forbidden"))
      throw :abort
    end

    def revision_must_be_published
      unless venue_seat_map_revision&.published?
        errors.add(:venue_seat_map_revision, I18n.t("events.event_date_seat_map.errors.revision_must_be_published"))
      end
      return if event_date&.venue_id == venue_seat_map_revision&.venue_id

      errors.add(:venue_seat_map_revision, I18n.t("events.event_date_seat_map.errors.venue_mismatch"))
    end
  end
end
