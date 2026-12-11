# frozen_string_literal: true

require "test_helper"

module Catalog
  class AssignedSeatCheckoutRaceTest < ActiveSupport::TestCase
    self.use_transactional_tests = false

    include Catalog::SeatReservationTestHelpers
    include Commercial::GovernanceTestHelpers
    include DatabaseRaceHelper

    setup do
      skip "run only on a dedicated scratch database with SEAT_RESERVATION_RACE_TEST=1" unless
        ENV["SEAT_RESERVATION_RACE_TEST"] == "1"

      Prosopite.pause do
        @event = events_events(:ready_listing)
        @buyers = [ core_users(:attendee), core_users(:support) ]
        @actor = core_users(:super_admin)
        @quoted_at = Time.current.change(usec: 0)
        Core::DataRetentionPolicy.find_by(category: "messaging_notification", version: 1, status: "active") ||
          create_messaging_policy
        create_checkout_terms
        setup_seat_checkout(admissions_per_unit: 1, quantity: 1, seat_count: 1, create_order: false)
      end
    end

    test "concurrent checkouts for one seat leave only the winner's artifacts" do
      seat_id = @seat_map.event_seats.sole.id
      assignments = [ {
        event_date_id: @seat_date.id,
        package_unit_number: 1,
        admission_position: 1,
        seat_id:
      } ]

      race = Prosopite.pause do
        run_database_race do |index|
          Orders::AdmissionSelections::Create.call(
            event: Events::Event.find(@seat_event.id),
            buyer: Core::User.find(@buyers.fetch(index).id),
            idempotency_key: "seat-race-#{index}-#{SecureRandom.hex(8)}",
            selection: {
              items: [ {
                event_product_id: @seat_product.id,
                quantity: 1,
                answers: [],
                consents: [],
                seat_assignments: assignments
              } ],
              charge_currency: "ETB",
              quoted_at: @quoted_at
            }
          )
        end
      end

      assert_empty race.errors, race.errors.inspect
      assert_equal 1, race.results.count(&:success?)
      loser = race.results.find(&:failure?)
      assert_equal "seat_unavailable", loser.error.code

      winner_orders = Orders::Order.joins(:order_items).where(
        orders_order_items: { event_product_id: @seat_product.id }, buyer_user_id: @buyers.map(&:id)
      )
      assert_equal 1, winner_orders.count
      winner_item_ids = Orders::OrderItem.where(
        order_id: winner_orders.select(:id), event_product_id: @seat_product.id
      ).pluck(:id)
      assert_equal 1, Ticketing::Registration.where(
        ticket_type: @seat_product.ticket_type, user_id: @buyers.map(&:id)
      ).count
      assert_equal 1, Catalog::EventSeatReservation.where(
        event_seat_id: seat_id, status: "held"
      ).count
      assert_equal winner_item_ids.sort, Catalog::EventSeatReservation.where(
        event_seat_id: seat_id, status: "held"
      ).pluck(:order_item_id).sort
      assert_equal 1, Catalog::VenueCapacityReservation.where(
        order_item_id: winner_item_ids, status: "held"
      ).count
    end

    private

    def create_checkout_terms
      schedule = create_schedule(code: "assigned_seat_race_#{SecureRandom.hex(5)}",
                                 schedule_type: "platform_default")
      version = create_version(schedule, effective_from: @quoted_at - 1.day)
      %w[platform_commission buyer_service_fee processing_cost_recovery].each do |component_type|
        create_component(
          version,
          component_type:,
          calculation_type: "explicit_zero",
          charged_to: component_type == "platform_commission" ? "organizer" : "buyer",
          funded_by: component_type == "platform_commission" ? "organizer" : "buyer",
          basis_type: nil,
          rate_bps: nil,
          label: component_type.humanize
        )
      end
      sync_definition_digest(version)
      version.update!(status: "active", activated_by: @actor, activated_at: @quoted_at - 1.day)
    end
  end
end
