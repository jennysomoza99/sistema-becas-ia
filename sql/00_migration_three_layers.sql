USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Migración única (2026-12-23): pasar al modelo de 3 capas.
--   RAW            = lo que llegó tal cual (archivos, OCR, respuestas crudas de IA)
--   Datos limpios  = filas tipadas que usa el triaje (sin prefijo RAW_)
--   Decisiones     = triaje, cola de revisión, excepciones, entrevistas
-- Ya se ejecutó una vez; se conserva como registro. NO volver a ejecutar.

-- 1. Tablas limpias viejas: estaban VACÍAS y con columnas del diseño anterior
--    (student_id dentro de la solicitud, banderas de entrevista duplicadas).
--    Se eliminan y 01_setup_snowflake.sql las crea con el modelo nuevo.
--    Verificado antes de ejecutar: 0 filas en las tres.
DROP TABLE IF EXISTS RAW_STUDENTS;
DROP TABLE IF EXISTS RAW_ACADEMIC_RECORDS;
DROP TABLE IF EXISTS RAW_SCHOLARSHIP_APPLICATIONS;

-- 2. Ground truth: tiene datos, solo se renombra (es de evaluación, no RAW).
ALTER TABLE IF EXISTS RAW_GROUND_TRUTH RENAME TO GROUND_TRUTH;

-- 3. Cola de revisión: columnas para filtrar, citar evidencia y cerrar casos.
ALTER TABLE AGENT_REVIEW_QUEUE ADD COLUMN IF NOT EXISTS issue_code       VARCHAR(50);
ALTER TABLE AGENT_REVIEW_QUEUE ADD COLUMN IF NOT EXISTS evidence         VARIANT;
ALTER TABLE AGENT_REVIEW_QUEUE ADD COLUMN IF NOT EXISTS resolved_by      VARCHAR(50);
ALTER TABLE AGENT_REVIEW_QUEUE ADD COLUMN IF NOT EXISTS resolved_at      TIMESTAMP_LTZ;
ALTER TABLE AGENT_REVIEW_QUEUE ADD COLUMN IF NOT EXISTS resolution_notes VARCHAR(500);

-- 2026-12-24: el ground truth guarda el total de egresos, no la suma de recibos.
ALTER TABLE GROUND_TRUTH RENAME COLUMN true_total_utility_bills TO true_total_expenses;

-- 2026-12-24: ids del triaje (MD5 = 32, UUID = 36 caracteres).
ALTER TABLE AGENT_REVIEW_QUEUE ALTER COLUMN task_id SET DATA TYPE VARCHAR(64);
ALTER TABLE AGENT_ACTION_LOG   ALTER COLUMN log_id  SET DATA TYPE VARCHAR(64);
