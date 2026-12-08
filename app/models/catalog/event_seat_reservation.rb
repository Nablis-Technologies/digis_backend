# frozen_string_literal: true

module Catalog
  class EventSeatReservation < Catalog::ApplicationRecord
    self.table_name = "catalog_event_seat_reservations"

    STATUSES = %w[held committed released expired].freeze
    ACTIVE_STATUSES = %w[held committed].freeze
    TERMINAL_STATUSES = %w[released expired].freeze
    IMMUTABLE_ATTRIBUTES = %w[
      reservation_group_id order_item_id event_date_id event_seat_id product_access_id
      package_unit_number admission_position expires_at request_fingerprint
    ].freeze

    belongs_to :order_item, class_name: "Orders::OrderItem", inverse_of: :event_seat_reservations
    belongs_to :event_date, class_name: "Events::EventDate", inverse_of: :event_seat_reservations
    belongs_to :event_seat, class_name: "Events::EventSeat", inverse_of: :seat_reservations
    belongs_to :product_access, class_name: "Catalog::ProductAccess", inverse_of: :event_seat_reservations
    has_one :seat_assignment,
            class_name: "Ticketing::AdmissionSlotSeatAssignment",
            inverse_of: :event_seat_reservation,
            dependent: :restrict_with_exception

    validates :reservation_group_id, presence: true
    validates :package_unit_number, :admission_position,
              numericality: { only_integer: true, greater_than: 0 }
    validates :status, inclusion: { in: STATUSES }
    validates :expires_at, presence: true, if: :held?
    validates :committed_at, presence: true, if: :committed?
    validates :released_at, presence: true, if: :terminal?
    validates :request_fingerprint, format: { with: /\A[0-9a-f]{64}\z/ }
    validate :reservation_identity_matches, on: :create
    validate :valid_status_transition, on: :update
    before_update :prevent_identity_changes

    scope :by_group, ->(group_id) { where(reservation_group_id: group_id) }
    scope :active, -> { where(status: ACTIVE_STATUSES) }

    def held? = status == "held"
    def committed? = status == "committed"
    def released? = status == "released"
    def expired? = status == "expired"
    def active? = ACTIVE_STATUSES.include?(status)
    def terminal? = TERMINAL_STATUSES.include?(status)

    def self.ransackable_attributes(_auth_object = nil)
      %w[id reservation_group_id order_item_id event_date_id event_seat_id product_access_id
         package_unit_number admission_position status expires_at committed_at released_at created_at updated_at]
    end

    def self.ransackable_associations(_auth_object = nil)
      %w[order_item event_date event_seat product_access seat_assignment]
    end

    private

    def reservation_identity_matches
      errors.add(:reservation_group_id, :invalid) unless reservation_group_id == order_item_id
      validate_seat_date
      validate_product_access
      validate_slot
    end

    def validate_seat_date
      return if event_seat_id.blank? || event_date_id.blank?

      seat_date_id = Events::EventDateSeatMap.joins(:event_seats)
        .where(events_event_seats: { id: event_seat_id })
        .pick(:event_date_id)
      errors.add(:event_seat, :invalid) unless seat_date_id.to_s == event_date_id.to_s
    end

    def validate_product_access
      return if product_access_id.blank? || order_item_id.blank? || event_date_id.blank?

      access = Catalog::ProductAccess.joins(:event_product)
        .where(id: product_access_id)
        .pick(:event_date_id, :event_product_id, :type, :seating_mode)
      valid = access && access[0].to_s == event_date_id.to_s &&
        access[1].to_s == Orders::OrderItem.where(id: order_item_id).pick(:event_product_id).to_s &&
        access[2] == "venue" && access[3] == "assigned_seating"
      errors.add(:product_access, :invalid) unless valid
    end

    def validate_slot
      return if order_item_id.blank? || package_unit_number.blank? || admission_position.blank?

      quantity, admissions = Orders::OrderItem.where(id: order_item_id)
        .pick(:quantity, :admissions_per_unit_snapshot)
      return unless quantity && admissions

      errors.add(:package_unit_number, :invalid) if package_unit_number > quantity
      errors.add(:admission_position, :invalid) if admission_position > admissions
    end

    def valid_status_transition
      previous = status_in_database
      valid = case previous
      when "held" then %w[committed released expired].include?(status)
      when "committed" then status == "released"
      else false
      end
      errors.add(:status, :invalid) unless valid
    end

    def prevent_identity_changes
      changed = changes_to_save.keys & IMMUTABLE_ATTRIBUTES
      return if changed.empty?

      errors.add(:base, I18n.t("catalog.event_seat_reservation.errors.identity_immutable"))
      throw :abort
    end
  end
end
