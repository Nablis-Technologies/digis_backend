# Optional Assigned Seating Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add optional assigned seating that safely sells and fulfills per-date physical seats while preserving general-admission checkout and supporting both Chapa and audited box-office cash sales.

**Architecture:** A published venue layout is versioned geometry; each configured event date snapshots it into normalized seat inventory. Seat availability is owned by transactional reservation rows, and physical seat identity is attached to a ticket's admission slot per event date. Online and box-office sales share seat reservation and fulfillment; provider payments and staff-confirmed cash remain distinct evidence sources into one order-acceptance/finance path.

**Tech Stack:** Rails 8.1, PostgreSQL, ActiveRecord, Minitest, ActiveModel Serializers, existing `Core::IdempotencyKeyResolver`, checkout locks, inventory reservations, outbox, Solid Queue, and Finance ledger. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-12-04-assigned-seating-design.md`

## Global Constraints

- Assigned seating is opt-in per event date and ticket product; GA remains the default and must be unchanged when no seat map is configured.
- Each assigned-seat admission slot gets one seat per event date; a group package can contain multiple slots and a multi-date pass can have a different seat per date.
- Every new table has a separate migration using UUIDv7, explicit foreign keys, constraints, and supporting indexes.
- Edit the original `catalog_product_accesses` and `finance_ledger_entries` migrations for existing-table changes; rebuild the preview DB per the repository's zero-debt rule.
- Use shared idempotency resolution on all new mutating routes; never invent request keys.
- Seat holds, count inventory, order state, tender evidence, and fulfillment transitions must be atomic/idempotent at their owning service boundary.
- Chapa successes still require provider verification; cash acceptance must be authenticated, authorized, audited, and represented as manual tender—not as a fake provider payment.
- Box-office attendee phone is a proposed default pending confirmation: require it at the counter and resolve/create a shadow user without marking the phone verified; anonymous walk-up orders are excluded unless approved.
- Provider-pending/manual-review refunds keep seats unavailable. Late provider success cannot take seats from a later buyer; use the existing `late_payment` reversal path.
- Keep exact raw payment/customer secrets and QR credentials out of map responses, logs, audit metadata, and Postman examples.
- Run focused tests with `N_PLUS_ONE=1`; test and production code must satisfy the repository's strict-loading and RuboCop rules.
- Update `postman/Digis API_collection.json` for every changed or added API contract.

## Review Focus

- Two checkouts request the same seat concurrently; exactly one hold wins and the loser creates no partial order/reservation.
- A group ticket (`admissions_per_unit > 1`) covering multiple dates mixes assigned-seat and GA access; every assigned slot/date maps to exactly one seat and GA dates reserve only count capacity.
- A late verified Chapa success arrives after its hold expires and the seat has been sold to another buyer; the old order is reversed and no seat/ticket is stolen.
- A refund is created, processing, or in manual review; the seat remains unavailable until the corresponding date/package refund succeeds and ticket access is terminally revoked.
- Cash is overpaid, underpaid, replayed, or attempted by unauthorized staff; server-derived amount/change, idempotency, authorization, audit, finance ledger, and ticket issuance remain consistent.

---

### Task 1: Add versioned venue maps and event-date seat inventory

**Files:**
- Create: `app/models/events/venue_seat_map_revision.rb`
- Create: `app/models/events/event_date_seat_map.rb`
- Create: `app/models/events/event_seat.rb`
- Create: `db/migrate/20261204100001_create_events_venue_seat_map_revisions.rb`
- Create: `db/migrate/20261204100002_create_events_event_date_seat_maps.rb`
- Create: `db/migrate/20261204100003_create_events_event_seats.rb`
- Modify: `app/models/events/venue.rb`
- Modify: `app/models/events/event_date.rb`
- Test: `test/models/events/venue_seat_map_revision_test.rb`
- Test: `test/models/events/event_date_seat_map_test.rb`
- Test: `test/models/events/event_seat_test.rb`

**Interfaces:**
- `Events::VenueSeatMapRevision` belongs to `Events::Venue`; draft geometry is JSONB, published revisions are immutable, and seat keys/section keys are stable within a revision.
- `Events::EventDateSeatMap` belongs to one `Events::EventDate` and one published revision; one active snapshot per event date. It stores a one-way `seat_inventory_frozen_at` marker.
- `Events::EventDateSeatMap#freeze_inventory!(at:)` performs the one-way null-to-timestamp transition; Task 5 calls it in the same transaction as the first seat hold.
- `Events::EventSeat` belongs to an event-date snapshot; unique `(event_date_seat_map_id, seat_key)`, section/row/label, integer normalized coordinates, optional non-sensitive features, and only `available`/`blocked` inventory state. Held/sold are derived from reservation/assignment records.
- PostgreSQL triggers reject direct update/delete of a published map revision; after an event-date snapshot is frozen they reject snapshot topology changes and seat insert/delete/identity/geometry edits. A pre-sale map replacement keeps the active snapshot identity and replaces its revision/seat rows in one transaction after validating all retained mappings.
- Geometry supports allowlisted primitive shapes and 0..10000 coordinates; every polygon point is validated and unknown keys/nested data are rejected. Seat features allow only `aisle` and `accessible` boolean flags; no arbitrary SVG/HTML/PII is persisted or returned.

