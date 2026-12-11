# frozen_string_literal: true

require "test_helper"

module BoxOffice
  class SalesTest < ActionDispatch::IntegrationTest
    include Core::AuthTestHelpers
    include Commercial::GovernanceTestHelpers
    include BoxOffice::SalesTestHelpers
    include Ticketing::ConsentTestHelpers

    setup { setup_box_office_sale_context }

    test "requires an idempotency key for a box-office sale" do
      post sales_path,
           params: { sale: { attendee_phone: @phone, items: @items, tender: { type: "cash", tendered_minor: 1_000 } } },
           headers: admin_headers,
           as: :json

      assert_response :bad_request
      assert_equal "missing_idempotency_key", response.parsed_body.fetch("code")
    end

    test "authorized staff creates a cash sale through the box-office endpoint" do
      post sales_path,
           params: { sale: { attendee_phone: @phone, items: @items, tender: { type: "cash", tendered_minor: 1_000 } } },
           headers: admin_headers.merge("Idempotency-Key" => "box-office-api-cash-sale"),
           as: :json

      assert_response :created
      data = response.parsed_body.fetch("data")
      assert_equal "fulfilled", data.dig("order", "status")
      assert_equal "walk_up", data.dig("order", "sales_channel")
      assert_equal "accepted", data.dig("manual_tender", "status")
      assert_equal 0, data.dig("manual_tender", "change_minor")
    end

    test "preserves nonempty attendee answers and consent acceptances" do
      Core::DataRetentionPolicy.find_or_create_by!(category: "registration_free_text", status: "active") do |policy|
        policy.version = 1
        policy.retention_days = 30
        policy.action = "erase_payload"
        policy.effective_at = 1.minute.ago
        policy.created_by = core_users(:super_admin)
      end
      @phone = core_users(:attendee).phone
      form = Ticketing::RegistrationForm.create!(
        event: @event, name: "Box office form #{SecureRandom.hex(3)}", active: true
      )
      form_version = form.versions.create!(version: 1, status: "draft")
      form_version.questions.create!(
        key: "attendee_name", type: "short_text", response_scope: "registration",
        sensitivity: "standard", label: "Attendee name", required: true, position: 0,
        options: [], validation_rules: {}
      )
      form_version.update!(status: "published", published_by: core_users(:super_admin), published_at: Time.current)
      @ticket_type = @product.ticket_type
      _document, consent_version = create_consent_document(scope: "buyer", required: true, product_scoped: true)
      @items.first[:answers] = [ { form_version_id: form_version.id, question_key: "attendee_name", value: "Aster" } ]
      @items.first[:consents] = [ {
        consent_document_version_id: consent_version.id,
        request_uuid: SecureRandom.uuid,
        idempotency_key: "box-office-consent-#{SecureRandom.hex(4)}",
        acceptance_method: "checkbox",
        content_sha256: consent_version.content_sha256
      } ]

      post sales_path,
           params: { sale: { attendee_phone: @phone, items: @items,
                             tender: { type: "cash", tendered_minor: 1_000 } } },
           headers: admin_headers.merge("Idempotency-Key" => "box-office-api-answer-consent"),
           as: :json

      assert_response :created
      order = Orders::Order.includes(order_items: { registration: [ :consent_requirements, { form_submissions: :answers } ] })
        .find(response.parsed_body.dig("data", "order", "id"))
      registration = order.order_items.sole.registration
      answer = registration.form_submissions.sole.answers.sole
      assert_equal "Aster", answer.answer
      assert_equal "accepted", registration.consent_requirements.find_by!(acceptance_scope: "buyer").status
    end

    private

    def sales_path
      "/box_office/events/#{@event.id}/sales"
    end
  end
end
