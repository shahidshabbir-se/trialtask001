import { api } from "encore.dev/api";

import { db } from "./db";

interface CreateOrderResponse {
  orderId: string;
  status: string;
}

interface CreateDeliveryRunResponse {
  deliveryRunId: string;
}

interface GetDeliveryRunRequest {
  deliveryRunId: string;
}

interface GetDeliveryRunResponse {
  deliveryRunId: string;
  stops: Stop[];
}

interface Stop {
  stopId: string;
  orderId: string;
  sequence: number;
  createdAt: string;
}

interface DeliveryRunStopRow {
  stop_id: string;
  order_id: string;
  sequence: number;
  created_at: string;
}

export const createOrder = api(
  { expose: true, method: "POST", path: "/dispatch/debug/orders" },
  async (): Promise<CreateOrderResponse> => {
    const row = await db.queryRow<{ id: string; status: string }>`
      INSERT INTO orders DEFAULT VALUES
      RETURNING id, status
    `;

    if (!row) {
      throw new Error("failed to create order");
    }

    return {
      orderId: row.id,
      status: row.status,
    };
  },
);

export const createDeliveryRun = api(
  { expose: true, method: "POST", path: "/dispatch/debug/delivery-runs" },
  async (): Promise<CreateDeliveryRunResponse> => {
    const row = await db.queryRow<{ id: string }>`
      INSERT INTO delivery_runs DEFAULT VALUES
      RETURNING id
    `;

    if (!row) {
      throw new Error("failed to create delivery run");
    }

    return {
      deliveryRunId: row.id,
    };
  },
);

export const getDeliveryRun = api(
  { expose: true, method: "GET", path: "/dispatch/debug/delivery-runs/:deliveryRunId" },
  async ({ deliveryRunId }: GetDeliveryRunRequest): Promise<GetDeliveryRunResponse> => {
    const rows = await db.query<DeliveryRunStopRow>`
      SELECT
        id AS stop_id,
        order_id,
        sequence,
        created_at::TEXT AS created_at
      FROM stops
      WHERE delivery_run_id = ${deliveryRunId}::UUID
      ORDER BY sequence ASC
    `;

    const stops: Stop[] = [];
    for await (const row of rows) {
      stops.push({
        stopId: row.stop_id,
        orderId: row.order_id,
        sequence: row.sequence,
        createdAt: row.created_at,
      });
    }

    return {
      deliveryRunId,
      stops,
    };
  },
);
