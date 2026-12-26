USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Demo escalonada de APP_023: etapa 1 -> 2 -> 3. Ejecutar POR BLOQUES, no todo junto.
-- Requiere: 01-11 desplegados.
--
--   Acto 1  Etapa 1   WAIT_INTERVIEW       80 % provisional (plantilla)       sin IA
--   Acto 2  Etapa 2   WAIT_HOME_VISIT      80 % provisional (plantilla)       sin IA
--   Acto 3  Etapa 3   SUGGEST_SCHOLARSHIP  80 % final (justificación con IA)  con IA
--   Reinicio: vuelve APP_023 a la etapa 1 para ensayar otra vez.
--
-- Por qué repetir la demo no vuelve a pagar IA: cada resultado de IA se guarda con la
-- huella (MD5) del archivo. El reinicio saca los archivos del stage pero NO borra esos
-- resultados; al volver los mismos archivos, el pipeline los reutiliza. La justificación
-- final también se reutiliza si la decisión es la misma (RAW_JUSTIFICATION_RESULTS).

------------------------------------------------------------------------------
-- Estado (ejecútalo después de cada acto)
------------------------------------------------------------------------------
SELECT application_id, final_stage, agent_action, coverage_pct, coverage_final,
       justification_source, justification
FROM TRIAGE_DECISIONS WHERE application_id = 'APP_023';

SELECT issue_code, priority, status, discrepancy_reason
FROM AGENT_REVIEW_QUEUE WHERE application_id = 'APP_023' ORDER BY status, priority, issue_code;

------------------------------------------------------------------------------
-- Acto 2: entrevista (Google Forms -> CSV -> INTERVIEW_RESPONSES_STAGE)
------------------------------------------------------------------------------
-- Primera vez: sube el CSV al stage (Snowsight: Catálogo > BOOTCAMP > STUDENT_JENNYSOMOZA >
-- Stages > INTERVIEW_RESPONSES_STAGE > + Archivos) y corre el pipeline.
-- En un ENSAYO (después del reinicio) el CSV ya está en el stage, pero COPY INTO recuerda
-- que ya lo cargó; esta línea lo vuelve a cargar a propósito (FORCE):
-- COPY INTO RAW_INTERVIEW_RESPONSES
--     (response_timestamp_raw, interviewer_email_raw, application_id_raw,
--      interview_date_raw, interviewer_raw, attendees_raw, family_income_confirmed_raw,
--      confirmed_amount_raw, situation_matches_raw, observations_raw, source_file, source_row)
-- FROM (SELECT $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER
--       FROM @INTERVIEW_RESPONSES_STAGE)
-- FILE_FORMAT = (FORMAT_NAME = 'INTERVIEW_CSV_FORMAT') PATTERN = '.*[.]csv' FORCE = TRUE;

CALL SP_RUN_PIPELINE('EXTERNADO_SJ');
-- Espera: ingest_interviews.rows_loaded = 1 (o 0 en ensayo con FORCE) y
--         APP_023 en etapa 2, WAIT_HOME_VISIT, justify_decisions.ai_calls = 0.

------------------------------------------------------------------------------
-- Acto 3: visita domiciliar y fotos (desde pending/)
------------------------------------------------------------------------------
-- 3a. Mover el informe y las 7 fotos al stage que lee el pipeline.
COPY FILES INTO @APPLICATION_DOCS_STAGE/APP_023/
    FROM @HOME_PHOTOS_STAGE/pending/APP_023/;

-- 3b. Vista previa SIN IA: qué se procesaría con IA (0 filas = se reutiliza todo).
CALL SP_REFRESH_INVENTORY();
SELECT 'AI_PARSE_DOCUMENT' AS ai_function, file_name
FROM RAW_STAGE_INVENTORY i
WHERE application_id = 'APP_023' AND processing_route = 'DOCUMENT_OCR'
  AND NOT EXISTS (SELECT 1 FROM RAW_PARSED_PAGES p WHERE p.file_path = i.file_path AND p.file_md5 = i.file_md5)
UNION ALL
SELECT 'AI_COMPLETE (visión)', file_name
FROM RAW_STAGE_INVENTORY i
WHERE application_id = 'APP_023' AND processing_route = 'PHOTO_VISION'
  AND NOT EXISTS (SELECT 1 FROM RAW_PARSED_PHOTOS p WHERE p.file_path = i.file_path AND p.file_md5 = i.file_md5);
-- Primera vez: 1 informe (8 páginas) + 7 fotos. Además, dentro del pipeline:
-- 1 AI_EXTRACT (informe) y 1 AI_COMPLETE (justificación final).
-- ⚠ Tarifas: https://docs.snowflake.com/en/user-guide/snowflake-cortex/aisql-cost