- [x] **Step 1: Add failing model/database tests** named `draft_layout_accepts_bounded_supported_geometry`, `draft_can_publish_once`, `published_revision_rejects_direct_update_and_delete`, `geometry_rejects_unknown_keys_nested_markup_and_out_of_range_polygon_points`, `features_allow_only_aisle_and_accessible_booleans`, `event_date_map_requires_published_revision`, `freeze_inventory_is_one_way`, `unfrozen_snapshot_can_be_replaced`, `frozen_snapshot_rejects_topology_change`, `frozen_snapshot_rejects_seat_insert_delete_and_geometry_change`, and `seat_key_is_unique_per_snapshot`; use direct SQL writes for trigger behavior.
- [x] **Step 2: Run the three model test files and confirm the new examples fail before implementation.** RED evidence is in the Task 1 report.
- [x] **Step 3: Implement the three one-table migrations and focused models** with UUIDv7, FKs, checks, indexes, map-size bounds, SQL immutability triggers, and model validations. Do not probe for Task 5/6 tables that do not exist yet; use the one-way `seat_inventory_frozen_at` marker.
- [x] **Step 4: Run `N_PLUS_ONE=1 bin/rails test test/models/events/venue_seat_map_revision_test.rb test/models/events/event_date_seat_map_test.rb test/models/events/event_seat_test.rb`**; 24 tests / 112 assertions passed.
- [x] **Step 5: Run targeted RuboCop and migration/schema checks**; changed-file RuboCop clean, scratch migration/schema parity verified, and each migration creates one table.

### Task 2: Configure per-product seating mode and section eligibility

**Files:**
- Modify: `app/models/catalog/product_access.rb`
- Modify: `app/models/catalog/event_product.rb`
- Modify: `app/models/events/event_date_seat_map.rb`
- Modify: `app/models/events/event_seat.rb`
- Modify: `app/services/catalog/products/activate.rb`
- Modify: `app/services/catalog/products/deactivate.rb`
- Modify: `app/services/catalog/accesses/replace.rb`
- Modify: `config/locales/catalog/event_product.en.yml`
- Modify: `db/migrate/20260730010001_create_catalog_product_accesses.rb`
- Modify: `db/structure.sql`
- Create: `app/models/catalog/seat_section_product.rb`
- Create: `app/services/catalog/seat_section_eligibility.rb`
- Create: `app/services/catalog/product_seating_lock.rb`
- Create: `db/migrate/20261204100004_create_catalog_seat_section_products.rb`
- Modify: `config/locales/catalog/product_access.en.yml`
- Test: `test/models/catalog/product_access_test.rb`
- Test: `test/models/catalog/event_product_test.rb`
- Test: `test/models/events/event_date_seat_map_test.rb`
- Test: `test/models/events/event_seat_test.rb`
- Test: `test/models/catalog/seat_section_product_test.rb`
- Test: `test/services/catalog/seat_section_eligibility_test.rb`
- Test: `test/services/catalog/products/lifecycle_test.rb`
- Test: `test/services/catalog/accesses/replace_test.rb`
- Test: `test/services/catalog/products/seating_window_race_test.rb`
- Modify: `test/test_helper.rb`
- Create: `test/fixtures/events/venue_seat_map_revisions.yml`

**Interfaces:**
- `Catalog::ProductAccess#seating_mode` is `general_admission` by default for `type: "venue"`; non-venue access rows require it to be null. Assigned seating requires a non-retired ticket product and active map. Configure it on a draft product; activation requires a valid non-empty section mapping for every assigned-seat date. An active GA product cannot switch to assigned seating; assigned-to-GA transition atomically removes section mappings before the first seat hold. After freeze, only product retirement may disable an assigned access, because the retired product is permanently unsellable. Edit the original migration and add a DB check.
- `Catalog::SeatSectionProduct` joins one ticket `ProductAccess` (draft or active; never retired) to a section key on its event-date seat map. Persistence validates the full date mapping set. A section/seat cannot have two simultaneously eligible products; sequential ticket tiers may reuse a section only when product sale windows do not overlap.
- `Catalog::SeatSectionEligibility.call(event_date:, mappings:, section_keys: nil)` is a pure whole-configuration validator; it returns normalized mappings or a typed `seat_product_eligibility_overlap` failure. It validates the full end-exclusive sales-window set and does not resolve current offers by timestamp. Passing `section_keys:` validates a pending map replacement against its proposed section set.
- A stable sorted product advisory lock is acquired before sorted event-date inventory locks for access creation/update and sales-window mutation. Activation and retirement use the same product-then-date order; Task 3 configuration must use it across validation and persistence. Model-only validation outside a transaction remains side-effect-free; model saves revalidate under their write transaction and locks.
- A mapped access cannot move event dates or products. Reassigning a mapping cannot remove the final section mapping from an active assigned access. Switching an access to GA removes its mapping rows atomically. Product activation and retirement serialize with seating configuration and use persisted state under the product lock. Events models reject direct map state mutation/destruction and direct seat deletion; Catalog's configuration command validates whether an unfrozen map may be archived/replaced. Before freeze, `EventDateSeatMap.replace_snapshot!` updates the active snapshot in place and regenerates seats; Catalog validates retained/proposed mappings before invoking it.

