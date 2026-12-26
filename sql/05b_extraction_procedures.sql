USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Paso 5b: procedimientos de clasificación, extracción y carga. Se crean UNA vez.
-- Requiere: 01, 02a, 04, 05a. Se llaman en este orden (lo hace SP_RUN_PIPELINE):
--   CALL SP_CLASSIFY_DOCUMENTS('EXTERNADO_SJ');   reglas; AI_CLASSIFY solo si hace falta
--   CALL SP_EXTRACT_DOCUMENTS('EXTERNADO_SJ');    AI_EXTRACT solo de lo nuevo
--   CALL SP_LOAD_TABLES('EXTERNADO_SJ');          sin IA: JSON crudo -> tablas limpias
-- P_INSTITUTION_ID elige las reglas y prompts de esa institución.

------------------------------------------------------------------------------
-- 1. Clasificar: reglas primero, AI_CLASSIFY solo para lo no resuelto
------------------------------------------------------------------------------
-- ⚠ AI_CLASSIFY solo para documentos sin regla o ambiguos, con el encabezado
-- de la página 1 (~1,500 caracteres). Tarifas:
-- https://docs.snowflake.com/en/user-guide/snowflake-cortex/aisql-cost
CREATE OR REPLACE PROCEDURE SP_CLASSIFY_DOCUMENTS(P_INSTITUTION_ID STRING)
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    v_run_id   STRING DEFAULT UUID_STRING();
    v_started  TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
    v_pending  INT DEFAULT 0;
    v_by_rule  INT DEFAULT 0;
    v_by_ai    INT DEFAULT 0;
    v_detail   VARIANT;
BEGIN
    -- Documentos sin clasificación para su MD5 actual (anti-join contra el historial).
    CREATE OR REPLACE TEMPORARY TABLE docs_to_classify AS
    SELECT h.*
    FROM STG_DOCUMENT_HEADER h
    WHERE NOT EXISTS (SELECT 1 FROM RAW_DOCUMENT_CLASSIFICATION k
                      WHERE k.file_path = h.file_path AND k.file_md5 = h.file_md5);
    v_pending := (SELECT COUNT(*) FROM docs_to_classify);

    IF (v_pending > 0) THEN
        -- Reglas activas de la institución que coinciden con cada encabezado.
        CREATE OR REPLACE TEMPORARY TABLE rule_hits AS
        SELECT d.file_path,
               ARRAY_AGG(DISTINCT r.doc_type) AS doc_types,
               ARRAY_AGG(r.pattern)           AS patterns
        FROM docs_to_classify d
        JOIN DOC_TYPE_RULES r
          ON r.institution_id = :P_INSTITUTION_ID
         AND r.active
         AND d.header_text ILIKE r.pattern
        GROUP BY d.file_path;

        -- a) Exactamente un tipo -> RULE (sin IA).
        INSERT INTO RAW_DOCUMENT_CLASSIFICATION
            (run_id, application_id, file_path, file_md5, doc_type, classification_method, raw_result)
        SELECT :v_run_id, d.application_id, d.file_path, d.file_md5,
               h.doc_types[0]::STRING, 'RULE',
               OBJECT_CONSTRUCT('matched_patterns', h.patterns)
        FROM docs_to_classify d
        JOIN rule_hits h ON h.file_path = d.file_path
        WHERE ARRAY_SIZE(h.doc_types) = 1;
        v_by_rule := SQLROWCOUNT;

        -- b) Ninguna regla o varias en conflicto -> AI_CLASSIFY sobre el encabezado.
        INSERT INTO RAW_DOCUMENT_CLASSIFICATION
            (run_id, application_id, file_path, file_md5, doc_type, classification_method, raw_result)
        SELECT :v_run_id, application_id, file_path, file_md5,
               c:labels[0]::STRING, 'AI_CLASSIFY',
               OBJECT_INSERT(c, 'rule_candidates', rule_candidates)
        FROM (
            SELECT d.application_id, d.file_path, d.file_md5, h.doc_types AS rule_candidates,
                   AI_CLASSIFY(
                       d.header_text,
                       [
                         {'label': 'formulario_socioeconomico', 'description': 'Cuestionario socioeconómico del programa de becas con datos de la familia, ingresos y egresos'},
                         {'label': 'constancia_ingresos',       'description': 'Constancia laboral o de salario emitida por un empleador'},
                         {'label': 'recibo_servicio',           'description': 'Recibo o factura de luz, agua, teléfono o internet'},
                         {'label': 'boleta_notas',              'description': 'Boleta, libreta o informe de calificaciones escolares'},
                         {'label': 'informe_visita',            'description': 'Informe o cuestionario de visita domiciliar realizado por el colegio'},
                         {'label': 'otro',                      'description': 'Cualquier otro documento'}
                       ],
                       {'task_description': 'Clasifica el tipo de documento adjunto a una solicitud de beca escolar'}
                   ) AS c
            FROM docs_to_classify d
            LEFT JOIN rule_hits h ON h.file_path = d.file_path
            WHERE h.file_path IS NULL OR ARRAY_SIZE(h.doc_types) > 1
        );
        v_by_ai := SQLROWCOUNT;
    END IF;

    v_detail := OBJECT_CONSTRUCT('pending', v_pending, 'by_rule', v_by_rule, 'by_ai_classify', v_by_ai);
    INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
        SELECT :v_run_id, 'CLASSIFY_DOCUMENTS', 'OK', :v_pending, :v_detail, :v_started;
    RETURN v_detail;
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
            SELECT :v_run_id, 'CLASSIFY_DOCUMENTS', 'ERROR', 0,
                   OBJECT_CONSTRUCT('sqlerrm', :SQLERRM), :v_started;
        RAISE;
