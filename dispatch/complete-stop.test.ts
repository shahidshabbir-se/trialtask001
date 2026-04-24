import { beforeEach, describe, expect, test } from "vitest";

import { assignOrder } from "./assign-order";
import { completeStop } from "./complete-stop";
import { db } from "./db";

describe("completeStop", () => {
  beforeEach(async () => {
    await db.exec`DELETE FROM completion_requests`;
    await db.exec`DELETE FROM assignment_requests`;
    await db.exec`DELETE FROM stops`;
    await db.exec`DELETE FROM orders`;
    await db.exec`DELETE FROM delivery_runs`;
  });

  test("completes a stop and updates the order status", async () => {
    const { stopId, orderId } = await createAssignedStop();

    const response = await completeStop({ stopId });

    expect(response.stopId).toBe(stopId);
    expect(response.orderId).toBe(orderId);
    expect(response.orderStatus).toBe("completed");
    expect(response.idempotencyReplayed).toBe(false);

    const stop = await db.queryRow<{ status: string; completed_at: string | null }>`
      SELECT status, completed_at::TEXT AS completed_at
      FROM stops
      WHERE id = ${stopId}::UUID
    `;
    const order = await db.queryRow<{ status: string }>`
      SELECT status
      FROM orders
      WHERE id = ${orderId}::UUID
    `;

    expect(stop?.status).toBe("completed");
    expect(stop?.completed_at).toBeTruthy();
    expect(order?.status).toBe("completed");
  });

  test("replays the same result for an idempotent completion retry", async () => {
    const { stopId } = await createAssignedStop();

    const first = await completeStop({ stopId, idempotencyKey: "complete-stop-1" });
    const second = await completeStop({ stopId, idempotencyKey: "complete-stop-1" });

    expect(second).toEqual({
      ...first,
      idempotencyReplayed: true,
    });
  });

  test("rejects reusing a completion idempotency key for another stop", async () => {
    const first = await createAssignedStop();
    const second = await createAssignedStop();

    await completeStop({ stopId: first.stopId, idempotencyKey: "complete-stop-1" });

    await expect(
      completeStop({ stopId: second.stopId, idempotencyKey: "complete-stop-1" }),
    ).rejects.toMatchObject({
      code: "failed_precondition",
      message: "idempotency key already used for a different completion request",
    });
  });
});

async function createAssignedStop(): Promise<{ stopId: string; orderId: string }> {
  const deliveryRunId = await insertDeliveryRun();
  const orderId = await insertOrder();
  const assignment = await assignOrder({ orderId, deliveryRunId });

  return { stopId: assignment.stopId, orderId };
}

async function insertDeliveryRun(): Promise<string> {
  const row = await db.queryRow<{ id: string }>`
    INSERT INTO delivery_runs DEFAULT VALUES
    RETURNING id
  `;

  if (!row) {
    throw new Error("failed to create delivery run");
  }

  return row.id;
}

async function insertOrder(): Promise<string> {
  const row = await db.queryRow<{ id: string }>`
    INSERT INTO orders DEFAULT VALUES
    RETURNING id
  `;

  if (!row) {
    throw new Error("failed to create order");
  }

  return row.id;
}
