# Lab Activity 2 — Time-Travel Analytics for a Food-Delivery Platform

**GitHub repository:** `https://github.com/ShinjanLaha2026201005/SSD_LAB2`

## 1. Assumptions

**Staging table.** `staging_delivery_events` mirrors the CSV columns exactly
(`OrderRequestorID`, `OrderID`, `PartnerID`, `PINCode`, `Status`, `Timestamp`)
and is loaded via `LOAD DATA LOCAL INFILE` before either procedure is called.
`PartnerID` is stored as an empty string (not NULL) for `PendingAssignment`
events, matching the source data.

**Order-placement time.** `MonthofOrder` / `YearofOrder` are derived from
each order's *first* `PendingAssignment` timestamp, as specified.

**Partner attribution for dropped-and-reassigned orders.** An order is
attributed **in full to the final (last chronologically assigned) partner**
— i.e. whichever partner was holding the order when it reached its terminal
status. This is computed by walking each order's events in timestamp order
and keeping the most recent non-empty `PartnerID` seen.

This was chosen deliberately over `MAX(PartnerID)` (a naive first attempt),
because `MAX()` on a `VARCHAR` is a **lexicographic string comparison with
no relationship to time**. Concretely, for `OrderID='ORD-8'`:

```
PendingAssignment   (unassigned)   02:17
Accepted   PRT-189                 02:21
Dropped    PRT-189                 02:27   <- dropped the order
PendingAssignment   (unassigned)   02:27
Accepted   PRT-129                 02:28   <- actually delivers it
...
Delivered  PRT-129                 02:57
```

`'PRT-189' > 'PRT-129'` as strings (`'8' > '2'`), so `MAX(PartnerID)` would
attribute this successfully delivered order to PRT-189 — the partner who
dropped it and never touched it again — rather than PRT-129, who did all the
work. Attributing by *last chronological partner* avoids this and gives
every reassigned order's full lifecycle (pickup, delivery, or failure) to
the partner who actually owned that outcome. All status counts for an order
(including any `Dropped` events from earlier, failed attempts) are rolled
into this same final-partner bucket, since the order itself is a single
unit of work being tracked, not the individual assignment attempts.

**Time metrics for reassigned orders.** Each order can contain multiple
`PendingAssignment→Accepted`, `Accepted→PickedUp`, and
`PickedUp→ArrivedatDoorStep` pairs (one per assignment attempt). Per the
spec's own wording ("*average* minutes from PendingAssignment to the
*following* Accepted event, **per order**"), each such pair is measured
individually and averaged within the order before that order's single
average value is rolled up into the PIN/Partner/Month/Year bucket via
`AVG()`. `TimetoDeliver` is a single value per order: first
`PendingAssignment` to the (final) `Delivered` event.

**Unassigned orders.** If an order never receives a non-empty `PartnerID`
(e.g. cancelled while still `PendingAssignment`), it is attributed to the
literal partner value `'UNASSIGNED'`.

**Orders without a `PendingAssignment` event.** Excluded from
`deliverystatistics` (filtered via `MonthofOrder IS NOT NULL`) since the
grouping key cannot be determined. No such orders exist in the supplied
dataset, but the guard is kept for robustness.

**Re-runnability.** Both procedures `TRUNCATE` their target table before
repopulating it, so they can be called repeatedly without manual cleanup.

## 2. Requestor KPI rationale (`requestorstatistics`)

| KPI | Why it matters to an ops team |
|---|---|
| `TotalOrdersPlaced` | Baseline volume — denominator for every rate below, and a signal of customer engagement/value. |
| `TotalDelivered` | Successful-order volume; the core "did we do our job" number per customer. |
| `TotalCancelled` | Surfaces customers who back out before fulfillment — useful for catching UX/pricing friction. |
| `TotalDeliveryFailed` | Surfaces customers being let down by operations (not their own cancellations) — a service-quality signal distinct from `TotalCancelled`. |
| `CancellationRate` | Normalizes cancellations by volume so high-order customers aren't unfairly flagged just for having more orders. |
| `FailureRate` | Normalized failure rate — the number ops actually wants to monitor per-customer, e.g. to flag accounts worth a support outreach. |
| `AvgTimeToDeliver` | Customer-experienced speed; low-volume/high-AvgTimeToDeliver customers are churn risks worth investigating. |
| `MostUsedPIN` | Identifies a customer's "home" delivery area — useful for regional demand planning and for partner-assignment tuning in that zone. |

These were chosen (over, e.g., `MostFrequentPartnerID`) because they pair a
volume metric with a *normalized rate* for both major negative outcomes
(cancellation, failure), which is what an ops team would actually use to
triage which customers need attention, rather than raw counts that scale
with order volume.

## 3. Cursor vs. set-based processing (Task 4)

The metric I implemented with a cursor is `TimetoAccept` (and, by the same
mechanism, `TimetoPickup` / `TimetoArriveatDoorStep`). It **could** be
implemented with pure set-based SQL (e.g., `ROW_NUMBER()` /
`LEAD()`-style window functions to pair each `PendingAssignment` with the
next `Accepted` per order by timestamp), and on a dataset this size a
window-function version would likely run faster than a row-by-row cursor,
since MySQL's cursor loop pays per-row procedural overhead instead of a
vectorized set operation. The reason I used a cursor instead is that the
pairing logic here isn't just "nearest next row of type X" — it's a small
stateful walk (an event can close out an *open* Pending, Accepted, or
PickedUp marker, and a new event of the same type must overwrite a stale
unmatched one from an earlier, dropped attempt) that maps far more directly
onto imperative state-machine code than onto a single declarative window
expression. The trade-off is exactly what you'd expect: the cursor version
is easier to reason about step-by-step and trivial to extend with more
transition rules, at the cost of being slower and more verbose than the
equivalent set-based query would be.
