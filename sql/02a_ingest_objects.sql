USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Paso 2a: objetos de ingesta. Se ejecuta UNA vez (idempotente: IF NOT EXISTS).
-- Los procedimientos que los llenan están en 02b_ingest_procedures.sql.

-- Inventario del stage: una fila por archivo. Lo mantiene SP_REFRESH_INVENTORY.
CREATE TABLE IF NOT EXISTS RAW_STAGE_INVENTORY (
    file_path        STRING,
    application_id   STRING,
    file_name        STRING,
    file_extension   STRING,
    processing_route STRING,          -- DOCUMENT_OCR | PHOTO_VISION | UNSUPPORTED
    uploaded_at      TIMESTAMP_LTZ,
    file_md5         STRING           -- huella del contenido: cambia solo si cambia el archivo
);

-- Texto por página de documentos e imágenes (imagen = 1 página). Lo llena SP_PARSE_DOCUMENTS.
CREATE TABLE IF NOT EXISTS RAW_PARSED_PAGES (
    application_id  STRING,
    file_name       STRING,
    file_path       STRING,
    file_md5        STRING,
    page_number     INT,              -- 1-based, para citar al usuario
    page_count      INT,
    content         STRING,
    parse_error     STRING,
    parsed_at       TIMESTAMP_LTZ
);

-- Análisis visual de fotos de vivienda. Lo llena SP_ANALYZE_PHOTOS.
CREATE TABLE IF NOT EXISTS RAW_PARSED_PHOTOS (
    application_id        STRING,
    file_name             STRING,
    file_path             STRING,
    file_md5              STRING,
    uploaded_at           TIMESTAMP_LTZ,
    visual_analysis_json  STRING,
    analyzed_at           TIMESTAMP_LTZ
);

-- Bitácora de TODAS las ejecuciones del pipeline (ingesta, clasificación, extracción, carga).
CREATE TABLE IF NOT EXISTS PIPELINE_RUN_LOG (
    run_id          STRING,
    step            STRING,
    status          STRING,           -- OK | ERROR
    rows_processed  INT,
    detail          VARIANT,
    started_at      TIMESTAMP_LTZ,
    finished_at     TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);
