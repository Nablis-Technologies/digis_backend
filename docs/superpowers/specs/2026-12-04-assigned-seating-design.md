# Optional Assigned Seating Design

Date: 2026-12-04
Status: Approved for planning; box-office buyer-identity default pending confirmation
Related gap: G-43 (`seat_map`) and the previously deferred full seating system

## Intent

Add real, optional assigned seating without changing the existing general-
admission experience. Organizers who need reserved seats can publish a layout
and enable it for selected event dates; all other events and dates continue to
use the current quantity-based capacity model.

The system must prevent concurrent buyers, box-office staff, or retries from
selling the same physical seat twice. A seat's map position is presentation
data; the database seat inventory and reservation records are the authority.

## Current backend boundary

`Catalog::VenueCapacityReservation` reserves a count of people per event date
and product. `Ticketing::AdmissionSlot` represents an admission position within
an issued ticket package, not a physical venue seat. The public event-detail
gap G-43 mentions a reported `seat_map` field, but the backend has no seat-map
model, physical seat inventory, seat-selection command, or seat-to-ticket
assignment. Adding a public serializer field alone would not implement safe
assigned seating.

## Domain ownership and map-draft authorization

`Events` owns reusable venue-map revisions, event-date map snapshots, and the
physical `EventSeat` rows. `Catalog` owns product/date seating modes, section
eligibility, the organizer date-configuration command, and public map reads
that must be scoped to a selected ticket product. The date-configuration wire
route remains event-nested, but its controller and command are Catalog-owned;
Catalog may consume Events models/services, while Events map services do not
call Catalog eligibility commands. Seat status changes are also Catalog-owned
after seat-hold and ticket-assignment records exist, so the command can reject
changes to held/sold seats.

The Events model's snapshot replacement method is storage-only: it keeps the
snapshot ID and transactionally replaces revision/seat rows after freeze and
geometry checks, but does not load ProductAccess or section mappings. Catalog's
date-configuration command validates the complete proposed ProductAccess
mapping set first, then calls that storage method. Direct model status/date
mutation and direct seat destruction are rejected so callers cannot bypass
the Catalog orchestration.

A draft venue-map revision records `created_by_id` and `source_event_id`. It is
created through a managed event date with a venue, so managers of that source
event can collaborate on the draft. A draft without a source event is
platform-admin-managed. Publishing makes the revision immutable and reusable
on any event date at that venue; attaching it to another date remains an
explicit organizer action. This avoids inventing a global venue-owner/staff
model while preventing unrelated organizers from editing another event's
draft.

## Goals

- Make assigned seating opt-in per ticket product and event date, including
  dates where assigned-seat and general-admission products coexist.
- Let organizers create and publish versioned venue layouts and apply a
  published layout to an event date.
- Let attendees view a seat map and choose specific available seats as part of
  the existing ticket checkout.
- Use the same seat inventory for online and box-office sales from the first
  release.
- Support both Chapa-hosted checkout and an audited staff-confirmed cash sale
  at the box office; both use the same quote, seat hold, order acceptance,
  fulfillment, and finance-ledger path.
- Atomically hold seats with the order's existing inventory reservation;
  commit them only after verified payment or valid zero-total fulfillment.
- Assign one physical seat to each durable admission slot and expose those
  seat labels in buyer/organizer ticket projections without putting PII in
  the map.
- Preserve resale and transfer behavior: the physical seat follows the ticket
  package when its owner changes.
- Keep existing general-admission APIs and checkout behavior unchanged when a
  date has no assigned-seating configuration.

## Non-goals for the first release

- Reserved-seat rules for accessible seating companions or legally required
  allocations; the model may carry accessibility metadata, but those policies
  need a separate product/legal decision.
- Seat-specific price overrides. Existing ticket products and prices remain
  authoritative; organizers map products to eligible sections/seat groups.
- Self-service seat changes after purchase, seat swaps, or organizer
  reassignment after ticket issuance.
- Timed-entry, table/booth reservations, standing-zone admission, or parking
  bays. These remain separate capacity/admission products.
- An offline venue-map editor or scanner-side seat enforcement.

## Approaches considered

1. **Versioned venue layout plus normalized event-date inventory (recommended).**
   Store geometry and stable seat keys in an immutable published layout
   revision. When applied to an event date, create normalized seat inventory
   rows. This separates visual editing from sale state, supports safe checkout
   constraints, and lets event dates snapshot a map revision.
