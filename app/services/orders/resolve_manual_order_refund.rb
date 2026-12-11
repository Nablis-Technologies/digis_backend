# frozen_string_literal: true

require "json"

module Orders
  # Records finance evidence that cash was returned to the original payer.
  # It never invokes a provider and only marks the refund succeeded after the
  # exact amount and currency are attested.
  class ResolveManualOrderRefund < Core::BaseService
    Result = Data.define(:refund, :replayed)
    PERMISSION = "orders.manual_order_refund.resolve"
    EVIDENCE_REFERENCE = /\A[A-Za-z0-9._:\/-]{1,120}\z/

    def initialize(refund:, actor:, amount_minor:, currency:, reason:, evidence_reference:, idempotency_key:, at: Time.current)
      @refund_id = refund.id
      @actor_id = actor&.id
      @amount_minor = amount_minor
      @currency = currency.to_s.strip.upcase
      @reason = reason.to_s.strip
      @evidence_reference = evidence_reference.to_s.strip
      @raw_idempotency_key = idempotency_key
      @at = at.to_time.utc
    rescue ArgumentError, NoMethodError => exception
      @initialization_error = exception
    end

    def call
      return failure(error(:manual_resolution_invalid, status: :bad_request)) if @initialization_error
      return failure(error(:manual_resolution_forbidden, status: :forbidden)) unless authorized?
      return failure(error(:manual_resolution_invalid, status: :bad_request)) unless valid_inputs?

      @idempotency_key = Core::IdempotencyKey.new(raw_idempotency_key)
      @idempotency_digest = Core::KeyedDigest.digest(
        namespace: "orders-manual-order-refund-resolution/#{refund_id}/#{actor_id}",
        value: idempotency_key.to_s
      )
      @audit_key = "orders-manual-order-refund-resolution-#{idempotency_digest}"
      result = ActiveRecord::Base.transaction do
        manual_tender_id = Orders::Refund.where(id: refund_id).pick(:manual_tender_id)
        raise ActiveRecord::RecordNotFound unless manual_tender_id

        tender = Orders::ManualTender.lock.find(manual_tender_id)
        refund = Orders::Refund.lock.find(refund_id)
        actor = Core::User.find(actor_id)
        existing_audit = Core::AuditLog.find_by(audit_key:)
        if existing_audit
          next replay_existing(refund, existing_audit)
        end
        validate_refund!(refund, tender)

        refund.update!(
          status: "succeeded",
          pending_reason: nil,
          next_retry_at: nil,
          manual_resolved_by: actor,
          manual_resolution_reason: reason,
          manual_evidence_reference: evidence_reference,
          manual_resolved_at: at
        )
        post_refund!(refund)
        record_audit!(refund, tender, actor)
        publish_succeeded!(refund, tender)
        resolve_cancellation_snapshot!(refund, tender)
        success(Result.new(refund, false))
      end
      result
    rescue ArgumentError
      failure(error(:invalid_idempotency_key, status: :bad_request))
    rescue ActiveRecord::RecordNotFound
      failure(error(:refund_not_found, status: :not_found))
    rescue ActiveRecord::RecordInvalid => exception
      failure(error(:manual_resolution_invalid, errors: exception.record.errors.to_hash))
    rescue ActiveRecord::RecordNotUnique
      retry_manual_resolution
    rescue Core::Error => exception
      failure(exception)
    end

    private

    attr_reader :refund_id, :actor_id, :amount_minor, :currency, :reason, :evidence_reference,
                :raw_idempotency_key, :idempotency_key, :idempotency_digest, :audit_key, :at

    def actor
      @actor ||= Core::User.find(actor_id)
    end

    def authorized?
      actor_id.present? && (actor.super_admin? || actor.has_permission?(PERMISSION) == true)
    end

    def valid_inputs?
      amount_minor.is_a?(Integer) && amount_minor.positive? && currency.match?(/\A[A-Z]{3}\z/) &&
        reason.length.between?(10, 255) && evidence_reference.match?(EVIDENCE_REFERENCE)
    end

    def request_digest
      Core::KeyedDigest.digest(
        namespace: "orders-manual-order-refund-resolution-request",
        value: JSON.generate(
          refund_id:, actor_id:, amount_minor:, currency:, reason:, evidence_reference:
        )
      )
    end

    def replay_existing(refund, audit)
      return failure(error(:idempotency_conflict, status: :conflict)) unless
        audit.metadata.to_h["request_digest"] == request_digest
      return failure(error(:refund_not_in_manual_review, status: :conflict)) unless refund.status == "succeeded"

      success(Result.new(refund, true))
    end

    def validate_refund!(refund, tender)
      valid = refund.type == "item_refund" && refund.manual_tender_id == tender.id &&
        refund.payment_id.nil? && refund.status == "manual_review" &&
        amount_minor == refund.amount_minor && currency == refund.currency && tender.status == "accepted"
      raise error(:manual_refund_amount_mismatch) unless valid
    end

    def post_refund!(refund)
      result = Finance::PostRefund.call(refund:, at:)
      raise result.error if result.failure?
    end

    def record_audit!(refund, tender, actor)
      result = Core::Audit::Record.call(
        audit_key:,
        action: "orders.manual_order_refund.resolved",
        auditable_type: refund.class.name,
        auditable_id: refund.id,
        actor_type: actor.class.name,
        actor_id: actor.id,
        audited_changes: { status: [ "manual_review", "succeeded" ] },
        metadata: {
          manual_tender_id: tender.id,
          order_id: tender.order_id,
          amount_minor:,
          currency:,
          reason:,
          evidence_reference:,
          request_digest:
        }
      )
      raise result.error if result.failure?
    end

    def publish_succeeded!(refund, tender)
      result = Core::Outbox::Publish.call(
        topic: "orders",
        event_type: "orders.refund.succeeded",
        aggregate: refund,
        payload: {
          refund_id: refund.id, payment_id: nil, manual_tender_id: tender.id,
          status: "succeeded", refund_type: refund.type,
          amount_minor: refund.amount_minor, currency: refund.currency
        },
        idempotency_key: "orders-refund-succeeded-#{refund.id}"
      )
      raise result.error if result.failure?
    end

    def resolve_cancellation_snapshot!(refund, tender)
      return unless refund.event_cancellation_id

      outstanding = Orders::Refund.where(
        event_cancellation_id: refund.event_cancellation_id,
        manual_tender_id: tender.id,
        type: "item_refund"
      ).where.not(status: "succeeded").exists?
      return if outstanding

      snapshot = Events::EventCancellationManualTender.lock.find_by!(
        event_cancellation_id: refund.event_cancellation_id,
        manual_tender_id: tender.id
      )
      snapshot.update!(status: "resolved", resolved_at: at, next_retry_at: nil, last_error: nil) unless
        snapshot.status == "resolved"
      progress = Events::Cancellation::RefreshProgress.call(
        cancellation: Events::EventCancellation.find(snapshot.event_cancellation_id), at:
      )
      raise progress.error if progress.failure?
    end

    def retry_manual_resolution
      refund = Orders::Refund.find_by(id: refund_id)
      return failure(error(:refund_not_found, status: :not_found)) unless refund
      return failure(error(:idempotency_conflict, status: :conflict)) unless refund.status == "succeeded"

      audit = Core::AuditLog.find_by(audit_key:)
      return failure(error(:idempotency_conflict, status: :conflict)) unless audit

      replay_existing(refund, audit)
    end

    def error(key, status: :unprocessable_entity, errors: nil)
      Core::BusinessError.new(
        I18n.t("orders.refunds.errors.#{key}"), code: key.to_s, status:, errors:
      )
    end
  end
end
