# Mejora #6 · Integridad de evidencias digitales con hash

Propuesta: [issue #6](https://github.com/lisie02/Practica-1-Modelo-entidad-relaci-n-/issues/6) ·
Autora: Lis Rosaura Suárez Mendoza (@lisie02), 3BV1, ESCOM-IPN.

## Limitación

Las fotos y PDF de los informes se guardan en el almacenamiento de objetos (Cloudflare R2) y su
referencia en `public.imagenes_informe`. Las dos escrituras no ocurren en una misma transacción,
así que pueden quedar referencias a archivos que ya no existen, archivos sin referencia, cargas
cortadas o archivos modificados después de subirse. El esquema original no guarda ningún dato que
permita detectarlo: no hay hash, ni estado, ni historial de verificaciones.

## Cambio (`001_integridad_evidencias.sql`)

| Objeto | Qué agrega |
| --- | --- |
| `public.imagenes_informe` | `hash_sha256`, `estado_verificacion` (pendiente, verificada, faltante, alterada, incompleta) y `fecha_verificacion` |
| `public.inventario_almacenamiento` | Listado del bucket (ruta, hash, tamaño) que carga el proceso de sincronización con R2 |
| `public.verificacion_evidencia` | Historial: cada verificación, su resultado, los dos hashes, quién la hizo (`personal`) y la acción sugerida |
| `warehouse.verificar_evidencias(verificador)` | Compara referencias contra el inventario y clasifica cada archivo |
| `warehouse.v_alertas_evidencia` | Último problema de cada archivo con su obra, informe y nombre |

Reglas de clasificación:

- **faltante**: la base referencia una ruta que no está en el bucket.
- **incompleta**: la referencia no tiene hash o el tamaño es 0.
- **alterada**: el hash o el tamaño del bucket no coinciden con los registrados al subir.
- **huerfana**: el bucket tiene un archivo que ninguna referencia usa.
- **verificada**: todo coincide.

## Prueba de antes y después (`prueba_antes_despues.sql`)

Siembra 5 fotos de prueba en informes existentes y un listado del bucket con 4 problemas conocidos
(1 faltante, 1 alterada, 1 incompleta, 1 huérfana) y 2 archivos correctos.

| | Antes (esquema original) | Después (con la mejora) |
| --- | --- | --- |
| Columnas de control en `imagenes_informe` | ninguna | hash, estado y fecha |
| Objetos de verificación | 0 | 3 (inventario, historial, vista de alertas) |
| Problemas detectados | 0 de 4 | 4 de 4, con obra, informe y archivo |
| Historial de verificaciones | no existe | 6 filas con verificador y acción |

El script termina con una comprobación automática: si los conteos no son exactamente
`verificada 2, faltante 1, alterada 1, incompleta 1, huerfana 1` y 4 alertas, lanza un error.
Salida completa: [`evidencia_prueba.txt`](evidencia_prueba.txt).

## Cómo ejecutarlo

Necesita el almacén cargado con el generador (tablas `informes` y `personal` con datos).
Con el perfil `almacen` del repositorio de prácticas (`Practica-1-Modelo-entidad-relaci-n-`):

```powershell
docker compose --profile almacen up -d almacen-db
docker compose --profile almacen run --rm almacen-runner
docker compose cp "$HOME\Desktop\PublicMunicipalWorks_DWH\db\mejoras\integridad-evidencias" almacen-db:/mejora
docker compose exec almacen-db psql -U obras -d obras_publicas -f /mejora/prueba_antes_despues.sql
docker compose --profile almacen down -v
```

La prueba modifica la base, así que se corre en una base desechable (el contenedor se borra con
`down -v`). Para aplicar solo la mejora en otra base: `psql -f 001_integridad_evidencias.sql`.

## Uso de IA

El script y la prueba se escribieron con ayuda de Claude (Anthropic) y se revisaron y ejecutaron
por la autora.