-- 3c. Correr el pipeline (aquí se gasta IA la primera vez).
CALL SP_RUN_PIPELINE('EXTERNADO_SJ');
-- Espera: APP_023 en etapa 3, SUGGEST_SCHOLARSHIP, 80 %, coverage_final = TRUE.

-- 3d. Lo que se leyó del informe y de las fotos.
SELECT visit_date, evaluator, household_members, guardian_1_net_income, guardian_2_net_income,
       visit_income, expenses_total, habitability, housing_tenure, income_stability, evaluator_consistency
FROM HOME_VISITS WHERE application_id = 'APP_023';
SELECT file_name, habitability_level FROM STG_HOME_PHOTOS WHERE application_id = 'APP_023' ORDER BY file_name;

-- 3e. Comparación con el ground truth (espera matches_gt = TRUE).
SELECT d.final_stage, g.expected_final_stage, d.agent_action, g.expected_agent_action,
       IFF(d.coverage_final, d.coverage_pct, 0) AS suggested_coverage, g.expected_coverage_pct,
       d.final_stage = g.expected_final_stage AND d.agent_action = g.expected_agent_action
         AND IFF(d.coverage_final, d.coverage_pct, 0) = g.expected_coverage_pct AS matches_gt
FROM TRIAGE_DECISIONS d JOIN GROUND_TRUTH g ON g.application_id = d.application_id
WHERE d.application_id = 'APP_023';

------------------------------------------------------------------------------
-- Correcciones manuales de lo leído en el informe de visita (sin IA)
------------------------------------------------------------------------------
-- El OCR del informe escrito a mano leyó mal dos datos (revisados contra el PDF):
--   * fecha "30/11/26" -> 2016-11-30; es 2026-11-30 (pág. 8)
--   * personas en el hogar 1; son 4: papá, mamá, hija y estudiante (pág. 2)
-- SP_LOAD_TABLES las aplica encima de la IA; el valor original queda en ai_value.
MERGE INTO MANUAL_CORRECTIONS t
USING (
    SELECT column1 AS target_table, column2 AS key_column, column3 AS key_value,
           column4 AS field_name, column5 AS ai_value, column6 AS corrected_value, column7 AS reason
    FROM VALUES
      ('HOME_VISITS', 'SOURCE_FILE_PATH', 'APP_023/doc_visita_domiciliar.pdf', 'VISIT_DATE',
       '2016-11-30', '2026-11-30', 'OCR leyó el año "26" como 2016; la visita es del 30/11/2026 (pág. 8)'),
      ('HOME_VISITS', 'SOURCE_FILE_PATH', 'APP_023/doc_visita_domiciliar.pdf', 'HOUSEHOLD_MEMBERS',
       '1', '4', 'La tabla de la pág. 2 lista 4 personas: papá, mamá, hija y el estudiante')
) s ON t.target_table = s.target_table AND t.key_value = s.key_value AND t.field_name = s.field_name
WHEN MATCHED THEN UPDATE SET ai_value = s.ai_value, corrected_value = s.corrected_value,
                             reason = s.reason, active = TRUE
WHEN NOT MATCHED THEN INSERT
    (target_table, key_column, key_value, field_name, ai_value, corrected_value, corrected_by, reason)
    VALUES (s.target_table, s.key_column, s.key_value, s.field_name, s.ai_value, s.corrected_value,
            CURRENT_USER(), s.reason);

CALL SP_LOAD_TABLES('EXTERNADO_SJ');

------------------------------------------------------------------------------
-- Reinicio (solo para ensayar): APP_023 vuelve a la etapa 1. Sin IA.
------------------------------------------------------------------------------
-- Quita la visita y las fotos del stage de documentos (siguen guardadas en pending/).
-- REMOVE @APPLICATION_DOCS_STAGE/APP_023/doc_visita_domiciliar.pdf;
-- REMOVE @APPLICATION_DOCS_STAGE/APP_023/ PATTERN = '.*foto_vivienda_.*';
-- Quita la entrevista cargada (el CSV se queda en su stage para el próximo ensayo).
-- DELETE FROM RAW_INTERVIEW_RESPONSES WHERE UPPER(TRIM(application_id_raw)) = 'APP_023';
-- CALL SP_RUN_PIPELINE('EXTERNADO_SJ');
-- Espera: APP_023 en etapa 1, WAIT_INTERVIEW; las alertas de la visita quedan AUTO_RESOLVED.
