CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE delivery_runs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE orders (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  status TEXT NOT NULL DEFAULT 'pending',
  assigned_delivery_run_id UUID REFERENCES delivery_runs (id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CHECK (status IN ('pending', 'assigned', 'completed')),
  CHECK (
    (status = 'pending' AND assigned_delivery_run_id IS NULL)
    OR (status IN ('assigned', 'completed') AND assigned_delivery_run_id IS NOT NULL)
  )
);

CREATE TABLE stops (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  delivery_run_id UUID NOT NULL REFERENCES delivery_runs (id) ON DELETE CASCADE,
  order_id UUID NOT NULL UNIQUE REFERENCES orders (id) ON DELETE CASCADE,
  sequence INTEGER NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending',
  completed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (delivery_run_id, sequence),
  CHECK (status IN ('pending', 'completed')),
  CHECK (
    (status = 'pending' AND completed_at IS NULL)
    OR (status = 'completed' AND completed_at IS NOT NULL)
  )
);

CREATE INDEX stops_delivery_run_sequence_idx ON stops (delivery_run_id, sequence DESC);

CREATE TABLE assignment_requests (
  idempotency_key TEXT PRIMARY KEY,
  order_id UUID NOT NULL,
  delivery_run_id UUID NOT NULL,
  stop_id UUID REFERENCES stops (id) ON DELETE SET NULL,
  sequence INTEGER,
  order_status TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE completion_requests (
  idempotency_key TEXT PRIMARY KEY,
  stop_id UUID NOT NULL,
  order_id UUID,
  completed_at TIMESTAMPTZ,
  order_status TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE OR REPLACE FUNCTION assign_order_to_delivery_run(
  p_order_id UUID,
  p_delivery_run_id UUID,
  p_idempotency_key TEXT DEFAULT NULL
)
RETURNS TABLE (
  order_id UUID,
  delivery_run_id UUID,
  stop_id UUID,
  sequence INTEGER,
  order_status TEXT,
  idempotency_replayed BOOLEAN
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order orders%ROWTYPE;
  v_request assignment_requests%ROWTYPE;
  v_stop_id UUID;
  v_sequence INTEGER;
  v_order_status TEXT;
BEGIN
  IF p_idempotency_key IS NOT NULL AND btrim(p_idempotency_key) = '' THEN
    p_idempotency_key := NULL;
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    INSERT INTO assignment_requests (idempotency_key, order_id, delivery_run_id)
    VALUES (p_idempotency_key, p_order_id, p_delivery_run_id)
    ON CONFLICT (idempotency_key) DO NOTHING;

    SELECT *
    INTO v_request
    FROM assignment_requests
    WHERE idempotency_key = p_idempotency_key
    FOR UPDATE;

    IF v_request.order_id <> p_order_id OR v_request.delivery_run_id <> p_delivery_run_id THEN
      RAISE EXCEPTION 'idempotency key already used for a different assignment request';
    END IF;

    IF v_request.stop_id IS NOT NULL THEN
      RETURN QUERY
      SELECT
        v_request.order_id,
        v_request.delivery_run_id,
        v_request.stop_id,
        v_request.sequence,
        v_request.order_status,
        TRUE;
      RETURN;
    END IF;
  END IF;

  PERFORM 1
  FROM delivery_runs
  WHERE id = p_delivery_run_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'delivery run not found';
  END IF;

  SELECT *
  INTO v_order
  FROM orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'order not found';
  END IF;

  IF v_order.assigned_delivery_run_id IS NOT NULL THEN
    RAISE EXCEPTION 'order already assigned';
  END IF;

  SELECT COALESCE(MAX(s.sequence), 0) + 1
  INTO v_sequence
  FROM stops AS s
  WHERE s.delivery_run_id = p_delivery_run_id;

  INSERT INTO stops (delivery_run_id, order_id, sequence)
  VALUES (p_delivery_run_id, p_order_id, v_sequence)
  RETURNING id INTO v_stop_id;

  UPDATE orders
  SET assigned_delivery_run_id = p_delivery_run_id,
      status = 'assigned'
  WHERE id = p_order_id
  RETURNING status INTO v_order_status;

  IF p_idempotency_key IS NOT NULL THEN
    UPDATE assignment_requests
    SET stop_id = v_stop_id,
        sequence = v_sequence,
        order_status = v_order_status,
        updated_at = NOW()
    WHERE idempotency_key = p_idempotency_key;
  END IF;

  RETURN QUERY
  SELECT p_order_id, p_delivery_run_id, v_stop_id, v_sequence, v_order_status, FALSE;
END;
$$;

CREATE OR REPLACE FUNCTION complete_stop(
  p_stop_id UUID,
  p_idempotency_key TEXT DEFAULT NULL
)
RETURNS TABLE (
  stop_id UUID,
  order_id UUID,
  completed_at TIMESTAMPTZ,
  order_status TEXT,
  idempotency_replayed BOOLEAN
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_stop stops%ROWTYPE;
  v_request completion_requests%ROWTYPE;
  v_completed_at TIMESTAMPTZ;
  v_order_status TEXT;
BEGIN
  IF p_idempotency_key IS NOT NULL AND btrim(p_idempotency_key) = '' THEN
    p_idempotency_key := NULL;
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    INSERT INTO completion_requests (idempotency_key, stop_id)
    VALUES (p_idempotency_key, p_stop_id)
    ON CONFLICT (idempotency_key) DO NOTHING;

    SELECT *
    INTO v_request
    FROM completion_requests
    WHERE idempotency_key = p_idempotency_key
    FOR UPDATE;

    IF v_request.stop_id <> p_stop_id THEN
      RAISE EXCEPTION 'idempotency key already used for a different completion request';
    END IF;

    IF v_request.completed_at IS NOT NULL THEN
      RETURN QUERY
      SELECT
        p_stop_id,
        v_request.order_id,
        v_request.completed_at,
        v_request.order_status,
        TRUE;
      RETURN;
    END IF;
  END IF;

  SELECT *
  INTO v_stop
  FROM stops
  WHERE id = p_stop_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'stop not found';
  END IF;

  IF v_stop.status = 'completed' THEN
    RETURN QUERY
    SELECT v_stop.id, v_stop.order_id, v_stop.completed_at, 'completed', FALSE;
    RETURN;
  END IF;

  v_completed_at := NOW();

  UPDATE stops
  SET status = 'completed',
      completed_at = v_completed_at
  WHERE id = p_stop_id;

  UPDATE orders
  SET status = 'completed'
  WHERE id = v_stop.order_id
  RETURNING status INTO v_order_status;

  IF p_idempotency_key IS NOT NULL THEN
    UPDATE completion_requests
    SET order_id = v_stop.order_id,
        completed_at = v_completed_at,
        order_status = v_order_status,
        updated_at = NOW()
    WHERE idempotency_key = p_idempotency_key;
  END IF;

  RETURN QUERY
  SELECT v_stop.id, v_stop.order_id, v_completed_at, v_order_status, FALSE;
END;
$$;
