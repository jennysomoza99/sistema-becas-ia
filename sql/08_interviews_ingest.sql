USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Paso 8: respuestas del formulario de entrevista (Google Forms -> Google Sheets).
-- Se ejecuta UNA vez (idempotente). Sin IA: los datos ya vienen estructurados.
--
-- Producción: Openflow Connector for Google Sheets replica la hoja de respuestas
--             directamente en RAW_INTERVIEW_RESPONSES.
-- Capstone:   se exporta la hoja como CSV (Archivo > Descargar > .csv), se sube a
--             INTERVIEW_RESPONSES_STAGE y SP_INGEST_INTERVIEWS la carga con COPY INTO.
-- En ambos casos SP_LOAD_TABLES (05b) pasa de RAW_INTERVIEW_RESPONSES a PARENT_INTERVIEWS.
--
-- El formulario garantiza la calidad del dato: entrevistador = lista desplegable,
-- correo = capturado por el formulario, fecha = selector de calendario.

------------------------------------------------------------------------------
-- 1. Stage propio (separado de los documentos: no pasa por el pipeline de IA)
------------------------------------------------------------------------------
CREATE STAGE IF NOT EXISTS INTERVIEW_RESPONSES_STAGE
  DIRECTORY = (ENABLE = TRUE)
  ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE');

-- CSV exportado de Google Sheets: primera fila = encabezados, UTF-8, comillas dobles.
CREATE FILE FORMAT IF NOT EXISTS INTERVIEW_CSV_FORMAT
  TYPE = CSV
  SKIP_HEADER = 1
  FIELD_OPTIONALLY_ENCLOSED_BY = '"'
  TRIM_SPACE = TRUE
  EMPTY_FIELD_AS_NULL = TRUE
  ENCODING = 'UTF8';

