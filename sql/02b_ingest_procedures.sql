USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Paso 2b: procedimientos de ingesta. Se crean UNA vez; luego se llaman con CALL
-- o desde SP_RUN_PIPELINE (06_pipeline_task.sql).
-- Todos son incrementales por MD5: llamarlos sin archivos nuevos no gasta IA.
-- Cada uno genera su propio run_id y registra el resultado en PIPELINE_RUN_LOG.

------------------------------------------------------------------------------
-- 1. Inventario del stage (sin IA)
------------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE SP_REFRESH_INVENTORY()
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    v_run_id  STRING DEFAULT UUID_STRING();
    v_started TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
    v_merged  INT DEFAULT 0;
    v_deleted INT DEFAULT 0;
    v_detail  VARIANT;
BEGIN
    ALTER STAGE APPLICATION_DOCS_STAGE REFRESH;

    MERGE INTO RAW_STAGE_INVENTORY t
    USING (
        SELECT RELATIVE_PATH                                  AS file_path,
               SPLIT_PART(RELATIVE_PATH, '/', 1)              AS application_id,
               SPLIT_PART(RELATIVE_PATH, '/', 2)              AS file_name,
               LOWER(SPLIT_PART(RELATIVE_PATH, '.', -1))      AS file_extension,
               CASE
                   WHEN SPLIT_PART(RELATIVE_PATH, '/', 2) ILIKE 'foto_vivienda%' THEN 'PHOTO_VISION'
                   WHEN LOWER(SPLIT_PART(RELATIVE_PATH, '.', -1)) IN ('pdf', 'jpg', 'jpeg', 'png') THEN 'DOCUMENT_OCR'
                   ELSE 'UNSUPPORTED'
               END                                            AS processing_route,
               LAST_MODIFIED::TIMESTAMP_LTZ                   AS uploaded_at,
               MD5                                            AS file_md5
        FROM DIRECTORY(@APPLICATION_DOCS_STAGE)
    ) s ON t.file_path = s.file_path
    WHEN MATCHED AND t.file_md5 <> s.file_md5 THEN UPDATE SET
        uploaded_at = s.uploaded_at, file_md5 = s.file_md5
    WHEN NOT MATCHED THEN INSERT
        (file_path, application_id, file_name, file_extension, processing_route, uploaded_at, file_md5)
        VALUES (s.file_path, s.application_id, s.file_name, s.file_extension,
                s.processing_route, s.uploaded_at, s.file_md5);
    v_merged := SQLROWCOUNT;

    -- Archivos borrados del stage salen del inventario (sus resultados quedan como historial).
    DELETE FROM RAW_STAGE_INVENTORY
    WHERE file_path NOT IN (SELECT RELATIVE_PATH FROM DIRECTORY(@APPLICATION_DOCS_STAGE));
    v_deleted := SQLROWCOUNT;

    v_detail := OBJECT_CONSTRUCT('new_or_changed', v_merged, 'removed', v_deleted);
    INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
        SELECT :v_run_id, 'REFRESH_INVENTORY', 'OK', :v_merged, :v_detail, :v_started;
    RETURN v_detail;
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
            SELECT :v_run_id, 'REFRESH_INVENTORY', 'ERROR', 0,
                   OBJECT_CONSTRUCT('sqlerrm', :SQLERRM), :v_started;
        RAISE;
END;
$$;

------------------------------------------------------------------------------
-- 2. Texto por página (AI_PARSE_DOCUMENT)
------------------------------------------------------------------------------
-- ⚠ Una llamada AI_PARSE_DOCUMENT por archivo nuevo o modificado. Tarifas:
-- https://docs.snowflake.com/en/user-guide/cost-understanding-overall#service-type
CREATE OR REPLACE PROCEDURE SP_PARSE_DOCUMENTS()
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    v_run_id  STRING DEFAULT UUID_STRING();
    v_started TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
    v_files   INT DEFAULT 0;
    v_pages   INT DEFAULT 0;
    v_errors  INT DEFAULT 0;
    v_detail  VARIANT;
