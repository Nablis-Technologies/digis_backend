# Box-office sales

`POST /box_office/events/:event_id/sales` is the authenticated cashier workflow
for in-person admissions. It creates a normal `walk_up` order and uses the same
registration, inventory, seat-reservation, ticket-issuance, and finance paths as
online checkout. Cash is not represented as a provider `Orders::Payment`.

## Authorization and identity

- The request requires a Bearer access token and `Idempotency-Key`.
- Platform admins and event/organization owners, admins, and event managers
  may sell for an event. Scanner-only assignments are not sales authority.
- `attendee_phone` is normalized to the platform's Ethiopian mobile format.
  The system resolves an existing account or creates an unverified shadow user.
  Cashier entry does not verify the attendee's phone or alter an existing
  account's verification state.
- The walk-up registration uses a server-only staff-attestation capability; it
  is never accepted from request JSON.
- The sale key is scoped to the event and cashier. Reusing it with a changed
  attendee, item/seat selection, tender, or receipt reference returns an
  idempotency conflict. Keep the same key for an exact retry.

## Request

```json
{
  "sale": {
    "attendee_phone": "+251911234567",
    "items": [
      {
        "event_product_id": "<product-uuid>",
        "quantity": 1,
        "selected_event_date_id": "<event-date-uuid>",
        "answers": [],
        "consents": [],
        "seat_assignments": []
      }
    ],
    "tender": {
      "type": "cash",
      "tendered_minor": 1250,
      "receipt_reference": "COUNTER-1234"
    }
  }
}
```

`charge_currency`, price, fees, discounts, and due amount are server-owned from
the event and product quote. For assigned seating, provide the same per-slot
`seat_assignments` used by online admission checkout. A zero-total admission
needs no tender record; if using `type: "cash"`, set `tendered_minor` to `0`.

Choose one tender:

- Cash: `{ "type": "cash", "tendered_minor": <integer>, "receipt_reference": "..." }`.
  The amount must cover the calculated total. The server records amount due,
  amount received, and change.
- Chapa: `{ "type": "chapa", "payment_method": "telebirr" }` (or another
  supported order payment method). The response contains a normal pending order,
  processing payment attempt, and hosted checkout URL. It is not treated as
  paid until the existing verified provider callback path accepts it.

## Response

The response includes a safe order summary and exactly one payment source:

- Cash sale: `order.status` is `fulfilled`; `payment` is `null`; `manual_tender`
  is `accepted` and contains `amount_due_minor`, `received_minor`,
  `tendered_minor`, `change_minor`, `currency`, receipt reference, and acceptance
  time.
- Chapa sale: `order.status` is `pending_payment`; `manual_tender` is `null`;
  `payment` includes its provider/method/status, amount/currency, and
  `checkout_url`.

The ticket issuance outbox receives the same fulfilled order items for either
accepted source. Manual cash posts one immutable finance sale fact tied to the
manual tender and has no provider fee or callback.

## Cash refunds and event cancellation

Event cancellation snapshots manual tenders separately from provider payments.
For each eligible cash order item it creates a durable `manual_review` refund
and never calls Chapa. These refunds are payable to the original order payer.
Cancellation remains in progress until finance resolves all cash refund
obligations with the exact amount/currency, reason, and evidence reference via
`POST /admin/orders/refunds/:id/resolve_manual`. Only then is the refund marked
`succeeded`, finance posts the negative refund fact, and the existing refund
outbox revokes the ticket/releases its seat. Seats stay unavailable while the
cash refund is unresolved.

The event-cancellation projection reports provider payment counts separately
from manual-tender refund counts; cash obligations are not mislabeled as
provider payments.