2. **Normalize every venue section, row, and seat as the authoring model.**
   This gives relational queries across reusable venue seats, but couples the
   map editor to many mutable records and makes revisions to a live event
   difficult to freeze and audit.
3. **Store only a static image or JSON seat map.** This is easy to render but
   cannot be the inventory authority or prevent double-selling a seat. It is
   insufficient for assigned seating.

Approach 1 is selected. Layout JSON is never used to determine whether a seat
is available or sold.

## Proposed product behavior

- Seating is configured per `Events::EventDate`, not as a required event-wide
  mode. A date with no map remains general admission. On a configured date,
  assigned-seat and GA ticket products may coexist.
- A venue layout is a versioned template with sections, rows, stable seat keys,
  display labels, coordinates, and non-sensitive attributes (for example,
  aisle or accessible-seat markers). Geometry uses integer coordinates in a
  fixed `0..10000` viewBox with supported primitives only (no arbitrary
  SVG/HTML). Published revisions are immutable.
- Applying a published revision to an event date creates an immutable
  event-date seating snapshot and one inventory row per sellable seat. A later
  venue-template edit does not mutate an on-sale event date.
- Before the first successful seat hold, organizers may replace the assigned
  snapshot. The first successful hold permanently sets
  `seat_inventory_frozen_at`; after that, the map revision and seat identity/
  geometry cannot be edited, inserted, or deleted. Inventory status alone may
  change from available to blocked/reopened through the audited seat operation.
- An assigned-seat `ProductAccess` must be a venue access for a non-retired
  ticket product and an event date with an active map snapshot. Draft ticket
  products may be configured before activation; activating one requires a
  valid section mapping for every assigned-seat date. Set assigned mode while
  the product is a draft; an active GA product cannot switch to assigned
  seating. An assigned access may be switched to GA through the organizer
  configuration flow, which atomically removes its now-dormant section
  mappings, but not after the event-date inventory freezes on its first hold.
  Product retirement is the exception: retirement atomically disables seating
  and clears mappings because the product becomes permanently unsellable.
- Catalog date configuration cannot archive a map while any assigned-seat
  access remains; Events models reject direct map status/date mutation and
  direct map destruction.
  It also cannot move to another event date while assigned accesses remain.
  Before the first hold, map replacement updates the existing date snapshot and
  regenerates its seats in place after validating every retained section
  mapping; after freeze it is forbidden. A mapped access cannot move to another
  event date or product, and reassigning its section mapping cannot remove the
  final section from an active assigned access. The final physical seat in a
  mapped section cannot be deleted directly. Mapped product sales windows are
  immutable; for a draft product, change a window by removing its section
  mapping, editing the window, then restoring and revalidating the mapping set.
- Product access creation, activation, retirement, and sale-window updates share
  a stable product-level advisory lock and acquire sorted event-date inventory
  locks afterwards. Decisions about active/retired product state are read from
  persisted state while holding that lock, not from potentially stale model
  associations.
- Each active ticket product's venue access for an event date is configured as
  assigned-seat or GA. Only ticket products (draft or active, never retired)
  may map sections; draft mapping is permitted so the complete configuration
  exists before activation. A GA product remains available on a map-enabled
  date; assigned-seat products map to eligible sections. A seat may be eligible
  for only one on-sale product at a time; sequential product tiers may reuse a
  section only when their sale windows do not overlap. The complete mapping set
  is validated under shared product/date inventory locks. Pricing uses
  existing product/price records; different tiers use different products, with
  no per-seat price overrides in the first release.
- For every assigned-seat date covered by a ticket line, selection includes
  exactly one distinct seat for each `(package_unit_number, admission_position)`
  pair. The count is `package_quantity * admissions_per_unit` per assigned
  date. A GA date has no seat assignments and continues to reserve count
  capacity. The server validates seat/date/slot/product eligibility and rejects
  client-supplied seat labels, section metadata, or prices.
- A ticket product covering multiple event dates may use different modes per
  date: assigned-seat dates require a seat per admission slot; GA dates do not.
  A single order may mix seated and GA products/dates.
- Each selected seat belongs to one admission slot for one event date within a
  ticket package. Existing package/individual credentials remain the admission
  credentials; seat labels are returned per date only in authorized wallet and
  organizer projections.
