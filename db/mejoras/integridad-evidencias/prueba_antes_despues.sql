-- Prueba de la mejora #6 con evidencia comparable ANTES y DESPUES.
-- Escenario de prueba (datos de prueba, no reales): 5 fotos de informes y un listado del bucket
-- con 4 problemas conocidos: 1 archivo faltante, 1 alterado, 1 carga incompleta y 1 huerfano.
\set ON_ERROR_STOP 1
\pset pager off
SET client_min_messages = notice;

\echo '################ ESCENARIO ################'
-- Contenido "original" de cada archivo; su hash es el que se registraria al subirlo.
CREATE TABLE prueba_archivos AS
SELECT n, inf.id_informe,
       'obras/' || inf.id_obra || '/' || inf.id_informe || '/foto-' || n || '.jpg' AS ruta_r2,
       convert_to('contenido de prueba de la foto ' || n, 'UTF8') AS contenido
FROM generate_series(1, 5) n
JOIN LATERAL (SELECT id_informe, id_obra FROM public.informes ORDER BY id_informe OFFSET n - 1 LIMIT 1) inf ON TRUE;

INSERT INTO public.imagenes_informe (id_informe, url_publica, ruta_r2, nombre_original, tipo_mime, "tamaño_bytes")
SELECT id_informe, 'https://evidencias.ejemplo.org/' || ruta_r2, ruta_r2, 'foto-' || n || '.jpg', 'image/jpeg',
       CASE WHEN n = 5 THEN 0 ELSE length(contenido) END        -- n=5: la carga se corto
FROM prueba_archivos;

-- Listado del bucket tal como lo entregaria el proceso de sincronizacion con R2
CREATE TABLE prueba_bucket AS
SELECT ruta_r2, encode(sha256(contenido), 'hex') AS hash_sha256, length(contenido)::bigint AS tamano_bytes
FROM prueba_archivos WHERE n IN (1, 2)                           -- correctos
UNION ALL
SELECT ruta_r2, encode(sha256(convert_to('contenido MODIFICADO', 'UTF8')), 'hex'), length(contenido)
FROM prueba_archivos WHERE n = 4                                 -- alterado
UNION ALL
SELECT ruta_r2, encode(sha256(''::bytea), 'hex'), 0
FROM prueba_archivos WHERE n = 5                                 -- incompleto
UNION ALL
SELECT 'obras/sin-referencia/foto-huerfana.jpg', encode(sha256(convert_to('huerfana', 'UTF8')), 'hex'), 8;
-- n = 3 no esta en el bucket: archivo faltante

SELECT n, ruta_r2,
       CASE n WHEN 3 THEN 'faltante' WHEN 4 THEN 'alterada' WHEN 5 THEN 'incompleta' ELSE 'correcta' END AS problema_sembrado
FROM prueba_archivos ORDER BY n;

\echo '################ ANTES (esquema original) ################'
\echo 'Columnas de imagenes_informe: no hay hash, estado ni fecha de verificacion'
SELECT column_name FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'imagenes_informe' ORDER BY ordinal_position;
\echo 'Objetos de verificacion de evidencias en la base (0 = no existe ningun mecanismo):'
SELECT COUNT(*) AS objetos_de_verificacion
FROM information_schema.tables
WHERE table_name IN ('inventario_almacenamiento', 'verificacion_evidencia', 'v_alertas_evidencia');
\echo 'Problemas que la base puede detectar: 0 de 4 sembrados. Las 5 referencias se ven igual de validas:'
SELECT nombre_original, ruta_r2, "tamaño_bytes" FROM public.imagenes_informe
WHERE ruta_r2 IN (SELECT ruta_r2 FROM prueba_archivos) ORDER BY nombre_original;

\echo '################ SE APLICA LA MEJORA ################'
\ir 001_integridad_evidencias.sql

-- La carga registra el hash del contenido original (la n=5 se corto: sin hash)
UPDATE public.imagenes_informe i
SET hash_sha256 = encode(sha256(a.contenido), 'hex')
FROM prueba_archivos a WHERE a.ruta_r2 = i.ruta_r2 AND a.n <> 5;
-- El proceso de sincronizacion carga el listado del bucket
INSERT INTO public.inventario_almacenamiento (ruta_r2, hash_sha256, tamano_bytes)
SELECT ruta_r2, hash_sha256, tamano_bytes FROM prueba_bucket;

\echo '################ DESPUES ################'
\echo 'Verificacion ejecutada por un supervisor:'
SELECT * FROM warehouse.verificar_evidencias((SELECT codigo_personal FROM public.personal WHERE rol = 'Supervisor' ORDER BY 1 LIMIT 1));
\echo 'Alertas con obra, informe y archivo:'
SELECT id_obra, id_informe, nombre_original, ruta_r2, resultado, accion FROM warehouse.v_alertas_evidencia ORDER BY resultado;
\echo 'Estado guardado en cada referencia:'
SELECT nombre_original, estado_verificacion, fecha_verificacion IS NOT NULL AS verificada_en_fecha
FROM public.imagenes_informe WHERE ruta_r2 IN (SELECT ruta_r2 FROM prueba_archivos) ORDER BY nombre_original;

DO $$
DECLARE r RECORD; esperado JSONB := '{"verificada":2,"faltante":1,"alterada":1,"incompleta":1,"huerfana":1}';
        obtenido JSONB;
BEGIN
    SELECT jsonb_object_agg(resultado, n) INTO obtenido
    FROM (SELECT resultado, COUNT(*) n FROM public.verificacion_evidencia GROUP BY resultado) t;
    IF obtenido <> esperado THEN
        RAISE EXCEPTION 'FALLA: se esperaba % y se obtuvo %', esperado, obtenido;
    END IF;
    IF (SELECT COUNT(*) FROM warehouse.v_alertas_evidencia) <> 4 THEN
        RAISE EXCEPTION 'FALLA: se esperaban 4 alertas';
    END IF;
    RAISE NOTICE 'OK: los 4 problemas sembrados se detectaron (antes: 0 de 4); 2 archivos correctos verificados';
END $$;
