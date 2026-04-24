import { beforeEach, describe, expect, test } from "vitest";

import { assignOrder } from "./assign-order";
import { db } from "./db";

describe("assignOrder", () => {
  beforeEach(async () => {
    await db.exec`DELETE FROM assignment_requests`;
    await db.exec`DELETE FROM stops`;
    await db.exec`DELETE FROM orders`;
    await db.exec`DELETE FROM delivery_runs`;
  });

  test("assigns an order and creates the first stop", async () => {
    const orderId = await insertOrder();
    const deliveryRunId = await insertDeliveryRun();

    const response = await assignOrder({ orderId, deliveryRunId });

    expect(response.orderId).toBe(orderId);
    expect(response.deliveryRunId).toBe(deliveryRunId);
    expect(response.sequence).toBe(1);
    expect(response.orderStatus).toBe("assigned");
    expect(response.idempotencyReplayed).toBe(false);

    const stop = await db.queryRow<{ sequence: number }>`
      SELECT sequence
      FROM stops
      WHERE order_id = ${orderId}::UUID
    `;
    const order = await db.queryRow<{ status: string; assigned_delivery_run_id: string }>`
      SELECT status, assigned_delivery_run_id
      FROM orders
      WHERE id = ${orderId}::UUID
    `;

    expect(stop?.sequence).toBe(1);
    expect(order?.status).toBe("assigned");
    expect(order?.assigned_delivery_run_id).toBe(deliveryRunId);
  });

  test("prevents assigning the same order twice", async () => {
    const orderId = await insertOrder();
    const firstRunId = await insertDeliveryRun();
    const secondRunId = await insertDeliveryRun();

    await assignOrder({ orderId, deliveryRunId: firstRunId });

    await expect(assignOrder({ orderId, deliveryRunId: secondRunId })).rejects.toMatchObject({
      code: "already_exists",
      message: "order already assigned",
    });
  });

  test("replays the same result for an idempotent retry", async () => {
    const orderId = await insertOrder();
    const deliveryRunId = await insertDeliveryRun();

    const first = await assignOrder({
      orderId,
      deliveryRunId,
      idempotencyKey: "assign-order-1",
    });
    const second = await assignOrder({
      orderId,
      deliveryRunId,
      idempotencyKey: "assign-order-1",
    });

    expect(second).toEqual({
      ...first,
      idempotencyReplayed: true,
    });
  });

  test("serializes sequence allocation within the same run", async () => {
    const deliveryRunId = await insertDeliveryRun();
    const firstOrderId = await insertOrder();
    const secondOrderId = await insertOrder();

    const [first, second] = await Promise.all([
      assignOrder({ orderId: firstOrderId, deliveryRunId }),
      assignOrder({ orderId: secondOrderId, deliveryRunId }),
    ]);

    expect([first.sequence, second.sequence].sort((left, right) => left - right)).toEqual([1, 2]);
  });
});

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
