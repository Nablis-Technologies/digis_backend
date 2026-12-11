# frozen_string_literal: true

require "test_helper"

module Catalog
  class PublicSeatMapsTest < ActionDispatch::IntegrationTest
    setup do
      @event = events_events(:ready_listing)
      @event.update_columns(status: "published", visibility: "public")
      @date = @event.event_dates.create!(
        starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
        status: "scheduled", venue: events_venues(:main_hall)
      )
      @revision = create_revision([ seat("main-1", "main", "1"), seat("vip-1", "vip", "1") ])
      Events::EventDateSeatMap.replace_snapshot!(event_date: @date, revision: @revision)
      @assigned_product = create_ticket_product("Assigned", seating_mode: "assigned_seating", section_keys: [ "main" ])
      @ga_product = create_ticket_product("General", seating_mode: "general_admission", section_keys: [])
    end

    test "public_map_shows_only_product_eligible_sections_without_seat_rows" do
      get seating_path(@assigned_product), as: :json

      assert_response :ok
      data = response.parsed_body.fetch("data")
      assert_equal [ "main" ], data.fetch("sections").map { |section| section.fetch("key") }
      assert_equal 1, data.fetch("sections").first.fetch("seat_count")
      assert_equal @revision.id, data.dig("revision", "id")
      assert_equal [], data.fetch("shapes")
      assert_empty data.fetch("seats")
    end

    test "unconfigured_date_has_no_public_map" do
      date = @event.event_dates.create!(
        starts_at: 3.days.from_now, ends_at: 3.days.from_now + 2.hours,
        status: "scheduled", venue: events_venues(:main_hall)
      )
      product = create_ticket_product("Unconfigured", seating_mode: "general_admission", section_keys: [], date:)

      get seating_path(product, date:), as: :json

      assert_response :not_found
    end

    test "ga_offer_returns_no_seat_inventory" do
      get seating_path(@ga_product), as: :json

      assert_response :not_found
    end

    test "section_read_is_product_scoped" do
      get seats_path(@assigned_product, section_key: "vip"), as: :json

      assert_response :not_found
    end

    test "seat_page_is_bounded" do
      seats = 502.times.map { |index| seat("main-#{index.to_s.rjust(3, '0')}", "main", index.to_s) }
      revision = create_revision(seats)
      Events::EventDateSeatMap.replace_snapshot!(event_date: @date, revision:)

      get seats_path(@assigned_product, section_key: "main", limit: 1_000), as: :json

      assert_response :ok
      data = response.parsed_body.fetch("data")
      assert_equal 500, data.fetch("seats").length
      assert data.fetch("next_cursor").present?
      assert_equal @date.id, data.fetch("event_date_id")
      assert_equal @assigned_product.id, data.fetch("event_product_id")
    end

    test "public_map_never_exposes_buyer_or_qr_data" do
      get seats_path(@assigned_product, section_key: "main", limit: 10), as: :json

      assert_response :ok
      seat = response.parsed_body.dig("data", "seats").first
      assert_equal %w[features id row_label seat_key seat_label section_key status x y].sort, seat.keys.sort
    end

    test "public_map_uses_a_short_conditional_cache" do
      etag = nil
      Prosopite.pause do
        get seating_path(@assigned_product), as: :json
        assert_response :ok
        etag = response.headers.fetch("ETag")
        assert_match(/public/, response.headers.fetch("Cache-Control"))
        assert_match(/max-age=5/, response.headers.fetch("Cache-Control"))

        get seating_path(@assigned_product), headers: { "If-None-Match" => etag }, as: :json
        assert_response :not_modified
      end
      assert etag.present?
    end

    test "public_map_etag_changes_when_the_published_geometry_revision_changes" do
      get seating_path(@assigned_product), as: :json
      assert_response :ok
      initial_etag = response.headers.fetch("ETag")

      revised_seat = seat("main-1", "main", "1").merge("x" => 240)
      revision = create_revision([ revised_seat, seat("vip-1", "vip", "1") ])
      Events::EventDateSeatMap.replace_snapshot!(event_date: @date, revision:)

      get seating_path(@assigned_product), as: :json

      assert_response :ok
      refute_equal initial_etag, response.headers.fetch("ETag")
    end

    test "public seat projection preserves allowlisted features and seat geometry" do
      accessible_seat = seat("main-1", "main", "1").merge("features" => { "accessible" => true })
      revision = create_revision([ accessible_seat, seat("vip-1", "vip", "1") ])
      Events::EventDateSeatMap.replace_snapshot!(event_date: @date, revision:)

      get seats_path(@assigned_product, section_key: "main", limit: 10), as: :json

      assert_response :ok
      seat_payload = response.parsed_body.dig("data", "seats").sole
      assert_equal true, seat_payload.dig("features", "accessible")
      assert_equal 100, seat_payload.fetch("y")
      assert_equal "A", seat_payload.fetch("row_label")
      assert_equal "1", seat_payload.fetch("seat_label")
    end

    test "public seat availability reflects an active checkout hold" do
      order, item = create_order_item(@assigned_product)
      seat = Events::EventDateSeatMap.active.find_by!(event_date_id: @date.id).event_seats.find_by!(seat_key: "main-1")
      hold = Catalog::Inventory::ReserveSeats.call(
        reservation_group_id: item.id,
        order_item: item,
        event_date_id: @date.id,
        seat_assignments: [ {
          event_date_id: @date.id,
          package_unit_number: 1,
          admission_position: 1,
          seat_id: seat.id
        } ],
        expires_at: order.expires_at
      )
      assert hold.success?, hold.error&.message

      get seats_path(@assigned_product, section_key: "main", limit: 10), as: :json

      assert_response :ok
      assert_equal "unavailable", response.parsed_body.dig("data", "seats").first.fetch("status")
    end

    test "public_product_projection_includes_date_scoped_seating_mode_and_url" do
      get "/public/events/#{@event.slug}/products", as: :json

      assert_response :ok
      products = response.parsed_body.fetch("data").index_by { |product| product.fetch("id") }
      assigned_access = products.fetch(@assigned_product.id).fetch("venue_accesses").sole
      ga_access = products.fetch(@ga_product.id).fetch("venue_accesses").sole

      assert_equal @date.id, assigned_access.fetch("event_date_id")
      assert_equal "assigned_seating", assigned_access.fetch("seating_mode")
      assert_equal seating_path(@assigned_product), assigned_access.fetch("seat_map_url")
      assert_equal "general_admission", ga_access.fetch("seating_mode")
      assert_nil ga_access.fetch("seat_map_url")
    end

    private

    def seating_path(product, date: @date)
      "/public/events/#{@event.slug}/event_dates/#{date.id}/seating?event_product_id=#{product.id}"
    end

    def seats_path(product, section_key:, date: @date, limit: nil)
      path = "/public/events/#{@event.slug}/event_dates/#{date.id}/seating/sections/#{section_key}/seats?event_product_id=#{product.id}"
      path += "&limit=#{limit}" if limit
      path
    end

    def create_ticket_product(name, seating_mode:, section_keys:, date: @date)
      product = Catalog::Products::CreateDraft.call(
        event: @event, actor: core_users(:super_admin),
        product_attributes: { name: "#{name} #{SecureRandom.hex(3)}", type: "ticket",
                              sales_start_at: 1.hour.ago, sales_end_at: 1.day.from_now },
        ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                  admissions_per_unit: 1 },
        price_attributes: { type: "base", currency: "ETB", amount_minor: 500, active_from: 1.hour.ago },
        inventory_configuration: { mode: "unlimited" }
      ).value
      access = product.product_accesses.create!(event_date: date, type: "venue", seating_mode:)
      section_keys.each { |key| Catalog::SeatSectionProduct.create!(product_access: access, section_key: key) }
      activation = Catalog::Products::Activate.call(product:, actor: core_users(:super_admin))
      assert activation.success?, activation.error&.message
      product.reload
    end

    def create_order_item(product)
      amount = 500
      order = Orders::Order.create!(
        event: @event, buyer_user: core_users(:attendee), sales_channel: "online", status: "draft",
        charge_currency: "ETB", commercial_signature: "a" * 64,
        subtotal_minor: amount, discount_minor: 0, subsidy_minor: 0, fee_minor: 0, tax_minor: 0,
        adjustment_minor: 0, total_minor: amount, settlement_currency: "ETB", settlement_total_minor: amount,
        exchange_rate: 1, exchange_rate_source: "same_currency", expires_at: 10.minutes.from_now,
        idempotency_key_digest: SecureRandom.hex(32), creation_request_digest: SecureRandom.hex(32)
      )
      item = order.order_items.create!(
        event_product: product, name_snapshot: product.name, type_snapshot: "ticket", quantity: 1,
        admissions_per_unit_snapshot: 1, base_currency: "ETB", base_unit_amount_minor: amount,
        charge_currency: "ETB", charge_unit_amount_minor: amount, exchange_rate: 1,
        discount_minor: 0, total_minor: amount, fulfillment_status: "pending"
      )
      [ order, item ]
    end

    def create_revision(seats)
      sections = seats.map { |entry| entry["section_key"] }.uniq.map { |key| { "key" => key, "label" => key.titleize } }
      Events::VenueSeatMapRevision.create!(
        venue: events_venues(:main_hall),
        version: Events::VenueSeatMapRevision.where(venue: events_venues(:main_hall)).maximum(:version).to_i + 1,
        status: "published", published_at: Time.current,
        geometry: { "shapes" => [], "sections" => sections, "seats" => seats }
      )
    end

    def seat(key, section_key, label)
      { "key" => key, "section_key" => section_key, "row" => "A", "label" => label,
        "x" => 100, "y" => 100 }
    end
  end
end
