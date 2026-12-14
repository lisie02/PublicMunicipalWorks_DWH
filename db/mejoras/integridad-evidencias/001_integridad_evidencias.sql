-- Mejora #6 · Control de integridad y recuperacion de evidencias digitales
-- Propuesta: https://github.com/lisie02/Practica-1-Modelo-entidad-relaci-n-/issues/6
--
-- Limitacion: las fotos y PDF viven en el almacenamiento de objetos (Cloudflare R2) y sus
-- referencias en public.imagenes_informe. No hay una transaccion comun, asi que pueden quedar
-- referencias a archivos que ya no existen, archivos sin referencia (huerfanos), cargas
-- incompletas o archivos alterados, y nada en la base lo detecta.
--
-- Cambio:
--   1. imagenes_informe guarda el hash SHA-256 esperado, el estado de verificacion y la fecha.
--   2. inventario_almacenamiento recibe el listado del bucket (ruta, hash, tamano) que produce
--      el proceso de sincronizacion con R2.
--   3. verificacion_evidencia guarda el historial de cada verificacion y quien la hizo.
--   4. warehouse.verificar_evidencias() compara referencias contra el inventario y clasifica:
--      verificada, faltante, alterada, incompleta y huerfana.
--   5. warehouse.v_alertas_evidencia muestra los problemas con obra, informe y archivo.

BEGIN;

ALTER TABLE public.imagenes_informe
    ADD COLUMN IF NOT EXISTS hash_sha256 CHAR(64),
    ADD COLUMN IF NOT EXISTS estado_verificacion VARCHAR(12) NOT NULL DEFAULT 'pendiente',
    ADD COLUMN IF NOT EXISTS fecha_verificacion TIMESTAMPTZ;

ALTER TABLE public.imagenes_informe
    ADD CONSTRAINT chk_imagen_estado_verificacion CHECK (estado_verificacion IN
        ('pendiente', 'verificada', 'faltante', 'alterada', 'incompleta')),
    ADD CONSTRAINT chk_imagen_hash_formato CHECK (hash_sha256 IS NULL OR hash_sha256 ~ '^[0-9a-f]{64}$');

CREATE TABLE IF NOT EXISTS public.inventario_almacenamiento (
    ruta_r2       TEXT PRIMARY KEY,
    hash_sha256   CHAR(64) NOT NULL CHECK (hash_sha256 ~ '^[0-9a-f]{64}$'),
    tamano_bytes  BIGINT NOT NULL CHECK (tamano_bytes >= 0),
    listado_en    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.verificacion_evidencia (
    id_verificacion  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    id_imagen        UUID REFERENCES public.imagenes_informe(id_imagen) ON DELETE SET NULL,
    ruta_r2          TEXT NOT NULL,
    resultado        VARCHAR(12) NOT NULL CHECK (resultado IN
                         ('verificada', 'faltante', 'alterada', 'incompleta', 'huerfana')),
    hash_esperado    CHAR(64),
    hash_obtenido    CHAR(64),
    verificado_por   TEXT REFERENCES public.personal(codigo_personal),
    verificado_en    TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    accion           VARCHAR(20) NOT NULL DEFAULT 'ninguna'
                         CHECK (accion IN ('ninguna', 'reintentar_carga', 'solicitar_revision')),
    detalle          TEXT
);
CREATE INDEX IF NOT EXISTS idx_verif_evidencia_resultado ON public.verificacion_evidencia (resultado, verificado_en);

CREATE OR REPLACE FUNCTION warehouse.verificar_evidencias(p_verificador TEXT DEFAULT NULL)
RETURNS TABLE (resultado TEXT, evidencias BIGINT)
LANGUAGE plpgsql AS $$
BEGIN
    CREATE TEMP TABLE IF NOT EXISTS _verif (
        id_imagen UUID, ruta_r2 TEXT, resultado TEXT,
        hash_esperado CHAR(64), hash_obtenido CHAR(64), detalle TEXT) ON COMMIT DROP;
    TRUNCATE _verif;

    -- Referencias de la base contra el inventario del bucket
    INSERT INTO _verif
    SELECT i.id_imagen, i.ruta_r2,
           CASE
             WHEN a.ruta_r2 IS NULL                                   THEN 'faltante'
             WHEN i.hash_sha256 IS NULL OR COALESCE(i."tamaño_bytes", 0) = 0
                  OR a.tamano_bytes = 0                               THEN 'incompleta'
             WHEN a.hash_sha256 <> i.hash_sha256
                  OR a.tamano_bytes <> i."tamaño_bytes"               THEN 'alterada'
             ELSE 'verificada'
           END,
           i.hash_sha256, a.hash_sha256,
           CASE
             WHEN a.ruta_r2 IS NULL THEN 'La base referencia un archivo que no esta en el almacenamiento'
             WHEN i.hash_sha256 IS NULL OR COALESCE(i."tamaño_bytes", 0) = 0 OR a.tamano_bytes = 0
                  THEN 'Carga incompleta: falta el hash o el tamano'
             WHEN a.hash_sha256 <> i.hash_sha256 OR a.tamano_bytes <> i."tamaño_bytes"
                  THEN 'El contenido del archivo no coincide con el registrado'
           END
    FROM public.imagenes_informe i
    LEFT JOIN public.inventario_almacenamiento a ON a.ruta_r2 = i.ruta_r2;

    -- Archivos del bucket que ninguna referencia usa
    INSERT INTO _verif
    SELECT NULL, a.ruta_r2, 'huerfana', NULL, a.hash_sha256,
           'Archivo en el almacenamiento sin referencia en la base'
    FROM public.inventario_almacenamiento a
    WHERE NOT EXISTS (SELECT 1 FROM public.imagenes_informe i WHERE i.ruta_r2 = a.ruta_r2);

    INSERT INTO public.verificacion_evidencia
           (id_imagen, ruta_r2, resultado, hash_esperado, hash_obtenido, verificado_por, accion, detalle)
    SELECT v.id_imagen, v.ruta_r2, v.resultado, v.hash_esperado, v.hash_obtenido, p_verificador,
           CASE v.resultado WHEN 'verificada' THEN 'ninguna'
                            WHEN 'huerfana'   THEN 'solicitar_revision'
                            ELSE 'reintentar_carga' END,
           v.detalle
    FROM _verif v;

    UPDATE public.imagenes_informe i
    SET estado_verificacion = v.resultado, fecha_verificacion = now()
    FROM _verif v
    WHERE v.id_imagen = i.id_imagen;

    RETURN QUERY SELECT v.resultado, COUNT(*) FROM _verif v GROUP BY v.resultado ORDER BY v.resultado;
END;
$$;

-- Alertas: ultimo resultado no exitoso de cada archivo, con su obra e informe.
CREATE OR REPLACE VIEW warehouse.v_alertas_evidencia AS
SELECT * FROM (
SELECT DISTINCT ON (ve.ruta_r2)
       inf.id_obra, img.id_informe, img.nombre_original, ve.ruta_r2,
       ve.resultado, ve.accion, ve.detalle, ve.verificado_en, ve.verificado_por
FROM public.verificacion_evidencia ve
LEFT JOIN public.imagenes_informe img ON img.id_imagen = ve.id_imagen
LEFT JOIN public.informes inf          ON inf.id_informe = img.id_informe
ORDER BY ve.ruta_r2, ve.verificado_en DESC, ve.id_verificacion DESC
) ultima
WHERE resultado <> 'verificada';

COMMIT;
