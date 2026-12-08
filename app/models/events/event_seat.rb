# frozen_string_literal: true

module Events
  class EventSeat < Events::ApplicationRecord
    self.table_name = "events_event_seats"

    STATUSES = %w[available blocked].freeze
    MAX_COORDINATE = 10_000
    FEATURE_KEYS = %w[aisle accessible].freeze

    belongs_to :event_date_seat_map, class_name: "Events::EventDateSeatMap",
               inverse_of: :event_seats
    has_many :seat_reservations, class_name: "Catalog::EventSeatReservation",
             inverse_of: :event_seat, dependent: :restrict_with_exception
    has_many :seat_assignments,
             class_name: "Ticketing::AdmissionSlotSeatAssignment",
             inverse_of: :event_seat,
             dependent: :restrict_with_exception

    validates :seat_key, :section_key, :row_label, :seat_label, presence: true
    validates :seat_key, uniqueness: { scope: :event_date_seat_map_id }
    validates :status, inclusion: { in: STATUSES }
    validates :x, :y, numericality: {
      only_integer: true,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: MAX_COORDINATE
    }
    validate :features_are_an_object
    before_validation :lock_event_date_inventory, if: :will_save_change_to_status?
    before_update :protect_persisted_identity_and_status
    before_destroy :lock_and_forbid_direct_destruction, prepend: true

    def self.ransackable_attributes(_auth_object = nil)
      %w[id event_date_seat_map_id seat_key section_key row_label seat_label x y status created_at updated_at]
    end

    def self.ransackable_associations(_auth_object = nil)
      %w[event_date_seat_map seat_reservations seat_assignments]
    end

    private

    def protect_persisted_identity_and_status
      changed = changes_to_save.keys - [ "updated_at" ]
      return if changed.empty?

      if (changed - [ "status" ]).any?
        errors.add(:base, I18n.t("events.event_seat.errors.topology_immutable"))
        throw :abort
      end
    end

    def features_are_an_object
      errors.add(:features, I18n.t("events.event_seat.errors.features_allowlist")) unless
        self.class.valid_features?(features)
    end

    def self.valid_features?(value)
      value.is_a?(Hash) && (value.keys - FEATURE_KEYS).empty? &&
        value.values.all? { |feature| feature.equal?(true) || feature.equal?(false) }
    end

    def lock_and_forbid_direct_destruction
      lock_event_date_inventory
      errors.add(:base, I18n.t("events.event_seat.errors.direct_destroy_forbidden"))
      throw :abort
    end

    def lock_event_date_inventory
      return unless self.class.connection.transaction_open?

      event_date_id = Events::EventDateSeatMap.where(id: event_date_seat_map_id).pick(:event_date_id)
      Events::EventDateSeatMap.lock_inventory!([ event_date_id ]) if event_date_id
    end
  end
end