- Box-office staff create the same quote/order and seat holds as online sales.
  Chapa tender follows the existing hosted-payment and verified-callback path.
  Cash/manual tender requires authenticated, authorized staff acceptance that
  durably records tender type, amount due, tendered amount, change, currency,
  accepting actor, timestamp, and an optional receipt/reference. The server
  calculates the order total/change; the client cannot set order status or
  self-assert payment. Cash is a first-class manual-tender record, not a fake
  provider payment. Both tender sources use the same locked order acceptance,
  fulfillment, and finance-ledger path. Cash refunds create durable manual
  refund obligations to the original payer; seats remain unavailable until
  the refund is resolved.
  Only organization owners/admins and event managers with an explicit
  `box_office.sale.accept` permission may confirm cash; scanner-only staff do
  not receive this permission by default.
  The first release requires the attendee's phone at the counter and resolves
  or creates the existing shadow identity; staff entry is not phone
  verification. Ticket claiming continues through the existing guest-claim
  flow.

## Data ownership and integrity

Proposed domains and records (each new table gets its own migration):

- **Events:** immutable venue seat-map revisions, event-date map snapshots,
  and one `EventSeat` row per physical seat in an assigned date. Map geometry
  and seat identity live here; drafts retain the source event and creator for
  authorization, and each event date snapshots a revision without mutating the
  venue's reusable template. Each event-date snapshot has a one-way
  `seat_inventory_frozen_at` marker set on the first committed hold.
- **Catalog:** normalized section-to-ticket-product eligibility and seat
  reservation rows linked to the existing reservation group, order item,
  event date, and `Events::EventSeat`. Holds carry the event date,
  package-unit number, and admission position so fulfillment binds each seat
  to the intended admission slot/date.
- The proposed seating mode is stored on the existing date-scoped
  `Catalog::ProductAccess` venue row (`general_admission` by default or
  `assigned_seating` when a map is configured). This allows products for the
  same date to use different modes without inventing an event-wide switch.
- **Ticketing:** `Ticketing::AdmissionSlot` is the correct seat owner because
  a ticket package may grant multiple admissions (`admissions_per_unit`), each
  with a durable, independently delegatable position. A separate
  `AdmissionSlotSeatAssignment` record preserves assignment/release history
  with `event_date_id`; partial unique indexes ensure at most one active seat
  per slot/date and one active slot/date assignment per seat.
- **Orders:** an immutable `ManualTender` records a staff-confirmed cash
  acceptance separately from provider `Orders::Payment` attempts. It stores
  order, staff actor, due/tendered/change amounts, currency, optional receipt
  reference, idempotency identity, and accepted time. No API can self-assert a
  paid order.
- **Orders::Refund:** an obligation may reference either a provider payment or
  a manual tender. A cash refund uses durable manual-resolution evidence and a
  finance-authorized resolution command that records actor, amount, currency,
  reason, and payout/receipt reference to the original payer; provider refund
  submission stays on its existing path.
- **Finance:** the immutable sale ledger records exactly one accepted source:
  provider payment or manual tender. Cash and Chapa sales use the same order,
  seat-reservation, ticket-issuance, and organizer-settlement accounting path.

Use UUIDv7 IDs and explicit foreign keys. Add database uniqueness for stable
seat keys within a layout revision, event-date seat keys, one live hold per
seat, one active seat assignment per admission-slot/date, and one active
assignment per seat. Assignment history retains `assigned_at`, `released_at`,
and a typed release reason. Use check constraints for seat, hold, and
assignment states. Map replacement/configuration, seat blocking, reservation,
and release share one advisory lock per event date; acquire multiple date locks
in sorted date-ID order, then lock seat rows in sorted seat-ID order. The first
successful seat hold sets `seat_inventory_frozen_at` in the same transaction.
Database triggers prevent changing a frozen snapshot's revision/date or
inserting/deleting/changing seat identity/geometry beneath it; status may still
change through the seat operation when there is no active hold/assignment.
Uniqueness remains the final race guard. Expiration, cancellation, refund, and
payment callbacks must be idempotent.

`Events::EventDateSeatMap#freeze_inventory!(at:)` is the single model
transition for the one-way null-to-timestamp freeze. The calling reservation
service must already hold the shared event-date advisory lock and call it
inside the same transaction that writes the first seat hold.

The event-date inventory is a snapshot: a venue map revision can be reused by
many events/dates, while each event date has independent availability and
sales. Deleting or editing a venue map must not cascade into published or
sold event-date inventory.

## Checkout and lifecycle

1. Public discovery indicates `seating_mode` and exposes the published map
   revision reference only for dates configured for assigned seating.
2. Public map reads return map geometry separately from a bounded availability
   projection. Seat selection reads are advisory; checkout is authoritative.
