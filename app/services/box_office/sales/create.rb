# frozen_string_literal: true

require "json"
require "digest"

module BoxOffice
  module Sales
    # Resolves a walk-up attendee, creates a normal admission checkout, and
    # accepts one provider or cash tender without bypassing shared order flows.
    class Create < Core::BaseService
      Result = Data.define(:order, :payment, :manual_tender, :replayed)

      class Abort < Core::Error
        attr_reader :business_error

        def initialize(business_error)
          @business_error = business_error
          super(business_error.message)
        end
      end

      def initialize(event:, actor:, attendee_phone:, items:, tender:, idempotency_key:, at: Time.current)
        @event_id = event.id
        @actor_id = actor&.id
        @attendee_phone = normalize_phone(attendee_phone)
        @items = Array(items).map { |item| item.respond_to?(:to_h) ? item.to_h.deep_symbolize_keys : item }
        @tender = normalize_tender(tender)
        @raw_idempotency_key = idempotency_key
        @at = at.to_time.utc
      rescue ArgumentError, NoMethodError, TypeError => exception
        @initialization_error = exception
      end

      def call
        return failure(error(:sale_invalid, status: :bad_request)) if @initialization_error
        return failure(error(:attendee_phone_required, status: :unprocessable_entity)) if attendee_phone.blank?
        return failure(error(:sale_items_required, status: :unprocessable_entity)) if items.empty?
        return failure(error(:sale_tender_invalid, status: :unprocessable_entity)) unless valid_tender?

        @idempotency_key = Core::IdempotencyKey.new(raw_idempotency_key)
        @idempotency_digest = Core::KeyedDigest.digest(
          namespace: "box-office-sale/#{event_id}/#{actor_id}", value: idempotency_key.to_s
        )
        @audit_key = "box-office-sale-#{idempotency_digest}"

        outcome = ActiveRecord::Base.transaction do
          Core::Database::AdvisoryLock.acquire!("box-office-sale", event_id, actor_id, idempotency_digest)
          event = Events::Event.find(event_id)
          actor = Core::User.find(actor_id)
          raise Abort, error(:box_office_sale_unauthorized, status: :forbidden) unless SalePolicy.new(actor, event).create?

          identity = resolve_attendee!
          @request_digest = request_digest_for(identity.digest)
          audit = Core::AuditLog.find_by(audit_key:)
          if audit
            replay = replay_result(audit)
            raise Abort, replay.error if replay.is_a?(Core::BaseService::Result) && replay.failure?

            next replay
          end

          checkout = create_walk_up_checkout(event, actor, identity.user)
          raise Abort, error(:sale_not_checkoutable, status: :conflict) unless checkout.order

          order = checkout.order
          manual_tender = accept_cash(order, actor)
          payment = nil
          record_sale!(order, actor, manual_tender)
          Result.new(order.reload, payment, manual_tender, false)
        end

        return outcome if outcome.is_a?(Core::BaseService::Result) && outcome.failure?
        complete_chapa_payment(outcome)
      rescue Abort => exception
        failure(exception.business_error)
      rescue ArgumentError
        failure(error(:invalid_idempotency_key, status: :bad_request))
      rescue ActiveRecord::RecordNotFound
        failure(error(:event_not_found, status: :not_found))
      rescue ActiveRecord::RecordInvalid => exception
        failure(error(:sale_invalid, errors: exception.record.errors.to_hash))
      rescue ActiveRecord::RecordNotUnique
        replay_after_conflict
      end

      private

      attr_reader :event_id, :actor_id, :attendee_phone, :items, :tender, :raw_idempotency_key,
                  :idempotency_key, :idempotency_digest, :audit_key, :request_digest, :at

      def normalize_phone(value)
        normalized = Core::PhoneIdentity::ResolveOrCreate.normalize(value)
        normalized.present? ? "+#{normalized}" : nil
      end

      def normalize_tender(value)
        attributes = value.respond_to?(:to_h) ? value.to_h.deep_symbolize_keys : {}
        {
          type: attributes[:type].to_s.strip.downcase,
          tendered_minor: attributes[:tendered_minor],
          receipt_reference: attributes[:receipt_reference].to_s.strip.presence,
          payment_method: attributes[:payment_method].to_s.strip.downcase
        }
      end

      def valid_tender?
        return false unless tender[:type].in?(%w[cash chapa])
        return tender[:payment_method].in?(Orders::Payment::PAYMENT_METHODS) if tender[:type] == "chapa"

        tender[:tendered_minor].is_a?(Integer) && tender[:tendered_minor] >= 0 &&
          tender[:receipt_reference].to_s.length <= 120
      end

      def resolve_attendee!
        result = Core::PhoneIdentity::ResolveOrCreate.call(
          phone: attendee_phone, actor: Core::User.find(actor_id), allow_actor_mismatch: true
        )
        raise Abort, result.error if result.failure?

        result.value
      end

      def create_walk_up_checkout(event, actor, buyer)
        result = Orders::AdmissionSelections::Create.call(
          event:,
          buyer:,
          sales_channel: "walk_up",
          initiated_by: actor,
          staff_attested: true,
          idempotency_key: admission_idempotency_key,
          selection: {
            items:,
            charge_currency: event.currency,
            phone: attendee_phone,
            guest: false
          }
        )
        raise Abort, result.error if result.failure?

        result.value
      end

      def accept_cash(order, actor)
        return unless tender[:type] == "cash"
        if order.total_minor.zero?
          raise Abort, error(:cash_tender_not_required) unless tender[:tendered_minor].zero?

          return
        end
        raise Abort, error(:sale_invalid) unless order.total_minor.positive?

        result = Orders::AcceptManualTender.call(
          order:,
          actor:,
          tendered_minor: tender[:tendered_minor],
          receipt_reference: tender[:receipt_reference],
          idempotency_key: manual_tender_idempotency_key,
          at:
        )
        raise Abort, result.error if result.failure?

        result.value
      end

      def complete_chapa_payment(result)
        return success(result) unless tender[:type] == "chapa" && result.order.total_minor.positive?
        return success(result) if result.payment

        payment_result = Orders::StartPaymentAttempt.call(
          order: result.order,
          buyer: result.order.buyer_user,
          provider: "chapa",
          payment_method: tender[:payment_method],
          idempotency_key: payment_attempt_idempotency_key
        )
        return payment_result if payment_result.failure?

        success(Result.new(result.order, payment_result.value, nil, result.replayed))
      end

      def replay_result(audit)
        return failure(error(:idempotency_conflict, status: :conflict)) unless
          audit.metadata.to_h["request_digest"] == request_digest

        order = Orders::Order.includes(:manual_tender, :payments).find(audit.auditable_id)
        manual_tender = order.manual_tender
        payment = if tender[:type] == "chapa"
          order.payments.order(:attempt_number).last
        end
        Result.new(order, payment, manual_tender, true)
      end

      def record_sale!(order, actor, manual_tender)
        result = Core::Audit::Record.call(
          audit_key:,
          action: "box_office.sale.created",
          auditable_type: order.class.name,
          auditable_id: order.id,
          actor_type: actor.class.name,
          actor_id: actor.id,
          audited_changes: { status: [ nil, order.status ], sales_channel: [ nil, "walk_up" ] },
          metadata: {
            event_id: event_id,
            attendee_identity_digest: Core::PhoneIdentity::ResolveOrCreate.digest_for(attendee_phone),
            request_digest:,
            tender_type: tender[:type],
            manual_tender_id: manual_tender&.id
          }
        )
        raise Abort, result.error if result.failure?
      end

      def replay_after_conflict
        audit = Core::AuditLog.find_by(audit_key:)
        return failure(error(:idempotency_conflict, status: :conflict)) unless audit

        outcome = replay_result(audit)
        return outcome if outcome.is_a?(Core::BaseService::Result) && outcome.failure?

        complete_chapa_payment(outcome.value)
      end

      def request_digest_for(identity_digest)
        Core::KeyedDigest.digest(
          namespace: "box-office-sale-request",
          value: JSON.generate(canonical(
            event_id:, actor_id:, attendee_identity_digest: identity_digest,
            items:, tender: tender.except(:receipt_reference).merge(
              receipt_reference_digest: Core::KeyedDigest.digest(
                namespace: "box-office-sale-receipt-reference", value: tender[:receipt_reference].to_s
              )
            )
          ))
        )
      end

      def admission_idempotency_key
        Digest::SHA256.hexdigest("box-office-admission:#{event_id}:#{actor_id}:#{idempotency_digest}")
      end

      def manual_tender_idempotency_key
        Digest::SHA256.hexdigest("box-office-cash:#{event_id}:#{actor_id}:#{idempotency_digest}")
      end

      def payment_attempt_idempotency_key
        Digest::SHA256.hexdigest("box-office-payment:#{event_id}:#{actor_id}:#{idempotency_digest}")
      end

      def canonical(value)
        case value
        when Hash
          value.to_h.transform_keys(&:to_s).sort.to_h.transform_values { |nested| canonical(nested) }
        when Array
          value.map { |nested| canonical(nested) }
        else
          value.respond_to?(:to_h) ? canonical(value.to_h) : value
        end
      end

      def error(key, status: :unprocessable_entity, errors: nil)
        Core::BusinessError.new(
          I18n.t("box_office.sales.errors.#{key}"), code: key.to_s, status:, errors:
        )
      end
    end
  end
end