END;
$$;

------------------------------------------------------------------------------
-- 2. Extraer con la versión activa de DOC_TYPE_CONFIG
------------------------------------------------------------------------------
-- Cola de extracción: qué documentos extraería SP_EXTRACT_DOCUMENTS y por qué.
-- La usan el procedimiento y 99_checks (sección 0), así que siempre coinciden.
--   NUEVO                   nunca tuvo un resultado válido (archivo nuevo, MD5 nuevo o error)
--   REEXTRACT_ACTIVE_CYCLE  la versión activa tiene reextract_scope = ACTIVE_CYCLE, la solicitud
--                           es del ciclo más reciente de la institución y NO está cerrada
--   REEXTRACT_ALL           reextract_scope = ALL (todo el histórico; solo para evaluación)
-- Con NEW_ONLY, una versión nueva del prompt NO toca lo ya extraído: ni años anteriores
-- ni solicitudes cerradas (TRIAGE_DECISIONS.is_closed).
CREATE OR REPLACE VIEW STG_EXTRACTION_QUEUE AS
WITH cfg AS (
    SELECT institution_id, doc_type, version AS config_version,
           COALESCE(reextract_scope, 'NEW_ONLY') AS reextract_scope
    FROM DOC_TYPE_CONFIG
    WHERE active AND ai_function = 'AI_EXTRACT'
),
docs AS (
    SELECT d.application_id, d.file_path, d.file_md5, d.document_text, k.doc_type,
           a.scholarship_year,
           MAX(a.scholarship_year) OVER (PARTITION BY a.institution_id) AS active_cycle,
           COALESCE(t.is_closed, FALSE) AS is_closed,
           EXISTS (SELECT 1 FROM RAW_EXTRACTION_RESULTS e
                   WHERE e.file_path = d.file_path AND e.file_md5 = d.file_md5
                     AND e.doc_type = k.doc_type AND e.raw_result:error::STRING IS NULL) AS has_result
    FROM STG_DOCUMENT_TEXT d
    JOIN STG_DOCUMENT_TYPES k ON k.file_path = d.file_path AND k.file_md5 = d.file_md5
    LEFT JOIN SCHOLARSHIP_APPLICATIONS a ON a.application_id = d.application_id
    LEFT JOIN TRIAGE_DECISIONS t ON t.application_id = d.application_id
    WHERE LENGTH(d.document_text) BETWEEN 1 AND 60000      -- guardrail del lab 1
)
SELECT c.institution_id, d.application_id, d.file_path, d.file_md5, d.document_text,
       d.doc_type, c.config_version, c.reextract_scope,
       CASE
           WHEN NOT d.has_result THEN 'NUEVO'
           WHEN c.reextract_scope = 'ALL' THEN 'REEXTRACT_ALL'
           ELSE 'REEXTRACT_ACTIVE_CYCLE'
       END AS reason
