# frozen_string_literal: true

require "timeout"
require "test_helper"

module Catalog
  module Products
    class SeatingWindowRaceTest < ActiveSupport::TestCase
      self.use_transactional_tests = false

      setup do
        @event = events_events(:ready_listing)
        @venue = events_venues(:red_hall)
        @date = @event.event_dates.create!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
                                           status: "scheduled", venue: @venue)
        @revision = events_venue_seat_map_revisions(:published_red_hall)
        @map = Events::EventDateSeatMap.create!(event_date: @date, venue_seat_map_revision: @revision)
        @map.event_seats.create!(seat_key: "a1", section_key: "main", row_label: "A", seat_label: "1", x: 1, y: 1)
        @product_ids = []
        now = Time.current
        @existing_tier = ticket_product("Existing tier", now - 2.hours, now - 1.hour)
        @incoming_tier = ticket_product("Concurrent tier", now - 4.hours, now - 3.hours)
        existing_access = Catalog::ProductAccess.create!(
          event_product: @existing_tier, event_date: @date, type: "venue", seating_mode: "assigned_seating"
        )
        Catalog::SeatSectionProduct.create!(product_access: existing_access, section_key: "main")
        @baseline_sales_start = @incoming_tier.sales_start_at
        @conflicting_sales_start = now - 90.minutes
        @conflicting_sales_end = now - 30.minutes
      end

      teardown do
        Catalog::SeatSectionProduct.joins(:product_access)
          .where(catalog_product_accesses: { event_product_id: @product_ids }).delete_all
        Catalog::ProductAccess.where(event_product_id: @product_ids).delete_all
        Ticketing::TicketType.where(event_product_id: @product_ids).delete_all
        Catalog::EventProduct.where(id: @product_ids).delete_all
        Events::EventSeat.where(event_date_seat_map_id: @map&.id).delete_all
        Events::EventDateSeatMap.where(id: @map&.id).delete_all
        Events::EventDate.where(id: @date&.id).delete_all
      end

      test "standalone_model_validation_does_not_require_a_transaction" do
        refute ActiveRecord::Base.connection.transaction_open?

        access = Catalog::ProductAccess.new(event_product: @incoming_tier, event_date: @date, type: "venue")
        assert_nothing_raised { access.valid? }

        assigned_access = Catalog::ProductAccess.new(event_product: @incoming_tier, event_date: @date, type: "venue",
          seating_mode: "assigned_seating")
        assert_nothing_raised { assigned_access.valid? }

        product = Catalog::EventProduct.find(@incoming_tier.id)
        product.sales_end_at = 2.hours.from_now
        assert_nothing_raised { product.valid? }

        map = Events::EventDateSeatMap.find(@map.id)
        map.status = "archived"
        assert_nothing_raised { map.valid? }

        mapping = Catalog::SeatSectionProduct.new(product_access: @existing_tier.product_accesses.first,
          section_key: "main")
        assert_nothing_raised { mapping.valid? }
      end

      test "concurrent_access_mapping_and_sales_window_update_preserve_eligibility" do
        access_ready = Queue.new
        commit_access = Queue.new
        window_started = Queue.new
        mapping_outcome = Queue.new
        window_outcome = Queue.new

        mapping_thread = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Catalog::ProductAccess.transaction do
              access = Catalog::ProductAccess.create!(event_product: Catalog::EventProduct.find(@incoming_tier.id),
                event_date: Events::EventDate.find(@date.id), type: "venue", seating_mode: "assigned_seating")
              Catalog::SeatSectionProduct.create!(product_access: access, section_key: "main")
              access_ready << true
              commit_access.pop
            end
          end
          mapping_outcome << :mapped
        rescue ActiveRecord::RecordInvalid => error
          access_ready << error
          mapping_outcome << [ :rejected, error.message ]
        rescue StandardError => error
          access_ready << error
          mapping_outcome << [ :error, error.class.name, error.message ]
        end

        ready = Timeout.timeout(10) { access_ready.pop }
        assert_equal true, ready, ready.inspect
        window_thread = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            window_started << true
            Catalog::EventProduct.find(@incoming_tier.id).update!(
              sales_start_at: @conflicting_sales_start, sales_end_at: @conflicting_sales_end
            )
          end
          window_outcome << :updated
        rescue ActiveRecord::RecordInvalid => error
          window_outcome << [ :rejected, error.message ]
        rescue StandardError => error
          window_outcome << [ :error, error.class.name, error.message ]
        end
        assert_equal true, Timeout.timeout(10) { window_started.pop }
        sleep 0.05
        commit_access << true

        Timeout.timeout(10) do
          mapping_thread.value
          window_thread.value
        end

        outcome = window_outcome.pop
        outcome_status = outcome.is_a?(Array) ? outcome.first : outcome
        assert_includes [ :updated, :rejected ], outcome_status, outcome.inspect

        incoming_tier = Catalog::EventProduct.find(@incoming_tier.id)
        has_mapping = Catalog::SeatSectionProduct.joins(:product_access)
          .exists?(catalog_product_accesses: { event_product_id: incoming_tier.id, event_date_id: @date.id })
        existing_tier = Catalog::EventProduct.find(@existing_tier.id)
        overlaps = incoming_tier.sales_start_at < existing_tier.sales_end_at &&
          existing_tier.sales_start_at < incoming_tier.sales_end_at

        assert_not (has_mapping && overlaps), "a mapped ticket product must not overlap another tier on that section"
        mapping_result = mapping_outcome.pop
        if has_mapping
          assert_equal @baseline_sales_start.to_time.floor(6).utc, incoming_tier.sales_start_at
          assert_equal :rejected, outcome_status
          assert_equal :mapped, mapping_result
        else
          assert_equal @conflicting_sales_start.to_time.floor(6).utc, incoming_tier.sales_start_at
          assert_equal :rejected, mapping_result.first
        end
      ensure
        commit_access << true if mapping_thread&.alive?
        mapping_thread&.join(2)
        window_thread&.join(2)
      end

      private

      def ticket_product(name, sales_start_at, sales_end_at)
        product = Catalog::EventProduct.new(
          event: @event, name:, type: "ticket", status: "draft", inventory_mode: "unlimited",
          sales_start_at:, sales_end_at:
        )
        product.build_ticket_type(
          audience: "public", approval_mode: "automatic", date_selection: "fixed", admissions_per_unit: 1
        )
        product.save!
        @product_ids << product.id
        product
      end
    end
  end
end