- [x] **Step 1: Add failing tests** for GA defaults, non-venue null mode, assigned-mode map/ticket constraints, draft-ticket configuration, mapping scope/overlap/adjacency/reassignment, map archive/move/replacement, active final-mapping retention, mapped-window immutability/freeze transition, activation/retirement stale-state checks, standalone validation, direct last-seat deletion, and the access/window race.
- [x] **Step 2: Run focused model/service/lifecycle tests under `N_PLUS_ONE=1` and confirm expected failures before implementation.**
- [x] **Step 3: Implement the original migration edit, mapping table, full-set validator, stable product/date lock order, map/product lifecycle guards, and activation validation.**
- [x] **Step 4: Run focused tests, changed-file RuboCop, and disposable schema/migration verification.** Final focused coverage: 103 tests / 371 assertions; full suite: 4,366 tests / 21,047 assertions, 0 failures/errors, 5 skips. Full RuboCop: 2,292 files, no offenses; `git diff --check` clean. Final Task 2 reviewer approved the implementation.

### Task 3: Add organizer map authoring and catalog-owned date configuration

**Files:**
- Create: `app/services/events/seat_maps/create_draft.rb`
- Create: `app/services/events/seat_maps/update_draft.rb`
- Create: `app/services/events/seat_maps/publish.rb`
- Create: `app/controllers/events/venue_seat_map_revisions_controller.rb`
- Create: `app/services/catalog/event_date_seatings/configure.rb`
- Create: `app/controllers/catalog/event_date_seatings_controller.rb`
- Create: `app/policies/events/venue_seat_map_revision_policy.rb`
- Create: `app/policies/catalog/event_date_seating_policy.rb`
- Create: `app/serializers/events/venue_seat_map_revision_serializer.rb`
- Create: `app/serializers/catalog/event_date_seating_serializer.rb`
- Create: `config/locales/events/venue_seat_map.en.yml`
- Create: `config/locales/catalog/event_date_seating.en.yml`
- Modify: `postman/Digis API_collection.json`
- Modify: `postman/Digis API_collection.json`
- Modify: `app/models/events/venue_seat_map_revision.rb`
- Modify: `app/models/events/event_date_seat_map.rb`
- Modify: `app/models/events/event_seat.rb`
- Modify: `db/migrate/20261204100001_create_events_venue_seat_map_revisions.rb`
- Modify: `db/structure.sql`
- Modify: `config/routes.rb`
- Test: `test/integration/events/venue_seat_map_revisions_test.rb`
- Test: `test/integration/catalog/event_date_seatings_test.rb`
- Test: focused service tests under `test/services/events/seat_maps/`.
- Test: focused service tests under `test/services/catalog/event_date_seatings/`.

