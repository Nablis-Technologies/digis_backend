# frozen_string_literal: true

module Events
  class EventDate < Events::ApplicationRecord
    self.table_name = "events_event_dates"
    self.inheritance_column = nil

    STATUSES = %w[scheduled postponed cancelled completed].freeze

    belongs_to :event, class_name: "Events::Event", inverse_of: :event_dates
    belongs_to :venue, class_name: "Events::Venue", optional: true

    has_many :event_participants, class_name: "Events::EventParticipant",
             dependent: :destroy, inverse_of: :event_date
    has_one :event_stream, class_name: "Events::EventStream",
            dependent: :destroy, inverse_of: :event_date
    has_many :access_zones, class_name: "Events::AccessZone",
             dependent: :destroy, inverse_of: :event_date
    has_many :venue_capacity_reservations,
             class_name: "Catalog::VenueCapacityReservation",
             inverse_of: :event_date
    has_many :product_accesses,
             class_name: "Catalog::ProductAccess",
             inverse_of: :event_date,
             dependent: :delete_all
    has_many :refund_items,
             class_name: "Orders::RefundItem",
             inverse_of: :event_date,
             dependent: :restrict_with_exception
    has_many :event_date_seat_maps, class_name: "Events::EventDateSeatMap",
             inverse_of: :event_date,
             dependent: :destroy
    has_many :event_seat_reservations, class_name: "Catalog::EventSeatReservation",
             inverse_of: :event_date, dependent: :restrict_with_exception
    has_many :admission_slot_seat_assignments,
             class_name: "Ticketing::AdmissionSlotSeatAssignment",
             inverse_of: :event_date,
             dependent: :restrict_with_exception
    has_one :active_event_date_seat_map,
            -> { active },
            class_name: "Events::EventDateSeatMap",
            inverse_of: :event_date

    # Creation and deletion change the offline schedule. Ordinary reschedules
    # use the explicit group command and bump once per group, so updates are
    # intentionally not handled here.
    after_create :bump_schedule_version
    after_destroy :bump_schedule_version

    validates :starts_at, :ends_at, presence: true
    validates :status, presence: true, inclusion: { in: STATUSES }
    validates :held_venue_count, :issued_venue_count,
              numericality: { greater_than_or_equal_to: 0 }
    validates :source_key, uniqueness: { scope: :event_id, allow_nil: true }
    validate :ends_at_after_starts_at
    validate :doors_at_before_or_equal_starts_at
    validate :venue_counts_within_capacity

    scope :for_event, ->(event) { where(event: event) }
    scope :chronological, -> { order(:starts_at) }

    def self.ransackable_attributes(_auth_object = nil)
      %w[id event_id venue_id name doors_at starts_at ends_at status
         venue_capacity held_venue_count issued_venue_count source_key
         created_at updated_at]
    end

    def self.ransackable_associations(_auth_object = nil)
      %w[event venue admission_slot_seat_assignments]
    end

    private

    def bump_schedule_version
      Events::Schedule::BumpVersion.call(event: event)
    end

    def ends_at_after_starts_at
      return if ends_at.blank? || starts_at.blank?

       errors.add(:ends_at, I18n.t("events.event_date.errors.ends_after_starts")) if ends_at <= starts_at
    end

    def doors_at_before_or_equal_starts_at
      return if doors_at.blank? || starts_at.blank?

       errors.add(:doors_at, I18n.t("events.event_date.errors.doors_before_starts")) if doors_at > starts_at
    end

    def venue_counts_within_capacity
      return if venue_capacity.blank?

      total = (held_venue_count || 0) + (issued_venue_count || 0)
      if total > venue_capacity
         errors.add(:base, I18n.t("events.event_date.errors.venue_capacity_exceeded"))
      end
    end
  end
end