FROM docs d
JOIN cfg c ON c.doc_type = d.doc_type
WHERE NOT EXISTS (
          SELECT 1 FROM RAW_EXTRACTION_RESULTS e
          WHERE e.file_path = d.file_path AND e.file_md5 = d.file_md5
            AND e.doc_type = c.doc_type AND e.config_version = c.config_version
            AND e.raw_result:error::STRING IS NULL)
  AND (   NOT d.has_result
       OR c.reextract_scope = 'ALL'
       OR (c.reextract_scope = 'ACTIVE_CYCLE'
           AND d.scholarship_year = d.active_cycle
           AND NOT d.is_closed));

-- Se extrae lo que está en STG_EXTRACTION_QUEUE: documento nuevo, MD5 nuevo, error previo,
-- o versión nueva del prompt según su reextract_scope. Un tipo sin fila activa en DOC_TYPE_CONFIG no se extrae
-- (hoy: informe_visita y otro); al agregar su prompt, este mismo paso lo extrae.
-- ⚠ Una llamada AI_EXTRACT por documento a extraer. Tarifas:
-- https://docs.snowflake.com/en/user-guide/snowflake-cortex/aisql-cost
CREATE OR REPLACE PROCEDURE SP_EXTRACT_DOCUMENTS(P_INSTITUTION_ID STRING)
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    v_run_id    STRING DEFAULT UUID_STRING();
    v_started   TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
    v_docs      INT DEFAULT 0;
    v_errors    INT DEFAULT 0;
    v_by_type   VARIANT;
    v_by_reason VARIANT;
    v_detail    VARIANT;
BEGIN
    -- Snapshot de los prompts que usa ESTA corrida.
    INSERT INTO RAW_EXTRACTION_RUNS (run_id, step, institution_id, doc_type, config_version, ai_function, response_format)
    SELECT :v_run_id, 'EXTRACT', institution_id, doc_type, version, ai_function, response_format
    FROM DOC_TYPE_CONFIG
    WHERE active AND institution_id = :P_INSTITUTION_ID AND ai_function = 'AI_EXTRACT';

    CREATE OR REPLACE TEMPORARY TABLE docs_to_extract AS
    SELECT q.application_id, q.file_path, q.file_md5, q.document_text,
           r.run_id, r.doc_type, r.config_version, r.response_format, q.reason
    FROM STG_EXTRACTION_QUEUE q
    JOIN RAW_EXTRACTION_RUNS r
      ON r.run_id = :v_run_id AND r.doc_type = q.doc_type AND r.config_version = q.config_version
    WHERE q.institution_id = :P_INSTITUTION_ID;
    v_docs := (SELECT COUNT(*) FROM docs_to_extract);

    IF (v_docs > 0) THEN
        INSERT INTO RAW_EXTRACTION_RESULTS
            (run_id, application_id, file_path, file_md5, doc_type, config_version, raw_result)
        SELECT run_id, application_id, file_path, file_md5, doc_type, config_version,
               AI_EXTRACT(text => document_text, responseFormat => response_format)
        FROM docs_to_extract;

        v_errors := (SELECT COUNT(*) FROM RAW_EXTRACTION_RESULTS
                     WHERE run_id = :v_run_id AND raw_result:error::STRING IS NOT NULL);
    END IF;

    v_by_type := (SELECT OBJECT_AGG(doc_type, n::VARIANT)
                  FROM (SELECT doc_type, COUNT(*) AS n FROM docs_to_extract GROUP BY doc_type));
    v_by_reason := (SELECT OBJECT_AGG(reason, n::VARIANT)
                    FROM (SELECT reason, COUNT(*) AS n FROM docs_to_extract GROUP BY reason));
    v_detail := OBJECT_CONSTRUCT('documents', v_docs, 'errors', v_errors, 'by_doc_type', v_by_type,
                                 'by_reason', v_by_reason);
    INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
        SELECT :v_run_id, 'EXTRACT_DOCUMENTS', IFF(:v_errors > 0, 'ERROR', 'OK'), :v_docs, :v_detail, :v_started;
    RETURN v_detail;
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
            SELECT :v_run_id, 'EXTRACT_DOCUMENTS', 'ERROR', 0,
                   OBJECT_CONSTRUCT('sqlerrm', :SQLERRM), :v_started;
        RAISE;