**Interfaces:**
- Venue map drafts are created through an event-date route and authorized against the managed event at that venue. Draft revisions persist `created_by_id` and `source_event_id`, allowing source-event managers to collaborate while preventing unrelated event managers from editing them. Published revisions are immutable and reusable venue templates. Publish validates map schema/size, stable keys, section/row references, and coordinate bounds. Product eligibility belongs to the Catalog date-configuration command, not venue-template publication.
- `Events::SeatMaps::Publish.call(revision:, actor:, idempotency_key:)` returns the published revision and validation errors as typed business failures.
- Revision CRUD routes are event/date scoped under `/events/:event_id/event_dates/:event_date_id/venue_seat_map_revisions`; the controller verifies the date has a venue and that the draft revision belongs to that venue. Drafts are editable only by managers of their source event (or platform administrators); published revisions may be reused on other event dates at the same venue.
- `Catalog::EventDateSeatings::Configure.call(event_date:, revision:, product_modes:, actor:, idempotency_key:)` acquires affected product advisory locks in sorted order, then the event-date seat-map advisory key, validates the complete proposed section/product mapping set, and replaces the active snapshot in place with bounded seat recreation before freeze. After freeze it refuses replacement or GA-mode disablement; retirement is the only path that clears assigned mode after freeze. It cannot archive a map while any assigned-seat access remains.
- `Events::EventDateSeatMap.replace_snapshot!(event_date:, revision:)` owns only the storage mutation: preserve the snapshot ID, derive physical seat rows from the validated published revision geometry, replace revision/seat rows atomically, and refuse changes after freeze. It does not load Catalog mappings. Seat rows are bulk inserted only after revision validation and under the shared date lock. Catalog configuration validates all proposed product/section mappings before invoking it.
- Domain ownership is intentionally split: Events owns venue layout revisions, event-date snapshots, and physical seat rows; Catalog owns date/product seating modes, section eligibility, and product-scoped reads/writes. Catalog may depend on Events, but Events models/services do not query Catalog mappings. Direct map-state updates and direct seat destruction are rejected; Catalog configuration is the only map archive/replacement orchestration path.
- The event-date configuration wire route remains `PATCH /events/:event_id/event_dates/:event_date_id/seating`, but its controller, policy, serializer, and command are Catalog-owned because it updates product modes and mappings. It returns the current map revision and per-product/date modes and eligible sections.
- Seat blocking is deferred to Task 5, where the reservation/assignment facts exist to reject blocking held or sold seats. Do not expose an incomplete status mutation in Task 3.
- Configuration acquires sorted product locks before the shared event-date seat-inventory advisory lock, then locks map/seat rows in deterministic order. Product-scoped reads and seat-blocking commands are owned by Catalog.
- `ProductAccess.seating_mode` plus section mappings define per-product/date assigned-seat versus GA behavior.

- [x] **Step 1: Write failing integration/service tests** named `organizer_can_create_and_publish_revision`, `foreign_organizer_cannot_edit_or_publish_another_event_draft`, `publish_rejects_duplicate_keys_and_bad_geometry`, `event_date_configuration_snapshots_published_revision`, and `on_sale_map_cannot_be_replaced`; assert source-event scoping, map version, seat rows, audit event, and 403/404/409 responses.
- [x] **Step 2: Run the tests and confirm expected authorization/validation failures.**
- [x] **Step 3: Implement the organizer APIs through command services**, with Pundit, atomic `Core::Audit::Record` writes, safe serializers, localized errors, and standard JSON response helpers.
- [x] **Step 4: Verify replay/no-op behavior via the shared idempotency assertions**, plus missing-key HTTP 400 integration coverage.
- [x] **Step 5: Run routes, focused tests, RuboCop, and `N_PLUS_ONE=1`.**
- [x] **Step 6: Synchronize Task 3 routes and safe request examples in Postman.**

### Task 4: Add bounded catalog-owned public seat-map and availability reads

**Files:**
- Create: `app/services/catalog/public/seat_map_query.rb`
- Create: `app/serializers/catalog/public/seat_map_serializer.rb`
- Create: `app/serializers/catalog/public/seat_section_serializer.rb`
- Create: `app/serializers/catalog/public/event_seat_serializer.rb`
- Create: `app/controllers/catalog/public/seat_maps_controller.rb`
- Create: `app/serializers/catalog/public/product_access_serializer.rb`
- Modify: `app/serializers/catalog/public/event_product_serializer.rb`
- Modify: `config/routes.rb`
- Test: `test/services/catalog/public/seat_map_query_test.rb`
- Test: `test/integration/catalog/public_seat_maps_test.rb`
- Test: public event product serializer/integration tests for date-scoped seating signals.

**Interfaces:**
- `Catalog::Public::EventProductSerializer` includes date-scoped venue access with `event_date_id`, `seating_mode`, and `seat_map_url` for assigned-seat offers; no event-wide mode flag is added.
- `Catalog::Public::SeatMapQuery.call(event_date:, event_product:, section_key:, cursor:, limit:, at:)` derives the product access and returns map revision metadata, bounded seat-state rows, next cursor, and no purchaser identity.
- `GET /public/events/:event_slug/event_dates/:event_date_id/seating?event_product_id=:id` returns the public map/section summary only for an assigned-seat offer on that date.
- `GET /public/events/:event_slug/event_dates/:event_date_id/seating/sections/:section_key/seats?event_product_id=:id` returns at most 500 seat states per page; the offer must be eligible for that section.
- Public availability is advisory; checkout remains authoritative. Short cache keys include event-date map revision and section; no cached data is used for hold decisions.

- [x] **Step 1: Add failing tests** named `unconfigured_date_has_no_public_map`, `ga_offer_returns_no_seat_inventory`, `section_read_is_product_scoped`, `seat_page_is_bounded`, and `public_map_never_exposes_buyer_or_qr_data`; assert exact status, max page size, and omitted sensitive fields.
- [x] **Step 2: Confirm the tests fail for missing route/query/serializer.**
- [x] **Step 3: Implement the grouped/bounded query and public serializers/controller.**
- [x] **Step 4: Run `N_PLUS_ONE=1 bin/rails test test/services/catalog/public/seat_map_query_test.rb test/integration/catalog/public_seat_maps_test.rb`.**

