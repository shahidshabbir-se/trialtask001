# Tanyatrial

Minimal Encore.ts + Postgres solution for the `assign order to delivery run` workflow, with concurrency safety, atomicity, and retry-safe idempotency.

## Overview

The key design choice is to keep the correctness-critical workflow in Postgres, not in application code.

- Encore provides the HTTP API surface.
- Postgres owns the transaction, locking, sequencing, and idempotency state.
- The API layer is intentionally thin and translates database outcomes into HTTP responses.

This keeps the workflow easy to reason about under concurrency and avoids partial updates.

## Implemented Workflows

### `POST /dispatch/orders/assign`

Assigns an order to a delivery run by:

- linking the order to the run
- creating a stop
- allocating the next sequence within the run
- updating the order status to `assigned`

Request:

```json
{
  "orderId": "<uuid>",
  "deliveryRunId": "<uuid>",
  "idempotencyKey": "optional-key"
}
```

Response:

```json
{
  "orderId": "<uuid>",
  "deliveryRunId": "<uuid>",
  "stopId": "<uuid>",
  "sequence": 1,
  "orderStatus": "assigned",
  "idempotencyReplayed": false
}
```

### `POST /dispatch/stops/complete`

Completes a stop by:

- marking the stop as `completed`
- setting `completed_at`
- updating the related order status to `completed`

Request:

```json
{
  "stopId": "<uuid>",
  "idempotencyKey": "optional-key"
}
```

## Project Structure

- `dispatch/migrations/001_initial_schema.up.sql`
  Contains the schema, invariants, and transactional Postgres functions.
- `dispatch/assign-order.ts`
  Encore endpoint for order assignment.
- `dispatch/complete-stop.ts`
  Encore endpoint for stop completion.
- `dispatch/debug.ts`
  Small debug endpoints for creating sample data and inspecting a run.
- `dispatch/*.test.ts`
  Focused workflow tests.

## Technical Explanation

### Atomicity

The assignment workflow runs inside `assign_order_to_delivery_run(...)`.
The completion workflow runs inside `complete_stop(...)`.

Each function performs all state changes inside a single database transaction. If any step fails, Postgres rolls the whole transaction back, so there is no partial state.

For assignment, that means these actions succeed or fail together:

- create stop
- assign sequence
- link order to delivery run
- update order status
- persist idempotency result

For completion, that means these actions succeed or fail together:

- update stop status
- set completion timestamp
- update order status
- persist idempotency result

### Concurrency Handling

For assignment, the database function uses row-level locking:

- it locks the target `delivery_runs` row with `FOR UPDATE`
- it locks the target `orders` row with `FOR UPDATE`

That prevents:

- double assignment of the same order
- duplicate sequence allocation within the same run

Database constraints provide a second layer of protection:

- `stops.order_id` is unique
- `(delivery_run_id, sequence)` is unique

### Sequence Consistency

Sequence allocation is done inside the same transaction after the delivery run row is locked.

The function calculates:

```sql
MAX(sequence) + 1
```

Because assignments into the same delivery run are serialized by the row lock, concurrent requests cannot read the same next sequence for that run.

### Idempotency

Both workflows support optional idempotency keys.

- `assignment_requests` stores assignment request state
- `completion_requests` stores completion request state

If the same key is retried with the same payload:

- the original result is returned
- no duplicate stop or duplicate completion is created

If the same key is reused with a different payload, the request fails.

## Assumptions

- Orders start in `pending`.
- Assigning an order moves it to `assigned`.
- Completing a stop moves the related order to `completed`.
- An order can only be assigned once.
- An order can only have one stop.
- Stop sequence is append-only within a delivery run.
- Reordering, route optimization, and unassignment are out of scope.

## Failure Scenarios

- missing order, run, or stop: `404`
- assigning an already assigned order: `409`
- reusing an idempotency key for a different payload: `400`
- unexpected database failure: `500`

In all cases, the database remains consistent because the workflow is transaction-bound.

## Manual Testing

Run locally:

```bash
encore run
```

Type-check:

```bash
npx tsc --noEmit
```

Run tests:

```bash
encore test
```

Run the plain PostgreSQL 17 integration test:

```bash
npm run test:pg
```

Create an order:

```bash
curl -X POST http://localhost:4000/dispatch/debug/orders
```

Create a delivery run:

```bash
curl -X POST http://localhost:4000/dispatch/debug/delivery-runs
```

Assign the order:

```bash
curl -X POST http://localhost:4000/dispatch/orders/assign \
  -H 'Content-Type: application/json' \
  -d '{
    "orderId": "<order-id>",
    "deliveryRunId": "<delivery-run-id>",
    "idempotencyKey": "assign-1"
  }'
```

Inspect the run:

```bash
curl http://localhost:4000/dispatch/debug/delivery-runs/<delivery-run-id>
```

Complete the stop:

```bash
curl -X POST http://localhost:4000/dispatch/stops/complete \
  -H 'Content-Type: application/json' \
  -d '{
    "stopId": "<stop-id>",
    "idempotencyKey": "complete-1"
  }'
```

## Tradeoffs

The main tradeoff is that assignments into the same delivery run are serialized by locking the run row.

That reduces per-run write concurrency, but it makes correctness straightforward and robust for this workflow. For this exercise, that is the preferred tradeoff.

## Supabase Note

Supabase is not required for the correctness of this implementation.

The SQL functions and constraints are standard PostgreSQL and run unchanged on plain Postgres 17, which is what `docker-compose.yml` uses for the integration test.

If this were deployed on Supabase, the natural options would be:

- call the Postgres function through Supabase RPC from a trusted backend or Edge Function
- call it directly from the client only if the authorization model and RLS policies are intentionally designed for that

For a production workflow like order assignment, I would usually prefer a server-side entry point over direct client RPC, even on Supabase.