END;
$$;

------------------------------------------------------------------------------
-- 3. Cargar las tablas limpias desde la última extracción válida (sin IA)
------------------------------------------------------------------------------
-- Las 7 tablas son DERIVADAS de los RAW (RAW_EXTRACTION_RESULTS y RAW_INTERVIEW_RESPONSES):
-- se reconstruyen completas en cada corrida (siempre reflejan la última extracción y los
-- archivos que siguen en el stage). Luego se aplican MANUAL_CORRECTIONS encima.
-- Re-ejecutar este paso es gratis: corrige PARSE_MONEY o una regla y vuelve a llamarlo.
-- Orden: solicitudes -> estudiantes -> notas (las notas se asignan a estudiantes).
CREATE OR REPLACE PROCEDURE SP_LOAD_TABLES(P_INSTITUTION_ID STRING)
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    v_run_id      STRING DEFAULT UUID_STRING();
    v_started     TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
    v_apps        INT DEFAULT 0;
    v_students    INT DEFAULT 0;
    v_grades      INT DEFAULT 0;
    v_declared    INT DEFAULT 0;
    v_proofs      INT DEFAULT 0;
    v_bills       INT DEFAULT 0;
    v_corrections INT DEFAULT 0;
    v_interviews  INT DEFAULT 0;
    v_visits      INT DEFAULT 0;
    v_skipped     ARRAY DEFAULT ARRAY_CONSTRUCT();
    v_detail      VARIANT;
    v_sql         STRING;
    v_cid         STRING;
    v_table       STRING;
    v_key         STRING;
    v_field       STRING;
    v_keyval      STRING;
    v_val         STRING;
    v_cols        INT;
    c_corrections CURSOR FOR
        SELECT correction_id, UPPER(target_table) AS target_table, UPPER(key_column) AS key_column,
               key_value, UPPER(field_name) AS field_name, corrected_value
        FROM MANUAL_CORRECTIONS
        WHERE active
        ORDER BY created_at;
