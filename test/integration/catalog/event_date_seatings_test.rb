# frozen_string_literal: true

require "test_helper"

module Catalog
  class EventDateSeatingsTest < ActionDispatch::IntegrationTest
    include Core::AuthTestHelpers

    setup do
      @event = events_events(:ready_listing)
      @date = @event.event_dates.create!(
        starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
        status: "scheduled", venue: events_venues(:main_hall)
      )
      @product = Catalog::Products::CreateDraft.call(
        event: @event, actor: core_users(:core_admin),
        product_attributes: { name: "Assigned ticket #{SecureRandom.hex(3)}", type: "ticket" },
        ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                  admissions_per_unit: 1 },
        inventory_configuration: { mode: "unlimited" }
      ).value
      @access = Catalog::ProductAccess.create!(event_product: @product, event_date: @date, type: "venue")
      @revision = Events::VenueSeatMapRevision.create!(
        venue: events_venues(:main_hall),
        version: Events::VenueSeatMapRevision.where(venue: events_venues(:main_hall)).maximum(:version).to_i + 1,
        status: "published", published_at: Time.current,
        geometry: {
          "shapes" => [],
          "sections" => [ { "key" => "main", "label" => "Main" } ],
          "seats" => [ { "key" => "seat-1", "section_key" => "main", "row" => "A", "label" => "1",
                         "x" => 100, "y" => 100 } ]
        }
      )
    end

    test "organizer configures an event date with a published assigned-seat map" do
      patch seating_path,
            params: configuration_params,
            headers: owner_headers.merge("Idempotency-Key" => SecureRandom.uuid),
            as: :json

      assert_response :ok
      data = response.parsed_body.fetch("data")
      assert_equal @date.id, data.fetch("event_date_id")
      assert_equal @revision.id, data.dig("seating", "revision", "id"), response.body
      assert_equal [ "main" ], data.dig("product_modes", 0, "section_keys")
      assert_equal "assigned_seating", @access.reload.seating_mode
      assert_equal [ "seat-1" ], Events::EventDateSeatMap.active.find_by!(event_date: @date).event_seats.pluck(:seat_key)
    end

    test "replaying an identical configuration request over HTTP is a no-op" do
      key = SecureRandom.uuid

      Prosopite.pause do
        2.times do
          patch seating_path,
                params: configuration_params,
                headers: owner_headers.merge("Idempotency-Key" => key),
                as: :json
          assert_response :ok
        end
      end

      assert_equal 1, Events::EventDateSeatMap.where(event_date: @date).count
      assert_equal 1, Core::AuditLog.where(
        action: "catalog.event_date_seating.configured", auditable_id: @date.id
      ).count
    end

    test "missing_idempotency_key_returns_400_for_seating_configuration" do
      patch seating_path, params: configuration_params, headers: owner_headers, as: :json

      assert_response :bad_request
      assert_equal "missing_idempotency_key", response.parsed_body.fetch("code")
      assert_equal "general_admission", @access.reload.seating_mode
    end

    test "attendee cannot configure event-date seating" do
      patch seating_path,
            params: configuration_params,
            headers: user_headers.merge("Idempotency-Key" => SecureRandom.uuid),
            as: :json

      assert_response :forbidden
      assert_equal "general_admission", @access.reload.seating_mode
    end

    private

    def seating_path
      "/events/#{@event.id}/event_dates/#{@date.id}/seating"
    end

    def configuration_params
      {
        seating: {
          revision_id: @revision.id,
          product_modes: [
            { product_access_id: @access.id, seating_mode: "assigned_seating", section_keys: [ "main" ] }
          ]
        }
      }
    end
  end
end