### Task 5: Reserve selected seats atomically through admission checkout

**Files:**
- Create: `app/services/catalog/inventory/reserve_seats.rb`
- Create: `app/services/catalog/inventory/commit_seats.rb`
- Create: `app/services/catalog/inventory/release_seats.rb`
- Create: `app/models/catalog/event_seat_reservation.rb`
- Create: `app/services/catalog/event_seat_operations/set_status.rb`
- Create: `app/controllers/catalog/event_seats_controller.rb`
- Create: `app/policies/catalog/event_seat_policy.rb`
- Create: `db/migrate/20261204100005_create_catalog_event_seat_reservations.rb`
- Modify: `app/services/catalog/inventory/commit.rb`
- Modify: `app/services/catalog/inventory/release.rb`
- Modify: `app/services/catalog/inventory/expire.rb`
- Modify: `app/services/orders/admission_selections/validate_line.rb`
- Modify: `app/services/orders/admission_selections/create.rb`
- Modify: `app/services/orders/admission_selections/request_otp.rb`
- Modify: `app/services/orders/create_checkout.rb`
- Modify: `app/values/orders/admission_selection_envelope.rb`
- Modify: `app/values/orders/admission_selection_context.rb`
- Modify: `config/routes.rb` only if the selected-seat wire shape requires no new route.
- Add: `PATCH /events/:event_id/event_dates/:event_date_id/seats/:seat_id` routed to `catalog/event_seats#update` for audited block/reopen.
- Test: `test/services/catalog/inventory/reserve_seats_test.rb`
- Test: `test/services/catalog/inventory/commit_seats_test.rb`
- Test: `test/services/catalog/inventory/release_seats_test.rb`
- Test: `test/services/catalog/event_seat_operations/set_status_test.rb`
- Test: `test/integration/catalog/event_seats_test.rb`
- Test: existing `test/services/orders/admission_selections/` tests and `test/integration/orders/admission_selections_test.rb`.

**Interfaces:**
- Each assigned-seat line carries `seat_assignments: [{event_date_id, package_unit_number, admission_position, seat_id}]`; GA lines omit it.
- Selection requires exactly one distinct seat per package-unit/admission-position pair for each assigned-seat date (`package_quantity * admissions_per_unit` per seated date); GA dates have none. A multi-date ticket can mix mapped and GA dates.
- `Catalog::Inventory::ReserveSeats.call(reservation_group_id:, order_item:, event_date_id:, seat_assignments:, expires_at:)` locks event-date advisory keys in sorted order before the reservation group and sorted seat rows, validates product/section/date eligibility, sets `seat_inventory_frozen_at` in the same transaction as the first hold, and creates all-or-none held rows bound to order item and slot coordinates.
- `Catalog::EventSeatOperations::SetStatus.call(seat:, status:, actor:, reason:, idempotency_key:)` rejects a seat with an active hold or assignment, locks its event date and seat row, writes only allowed available/blocked status changes, and records an audit event.
- `ReserveSeats` calls `event_date_seat_map.freeze_inventory!(at:)` after taking the advisory/map-row lock and inside the reservation transaction; Task 1 must not query reservation/assignment tables from later tasks.
- For multi-date selections, acquire each event-date advisory lock in sorted ID order before the existing reservation-group/seat-row locks. Seat release and assignment closure follow the same event-date lock order.
- Reservation/replay fingerprints include seat assignments and date/slot coordinates. `Idempotency-Key` replay returns the same seat holds; changing seat selection with the same key conflicts.
- Cash and Chapa orders use the same reservation group and seat locking path.

- [x] **Step 1: Add failing tests** named `assigned_line_requires_one_seat_per_slot_and_date`, `rejects_duplicate_or_foreign_seat_ids`, `mixed_ga_and_seated_dates_reserve_the_correct_pools`, `selection_replay_returns_same_holds`, and `changed_seat_selection_conflicts_on_same_key`.
- [x] **Step 2: Add a concurrency test** where two checkout transactions contend for one seat; assert one success, one conflict, one active hold, and no partial reservations/order artifacts for the loser.
- [x] **Step 3: Run focused tests under `N_PLUS_ONE=1` and verify they fail before implementation.**
- [x] **Step 4: Implement sorted seat locking and seat reservations inside the existing checkout transaction.**
- [x] **Step 5: Wire commit/release/expiry into existing reservation-group lifecycle**, preserving the count-based GA path untouched.
- [x] **Step 6: Re-run admission selection, checkout, inventory lifecycle, and concurrency suites.**

### Task 6: Assign seats to admission slots and preserve lifecycle behavior