------------------------------------------------------------------------------
-- 2. Respuestas crudas, tal cual llegan (texto), en el orden de la hoja de
--    respuestas de Google Forms (con "Recopilar correos electrónicos" activado):
--    A Marca temporal | B Dirección de correo electrónico | C ID de solicitud |
--    D Fecha de entrevista | E Entrevistador | F Asistentes |
--    G ¿Se confirmó el ingreso familiar declarado? | H Monto confirmado del ingreso familiar |
--    I ¿La situación familiar coincide? | J Observaciones
-- Si se agregan preguntas al formulario, Google las pone al final: se agregan columnas aquí.
------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS RAW_INTERVIEW_RESPONSES (
    response_timestamp_raw        STRING,   -- A: la pone Google al enviar
    interviewer_email_raw         STRING,   -- B: la captura el formulario
    application_id_raw            STRING,   -- C
    interview_date_raw            STRING,   -- D: selector de calendario
    interviewer_raw               STRING,   -- E: lista desplegable
    attendees_raw                 STRING,   -- F
    family_income_confirmed_raw STRING,   -- G
    confirmed_amount_raw          STRING,   -- H
    situation_matches_raw         STRING,   -- I
    observations_raw              STRING,   -- J
    source_file                   STRING,
    source_row                    INT,
    loaded_at                     TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

------------------------------------------------------------------------------
-- 3. Columnas adicionales de PARENT_INTERVIEWS (tabla limpia, creada en 01)
------------------------------------------------------------------------------
ALTER TABLE PARENT_INTERVIEWS ADD COLUMN IF NOT EXISTS interviewer_email        VARCHAR(200);
ALTER TABLE PARENT_INTERVIEWS ADD COLUMN IF NOT EXISTS confirmed_family_income NUMBER(10,2);
ALTER TABLE PARENT_INTERVIEWS ADD COLUMN IF NOT EXISTS family_situation_matches  BOOLEAN;
ALTER TABLE PARENT_INTERVIEWS ADD COLUMN IF NOT EXISTS source_file               STRING;

------------------------------------------------------------------------------
-- 4. Ingesta del CSV (sin IA)
------------------------------------------------------------------------------
-- COPY INTO recuerda qué archivos ya cargó: volver a llamarlo no duplica.
-- Si exportas la hoja otra vez, súbela con otro nombre (p. ej. entrevistas_2026-12-24.csv);
-- SP_LOAD_TABLES se queda con la respuesta más reciente de cada solicitud.
CREATE OR REPLACE PROCEDURE SP_INGEST_INTERVIEWS()
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    v_run_id  STRING DEFAULT UUID_STRING();
    v_started TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
    v_before  INT;
    v_rows    INT;
    v_detail  VARIANT;
BEGIN
    v_before := (SELECT COUNT(*) FROM RAW_INTERVIEW_RESPONSES);

    COPY INTO RAW_INTERVIEW_RESPONSES
        (response_timestamp_raw, interviewer_email_raw, application_id_raw,
         interview_date_raw, interviewer_raw, attendees_raw, family_income_confirmed_raw,
         confirmed_amount_raw, situation_matches_raw, observations_raw, source_file, source_row)
    FROM (
        SELECT $1, $2, $3, $4, $5, $6, $7, $8, $9, $10,
               METADATA$FILENAME, METADATA$FILE_ROW_NUMBER
        FROM @INTERVIEW_RESPONSES_STAGE
    )
    FILE_FORMAT = (FORMAT_NAME = 'INTERVIEW_CSV_FORMAT')
    PATTERN = '.*[.]csv'
    ON_ERROR = 'CONTINUE';

    v_rows := (SELECT COUNT(*) FROM RAW_INTERVIEW_RESPONSES) - v_before;
    v_detail := OBJECT_CONSTRUCT('rows_loaded', v_rows);
    INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
        SELECT :v_run_id, 'INGEST_INTERVIEWS', 'OK', :v_rows, :v_detail, :v_started;
    RETURN v_detail;
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
            SELECT :v_run_id, 'INGEST_INTERVIEWS', 'ERROR', 0,
                   OBJECT_CONSTRUCT('sqlerrm', :SQLERRM), :v_started;
        RAISE;
END;
$$;

------------------------------------------------------------------------------
-- 5. Vista de staging: normaliza las respuestas (la usa SP_LOAD_TABLES)
------------------------------------------------------------------------------
-- Sí/Si/SI -> TRUE, No -> FALSE, No aplica -> NULL. Fecha del selector de calendario:
-- el CSV la exporta según la configuración regional de la hoja (DD/MM/YYYY o YYYY-MM-DD).
CREATE OR REPLACE VIEW STG_INTERVIEW_RESPONSES AS
SELECT UPPER(TRIM(application_id_raw))                         AS application_id,
       COALESCE(TRY_TO_TIMESTAMP(response_timestamp_raw, 'DD/MM/YYYY HH24:MI:SS'),
                TRY_TO_TIMESTAMP(response_timestamp_raw))      AS response_timestamp,
       COALESCE(TRY_TO_DATE(interview_date_raw, 'DD/MM/YYYY'),
                TRY_TO_DATE(interview_date_raw, 'YYYY-MM-DD')) AS interview_date,
       TRIM(interviewer_raw)                                   AS interviewer,
       LOWER(TRIM(interviewer_email_raw))                      AS interviewer_email,
       ARRAY_TO_STRING(
           TRANSFORM(SPLIT(LOWER(attendees_raw), ','), x -> TRIM(x::STRING)), ', ') AS attendees,
       CASE WHEN TRANSLATE(UPPER(TRIM(family_income_confirmed_raw)), 'Í', 'I') = 'SI' THEN TRUE
            WHEN UPPER(TRIM(family_income_confirmed_raw)) = 'NO' THEN FALSE END AS family_income_confirmed,
       PARSE_MONEY(confirmed_amount_raw)                       AS confirmed_family_income,
       CASE WHEN TRANSLATE(UPPER(TRIM(situation_matches_raw)), 'Í', 'I') = 'SI' THEN TRUE
            WHEN UPPER(TRIM(situation_matches_raw)) = 'NO' THEN FALSE END AS family_situation_matches,
       NULLIF(TRIM(observations_raw), '')                      AS notes,
       source_file, source_row, loaded_at
FROM RAW_INTERVIEW_RESPONSES
WHERE NULLIF(TRIM(application_id_raw), '') IS NOT NULL
-- Respuesta más reciente por solicitud según la marca temporal de Google
-- (si el entrevistador corrige y reenvía, gana el último envío).
QUALIFY ROW_NUMBER() OVER (PARTITION BY UPPER(TRIM(application_id_raw))
                           ORDER BY response_timestamp DESC NULLS LAST,
                                    loaded_at DESC, source_row DESC) = 1;
