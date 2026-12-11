# frozen_string_literal: true

module Events
  # Durable cancellation work for an accepted cash tender. Unlike provider
  # payment snapshots, this row waits for explicit finance evidence.
  class EventCancellationManualTender < Events::ApplicationRecord
    self.table_name = "events_event_cancellation_manual_tenders"

    STATUSES = %w[pending processing manual_review resolved failed].freeze

    belongs_to :event_cancellation, class_name: "Events::EventCancellation",
               inverse_of: :manual_tender_snapshots
    belongs_to :manual_tender, class_name: "Orders::ManualTender", inverse_of: :cancellation_snapshots

    validates :status, inclusion: { in: STATUSES }
    validates :attempts, :lock_version, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
    validate :resolved_at_matches_status

    def self.ransackable_attributes(_auth_object = nil)
      %w[id event_cancellation_id manual_tender_id status attempts next_retry_at resolved_at last_error
         lock_version created_at updated_at]
    end

    def self.ransackable_associations(_auth_object = nil)
      %w[event_cancellation manual_tender]
    end

    private

    def resolved_at_matches_status
      return if (status == "resolved") == resolved_at.present?

      errors.add(:resolved_at, :invalid)
    end
  end
end