BEGIN
    BEGIN TRANSACTION;

    -- Solicitud: lo DECLARADO por la familia.
    DELETE FROM SCHOLARSHIP_APPLICATIONS;
    INSERT INTO SCHOLARSHIP_APPLICATIONS
        (application_id, institution_id, form_template_id, scholarship_year, application_date,
         is_new_student, declared_net_income, declared_total_income, declared_total_expenses,
         declared_balance, family_notes, source_file_path)
    SELECT f.application_id, c.institution_id, c.form_template_id,
           TRY_TO_NUMBER(f.r:scholarship_year::STRING),
           TRY_TO_DATE(f.r:submission_deadline::STRING),
           f.r:is_new_student::STRING = 'SI',
           PARSE_MONEY(f.r:family_net_income_raw::STRING),
           PARSE_MONEY(f.r:declared_total_income_raw::STRING),
           PARSE_MONEY(f.r:total_expenses_raw::STRING),
           TRY_TO_NUMBER(REGEXP_SUBSTR(REPLACE(f.r:balance_raw::STRING, ',', ''), '-?[0-9]+([.][0-9]+)?'), 10, 2),
           NULLIF(f.r:family_notes::STRING, 'NOT_FOUND'),
           f.file_path
    FROM STG_FORM_EXTRACTED f
    JOIN DOC_TYPE_CONFIG c
      ON c.doc_type = f.doc_type AND c.version = f.config_version
     AND c.institution_id = :P_INSTITUTION_ID;
    v_apps := SQLROWCOUNT;

    -- Estudiantes: una fila por hermano de la PRIMERA tabla (grado 2027).
    -- Grado 2026 de la segunda tabla, por posición, solo para validar la boleta.
    DELETE FROM STUDENTS;
    INSERT INTO STUDENTS
        (student_id, application_id, full_name, grade_level, grade_number,
         prior_grade_level, current_fee, source_file_path)
    SELECT f.application_id || '_S' || (n.index + 1),
           f.application_id,
           -- Sin el número de fila del formulario ("1. María Gómez" -> "María Gómez").
           -- Los marcadores de vacío de la IA ("None", "NOT_FOUND", "null", "N/A") quedan como NULL.
           IFF(UPPER(TRIM(REGEXP_REPLACE(n.value::STRING, '^\\s*[0-9]+\\s*[.)-]?\\s*', '')))
                   IN ('', 'NONE', 'NOT_FOUND', 'NULL', 'N/A'),
               NULL,
               TRIM(REGEXP_REPLACE(n.value::STRING, '^\\s*[0-9]+\\s*[.)-]?\\s*', ''))),
           NULLIF(TRIM(f.r:students:grade_next_year[n.index]::STRING), ''),
           TRY_TO_NUMBER(REGEXP_SUBSTR(f.r:students:grade_next_year[n.index]::STRING, '[0-9]+')),
           NULLIF(TRIM(f.r:prior_grades:grade_prior_year[n.index]::STRING), ''),
           PARSE_MONEY(f.r:students:current_fee_raw[n.index]::STRING),
           f.file_path
    FROM STG_FORM_EXTRACTED f,
         LATERAL FLATTEN(INPUT => f.r:students:student_name) n
    WHERE NULLIF(TRIM(n.value::STRING), '') IS NOT NULL
       OR NULLIF(TRIM(f.r:students:grade_next_year[n.index]::STRING), '') IS NOT NULL;
    v_students := SQLROWCOUNT;

    -- Fuentes de ingreso DECLARADAS del hogar (formulario v2):
    -- responsables 1 y 2 (págs. 5-6), aportes de hermanos (pág. 7) y remesas (pág. 8).
    DELETE FROM DECLARED_INCOME;
    INSERT INTO DECLARED_INCOME
        (declared_income_id, application_id, income_source, guardian_slot, full_name, relationship,
         member_status, employment_type, employer, job_title,
         declared_amount_raw, declared_amount, evidence, source_file_path)
    -- Responsables: siempre 2 filas por formulario (slot 1 y 2).
    SELECT f.application_id || '_R' || g.n, f.application_id, 'RESPONSABLE', 'responsable_' || g.n,
           NULLIF(GET(f.r, 'guardian_' || g.n || '_name')::STRING, 'NOT_FOUND'),
           LOWER(NULLIF(GET(f.r, 'guardian_' || g.n || '_relationship')::STRING, 'NOT_FOUND')),
           LOWER(GET(f.r, 'guardian_' || g.n || '_status')::STRING),
           LOWER(GET(f.r, 'guardian_' || g.n || '_employment_type')::STRING),
           NULLIF(GET(f.r, 'guardian_' || g.n || '_employer')::STRING, 'NOT_FOUND'),
           NULLIF(GET(f.r, 'guardian_' || g.n || '_job_title')::STRING, 'NOT_FOUND'),
           GET(f.r, 'guardian_' || g.n || '_gross_salary_raw')::STRING,
           PARSE_MONEY(GET(f.r, 'guardian_' || g.n || '_gross_salary_raw')::STRING),
           GET(f.r, 'guardian_' || g.n || '_evidence')::STRING,
           f.file_path
    FROM STG_FORM_EXTRACTED f
    CROSS JOIN (SELECT 1 AS n UNION ALL SELECT 2) g
    UNION ALL
    -- Hermanos que trabajan y aportan (una fila por hermano con dato).
    SELECT f.application_id || '_H' || (c.index + 1), f.application_id, 'APORTE_FAMILIAR', NULL,
           NULLIF(TRIM(c.value::STRING), ''), 'hermano', 'presente', NULL,
           NULLIF(TRIM(f.r:sibling_contributions:workplace[c.index]::STRING), ''), NULL,
           f.r:sibling_contributions:contribution_raw[c.index]::STRING,
           PARSE_MONEY(f.r:sibling_contributions:contribution_raw[c.index]::STRING),
           f.r:sibling_contributions_evidence::STRING,
           f.file_path
    FROM STG_FORM_EXTRACTED f,
         LATERAL FLATTEN(INPUT => f.r:sibling_contributions:contributor_name) c
    WHERE NULLIF(TRIM(c.value::STRING), '') IS NOT NULL
       OR PARSE_MONEY(f.r:sibling_contributions:contribution_raw[c.index]::STRING) IS NOT NULL
    UNION ALL
    -- Remesa: solo si respondieron SI (con o sin monto; sin monto -> alerta en el triaje).
    SELECT f.application_id || '_REM', f.application_id, 'REMESA', NULL,
           NULL, LOWER(NULLIF(f.r:remittance_relationship::STRING, 'NOT_FOUND')), 'presente', NULL,
           NULL, NULL,
           f.r:remittance_amount_raw::STRING, PARSE_MONEY(f.r:remittance_amount_raw::STRING),
           f.r:remittance_evidence::STRING,
           f.file_path
    FROM STG_FORM_EXTRACTED f
    WHERE TRANSLATE(UPPER(TRIM(f.r:receives_remittance::STRING)), 'Í', 'I') = 'SI';
    v_declared := SQLROWCOUNT;

    -- Constancias: el verificado usa net_salary (líquido). Los descuentos no se guardan.
    DELETE FROM INCOME_PROOFS;
    INSERT INTO INCOME_PROOFS
        (application_id, source_file_path, employee_name, gender_hint, employer, job_title,
         gross_salary_raw, gross_salary, net_salary_raw, net_salary, evidence)
    SELECT application_id, file_path,
           NULLIF(r:employee_name::STRING, 'NOT_FOUND'), LOWER(r:employee_gender_hint::STRING),
           r:employer::STRING, r:job_title::STRING,
           r:gross_salary_raw::STRING,     PARSE_MONEY(r:gross_salary_raw::STRING),
           r:net_salary_raw::STRING,       PARSE_MONEY(r:net_salary_raw::STRING),
           r:net_salary_evidence::STRING
    FROM STG_EXTRACTED_LATEST
    WHERE doc_type = 'constancia_ingresos';
    v_proofs := SQLROWCOUNT;

    -- Recibos de servicios.
    DELETE FROM UTILITY_BILLS;
    INSERT INTO UTILITY_BILLS
        (application_id, source_file_path, service_type, provider, account_holder,
         service_address, billing_period, amount_due_raw, amount_due, evidence)
    SELECT application_id, file_path, LOWER(r:service_type::STRING), r:provider::STRING,
           NULLIF(r:account_holder::STRING, 'NOT_FOUND'), r:service_address::STRING,
           r:billing_period::STRING, r:amount_due_raw::STRING,
           PARSE_MONEY(r:amount_due_raw::STRING), r:amount_evidence::STRING
    FROM STG_EXTRACTED_LATEST
    WHERE doc_type = 'recibo_servicio';
    v_bills := SQLROWCOUNT;

    -- Notas (la vista ya ve las solicitudes y estudiantes recién cargados).
    DELETE FROM ACADEMIC_RECORDS;
    INSERT INTO ACADEMIC_RECORDS
        (record_id, application_id, student_id, academic_year, term, subject_name,
         source_subject_name, final_grade, card_student_name, card_grade_section,
         evidence, source_file_path)
    SELECT LEFT(MD5(file_path || '|' || subject_name || '|' || term), 40),
           application_id, student_id, academic_year, term, subject_name,
           source_subject_name, final_grade, card_student_name, card_grade_section,
           evidence, file_path
    FROM STG_REPORT_CARD_GRADES
    WHERE final_grade IS NOT NULL;
    v_grades := SQLROWCOUNT;

    -- Entrevistas (Etapa 2): desde las respuestas del formulario (08_interviews_ingest.sql).
    DELETE FROM PARENT_INTERVIEWS;
    INSERT INTO PARENT_INTERVIEWS
        (application_id, interview_date, interviewer, interviewer_email, attendees,
         family_income_confirmed, confirmed_family_income, family_situation_matches,
         notes, source_file)
    SELECT application_id, interview_date, interviewer, interviewer_email, attendees,
           family_income_confirmed, confirmed_family_income, family_situation_matches,
           notes, source_file
    FROM STG_INTERVIEW_RESPONSES;
    v_interviews := SQLROWCOUNT;

    -- Informe de visita (Etapa 3). Los totales los calcula SQL a partir de lo leído.
    DELETE FROM HOME_VISITS;
    INSERT INTO HOME_VISITS
        (application_id, source_file_path, visit_date, evaluator, household_members,
         guardian_1_employment_type, guardian_1_net_income_raw, guardian_1_net_income,
         guardian_2_employment_type, guardian_2_net_income_raw, guardian_2_net_income,
         visit_income, expenses, expenses_total, has_debts, habitability, basic_services,
         housing_tenure, income_stability, evaluator_consistency, evaluator_notes, evidence)
    WITH vis AS (
        SELECT application_id, file_path, r FROM STG_EXTRACTED_LATEST WHERE doc_type = 'informe_visita'
    ),
    exp AS (
        -- Filas de la tabla de gastos con monto > 0; la suma la hace SQL.
        SELECT v.file_path,
               ARRAY_AGG(OBJECT_CONSTRUCT('concepto', TRIM(c.value::STRING),
                                          'monto', PARSE_MONEY(v.r:expenses:amount_raw[c.index]::STRING)))
                   WITHIN GROUP (ORDER BY c.index) AS items,
               SUM(PARSE_MONEY(v.r:expenses:amount_raw[c.index]::STRING)) AS total
        FROM vis v, LATERAL FLATTEN(INPUT => v.r:expenses:concept) c
        WHERE PARSE_MONEY(v.r:expenses:amount_raw[c.index]::STRING) > 0
        GROUP BY v.file_path
    ),
    v AS (
        SELECT vis.*, x.items, x.total,
               PARSE_MONEY(vis.r:guardian_1_net_income_raw::STRING) AS g1,
               PARSE_MONEY(vis.r:guardian_2_net_income_raw::STRING) AS g2
        FROM vis LEFT JOIN exp x ON x.file_path = vis.file_path
    )
    SELECT application_id, file_path,
           TRY_TO_DATE(r:visit_date::STRING),
           NULLIF(r:evaluator::STRING, 'NOT_FOUND'),
           TRY_TO_NUMBER(REGEXP_SUBSTR(r:household_members::STRING, '[0-9]+')),
           LOWER(NULLIF(r:guardian_1_employment_type::STRING, 'NOT_FOUND')),
           r:guardian_1_net_income_raw::STRING, g1,
           LOWER(NULLIF(r:guardian_2_employment_type::STRING, 'NOT_FOUND')),
           r:guardian_2_net_income_raw::STRING, g2,
           IFF(g1 IS NULL AND g2 IS NULL, NULL, COALESCE(g1, 0) + COALESCE(g2, 0)),
           COALESCE(items, ARRAY_CONSTRUCT()), total,
           NULLIF(r:has_debts::STRING, 'NOT_FOUND'),
           INITCAP(NULLIF(r:habitability::STRING, 'NOT_FOUND')),
           NULLIF(r:basic_services::STRING, 'NOT_FOUND'),
           INITCAP(NULLIF(r:housing_tenure::STRING, 'NOT_FOUND')),
           NULLIF(r:income_stability::STRING, 'NOT_FOUND'),
           NULLIF(r:evaluator_consistency::STRING, 'NOT_FOUND'),
           NULLIF(r:evaluator_notes::STRING, 'NOT_FOUND'),
           OBJECT_CONSTRUCT('household', r:household_evidence, 'income', r:income_evidence,
                            'expenses', r:expenses_evidence, 'housing', r:housing_evidence,
                            'evaluator', r:evaluator_notes)
    FROM v;
    v_visits := SQLROWCOUNT;

    -- Correcciones manuales encima de la IA. Solo tablas limpias y columnas existentes
    -- (validado contra INFORMATION_SCHEMA para evitar SQL arbitrario).
    FOR rec IN c_corrections DO
        v_cid    := rec.correction_id;
        v_table  := rec.target_table;
        v_key    := rec.key_column;
        v_field  := rec.field_name;
        v_keyval := rec.key_value;
        v_val    := rec.corrected_value;
        v_cols   := (SELECT COUNT(*) FROM INFORMATION_SCHEMA.COLUMNS
                     WHERE table_schema = CURRENT_SCHEMA()
                       AND table_name = :v_table
                       AND column_name IN (:v_field, :v_key));
        IF (ARRAY_CONTAINS(v_table::VARIANT,
                ARRAY_CONSTRUCT('SCHOLARSHIP_APPLICATIONS', 'STUDENTS', 'ACADEMIC_RECORDS',
                                'DECLARED_INCOME', 'INCOME_PROOFS', 'UTILITY_BILLS',
                                'PARENT_INTERVIEWS', 'HOME_VISITS'))
            AND v_cols = 2) THEN
            v_sql := 'UPDATE ' || v_table || ' SET ' || v_field || ' = ? WHERE ' || v_key || ' = ?';
            EXECUTE IMMEDIATE :v_sql USING (v_val, v_keyval);
            v_corrections := v_corrections + SQLROWCOUNT;
        ELSE
            v_skipped := ARRAY_APPEND(v_skipped, v_cid);
        END IF;
    END FOR;

    COMMIT;

    v_detail := OBJECT_CONSTRUCT('applications', v_apps, 'students', v_students,
                                 'declared_income_rows', v_declared, 'income_proofs', v_proofs,
                                 'utility_bills', v_bills, 'grade_rows', v_grades,
                                 'interviews', v_interviews, 'home_visits', v_visits,
                                 'corrected_rows', v_corrections, 'skipped_corrections', v_skipped);
    INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
        SELECT :v_run_id, 'LOAD_TABLES', IFF(ARRAY_SIZE(:v_skipped) > 0, 'ERROR', 'OK'),
               :v_apps + :v_students + :v_grades + :v_declared + :v_proofs + :v_bills + :v_interviews + :v_visits,
               :v_detail, :v_started;
    RETURN v_detail;
EXCEPTION
    WHEN OTHER THEN
        ROLLBACK;
        INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
            SELECT :v_run_id, 'LOAD_TABLES', 'ERROR', 0,
                   OBJECT_CONSTRUCT('sqlerrm', :SQLERRM), :v_started;
        RAISE;
END;
$$;
