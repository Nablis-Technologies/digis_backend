# Public Projections and Payment Recovery Implementation Plan

## Objective

Resolve the confirmed frontend/backend gaps G-64 through G-68 from `BACKEND_GAPS (10).md`, preserving the existing provider-verification, checkout, inventory, and authorization boundaries.

## Scope

1. **G-68 — payment inbox recovery:** Add a bounded scheduled recovery for stale, nonterminal payment-event inbox rows. Re-enqueue through a new deterministic recovery outbox event, so the existing `Orders::ProcessPaymentEventJob` and `Orders::ProcessPaymentEvent` remain authoritative. Permit one recovery event per inbox row; after that, emit an operator-visible warning and stop automatic recovery. Do not accept a payment based only on webhook fields or bypass Chapa verification.
2. **G-65 — parking availability:** Return the existing safe `unavailable` state for credential-bearing non-ticket products until parking admission/fulfillment is supported; never dereference a missing ticket type.
3. **G-67 — ticket activation readiness:** Reject activation of ticket products without at least one event-date access, leaving the product draft.
4. **G-64 — public card date count:** Batch-compute the count of scheduled/postponed upcoming or ongoing event dates and expose `upcoming_event_date_count` in card projections; preserve the separate recurrence signal and bounded date preview.
5. **G-66 — public attendance format:** Expose only `in_person`, `online`, `hybrid`, or `unspecified` on public date projections, derived from physical venue and configured event stream presence. Do not expose stream provider IDs, playback credentials, or stream configuration.

## Implementation Sequence

1. Add focused regression tests for the five findings and confirm they fail for the reported behavior.
2. Implement G-68 with a small reconciliation service/job and a production recurring schedule. Ensure stale rows are selected in bounded batches, locked safely, and recovery publication is idempotent. Test that terminal/new rows are ignored, only one recovery outbox event is created, and existing payment verification remains the only fulfillment path.
3. Fix G-65 and G-67 with focused service changes and regression tests.
4. Add the batched public date-count projection and safe per-date attendance format. Update preload/query behavior, serializers, integration tests, and Postman examples.
5. Update tracker rows G-64–G-68 with implementation/test status without claiming deployment or live payment success.
6. Run focused tests under `N_PLUS_ONE=1`, targeted RuboCop, Postman JSON validation, and `git diff --check`.

## Constraints and Risks

- Do not create another test payment or manually fulfill/refund the already-paid test order.
- Duplicate payment-event delivery remains safe because processing is idempotent and revalidates Chapa references, amount, and currency.
- The recovery path is deliberately one-shot; persistent memory exhaustion requires operator action or a larger service plan, not an unbounded queue loop.
- Public attendance is a derived hint, not a guarantee that a stream is currently available.
- No schema migration is expected; if implementation evidence requires one, stop and revise the plan before adding it.

## Completion Criteria

- Regression tests reproduce each gap before the fix and pass after it.
- The recovery reconciler proves one-shot behavior and skips completed/ignored events.
- Public projections stay bounded and do not leak stream credentials.
- Tracker clearly distinguishes local verification from deployment/live verification.