**Files:**
- Create: `app/models/ticketing/admission_slot_seat_assignment.rb`
- Create: `app/services/ticketing/admission_slot_seat_assignments/assign.rb`
- Create: `app/services/ticketing/admission_slot_seat_assignments/release.rb`
- Create: `app/services/catalog/inventory/extend_seats.rb`
- Create: `db/migrate/20261204100006_create_ticketing_admission_slot_seat_assignments.rb`
- Modify: `app/services/ticketing/packages/issue.rb`
- Modify: `app/services/ticketing/outbox_handlers/order_fulfilled.rb`
- Modify: `app/models/ticketing/admission_slot.rb`, `app/models/ticketing/ticket.rb`, `app/models/events/event_date.rb`, `app/models/events/event_seat.rb`, and `app/models/catalog/event_seat_reservation.rb` for assignment associations.
- Modify: `app/services/orders/accept_payment.rb` and `app/services/orders/expire_checkout.rb` to validate and extend seat holds through settlement grace.
- Modify: `app/services/catalog/inventory/release_seats.rb` to release only the exact refunded seat reservations.
- Modify: `app/serializers/ticketing/ticket_wallet_serializer.rb`
- Modify: `app/services/orders/gift_purchases/expire.rb`, `app/services/ticketing/registrations/expire_gift_claim.rb`, and `config/initializers/ticketing_outbox_handlers.rb` so unused gift seats release at event end and successful refunds release only after terminal access revocation.
- Admission-slot seat assignment runs from `Ticketing::Packages::Issue`, the shared ticket/slot issuance transaction used by ordinary fulfillment and gift claims; no direct transfer/resale mutation is needed because the durable ticket/slot identity is unchanged.
- Modify: wallet Postman example to include the optional slot-level seat projection.
- Test: `test/models/ticketing/admission_slot_seat_assignment_test.rb`
- Test: `test/services/ticketing/admission_slot_seat_assignments/assign_test.rb`
- Test: `test/services/ticketing/admission_slot_seat_assignments/release_test.rb`
- Test: `test/services/catalog/inventory/extend_seats_test.rb`
- Test: `test/services/orders/assigned_seat_late_payment_test.rb`
- Test: `test/integration/ticketing/assigned_seat_wallet_test.rb`
- Test: `test/services/ticketing/admission_slot_seat_assignments/ownership_test.rb`
- Test: existing package issue, order fulfillment, cancel/refund, transfer, and resale suites.
- Test: existing gift-purchase claim/expiry/refund suites with assigned-seat gift lines.

**Interfaces:**
- `Ticketing::AdmissionSlotSeatAssignments::Assign.call(ticket:, order_item:, unit_number:, at:)` finds committed seat reservations for that order-item package unit, matches `(event_date_id, admission_position)` to created slots, and creates one assignment per slot/date. Repeated issuance is idempotent.
- `Ticketing::AdmissionSlotSeatAssignments::Release.call(refund_item: nil, gift_purchase: nil, at:)` closes assignment rows only after a successful refund and terminal date/package access revocation, or after an expired incomplete gift claim's ticket is void. It never releases for `created`, `processing`, `manual_review`, or failed refunds.
- `Catalog::Inventory::ReleaseSeats` receives the exact reservation IDs being released; whole-order-item release would free unrelated package units or dates. The reservation group and event-date locks remain the inventory authority.
- While the current payment attempt is in settlement grace, `ExpireCheckout` extends held seat reservations to the same provider deadline. `AcceptPayment` treats seat reservations as authoritative eligibility and commits them through the existing inventory-group command; late verified success after release becomes `late_payment` and never reissues the ticket.
- `Ticketing::AdmissionSlot` stays the durable attendee/admission identity; assignment history is append/close-only and transfers/resale retain the seat on the same ticket.
- Wallet/organizer projections expose section, row, seat label, and event date; QR credentials remain unchanged.

- [x] **Step 1: Add failing tests** for grouped/multi-date slot assignment, duplicate active assignment, GA behavior, and wallet seat projection.
- [x] **Step 2: Add late payment tests** proving a verified success after hold expiry/resale uses `late_payment` reversal and does not steal the seat or issue a second ticket; also prove success inside settlement grace commits the extended seat hold.
- [x] **Step 3: Add refund/gift lifecycle tests** for pending/manual review, successful package/date refunds, unclaimed and pending-consent gift expiry, claimed-gift retention, and transfer/resale ownership retention.
- [x] **Step 4: Implement assignment linking at the shared `Ticketing::Packages::Issue` slot-creation seam**, covering outbox fulfillment retries and gift claims in one transaction.
- [x] **Step 5: Run focused order/payment/refund/ticket/marketplace suites under `N_PLUS_ONE=1`, including settlement-grace extension and late-success resale recovery.**

### Task 7: Add shared box-office sale, first-class cash tender, and cash-refund lifecycle