3. Admission selection accepts seat assignments on ticket lines, keyed by
   event date, package unit, admission position, and seat ID. It validates one
   seat for each slot on assigned-seat dates, no seat assignments on GA dates,
   selected-product eligibility, and active seat state before creating or
   reusing registrations.
4. Checkout locks all selected seats deterministically and creates seat holds
   within the same transaction as order, ticket inventory, and venue-capacity
   reservations. On the first successful seat hold, it sets
   `seat_inventory_frozen_at` in that same transaction. Any conflict fails the
   entire basket without partial holds.
5. Chapa-verified payment, staff-confirmed cash tender, or valid zero-total
   checkout enters the same order-acceptance command. It commits seat holds,
   confirms registrations, issues packages/credentials, and posts the matching
   finance sale fact atomically.
6. For a paid gift line, the committed seat remains unavailable while the gift
   is pending recipient claim/consent. Once claim requirements complete, the
   issued ticket's admission slots receive the reserved per-date seat
   assignments. A gift is not exposed with an active QR before requirements
   complete; an unused gift expires at event end without reopening that past
   date's seat inventory. Refund/cancellation returns funds to the original
   payer and revokes the recipient's ticket/seat assignments after refund
   success.
7. Payment failure, checkout restart, or hold expiry releases the seats with
   the existing order/reservation lifecycle. A retry with the same
   idempotency key returns the same seat outcome; changed seat selection
   conflicts.
8. An organizer may block or reopen a seat only while it is unsold and has no
   active hold. The operation locks the seat and records an audit reason; an
   active hold returns a conflict. Sold seats are changed only through their
   ticket refund/revocation lifecycle.
9. Holds expire with the existing checkout expiry. If provider success arrives
   after expiry and the seat is no longer available, fulfillment is rejected
   and the existing late-payment reversal/refund path runs; the system never
   takes a seat from a later buyer.
10. A refund request, provider-pending state, or unresolved cash refund does not
    release a sold seat. For a whole-package refund, release all date-specific
    assignments only when the provider refund succeeds (or manual cash refund
    is explicitly resolved with evidence) and the ticket package is terminally
    revoked/refunded. For an existing date-scoped refund, release only that
    date's assignment after refund success and date access revocation.
    Failed/manual-review refunds keep seats unavailable. No per-seat partial
    refund inside one admission slot is invented. Event cancellation closes
    unsold seats and follows existing payer refund rules.
11. Resale and ticket transfer retain seat assignments on the same ticket;
    only ticket ownership/acquisition changes. A seat is never recreated or
    reassigned by matching buyer identity or seat label.

## API surfaces (proposed)

- Organizer venue-map draft/create/update/publish endpoints under the existing
  venue and event authorization boundaries. Publish validates unique stable
  seat keys, section/row membership, coordinate bounds, and a configured seat
  count limit before creating an immutable revision.
- Organizer event-date seating configuration endpoint to attach a published
  layout revision, choose assigned-seat or GA per ticket product, and map
  assigned-seat products to eligible sections before sale.
- The public product projection includes venue-access rows with
  `event_date_id`, `seating_mode`, and a `seat_map_url` only for assigned-seat
  access. It does not invent one event-wide seat-map flag when products on the
  same date may use different modes.
- Public event-date map and section-availability endpoints require the selected
  `event_product_id` so the server can derive its date access and show only
  sections that offer may sell; a section-scoped availability endpoint keeps
  large maps bounded.
  Provisional limits are 50,000 seats per map/date snapshot and 500 seat states
  per section page; load tests must validate or adjust these caps before
  implementation is approved.
- Existing admission-selection request gains an optional `seat_assignments`
  list on ticket lines (`event_date_id`, `package_unit_number`,
  `admission_position`, `seat_id`); the containing line already carries
  `event_product_id`. GA clients omit it and preserve existing behavior.
- A new authenticated box-office sale endpoint accepts the shared selection
  envelope plus either `tender: {type: "chapa"}` or
  `tender: {type: "cash", tendered_minor: integer, receipt_reference?: string}`.
  The server computes amount due/change, requires the cash tender to cover the
  amount due, records the accepting staff actor, and returns only a
  cashier-safe receipt/ticket summary.
- The existing `POST /admin/orders/refunds/:id/resolve_manual` route is extended
  to resolve cash-tender refund obligations with exact amount/currency,
  original-payer confirmation, reason, and evidence reference; only finance-
  authorized operators can mark the manual refund as succeeded.
- Organizer/attendee ticket projections return section, row, and seat labels
  only when authorized. QR tokens, buyer contact details, and internal
  reservation state never appear in public map payloads.

