# frozen_string_literal: true

module BoxOffice
  class SalesController < Core::ApplicationController
    include Core::CommandResponse

    before_action :ensure_idempotency_key_present, only: :create

    def create
      event = Events::Event.find(params.require(:event_id))
      authorize event, :create?, policy_class: BoxOffice::SalePolicy

      result = BoxOffice::Sales::Create.call(
        event:,
        actor: current_user,
        attendee_phone: sale_params[:attendee_phone],
        items: sale_params[:items],
        tender: sale_params[:tender],
        idempotency_key:
      )
      render_service_result(
        result,
        success_status: :created,
        message: I18n.t("box_office.sales.success.created"),
        serializer_options: { serializer: BoxOffice::SaleSerializer }
      )
    end

    private

    def sale_params
      @sale_params ||= params.require(:sale).permit(
        :attendee_phone,
        items: [
          :event_product_id, :registration_id, :quantity, :selected_event_date_id, :line_id,
          { event_date_ids: [], audience_proof: [ :access_code, :invitation_token ],
            gift: [ :recipient_phone, :recipient_email, :note ],
            answers: Ticketing::RegistrationSubmission::ANSWER_FIELDS.map(&:to_sym),
            consents: Ticketing::RegistrationSubmission::CONSENT_FIELDS.map(&:to_sym),
            seat_assignments: [ :event_date_id, :package_unit_number, :admission_position, :seat_id ] }
        ],
        tender: [ :type, :payment_method, :tendered_minor, :receipt_reference ]
      ).to_h.deep_symbolize_keys
    end
  end
end