**Files:**
- Create: `app/controllers/box_office/sales_controller.rb`
- Create: `app/policies/box_office/sale_policy.rb`
- Create: `app/services/box_office/sales/create.rb`
- Create: `app/models/orders/manual_tender.rb`
- Create: `app/services/orders/accept_manual_tender.rb`
- Create: `app/services/orders/accept_order_sale.rb`
- Create: `app/services/orders/resolve_manual_order_refund.rb`
- Create: `app/models/events/event_cancellation_manual_tender.rb`
- Create: `app/services/events/cancellation/process_manual_tender.rb` and `app/services/events/cancellation/refresh_progress.rb`
- Create: `db/migrate/20261204100007_create_orders_manual_tenders.rb`
- Create: `db/migrate/20261204100008_create_events_event_cancellation_manual_tenders.rb`
- Modify: `db/migrate/20260813090004_create_finance_ledger_entries.rb` and `app/models/finance/ledger_entry.rb` to add a nullable manual-tender source, preserving exactly one accepted sale source.
- Modify: `db/migrate/20260812090011_create_refunds.rb` and `app/models/orders/refund.rb` so event refunds reference exactly one of provider payment or manual tender; billing-purchase refund ownership remains unchanged.
- Modify: `db/seeds/base.rb` to seed `box_office.sale.accept` and grant it only to the intended owner/admin/event-manager roles; scanner-only staff remain excluded.
- The new manual-tender migration adds FKs from `finance_ledger_entries.manual_tender_id` and `orders_refunds.manual_tender_id` after creating `orders_manual_tenders`.
- Modify: `app/models/events/event_cancellation.rb`, `app/services/events/cancellation/prepare_batch.rb`, and `app/jobs/events/process_cancellation_batch_job.rb` to snapshot and process accepted cash tenders without routing them through provider refund submission.
- Modify: `app/serializers/events/event_cancellation_serializer.rb` to expose manual-tender refund totals separately from provider-payment counters.
- Modify: `app/services/events/authorization_resolver.rb`, `app/policies/box_office/sale_policy.rb`, and `db/seeds/base.rb` to authorize owners/admins and event managers while excluding scanner-only staff.
- Modify: `app/services/orders/admission_selections/create.rb`, `app/services/orders/admission_selections/checkout_dispatcher.rb`, `app/values/orders/admission_selection_context.rb`, and `app/services/ticketing/registrations/submit.rb` for a server-only staff attestation; walk-up identities remain unverified and registrations retain `source: "walk_up"`.
- Modify: `app/services/orders/accept_payment.rb`, `app/services/orders/fulfill_order.rb`, and `app/services/ticketing/registrations/confirm_paid.rb` to share accepted-sale completion without changing Chapa verification or inventing an `Orders::Payment` for cash.
- Modify: `app/controllers/box_office/sales_controller.rb`, `app/serializers/box_office/sale_serializer.rb`, and `config/routes.rb` for the authorized API contract.
- Modify: `app/services/orders/create_item_refund.rb` and `app/models/orders/refund.rb` so a cash refund creates a durable `manual_review` obligation tied to its original tender.
- Modify: `app/services/orders/submit_refund.rb`, `app/services/orders/reconcile_refund.rb`, `app/services/orders/apply_refund_result.rb`, `app/services/finance/post_refund.rb`, and `config/initializers/orders_outbox_handlers.rb` so manual refunds can never enter provider refund submission.
- Edit the original refund-item migration to validate manual-tender source order scope while preserving the migration history rule.
- Modify: `app/services/orders/accept_payment.rb` to delegate post-verification order acceptance to `Orders::AcceptOrderSale`.
- Modify: `app/services/finance/post_accepted_sale.rb` to accept exactly one provider payment or manual tender as sale evidence.
- Create: `app/services/orders/resolve_manual_order_refund.rb` and extend the existing admin refund-resolution route/policy path to resolve cash refund obligations with actor, amount, currency, reason, and evidence reference.
- Modify: `app/controllers/admin/orders/refund_resolutions_controller.rb`, `app/policies/admin/orders/refund_resolution_policy.rb`, and `test/integration/admin/orders/refund_resolutions_test.rb` to authorize and test manual-tender refund resolution alongside the existing billing case.
- Modify: `config/routes.rb`, payment/sale serializers, locales, and audits.
- Test: `test/integration/box_office/sales_test.rb`
- Test: `test/services/box_office/sales/create_test.rb`
- Test: `test/services/orders/accept_manual_tender_test.rb`
- Test: `test/services/orders/resolve_manual_order_refund_test.rb`
- Test: `test/services/events/cancellation/process_manual_tender_test.rb`
- Test: existing `test/services/finance/post_accepted_sale_test.rb`

