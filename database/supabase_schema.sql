-- ============================================================================
-- PASEU SCZ - Esquema de Base de Datos (Supabase / PostgreSQL)
-- Propósito: Sistema de pasaje estudiantil por QR diario en buses urbanos
--            de Santa Cruz de la Sierra (excluye rutas interprovinciales).
--
-- Reglas clave:
--   1. Horario del QR diario: 04:00 a 22:30 (hora de Bolivia: America/La_Paz).
--   2. Alcance permitido: solo líneas urbanas (URBAN_SCZ).
--   3. Bloqueo duro: matrícula vencida/inactiva o saldo insuficiente -> RECHAZADO.
--   4. Anti-duplicado: máximo 1 cobro aprobado cada 15 min por alumno y unidad.
--   5. Comprobante anti-captura: vigencia de 60 segundos.
--   6. Contabilidad: saldo protegido con bloqueos ACID y libro mayor (ledger).
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- ----------------------------------------------------------------------------
-- 1. Instituciones educativas (Fase 1: universidades)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS instituciones (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  nombre          VARCHAR(150) NOT NULL,
  tipo            VARCHAR(20)  NOT NULL CHECK (tipo IN ('UNIVERSIDAD', 'COLEGIO')),
  url_api         TEXT,
  activa          BOOLEAN      NOT NULL DEFAULT TRUE,
  creado_en       TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE instituciones IS 'Universidades o colegios habilitados para validar estudiantes.';

-- ----------------------------------------------------------------------------
-- 2. Usuarios del sistema (alumnos, choferes, admins de uni/sindicato)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS usuarios (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  ci              VARCHAR(30)  UNIQUE NOT NULL,
  nombre_completo VARCHAR(150) NOT NULL,
  rol             VARCHAR(20)  NOT NULL CHECK (rol IN (
                    'ESTUDIANTE', 'ADMIN_INSTITUCION', 'ADMIN_SINDICATO', 'CHOFER', 'ADMIN_PLATAFORMA'
                  )),
  url_foto        TEXT,
  bloqueado       BOOLEAN      NOT NULL DEFAULT FALSE,
  creado_en       TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE usuarios IS 'Cuentas base del sistema y sus roles operativos.';

-- ----------------------------------------------------------------------------
-- 3. Matrícula y vigencia académica del estudiante
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS matriculas_estudiantes (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  usuario_id      UUID         NOT NULL REFERENCES usuarios(id),
  institucion_id  UUID         NOT NULL REFERENCES instituciones(id),
  codigo_estudiante VARCHAR(50) NOT NULL,
  url_documento   TEXT,
  estado          VARCHAR(20)  NOT NULL CHECK (estado IN (
                    'PENDIENTE', 'ACTIVA', 'VENCIDA', 'RECHAZADA', 'SUSPENDIDA'
                  )),
  vigente_hasta   DATE         NOT NULL,
  verificado_por  UUID         REFERENCES usuarios(id),
  verificado_en   TIMESTAMPTZ,
  actualizado_en  TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  UNIQUE (institucion_id, codigo_estudiante)
);

COMMENT ON TABLE matriculas_estudiantes IS 'Controla si el alumno tiene matrícula vigente para el bloqueo duro.';

-- ----------------------------------------------------------------------------
-- 4. Tarjeta virtual / Billetera de saldo (en Bolivianos - BOB)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS billeteras (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  usuario_id      UUID         UNIQUE NOT NULL REFERENCES usuarios(id),
  moneda          VARCHAR(10)  NOT NULL DEFAULT 'BOB',
  saldo           NUMERIC(12,2) NOT NULL DEFAULT 0.00 CHECK (saldo >= 0),
  actualizado_en  TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE billeteras IS 'Saldo prepago centralizado del estudiante; nunca puede bajar de 0.';

-- ----------------------------------------------------------------------------
-- 5. Sindicatos y líneas de transporte
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS sindicatos_transporte (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  nombre          VARCHAR(150) NOT NULL,
  creado_en       TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS lineas_transporte (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sindicato_id    UUID         NOT NULL REFERENCES sindicatos_transporte(id),
  codigo          VARCHAR(30)  NOT NULL,
  nombre          VARCHAR(120) NOT NULL,
  alcance_servicio VARCHAR(20) NOT NULL CHECK (alcance_servicio IN ('URBANO_SCZ', 'INTERPROVINCIAL')),
  tarifa_estudiante NUMERIC(10,2) NOT NULL CHECK (tarifa_estudiante > 0),
  activa          BOOLEAN      NOT NULL DEFAULT TRUE
);

COMMENT ON TABLE lineas_transporte IS 'Rutas; solo URBANO_SCZ permite cobro estudiantil en Fase 1.';

-- ----------------------------------------------------------------------------
-- 6. Vehículos (micros/trufis) y código QR diario
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS vehiculos (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  linea_id        UUID         NOT NULL REFERENCES lineas_transporte(id),
  placa           VARCHAR(20)  UNIQUE NOT NULL,
  qr_publico_id   UUID         UNIQUE NOT NULL DEFAULT gen_random_uuid(),
  codigo_diario   VARCHAR(64),
  fecha_diaria    DATE,
  activo          BOOLEAN      NOT NULL DEFAULT TRUE
);

COMMENT ON TABLE vehiculos IS 'Unidades físicas con QR fijo y rotación diaria de código.';

-- ----------------------------------------------------------------------------
-- 7. Turnos del chofer (para conteo en vivo y cierre)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS turnos_chofer (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  chofer_id       UUID         NOT NULL REFERENCES usuarios(id),
  vehiculo_id     UUID         NOT NULL REFERENCES vehiculos(id),
  estado          VARCHAR(20)  NOT NULL CHECK (estado IN ('ABIERTO', 'CERRADO', 'LIQUIDADO')),
  iniciado_en     TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  finalizado_en   TIMESTAMPTZ,
  total_viajes    INT          NOT NULL DEFAULT 0,
  monto_total     NUMERIC(12,2) NOT NULL DEFAULT 0.00,
  hash_cierre     VARCHAR(128)
);

-- ----------------------------------------------------------------------------
-- 8. Recargas de saldo
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS recargas (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  billetera_id    UUID         NOT NULL REFERENCES billeteras(id),
  monto           NUMERIC(12,2) NOT NULL CHECK (monto > 0),
  canal           VARCHAR(20)  NOT NULL CHECK (canal IN ('QR_BANCO', 'BILLETERA', 'COMPROBANTE_MANUAL')),
  referencia_externa VARCHAR(100) UNIQUE,
  estado          VARCHAR(20)  NOT NULL CHECK (estado IN ('PENDIENTE', 'APROBADA', 'RECHAZADA')),
  creado_en       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  confirmado_en   TIMESTAMPTZ
);

-- ----------------------------------------------------------------------------
-- 9. Viajes / Validaciones de QR
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS viajes (
  id                    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  clave_idempotencia     UUID         UNIQUE NOT NULL,
  estudiante_id         UUID         NOT NULL REFERENCES usuarios(id),
  vehiculo_id           UUID         NOT NULL REFERENCES vehiculos(id),
  turno_id              UUID         REFERENCES turnos_chofer(id),
  tarifa_cobrada        NUMERIC(10,2) NOT NULL,
  estado                VARCHAR(20)  NOT NULL CHECK (estado IN ('APROBADO', 'RECHAZADO')),
  motivo_rechazo        VARCHAR(40), -- Ej: FUERA_HORARIO, FUERA_ALCANCE, QR_VENCIDO, MATRICULA_VENCIDA, ESCANEO_DUPLICADO, SALDO_INSUFICIENTE
  codigo_comprobante    VARCHAR(12),
  comprobante_expira_en TIMESTAMPTZ,
  latitud               NUMERIC(9,6),
  longitud              NUMERIC(9,6),
  creado_en             TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_viajes_duplicado_15m
  ON viajes (estudiante_id, vehiculo_id, creado_en DESC)
  WHERE estado = 'APROBADO';

-- ----------------------------------------------------------------------------
-- 10. Libro mayor contable (no se borra ni se edita)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS movimientos_contables (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  billetera_id    UUID         NOT NULL REFERENCES billeteras(id),
  tipo_movimiento VARCHAR(20)  NOT NULL CHECK (tipo_movimiento IN (
                    'RECARGA', 'DEBITO_VIAJE', 'RETENCION_LIQUIDACION', 'AJUSTE'
                  )),
  referencia_id   UUID         NOT NULL,
  monto           NUMERIC(12,2) NOT NULL, -- Negativo en débitos, positivo en recargas
  saldo_posterior NUMERIC(12,2) NOT NULL,
  creado_en       TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

-- ----------------------------------------------------------------------------
-- 11. Cortes / Lotes de liquidación para sindicatos
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS lotes_liquidacion (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sindicato_id    UUID         NOT NULL REFERENCES sindicatos_transporte(id),
  inicio_periodo  TIMESTAMPTZ  NOT NULL,
  fin_periodo     TIMESTAMPTZ  NOT NULL,
  total_viajes    INT          NOT NULL,
  monto_bruto     NUMERIC(12,2) NOT NULL,
  estado          VARCHAR(20)  NOT NULL CHECK (estado IN ('BORRADOR', 'PUBLICADO', 'CONCILIADO')),
  creado_en       TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

-- ----------------------------------------------------------------------------
-- 12. Bandeja de salida (Outbox) para RabbitMQ y WebSockets
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS eventos_salida (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  tipo_evento     VARCHAR(60)  NOT NULL,
  datos           JSONB        NOT NULL,
  publicado_en    TIMESTAMPTZ,
  creado_en       TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE eventos_salida IS 'Garantiza no perder eventos hacia RabbitMQ/WebSockets si cae la red.';

-- ----------------------------------------------------------------------------
-- Función transaccional: Validar QR, debitar saldo y emitir pase de 60 s
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION validar_viaje_qr(
  p_clave_idempotencia UUID,
  p_estudiante_id      UUID,
  p_qr_publico_id      UUID,
  p_codigo_diario      VARCHAR,
  p_latitud            NUMERIC DEFAULT NULL,
  p_longitud           NUMERIC DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
  v_ahora_bo          TIMESTAMP := (NOW() AT TIME ZONE 'America/La_Paz');
  v_hora_bo           TIME      := v_ahora_bo::TIME;
  v_fecha_bo          DATE      := v_ahora_bo::DATE;
  v_viaje_existente   RECORD;
  v_unidad            RECORD;
  v_matricula         RECORD;
  v_billetera         RECORD;
  v_turno_id          UUID;
  v_viaje_id          UUID;
  v_codigo_pase       VARCHAR(12);
  v_expira_pase       TIMESTAMPTZ;
  v_ultimo_viaje      TIMESTAMPTZ;
  v_nuevo_saldo       NUMERIC(12,2);
BEGIN
  -- 0. Idempotencia: si ya se procesó esta clave, devolver el mismo resultado
  SELECT id, estado, motivo_rechazo, tarifa_cobrada, codigo_comprobante, comprobante_expira_en
    INTO v_viaje_existente
    FROM viajes
   WHERE clave_idempotencia = p_clave_idempotencia;

  IF FOUND THEN
    RETURN jsonb_build_object(
      'viaje_id', v_viaje_existente.id,
      'estado', v_viaje_existente.estado,
      'motivo', v_viaje_existente.motivo_rechazo,
      'tarifa', v_viaje_existente.tarifa_cobrada,
      'codigo_comprobante', v_viaje_existente.codigo_comprobante,
      'expira_en', v_viaje_existente.comprobante_expira_en,
      'repeticion_idempotente', TRUE
    );
  END IF;

  -- Buscar vehículo y línea asociada
  SELECT v.id AS vehiculo_id, v.activo AS vehiculo_activo, v.codigo_diario, v.fecha_diaria,
         l.id AS linea_id, l.sindicato_id, l.alcance_servicio, l.tarifa_estudiante, l.activa AS linea_activa
    INTO v_unidad
    FROM vehiculos v
    JOIN lineas_transporte l ON l.id = v.linea_id
   WHERE v.qr_publico_id = p_qr_publico_id;

  IF NOT FOUND OR NOT v_unidad.vehiculo_activo OR NOT v_unidad.linea_activa THEN
    RETURN jsonb_build_object('estado', 'RECHAZADO', 'motivo', 'QR_INVALIDO');
  END IF;

  -- Turno abierto del vehículo (si existe)
  SELECT id INTO v_turno_id
    FROM turnos_chofer
   WHERE vehiculo_id = v_unidad.vehiculo_id AND estado = 'ABIERTO'
   ORDER BY iniciado_en DESC
   LIMIT 1;

  -- Regla 1: Solo rutas urbanas de Santa Cruz
  IF v_unidad.alcance_servicio <> 'URBANO_SCZ' THEN
    INSERT INTO viajes (clave_idempotencia, estudiante_id, vehiculo_id, turno_id, tarifa_cobrada, estado, motivo_rechazo, latitud, longitud)
    VALUES (p_clave_idempotencia, p_estudiante_id, v_unidad.vehiculo_id, v_turno_id, v_unidad.tarifa_estudiante, 'RECHAZADO', 'FUERA_ALCANCE', p_latitud, p_longitud);
    RETURN jsonb_build_object('estado', 'RECHAZADO', 'motivo', 'FUERA_ALCANCE');
  END IF;

  -- Regla 2: Horario diario 04:00 a 22:30 (hora de Bolivia)
  IF v_hora_bo < TIME '04:00:00' OR v_hora_bo > TIME '22:30:00' THEN
    INSERT INTO viajes (clave_idempotencia, estudiante_id, vehiculo_id, turno_id, tarifa_cobrada, estado, motivo_rechazo, latitud, longitud)
    VALUES (p_clave_idempotencia, p_estudiante_id, v_unidad.vehiculo_id, v_turno_id, v_unidad.tarifa_estudiante, 'RECHAZADO', 'FUERA_HORARIO', p_latitud, p_longitud);
    RETURN jsonb_build_object('estado', 'RECHAZADO', 'motivo', 'FUERA_HORARIO');
  END IF;

  -- Regla 3: Validar código QR del día
  IF v_unidad.fecha_diaria IS DISTINCT FROM v_fecha_bo OR v_unidad.codigo_diario IS DISTINCT FROM p_codigo_diario THEN
    INSERT INTO viajes (clave_idempotencia, estudiante_id, vehiculo_id, turno_id, tarifa_cobrada, estado, motivo_rechazo, latitud, longitud)
    VALUES (p_clave_idempotencia, p_estudiante_id, v_unidad.vehiculo_id, v_turno_id, v_unidad.tarifa_estudiante, 'RECHAZADO', 'QR_VENCIDO', p_latitud, p_longitud);
    RETURN jsonb_build_object('estado', 'RECHAZADO', 'motivo', 'QR_VENCIDO');
  END IF;

  -- Regla 4: Bloqueo duro por matrícula activa y vigente
  SELECT estado, vigente_hasta
    INTO v_matricula
    FROM matriculas_estudiantes
   WHERE usuario_id = p_estudiante_id AND estado = 'ACTIVA'
   ORDER BY vigente_hasta DESC
   LIMIT 1;

  IF NOT FOUND OR v_matricula.vigente_hasta < v_fecha_bo THEN
    INSERT INTO viajes (clave_idempotencia, estudiante_id, vehiculo_id, turno_id, tarifa_cobrada, estado, motivo_rechazo, latitud, longitud)
    VALUES (p_clave_idempotencia, p_estudiante_id, v_unidad.vehiculo_id, v_turno_id, v_unidad.tarifa_estudiante, 'RECHAZADO', 'MATRICULA_VENCIDA', p_latitud, p_longitud);
    RETURN jsonb_build_object('estado', 'RECHAZADO', 'motivo', 'MATRICULA_VENCIDA');
  END IF;

  -- Regla 5: Anti-duplicado de 15 minutos en la misma unidad
  SELECT creado_en INTO v_ultimo_viaje
    FROM viajes
   WHERE estudiante_id = p_estudiante_id
     AND vehiculo_id = v_unidad.vehiculo_id
     AND estado = 'APROBADO'
     AND creado_en >= NOW() - INTERVAL '15 minutes'
   ORDER BY creado_en DESC
   LIMIT 1;

  IF FOUND THEN
    INSERT INTO viajes (clave_idempotencia, estudiante_id, vehiculo_id, turno_id, tarifa_cobrada, estado, motivo_rechazo, latitud, longitud)
    VALUES (p_clave_idempotencia, p_estudiante_id, v_unidad.vehiculo_id, v_turno_id, v_unidad.tarifa_estudiante, 'RECHAZADO', 'ESCANEO_DUPLICADO', p_latitud, p_longitud);
    RETURN jsonb_build_object('estado', 'RECHAZADO', 'motivo', 'ESCANEO_DUPLICADO');
  END IF;

  -- Regla 6: Bloquear fila de billetera y verificar saldo
  SELECT id, saldo INTO v_billetera
    FROM billeteras
   WHERE usuario_id = p_estudiante_id
   FOR UPDATE;

  IF NOT FOUND OR v_billetera.saldo < v_unidad.tarifa_estudiante THEN
    INSERT INTO viajes (clave_idempotencia, estudiante_id, vehiculo_id, turno_id, tarifa_cobrada, estado, motivo_rechazo, latitud, longitud)
    VALUES (p_clave_idempotencia, p_estudiante_id, v_unidad.vehiculo_id, v_turno_id, v_unidad.tarifa_estudiante, 'RECHAZADO', 'SALDO_INSUFICIENTE', p_latitud, p_longitud);
    RETURN jsonb_build_object('estado', 'RECHAZADO', 'motivo', 'SALDO_INSUFICIENTE');
  END IF;

  -- Regla 7: Cobro atómico + comprobante de 60 s + libro mayor + outbox
  v_nuevo_saldo := v_billetera.saldo - v_unidad.tarifa_estudiante;
  v_codigo_pase := UPPER(SUBSTRING(REPLACE(gen_random_uuid()::TEXT, '-', '') FROM 1 FOR 6));
  v_expira_pase := NOW() + INTERVAL '60 seconds';

  UPDATE billeteras
     SET saldo = v_nuevo_saldo, actualizado_en = NOW()
   WHERE id = v_billetera.id;

  INSERT INTO viajes (
    clave_idempotencia, estudiante_id, vehiculo_id, turno_id, tarifa_cobrada,
    estado, codigo_comprobante, comprobante_expira_en, latitud, longitud
  )
  VALUES (
    p_clave_idempotencia, p_estudiante_id, v_unidad.vehiculo_id, v_turno_id, v_unidad.tarifa_estudiante,
    'APROBADO', v_codigo_pase, v_expira_pase, p_latitud, p_longitud
  )
  RETURNING id INTO v_viaje_id;

  INSERT INTO movimientos_contables (billetera_id, tipo_movimiento, referencia_id, monto, saldo_posterior)
  VALUES (v_billetera.id, 'DEBITO_VIAJE', v_viaje_id, -v_unidad.tarifa_estudiante, v_nuevo_saldo);

  IF v_turno_id IS NOT NULL THEN
    UPDATE turnos_chofer
       SET total_viajes = total_viajes + 1,
           monto_total  = monto_total + v_unidad.tarifa_estudiante
     WHERE id = v_turno_id;
  END IF;

  INSERT INTO eventos_salida (tipo_evento, datos)
  VALUES (
    'viaje.aprobado',
    jsonb_build_object(
      'viaje_id', v_viaje_id,
      'estudiante_id', p_estudiante_id,
      'vehiculo_id', v_unidad.vehiculo_id,
      'sindicato_id', v_unidad.sindicato_id,
      'turno_id', v_turno_id,
      'tarifa', v_unidad.tarifa_estudiante,
      'saldo_posterior', v_nuevo_saldo,
      'codigo_comprobante', v_codigo_pase,
      'expira_en', v_expira_pase
    )
  );

  RETURN jsonb_build_object(
    'viaje_id', v_viaje_id,
    'estado', 'APROBADO',
    'tarifa', v_unidad.tarifa_estudiante,
    'saldo_posterior', v_nuevo_saldo,
    'codigo_comprobante', v_codigo_pase,
    'expira_en', v_expira_pase
  );
END;
$$;

-- Seguridad (RLS) en tablas sensibles: el backend usa credenciales de servidor
ALTER TABLE billeteras ENABLE ROW LEVEL SECURITY;
ALTER TABLE movimientos_contables ENABLE ROW LEVEL SECURITY;
ALTER TABLE viajes ENABLE ROW LEVEL SECURITY;
ALTER TABLE eventos_salida ENABLE ROW LEVEL SECURITY;