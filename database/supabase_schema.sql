-- ==========================================
-- PaseU SCZ - Esquema MVP Supabase (PostgreSQL)
-- Ventana QR: 04:00 - 22:30 (America/La_Paz)
-- Alcance: URBAN_SCZ (excluye interprovincial)
-- Anti-duplicado: 15 min | Pase: 60 s | Ledger ACID
-- ==========================================
CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- 1. Instituciones (Fase 1: universidades)
CREATE TABLE IF NOT EXISTS institutions (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name            VARCHAR(150) NOT NULL,
  type            VARCHAR(20)  NOT NULL CHECK (type IN ('UNIVERSITY', 'SCHOOL')),
  api_endpoint    TEXT,
  is_active       BOOLEAN      NOT NULL DEFAULT TRUE,
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

-- 2. Usuarios
CREATE TABLE IF NOT EXISTS users (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  ci              VARCHAR(30)  UNIQUE NOT NULL,
  full_name       VARCHAR(150) NOT NULL,
  role            VARCHAR(20)  NOT NULL CHECK (role IN (
                    'STUDENT', 'INSTITUTION_ADMIN', 'UNION_ADMIN', 'DRIVER', 'PLATFORM_ADMIN'
                  )),
  photo_url       TEXT,
  is_blocked      BOOLEAN      NOT NULL DEFAULT FALSE,
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

-- 3. Matrícula y vigencia académica
CREATE TABLE IF NOT EXISTS student_enrollments (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id         UUID         NOT NULL REFERENCES users(id),
  institution_id  UUID         NOT NULL REFERENCES institutions(id),
  student_code    VARCHAR(50)  NOT NULL,
  doc_url         TEXT,
  status          VARCHAR(20)  NOT NULL CHECK (status IN (
                    'PENDING', 'ACTIVE', 'EXPIRED', 'REJECTED', 'SUSPENDED'
                  )),
  valid_until     DATE         NOT NULL,
  verified_by     UUID         REFERENCES users(id),
  verified_at     TIMESTAMPTZ,
  updated_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  UNIQUE (institution_id, student_code)
);

-- 4. Tarjeta de saldo virtual / billetera
CREATE TABLE IF NOT EXISTS wallet_accounts (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id         UUID         UNIQUE NOT NULL REFERENCES users(id),
  currency        VARCHAR(10)  NOT NULL DEFAULT 'BOB',
  balance         NUMERIC(12,2) NOT NULL DEFAULT 0.00 CHECK (balance >= 0),
  updated_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

-- 5. Sindicatos y líneas urbanas (excluye interprovincial)
CREATE TABLE IF NOT EXISTS transport_unions (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name            VARCHAR(150) NOT NULL,
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS transport_lines (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  union_id        UUID         NOT NULL REFERENCES transport_unions(id),
  code            VARCHAR(30)  NOT NULL,
  name            VARCHAR(120) NOT NULL,
  service_scope   VARCHAR(20)  NOT NULL CHECK (service_scope IN ('URBAN_SCZ', 'INTERPROVINCIAL')),
  student_fare    NUMERIC(10,2) NOT NULL CHECK (student_fare > 0),
  is_active       BOOLEAN      NOT NULL DEFAULT TRUE
);

-- 6. Unidades (micros/trufis) y QR diario
CREATE TABLE IF NOT EXISTS vehicles (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  line_id         UUID         NOT NULL REFERENCES transport_lines(id),
  plate           VARCHAR(20)  UNIQUE NOT NULL,
  qr_public_id    UUID         UNIQUE NOT NULL DEFAULT gen_random_uuid(),
  daily_code      VARCHAR(64),
  daily_date      DATE,
  is_active       BOOLEAN      NOT NULL DEFAULT TRUE
);

-- 7. Turnos del chofer
CREATE TABLE IF NOT EXISTS driver_shifts (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  driver_id       UUID         NOT NULL REFERENCES users(id),
  vehicle_id      UUID         NOT NULL REFERENCES vehicles(id),
  status          VARCHAR(20)  NOT NULL CHECK (status IN ('OPEN', 'CLOSED', 'SETTLED')),
  started_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  ended_at        TIMESTAMPTZ,
  trips_count     INT          NOT NULL DEFAULT 0,
  total_amount    NUMERIC(12,2) NOT NULL DEFAULT 0.00,
  closing_hash    VARCHAR(128)
);

-- 8. Recargas
CREATE TABLE IF NOT EXISTS topups (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id      UUID         NOT NULL REFERENCES wallet_accounts(id),
  amount          NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  channel         VARCHAR(20)  NOT NULL CHECK (channel IN ('QR_BANK', 'WALLET', 'MANUAL_RECEIPT')),
  provider_ref    VARCHAR(100) UNIQUE,
  status          VARCHAR(20)  NOT NULL CHECK (status IN ('PENDING', 'APPROVED', 'REJECTED')),
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  confirmed_at    TIMESTAMPTZ
);

-- 9. Viajes / Cobros por QR fijo
CREATE TABLE IF NOT EXISTS trips (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  idempotency_key     UUID         UNIQUE NOT NULL,
  student_id          UUID         NOT NULL REFERENCES users(id),
  vehicle_id          UUID         NOT NULL REFERENCES vehicles(id),
  shift_id            UUID         REFERENCES driver_shifts(id),
  fare_amount         NUMERIC(10,2) NOT NULL,
  status              VARCHAR(20)  NOT NULL CHECK (status IN ('APPROVED', 'REJECTED')),
  reject_reason       VARCHAR(40),
  receipt_code        VARCHAR(12),
  receipt_expires_at  TIMESTAMPTZ,
  geo_lat             NUMERIC(9,6),
  geo_lng             NUMERIC(9,6),
  created_at          TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_trips_student_vehicle_created
  ON trips (student_id, vehicle_id, created_at DESC)
  WHERE status = 'APPROVED';

-- 10. Libro mayor inmutable
CREATE TABLE IF NOT EXISTS ledger_entries (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id      UUID         NOT NULL REFERENCES wallet_accounts(id),
  entry_type      VARCHAR(20)  NOT NULL CHECK (entry_type IN (
                    'TOPUP', 'TRIP_DEBIT', 'SETTLEMENT_HOLD', 'ADJUSTMENT'
                  )),
  reference_id    UUID         NOT NULL,
  amount          NUMERIC(12,2) NOT NULL,
  balance_after   NUMERIC(12,2) NOT NULL,
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

-- 11. Cortes de liquidación para sindicatos
CREATE TABLE IF NOT EXISTS settlement_batches (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  union_id        UUID         NOT NULL REFERENCES transport_unions(id),
  period_start    TIMESTAMPTZ  NOT NULL,
  period_end      TIMESTAMPTZ  NOT NULL,
  total_trips     INT          NOT NULL,
  gross_amount    NUMERIC(12,2) NOT NULL,
  status          VARCHAR(20)  NOT NULL CHECK (status IN ('DRAFT', 'PUBLISHED', 'RECONCILED')),
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

-- 12. Outbox para publicar eventos a RabbitMQ / WebSockets sin pérdida
CREATE TABLE IF NOT EXISTS outbox_events (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  event_type      VARCHAR(60)  NOT NULL,
  payload         JSONB        NOT NULL,
  published_at    TIMESTAMPTZ,
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

-- ==========================================
-- Función transaccional: Validar y cobrar QR
-- ==========================================
CREATE OR REPLACE FUNCTION validate_qr_trip(
  p_idempotency_key UUID,
  p_student_id      UUID,
  p_qr_public_id    UUID,
  p_daily_code      VARCHAR,
  p_lat             NUMERIC DEFAULT NULL,
  p_lng             NUMERIC DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
  v_now_bo        TIMESTAMP := (NOW() AT TIME ZONE 'America/La_Paz');
  v_time_bo       TIME      := v_now_bo::TIME;
  v_date_bo       DATE      := v_now_bo::DATE;
  v_vehicle       RECORD;
  v_enrollment    RECORD;
  v_wallet        RECORD;
  v_shift_id      UUID;
  v_trip_id       UUID;
  v_receipt_code  VARCHAR(12);
  v_receipt_exp   TIMESTAMPTZ;
  v_last_trip_at  TIMESTAMPTZ;
  v_new_balance   NUMERIC(12,2);
BEGIN
  -- Idempotencia si ya existe el viaje
  SELECT id, status, reject_reason, fare_amount, receipt_code, receipt_expires_at
    INTO v_vehicle
    FROM trips
   WHERE idempotency_key = p_idempotency_key;

  IF FOUND THEN
    RETURN jsonb_build_object(
      'trip_id', v_vehicle.id,
      'status', v_vehicle.status,
      'reason', v_vehicle.reject_reason,
      'fare_amount', v_vehicle.fare_amount,
      'receipt_code', v_vehicle.receipt_code,
      'receipt_expires_at', v_vehicle.receipt_expires_at,
      'idempotent_replay', TRUE
    );
  END IF;

  -- Buscar vehículo y línea
  SELECT v.id AS vehicle_id, v.is_active AS vehicle_active, v.daily_code, v.daily_date,
         l.id AS line_id, l.union_id, l.service_scope, l.student_fare, l.is_active AS line_active
    INTO v_vehicle
    FROM vehicles v
    JOIN transport_lines l ON l.id = v.line_id
   WHERE v.qr_public_id = p_qr_public_id;

  IF NOT FOUND OR NOT v_vehicle.vehicle_active OR NOT v_vehicle.line_active THEN
    RETURN jsonb_build_object('status', 'REJECTED', 'reason', 'INVALID_QR');
  END IF;

  -- Turno abierto del vehículo (si existe)
  SELECT id INTO v_shift_id
    FROM driver_shifts
   WHERE vehicle_id = v_vehicle.vehicle_id AND status = 'OPEN'
   ORDER BY started_at DESC
   LIMIT 1;

  -- 1. Alcance urbano SCZ (excluye interprovincial)
  IF v_vehicle.service_scope <> 'URBAN_SCZ' THEN
    INSERT INTO trips (idempotency_key, student_id, vehicle_id, shift_id, fare_amount, status, reject_reason, geo_lat, geo_lng)
    VALUES (p_idempotency_key, p_student_id, v_vehicle.vehicle_id, v_shift_id, v_vehicle.student_fare, 'REJECTED', 'OUT_OF_SCOPE', p_lat, p_lng);
    RETURN jsonb_build_object('status', 'REJECTED', 'reason', 'OUT_OF_SCOPE');
  END IF;

  -- 2. Ventana operativa diaria: 04:00 a 22:30 (America/La_Paz)
  IF v_time_bo < TIME '04:00:00' OR v_time_bo > TIME '22:30:00' THEN
    INSERT INTO trips (idempotency_key, student_id, vehicle_id, shift_id, fare_amount, status, reject_reason, geo_lat, geo_lng)
    VALUES (p_idempotency_key, p_student_id, v_vehicle.vehicle_id, v_shift_id, v_vehicle.student_fare, 'REJECTED', 'OUT_OF_SERVICE_WINDOW', p_lat, p_lng);
    RETURN jsonb_build_object('status', 'REJECTED', 'reason', 'OUT_OF_SERVICE_WINDOW');
  END IF;

  -- 3. Validar QR del día
  IF v_vehicle.daily_date IS DISTINCT FROM v_date_bo OR v_vehicle.daily_code IS DISTINCT FROM p_daily_code THEN
    INSERT INTO trips (idempotency_key, student_id, vehicle_id, shift_id, fare_amount, status, reject_reason, geo_lat, geo_lng)
    VALUES (p_idempotency_key, p_student_id, v_vehicle.vehicle_id, v_shift_id, v_vehicle.student_fare, 'REJECTED', 'EXPIRED_DAY_QR', p_lat, p_lng);
    RETURN jsonb_build_object('status', 'REJECTED', 'reason', 'EXPIRED_DAY_QR');
  END IF;

  -- 4. Bloqueo duro: matrícula activa y vigente
  SELECT status, valid_until
    INTO v_enrollment
    FROM student_enrollments
   WHERE user_id = p_student_id AND status = 'ACTIVE'
   ORDER BY valid_until DESC
   LIMIT 1;

  IF NOT FOUND OR v_enrollment.valid_until < v_date_bo THEN
    INSERT INTO trips (idempotency_key, student_id, vehicle_id, shift_id, fare_amount, status, reject_reason, geo_lat, geo_lng)
    VALUES (p_idempotency_key, p_student_id, v_vehicle.vehicle_id, v_shift_id, v_vehicle.student_fare, 'REJECTED', 'EXPIRED_ENROLLMENT', p_lat, p_lng);
    RETURN jsonb_build_object('status', 'REJECTED', 'reason', 'EXPIRED_ENROLLMENT');
  END IF;

  -- 5. Anti-duplicado de 15 minutos en el mismo vehículo
  SELECT created_at INTO v_last_trip_at
    FROM trips
   WHERE student_id = p_student_id
     AND vehicle_id = v_vehicle.vehicle_id
     AND status = 'APPROVED'
     AND created_at >= NOW() - INTERVAL '15 minutes'
   ORDER BY created_at DESC
   LIMIT 1;

  IF FOUND THEN
    INSERT INTO trips (idempotency_key, student_id, vehicle_id, shift_id, fare_amount, status, reject_reason, geo_lat, geo_lng)
    VALUES (p_idempotency_key, p_student_id, v_vehicle.vehicle_id, v_shift_id, v_vehicle.student_fare, 'REJECTED', 'DUPLICATE_SCAN', p_lat, p_lng);
    RETURN jsonb_build_object('status', 'REJECTED', 'reason', 'DUPLICATE_SCAN');
  END IF;

  -- 6. Bloqueo de fila en billetera y validación de saldo
  SELECT id, balance INTO v_wallet
    FROM wallet_accounts
   WHERE user_id = p_student_id
   FOR UPDATE;

  IF NOT FOUND OR v_wallet.balance < v_vehicle.student_fare THEN
    INSERT INTO trips (idempotency_key, student_id, vehicle_id, shift_id, fare_amount, status, reject_reason, geo_lat, geo_lng)
    VALUES (p_idempotency_key, p_student_id, v_vehicle.vehicle_id, v_shift_id, v_vehicle.student_fare, 'REJECTED', 'INSUFFICIENT_BALANCE', p_lat, p_lng);
    RETURN jsonb_build_object('status', 'REJECTED', 'reason', 'INSUFFICIENT_BALANCE');
  END IF;

  -- 7. Débito atómico + comprobante de 60 s + ledger + outbox
  v_new_balance := v_wallet.balance - v_vehicle.student_fare;
  v_receipt_code := UPPER(SUBSTRING(REPLACE(gen_random_uuid()::TEXT, '-', '') FROM 1 FOR 6));
  v_receipt_exp := NOW() + INTERVAL '60 seconds';

  UPDATE wallet_accounts
     SET balance = v_new_balance, updated_at = NOW()
   WHERE id = v_wallet.id;

  INSERT INTO trips (
    idempotency_key, student_id, vehicle_id, shift_id, fare_amount,
    status, receipt_code, receipt_expires_at, geo_lat, geo_lng
  )
  VALUES (
    p_idempotency_key, p_student_id, v_vehicle.vehicle_id, v_shift_id, v_vehicle.student_fare,
    'APPROVED', v_receipt_code, v_receipt_exp, p_lat, p_lng
  )
  RETURNING id INTO v_trip_id;

  INSERT INTO ledger_entries (account_id, entry_type, reference_id, amount, balance_after)
  VALUES (v_wallet.id, 'TRIP_DEBIT', v_trip_id, -v_vehicle.student_fare, v_new_balance);

  IF v_shift_id IS NOT NULL THEN
    UPDATE driver_shifts
       SET trips_count = trips_count + 1,
           total_amount = total_amount + v_vehicle.student_fare
     WHERE id = v_shift_id;
  END IF;

  INSERT INTO outbox_events (event_type, payload)
  VALUES (
    'trips.approved',
    jsonb_build_object(
      'trip_id', v_trip_id,
      'student_id', p_student_id,
      'vehicle_id', v_vehicle.vehicle_id,
      'union_id', v_vehicle.union_id,
      'shift_id', v_shift_id,
      'fare_amount', v_vehicle.student_fare,
      'balance_after', v_new_balance,
      'receipt_code', v_receipt_code,
      'receipt_expires_at', v_receipt_exp
    )
  );

  RETURN jsonb_build_object(
    'trip_id', v_trip_id,
    'status', 'APPROVED',
    'fare_amount', v_vehicle.student_fare,
    'balance_after', v_new_balance,
    'receipt_code', v_receipt_code,
    'receipt_expires_at', v_receipt_exp
  );
END;
$$;

-- Habilitar RLS en tablas sensibles (el backend usa service_role / pooler server-side)
ALTER TABLE wallet_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE trips ENABLE ROW LEVEL SECURITY;
ALTER TABLE outbox_events ENABLE ROW LEVEL SECURITY;