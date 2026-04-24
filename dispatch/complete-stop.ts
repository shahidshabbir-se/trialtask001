import { APIError, api } from "encore.dev/api";

import { db } from "./db";

interface CompleteStopRequest {
  stopId: string;
  idempotencyKey?: string;
}

interface CompleteStopResponse {
  stopId: string;
  orderId: string;
  completedAt: string;
  orderStatus: string;
  idempotencyReplayed: boolean;
}

interface CompletionRow {
  stop_id: string;
  order_id: string;
  completed_at: string;
  order_status: string;
  idempotency_replayed: boolean;
}

interface DatabaseError {
  message: string;
}

export const completeStop = api(
  { expose: true, method: "POST", path: "/dispatch/stops/complete" },
  async ({ stopId, idempotencyKey }: CompleteStopRequest): Promise<CompleteStopResponse> => {
    try {
      const row = await db.queryRow<CompletionRow>`
        SELECT
          stop_id,
          order_id,
          completed_at::TEXT AS completed_at,
          order_status,
          idempotency_replayed
        FROM complete_stop(
          ${stopId}::UUID,
          ${idempotencyKey ?? null}::TEXT
        )
      `;

      if (!row) {
        throw APIError.internal("stop completion failed");
      }

      return {
        stopId: row.stop_id,
        orderId: row.order_id,
        completedAt: row.completed_at,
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

  if (message === "stop not found") {
    return APIError.notFound(message);
  }

  if (message === "idempotency key already used for a different completion request") {
    return APIError.failedPrecondition(message);
  }

  return APIError.internal("stop completion failed");
}

function getErrorMessage(error: unknown): string {
  if (typeof error === "object" && error !== null && "message" in error) {
    return (error as DatabaseError).message;
  }

  return "unknown error";
}
