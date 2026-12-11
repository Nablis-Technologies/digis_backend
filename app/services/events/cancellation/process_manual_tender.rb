# frozen_string_literal: true

module Events
  module Cancellation
    # Creates cash-refund obligations for one accepted walk-up tender. No
    # provider operation is attempted; the row waits for finance evidence.
    class ProcessManualTender < Core::BaseService
      RETRY_DELAY = 15.minutes

      def initialize(cancellation:, now: Time.current)
        @cancellation_id = cancellation.id
        @now = now.to_time.utc
      end

      def call
        snapshot = claim_snapshot
        return success(nil) unless snapshot

        Orders::ManualTender.transaction do
          tender = Orders::ManualTender.lock.find(snapshot.manual_tender_id)
          create_refunds(snapshot, tender:)
          statuses = Orders::Refund.where(
            event_cancellation_id: cancellation_id, manual_tender_id: tender.id, type: "item_refund"
          ).pluck(:status)
          status = if statuses.any? { |value| value == "failed" }
            "failed"
          elsif statuses.any? { |value| value != "succeeded" }
            "manual_review"
          else
            "resolved"
          end
          finalize_snapshot(snapshot, status:, error: status == "manual_review" ? "manual_refund_requires_evidence" : nil)
        end
      rescue ActiveRecord::RecordNotFound
        failure(cancellation_error(:cancellation_failed, status: :not_found))
      rescue ActiveRecord::RecordInvalid => exception
        update_failed_snapshot(snapshot, exception.record.errors.full_messages.join(", ")) if snapshot
        success(snapshot)
      rescue Core::Error => exception
        update_failed_snapshot(snapshot, exception.code || "manual_refund_failed") if snapshot
        success(snapshot)
      end

      private

      def claim_snapshot
        Events::EventCancellationManualTender.transaction do
          candidates = Events::EventCancellationManualTender
            .where(event_cancellation_id: cancellation_id)
            .where(
              "(status = 'pending' AND (next_retry_at IS NULL OR next_retry_at <= ?)) OR " \
                "(status = 'processing' AND next_retry_at IS NOT NULL AND next_retry_at <= ?)",
              now, now
            )
            .order(:id)
            .lock("FOR UPDATE SKIP LOCKED")
          snapshot = candidates.first
          next unless snapshot

          snapshot.update!(
            status: "processing",
            attempts: snapshot.attempts + 1,
            last_error: nil,
            next_retry_at: now + RETRY_DELAY
          )
          snapshot
        end
      end

      def create_refunds(snapshot, tender:)
        order = Orders::Order.includes(order_items: :gift_purchase).find(tender.order_id)
        items = order.order_items.order(:id).to_a
        item_ids = items.map(&:id)
        tickets_by_item = Ticketing::Ticket.where(
          order_item_id: item_ids,
          status: "active",
          current_acquisition_type: Ticketing::Ticket::PAID_ACQUISITION_TYPES
        ).order(:id).to_a.group_by(&:order_item_id)
        refundable_items(items, tickets_by_item:).flat_map do |item, ticket|
          result = Orders::CreateItemRefund.call(
            manual_tender: tender,
            order_item: item,
            ticket:,
            quantity: ticket ? 1 : item.quantity,
            reason_code: "event_cancellation",
            idempotency_key: "event-cancellation-cash-refund-#{cancellation_id}-#{tender.id}-#{item.id}-#{ticket&.id || 'item'}",
            event_cancellation: Events::EventCancellation.find(cancellation_id)
          )
          raise result.error if result.failure?

          result.value
        end
      end

      def refundable_items(items, tickets_by_item:)
        items.flat_map do |item|
          if item.type_snapshot == "ticket"
            tickets = tickets_by_item.fetch(item.id, [])
            next [ [ item, nil ] ] if tickets.empty?

            tickets.map { |ticket| [ item, ticket ] }
          elsif !item.fulfilled?
            [ [ item, nil ] ]
          else
            []
          end
        end
      end

      def finalize_snapshot(snapshot, status:, error:, next_retry_at: nil)
        outcome = nil
        Events::EventCancellation.transaction do
          locked_snapshot = Events::EventCancellationManualTender.lock.find(snapshot.id)
          locked_snapshot.update!(
            status:,
            last_error: error,
            next_retry_at:,
            resolved_at: status == "resolved" ? now : nil
          )
          progress = RefreshProgress.call(
            cancellation: Events::EventCancellation.find(locked_snapshot.event_cancellation_id), at: now
          )
          raise progress.error if progress.failure?
          outcome = success(locked_snapshot)
        end
        outcome
      end

      def update_failed_snapshot(snapshot, error_code)
        finalize_snapshot(
          snapshot,
          status: "pending",
          error: error_code.to_s,
          next_retry_at: now + RETRY_DELAY
        )
      end

      attr_reader :cancellation_id, :now

      def cancellation_error(key, status: :conflict)
        Core::BusinessError.new(
          I18n.t("events.cancellation.errors.#{key}"), code: key.to_s, status:
        )
      end
    end
  end
end