BEGIN
    -- Archivos nuevos o con MD5 distinto.
    CREATE OR REPLACE TEMPORARY TABLE files_to_parse AS
    SELECT i.*
    FROM RAW_STAGE_INVENTORY i
    WHERE i.processing_route = 'DOCUMENT_OCR'
      AND NOT EXISTS (SELECT 1 FROM RAW_PARSED_PAGES p
                      WHERE p.file_path = i.file_path AND p.file_md5 = i.file_md5);
    v_files := (SELECT COUNT(*) FROM files_to_parse);

    IF (v_files > 0) THEN
        -- Las páginas de la versión anterior del archivo se reemplazan.
        DELETE FROM RAW_PARSED_PAGES WHERE file_path IN (SELECT file_path FROM files_to_parse);

        -- PDFs con page_split (una fila por página); imágenes = 1 página.
        -- return_error_details=TRUE devuelve {value, error} en vez de fallar la consulta.
        INSERT INTO RAW_PARSED_PAGES
        WITH parsed AS (
            SELECT t.*,
                   TO_VARIANT(AI_PARSE_DOCUMENT(
                       TO_FILE('@BOOTCAMP.STUDENT_JENNYSOMOZA.APPLICATION_DOCS_STAGE', t.file_path),
                       {'mode': 'LAYOUT', 'page_split': TRUE}, TRUE)) AS r
            FROM files_to_parse t
            WHERE t.file_extension = 'pdf'
            UNION ALL
            SELECT t.*,
                   TO_VARIANT(AI_PARSE_DOCUMENT(
                       TO_FILE('@BOOTCAMP.STUDENT_JENNYSOMOZA.APPLICATION_DOCS_STAGE', t.file_path),
                       {'mode': 'LAYOUT'}, TRUE)) AS r
            FROM files_to_parse t
            WHERE t.file_extension <> 'pdf'
        ),
        pages AS (
            -- Las imágenes no traen "pages": se envuelven como una página (index 0).
            SELECT p.*,
                   COALESCE(p.r:value:pages,
                            ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('index', 0, 'content', p.r:value:content))) AS page_array
            FROM parsed p
        )
        SELECT p.application_id, p.file_name, p.file_path, p.file_md5,
               f.value:index::INT + 1,
               ARRAY_SIZE(p.page_array),
               f.value:content::STRING,
               COALESCE(p.r:error::STRING, p.r:value:error::STRING),
               CURRENT_TIMESTAMP()
        FROM pages p,
             LATERAL FLATTEN(INPUT => p.page_array, OUTER => TRUE) f;
        v_pages := SQLROWCOUNT;

        v_errors := (SELECT COUNT(DISTINCT file_path) FROM RAW_PARSED_PAGES
                     WHERE parse_error IS NOT NULL
                       AND file_path IN (SELECT file_path FROM files_to_parse));
    END IF;

    v_detail := OBJECT_CONSTRUCT('files_parsed', v_files, 'pages', v_pages, 'files_with_error', v_errors);
    INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
        SELECT :v_run_id, 'PARSE_DOCUMENTS', IFF(:v_errors > 0, 'ERROR', 'OK'), :v_files, :v_detail, :v_started;
    RETURN v_detail;
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
            SELECT :v_run_id, 'PARSE_DOCUMENTS', 'ERROR', 0,
                   OBJECT_CONSTRUCT('sqlerrm', :SQLERRM), :v_started;
        RAISE;
END;
$$;

------------------------------------------------------------------------------
-- 3. Análisis visual de fotos de vivienda (AI_COMPLETE con visión)
------------------------------------------------------------------------------
-- ⚠ Una llamada AI_COMPLETE por foto nueva o modificada. Tarifas:
-- https://docs.snowflake.com/en/user-guide/snowflake-cortex/aisql-cost
CREATE OR REPLACE PROCEDURE SP_ANALYZE_PHOTOS()
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    v_run_id  STRING DEFAULT UUID_STRING();
    v_started TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
    v_photos  INT DEFAULT 0;
    v_detail  VARIANT;
BEGIN
    MERGE INTO RAW_PARSED_PHOTOS p
    USING (
        SELECT i.application_id, i.file_name, i.file_path, i.file_md5,
               i.uploaded_at::TIMESTAMP_LTZ AS uploaded_at,   -- el inventario puede venir como TIMESTAMP_TZ
               AI_COMPLETE(
                   'claude-sonnet-4-5',
                   'Analiza esta fotografía de una vivienda tomada durante una visita domiciliar para evaluación de beca escolar. Responde ÚNICAMENTE con un objeto JSON válido con estas claves: "nivel_habitabilidad" ("precario", "estandar", "alto"), "materiales_observados" (resumen breve de techo, paredes y piso) y "resumen_visual" (1 oración objetiva).',
                   TO_FILE('@BOOTCAMP.STUDENT_JENNYSOMOZA.APPLICATION_DOCS_STAGE', i.file_path)
               ) AS visual_analysis_json
        FROM RAW_STAGE_INVENTORY i
        LEFT JOIN RAW_PARSED_PHOTOS ph ON ph.file_path = i.file_path
        WHERE i.processing_route = 'PHOTO_VISION'
          AND (ph.file_path IS NULL OR i.file_md5 <> ph.file_md5)
    ) s
    ON p.file_path = s.file_path
    WHEN MATCHED THEN UPDATE SET
        application_id = s.application_id, file_name = s.file_name, file_md5 = s.file_md5,
        uploaded_at = s.uploaded_at, visual_analysis_json = s.visual_analysis_json,
        analyzed_at = CURRENT_TIMESTAMP()
    WHEN NOT MATCHED THEN INSERT
        (application_id, file_name, file_path, file_md5, uploaded_at, visual_analysis_json, analyzed_at)
        VALUES (s.application_id, s.file_name, s.file_path, s.file_md5, s.uploaded_at,
                s.visual_analysis_json, CURRENT_TIMESTAMP());
    v_photos := SQLROWCOUNT;

    v_detail := OBJECT_CONSTRUCT('photos_analyzed', v_photos);
    INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
        SELECT :v_run_id, 'ANALYZE_PHOTOS', 'OK', :v_photos, :v_detail, :v_started;
    RETURN v_detail;
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
            SELECT :v_run_id, 'ANALYZE_PHOTOS', 'ERROR', 0,
                   OBJECT_CONSTRUCT('sqlerrm', :SQLERRM), :v_started;
        RAISE;
END;
$$;