All mutating endpoints use the shared `Idempotency-Key` resolver, policy
authorization, audit logging for publish/configuration/blocking actions, and
explicit serializers/visibility. Postman examples must be updated with the
routes and payloads after the API design is approved.

## Performance and resilience

- Paginate/stream map authoring and inventory operations; enforce a maximum
  seat count per published map and per event date before allocation.
- Load a section's seat state in one bounded query; do not issue one query per
  seat or serialize reservations/attendee identities into the map.
- Public map availability may be cached briefly by event date and map revision;
  holds and checkout decisions are never served from cache.
- Keep GA list/discovery/checkout queries unchanged for dates with no map.
- Use the existing scheduled inventory-expiry/reconciliation approach for
  orphaned holds; recovery must not release a seat whose payment is still
  being verified.

## Rollout and migration

This is a new feature in development. Keep GA as the default; only dates with
an explicitly assigned published layout use seat inventory. New tables must
be separated one table per migration. Do not add columns to existing tables
with a forward migration under the repo's zero-debt development rule; if an
existing table must change, edit its original migration and rebuild the
preview database as planned. Before implementation, reconcile the actual
Render preview schema and seed data with the reset/rebuild workflow.

## Acceptance criteria

- GA event/date checkout, RSVP, inventory, and wallet behavior remain
  unchanged when no seating map is configured.
- One event date can mix assigned-seat and GA ticket products; dates
  independently use a map or remain GA, and every line follows its own mode.
- Two simultaneous checkouts cannot hold or sell the same seat. Expired,
  failed, replayed, or changed-idempotency requests have deterministic state.
- A successful paid and zero-total checkout assigns exactly one selected seat
  to each admission slot on each assigned-seat date; GA-date slots receive no
  seat. Multi-date passes can have a different seat per date.
- The attendee sees the purchased section/row/seat; a public map reveals
  availability and geometry only, not purchaser identity or QR credentials.
- Box-office and online checkout compete for the same event-date seat rows.
- Cash acceptance is role-authorized, idempotent, audited, amount/currency
  exact, and posts one manual-tender-backed finance sale. Chapa acceptance must
  still pass provider verification; neither path may bypass seat reservation.
- Cashier authorization is event/organization scoped; the request cannot
  self-assert that cash was received or set an order/payment status.
- Refund, cancellation, transfer, and resale preserve the invariants above.
- Published map revisions are immutable, and an on-sale event date cannot
  silently change its seat topology.
- Capacity/performance tests cover large layouts, section reads, concurrent
  checkout, and strict loading/N+1 detection.
- Group-ticket tests cover `admissions_per_unit > 1`, package quantity greater
  than one, and exact seat-to-admission-slot assignment through fulfillment,
  delegation, transfer, refund, and resale, including separate seat choices
  for every assigned-seat date on a multi-date pass.
- Gift tests prove paid seats remain reserved before recipient claim, no active
  QR is exposed before required consent, claim assigns the reserved seats to
  the recipient's slots, refund revokes/release only after success, and an
  unused gift expires at event end without being resold into a past date.

## Decisions recorded and deferred policy

- User-approved: seating is optional; a date may mix assigned-seat and GA
  products; box-office and online sales share the same inventory; section
  eligibility maps to existing ticket products/prices with no individual
  seat-price overrides in the first release.
- Design call: organizers may block or reopen only unsold, unheld seats with
  an audit reason. Sold seats stay governed by refund/revocation flows.
- Design calls from existing payment/refund behavior: a late verified payment
  after hold expiry cannot fulfill against a seat already sold to someone else;
  route it through the existing `late_payment` reversal/refund path. Refund
  requests or provider-pending/manual-review states do not release seats;
  release only after refund success and terminal ticket revocation.
- Design call for product tiers: a seat can be eligible for only one product
  with an active sales window at a time. Sequential product tiers may reuse a
  section only with non-overlapping sale windows; publication/configuration
  rejects overlapping eligibility.
- Provisional builder limits: integer normalized 0..10000 coordinates,
  supported primitives only, up to 50,000 seats per map/date and at most 500
  seat states per section page. Performance tests validate these caps.
- Deferred policy: accessibility attributes may be stored, but no eligibility,
  companion-seat, or presale restriction is invented. Confirm those policies
  before implementing restrictions or priority windows.
- Proposed default pending confirmation: box-office staff require attendee
  phone and resolve/create a shadow user without marking the phone verified;
  ticket claim continues through the existing guest-claim flow. Anonymous
  walk-up sales are not included unless explicitly requested.