**Interfaces:**
- `POST /box_office/events/:event_id/sales` is event/organization staff-authorized and requires `Idempotency-Key`; it accepts `attendee_phone`, the same item/seat selection envelope, and exactly one tender: `{type: "chapa", payment_method: "telebirr|card|bank|cbebirr"}` or `{type: "cash", tendered_minor: Integer, receipt_reference?: String}`.
- `BoxOffice::Sales::Create.call(event:, actor:, attendee_phone:, items:, tender:, idempotency_key:)` normalizes the phone, resolves/creates the existing shadow user without marking it phone-verified, creates the walk-up order/seat holds, then dispatches Chapa checkout or an authorized manual cash acceptance.
- The walk-up registration command receives a server-only staff-attestation capability after box-office authorization; public clients cannot submit this flag, and existing attendee identity verification state is never changed by a cashier-entered phone number.
- Zero-total walk-up admissions need no tender record; a positive cash tender over a zero total is rejected rather than silently kept.
- The server builds price/fee/currency totals; cash cannot set order status or accepted amount. `tendered_minor` must cover the server total; the server records amount due and change.
- Sale idempotency is scoped to event and cashier, not the attendee identity; a keyed request digest binds phone, selected lines/seats, and tender shape so a changed retry conflicts without persisting raw contact or tender data.
- `Orders::ManualTender` stores the authenticated accepting actor, tendered/received/change amounts, currency, receipt reference, acceptance timestamp, and request idempotency digest. It is not an `Orders::Payment` and has no provider callback or provider fee.
- `Orders::AcceptOrderSale.call(order:, payment: nil, manual_tender: nil, at:)` requires exactly one accepted source and owns the shared order lock, reservation commit, registration/purchase-limit confirmation, fulfillment outbox, and sale-ledger posting. `Orders::AcceptPayment` calls it only after provider verification; `Orders::AcceptManualTender` calls it only after authorized staff records received cash.
- `Finance::PostAcceptedSale.call(payment: nil, manual_tender: nil, at:)` requires exactly one source and writes an immutable ledger row referencing it. Cash refunds use the existing durable manual-resolution fields and do not release seats until resolved.
- Event cancellation snapshots accepted manual tenders separately from provider payments. The cash processor creates refund obligations in `manual_review`, including accepted ticket lines whose issuance outbox has not yet produced a ticket row; it never calls the provider and leaves cancellation processing incomplete until finance resolves all cash refunds with evidence.
- `Orders::ResolveManualOrderRefund.call(refund:, actor:, amount_minor:, currency:, reason:, evidence_reference:, idempotency_key:)` only resolves a manual-tender refund after evidence that the original payer was repaid; it delegates to seat/ticket release only after `Orders::Refund` becomes `succeeded`.

- [x] **Step 1: Add failing tests** for cashier authorization, shadow/existing attendee identity, Chapa pending checkout, cash amounts/change/underpayment, idempotency replay/conflict, accepted-sale ledger provenance, and cash-refund lifecycle.
- [x] **Step 2: Add finance/refund/cancellation tests** proving manual-review obligations, evidence-gated resolution, seat retention until success, and cancellation progress waiting for cash refunds.
- [x] **Step 3: Run tests and confirm failures before implementing.**
- [x] **Step 4: Implement the staff sale route and cash/manual tender path without changing provider `Orders::Payment` semantics.**
- [x] **Step 5: Run box-office Chapa/manual, provider callback, finance, manual refund-resolution, cancellation, gift, and seat-concurrency tests under `N_PLUS_ONE=1`.**

### Task 8: Synchronize API artifacts and run full regression verification

**Files:**
- Modify: `postman/Digis API_collection.json`
- Modify: map/box-office API docs and any event/ticket API contract docs identified by existing conventions.
- Test: `test/integration/events/public_seat_maps_test.rb`
- Test: `test/integration/orders/admission_selections_test.rb`
- Test: `test/integration/box_office/sales_test.rb`
- Test: relevant `test/integration/ticketing/`, `test/services/orders/`, `test/services/finance/`, `test/services/catalog/inventory/`, and `test/integration/marketplace/` suites.

**Interfaces:**
- Postman documents draft/publish/configure, public map/section reads, seat-assignment payloads, online Chapa, and cash/manual box-office tender; use placeholders only for secrets and QR tokens.

- [x] **Step 1: Update Postman examples and assert they parse as JSON.**
- [x] **Step 2: Run full feature regression under `N_PLUS_ONE=1`**, including all APIs and lifecycle suites above.
- [x] **Step 3: Run `bundle exec rubocop` and `bin/rails zeitwerk:check`; resolve changed-file offenses and load errors.**
- [x] **Step 4: Run the migration sequence against a fresh development/test database and verify seat inventory/assignment constraints.**
- [x] **Step 5: Reconcile Render preview reset/seed requirements before deployment; do not reset or deploy without the user's explicit follow-up approval.**
