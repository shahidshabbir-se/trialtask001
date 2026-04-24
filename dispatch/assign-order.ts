import { APIError, api } from "encore.dev/api";

import { db } from "./db";

interface AssignOrderRequest {
  orderId: string;
  deliveryRunId: string;
  idempotencyKey?: string;
}

interface AssignOrderResponse {
  orderId: string;
  deliveryRunId: string;
  stopId: string;
  sequence: number;
  orderStatus: string;
  idempotencyReplayed: boolean;
}

interface AssignmentRow {
  order_id: string;
  delivery_run_id: string;
  stop_id: string;
  sequence: number;
  order_status: string;
  idempotency_replayed: boolean;
}

interface DatabaseError {
  message: string;
}

export const assignOrder = api(
  { expose: true, method: "POST", path: "/dispatch/orders/assign" },
  async ({ orderId, deliveryRunId, idempotencyKey }: AssignOrderRequest): Promise<AssignOrderResponse> => {
    try {
      const row = await db.queryRow<AssignmentRow>`
        SELECT *
        FROM assign_order_to_delivery_run(
          ${orderId}::UUID,
          ${deliveryRunId}::UUID,
          ${idempotencyKey ?? null}::TEXT
        )
      `;

      if (!row) {
        throw APIError.internal("assignment failed");
      }

      return {
        orderId: row.order_id,
        deliveryRunId: row.delivery_run_id,
        stopId: row.stop_id,
        sequence: row.sequence,
        orderStatus: row.order_status,
        idempotencyReplayed: row.idempotency_replayed,
      };
    } catch (error) {
      throw toAPIError(error);
    }
  },
);

function toAPIError(error: unknown): APIError {
  if (error instanceof APIError) {
    return error;
  }

  const message = getErrorMessage(error);

  if (message === "order not found" || message === "delivery run not found") {
    return APIError.notFound(message);
  }

  if (message === "order already assigned") {
    return APIError.alreadyExists(message);
  }

  if (message === "idempotency key already used for a different assignment request") {
    return APIError.failedPrecondition(message);
  }

  return APIError.internal("assignment failed");
}

function getErrorMessage(error: unknown): string {
  if (typeof error === "object" && error !== null && "message" in error) {
    return (error as DatabaseError).message;
  }

  return "unknown error";
}
