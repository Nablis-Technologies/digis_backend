# frozen_string_literal: true

module Events
  class EventCancellationSerializer < ActiveModel::Serializer
    include Core::AttributeVisibilitySerializer

    type :event_cancellation

    attributes :id, :event_id, :initiated_by_id, :attendee_reason, :status,
               :total_payments_count, :resolved_payments_count, :failed_payments_count,
               :total_manual_tenders_count, :resolved_manual_tenders_count, :failed_manual_tenders_count,
               :initiated_at, :refunds_started_at, :completed_at, :created_at, :updated_at

    attribute :manual_tender_refund_count do
      Events::EventCancellationManualTender.where(event_cancellation_id: object.id).count
    end

    attribute :resolved_manual_tender_refund_count do
      Events::EventCancellationManualTender.where(event_cancellation_id: object.id, status: "resolved").count
    end

    attribute :manual_review_refund_count do
      Events::EventCancellationManualTender.where(event_cancellation_id: object.id, status: "manual_review").count
    end
  end
end
