# frozen_string_literal: true

module Events
  module Cancellation
    # Recomputes completion from both provider-payment and manual-cash refund
    # obligations; cash manual review remains unresolved until explicit proof.
    class RefreshProgress < Core::BaseService
      def initialize(cancellation:, at: Time.current)
        @cancellation_id = cancellation.id
        @at = at.to_time.utc
      end

      def call
        outcome = nil
        Events::EventCancellation.transaction do
          cancellation = Events::EventCancellation.lock.find(cancellation_id)
          payment_resolved = cancellation.payment_snapshots.where(status: "resolved").count
          payment_failed = cancellation.payment_snapshots.where(status: "failed").count
          payment_failed += cancellation.payment_snapshots.where(status: "pending").where.not(last_error: nil).count
          manual_total = cancellation.total_manual_tenders_count
          manual_snapshots_count = cancellation.manual_tender_snapshots.count
          manual_resolved = cancellation.manual_tender_snapshots.where(status: "resolved").count
          manual_failed = cancellation.manual_tender_snapshots.where(status: "failed").count
          manual_failed += cancellation.manual_tender_snapshots.where(status: "pending").where.not(last_error: nil).count
          completed = payment_resolved == cancellation.total_payments_count &&
            manual_resolved == manual_total && manual_snapshots_count == manual_total
          status = if completed
            "completed"
          elsif payment_failed.positive? || manual_failed.positive?
            "partially_failed"
          else
            "processing"
          end
          cancellation.update!(
            status:,
            resolved_payments_count: payment_resolved,
            failed_payments_count: payment_failed,
            resolved_manual_tenders_count: manual_resolved,
            failed_manual_tenders_count: manual_failed,
            completed_at: status == "completed" ? (cancellation.completed_at || at) : nil,
            refunds_started_at: cancellation.refunds_started_at || at
          )
          outcome = success(cancellation)
        end
        outcome
      rescue ActiveRecord::RecordNotFound
        failure(error(:cancellation_failed, status: :not_found))
      rescue ActiveRecord::RecordInvalid => exception
        failure(error(:cancellation_failed, errors: exception.record.errors.to_hash))
      end

      private

      attr_reader :cancellation_id, :at

      def error(key, status: :conflict, errors: nil)
        Core::BusinessError.new(
          I18n.t("events.cancellation.errors.#{key}"), code: key.to_s, status:, errors:
        )
      end
    end
  end
end
