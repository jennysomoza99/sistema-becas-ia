USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Paso 9: alertas del triaje -> AGENT_REVIEW_QUEUE. Sin IA.
-- Requiere: 01, 04, 05a (vistas *_CHECKS, VERIFIED_INCOME), 05b, 07.
--
-- Flujo:  verificaciones (vistas)  ->  TRIAGE_ALERTS  ->  SP_SYNC_REVIEW_QUEUE  ->  AGENT_REVIEW_QUEUE
-- La cola es idempotente: task_id = MD5(alert_key), así que correrlo cada hora no duplica.

------------------------------------------------------------------------------
-- 1. Catálogo de alertas: prioridad, etapa y parámetros (sin tocar código)
------------------------------------------------------------------------------
-- ALTA  = bloquea la etapa 1 (documento faltante o equivocado)
-- MEDIA = dato que requiere verificación humana (montos, constancias, entrevista)
-- BAJA  = inconsistencia informativa
-- blocks_stage (lo usa SP_DECIDE_TRIAGE en 10):
--   0    detiene en cualquier etapa hasta que una persona la cierre (WAIT_COMMITTEE)
--   1    documento equivocado: hay que corregirlo antes de avanzar
--   2    faltante o discrepancia de entrevista: se puede entregar/aclarar hasta la entrevista
--   NULL solo informa
-- manual = TRUE: la crea una persona (no sale de TRIAGE_ALERTS); la sincronización
--                nunca la auto-resuelve.
CREATE TABLE IF NOT EXISTS ALERT_TYPES (
    issue_code  VARCHAR(50) PRIMARY KEY,
    priority    VARCHAR(10),       -- ALTA | MEDIA | BAJA
    stage       INT,
    description STRING,
    params      VARIANT,
    active      BOOLEAN DEFAULT TRUE,
    manual      BOOLEAN DEFAULT FALSE,
    blocks_stage INT               -- etapa que no se puede superar mientras esté PENDING (NULL = informa)
);
-- Sin DEFAULT: con IF NOT EXISTS + DEFAULT, Snowflake falla si la columna ya existe.
ALTER TABLE ALERT_TYPES ADD COLUMN IF NOT EXISTS manual BOOLEAN;
ALTER TABLE ALERT_TYPES ADD COLUMN IF NOT EXISTS blocks_stage INT;

MERGE INTO ALERT_TYPES t
USING (
    SELECT column1 AS issue_code, column2 AS priority, column3 AS stage,
           column4 AS description, PARSE_JSON(column5) AS params,
           COALESCE(column6, FALSE) AS is_manual, column7 AS blocks_stage
    FROM VALUES
      ('BOLETA_FALTANTE',                     'ALTA',  1, 'No se adjuntó boleta para el estudiante', NULL, NULL, 2),
      ('BOLETA_GRADO_NO_COINCIDE',            'ALTA',  1, 'El grado de la boleta no es el grado del año anterior en el formulario', NULL, NULL, 1),
      ('BOLETA_NUEVO_INGRESO_COLEGIO_PROPIO', 'ALTA',  1, 'Nuevo ingreso con boleta de la propia institución', NULL, NULL, 1),
      ('BOLETA_SIN_ASIGNAR',                  'ALTA',  1, 'Boleta que no se pudo asignar a un estudiante', NULL, NULL, 1),
      -- Solo informa: R3/R9 ya usan la nota oficial del SIS (14, mart de dbt).
      ('BOLETA_NO_COINCIDE_REGISTRO',         'ALTA',  1, 'La nota final de la boleta difiere del registro oficial del colegio (SIS)', '{"tolerance": 0.1}', NULL, NULL),
      ('RECIBO_LUZ_FALTANTE',                 'ALTA',  1, 'Falta recibo de luz', NULL, NULL, 2),
      ('RECIBO_AGUA_FALTANTE',                'ALTA',  1, 'Falta recibo de agua', NULL, NULL, 2),
      ('CONSTANCIA_SIN_ASIGNAR',              'MEDIA', 1, 'Constancia de ingresos sin responsable asignado', NULL, NULL, NULL),
      ('MONTO_NO_LEGIBLE',                    'MEDIA', 1, 'La IA leyó un monto que SQL no pudo convertir a número', NULL, NULL, NULL),
      ('REMESA_SIN_MONTO',                    'MEDIA', 1, 'Declara recibir remesa pero sin monto', NULL, NULL, NULL),
      ('ESTUDIANTE_SIN_NOMBRE',               'MEDIA', 1, 'No se extrajo el nombre del estudiante del formulario', NULL, NULL, NULL),
      ('INGRESO_ENTREVISTA_DIFIERE',          'MEDIA', 2, 'Ingreso confirmado en entrevista difiere del verificado', '{"threshold_pct": 15}', NULL, NULL),
      ('CUOTA_HERMANOS_INCONSISTENTE',        'BAJA',  1, 'Hermano de grado menor con cuota actual mayor', NULL, NULL, NULL),
      ('INGRESO_VISITA_DIFIERE',              'MEDIA', 3, 'Ingreso líquido del informe de visita difiere del verificado', '{"threshold_pct": 15}', NULL, NULL),
      ('EGRESOS_VISITA_DIFIEREN',             'MEDIA', 3, 'Egresos del informe de visita difieren de los declarados', '{"threshold_pct": 15}', NULL, NULL),
      ('HABITABILIDAD_NO_COINCIDE',           'MEDIA', 3, 'Habitabilidad del informe no coincide con el análisis de las fotos',
       '{"report_to_photo": {"Buena": ["estandar", "alto"], "Regular": ["estandar", "precario"], "Hacinamiento": ["precario"], "Riesgo": ["precario"]}}', NULL, NULL),
      ('SITUACION_NO_COINCIDE',               'ALTA',  2, 'La entrevista indica que la situación familiar no coincide con el formulario', NULL, NULL, 2),
      ('COMMITTEE_REVIEW',                    'ALTA',  NULL, 'Revisión manual del comité (la crea una persona); detiene con WAIT_COMMITTEE', NULL, TRUE, 0)
) s ON t.issue_code = s.issue_code
WHEN MATCHED THEN UPDATE SET priority = s.priority, stage = s.stage,
                             description = s.description, params = s.params, manual = s.is_manual,
                             blocks_stage = s.blocks_stage
WHEN NOT MATCHED THEN INSERT (issue_code, priority, stage, description, params, manual, blocks_stage)
    VALUES (s.issue_code, s.priority, s.stage, s.description, s.params, s.is_manual, s.blocks_stage);

------------------------------------------------------------------------------
-- 2. Vista unificada: una fila por alerta vigente
------------------------------------------------------------------------------
-- alert_key = solicitud | código | sujeto (estudiante, archivo, servicio o ítem de ingreso).
-- evidence lleva archivo, página y los valores comparados, para citar en la revisión.
CREATE OR REPLACE VIEW TRIAGE_ALERTS AS
WITH alerts AS (
    -- Boletas
    SELECT application_id, student_id, check_code AS issue_code,
           COALESCE(student_id, report_card_file) AS subject,
           check_message AS message,
           OBJECT_CONSTRUCT('file', report_card_file, 'evidence', evidence,
                            'card_grade', card_grade_section, 'form_grade_prior_year', grade_prior_year,
                            'is_new_student', is_new_student) AS evidence
    FROM REPORT_CARD_CHECKS c
    WHERE check_code <> 'OK'
      -- Activo con registro oficial en el SIS: la boleta no se exige (14).
      AND NOT (check_code = 'BOLETA_FALTANTE'
               AND EXISTS (SELECT 1 FROM STG_SIS_PRIOR_YEAR p WHERE p.student_id = c.student_id))
    UNION ALL
    -- Boleta verificada vs registro oficial (SIS): NF por materia
    SELECT r.application_id, r.student_id, 'BOLETA_NO_COINCIDE_REGISTRO',
           r.student_id || '|' || r.subject_name,
           r.subject_name || ': boleta ' || r.final_grade::STRING || ' vs SIS ' ||
           p.nf_by_subject[r.subject_name]::STRING,
           OBJECT_CONSTRUCT('file', r.source_file_path, 'evidence', r.evidence,
                            'subject', r.subject_name, 'card_grade', r.final_grade,
                            'sis_grade', p.nf_by_subject[r.subject_name],
                            'sis_student_code', p.student_code, 'sis_year', p.academic_year)
    FROM ACADEMIC_RECORDS r
    JOIN REPORT_CARD_CHECKS c
      ON c.student_id = r.student_id AND c.report_card_file = r.source_file_path AND c.check_code = 'OK'
    JOIN STG_SIS_PRIOR_YEAR p ON p.student_id = r.student_id
    JOIN ALERT_TYPES t ON t.issue_code = 'BOLETA_NO_COINCIDE_REGISTRO'
    WHERE r.term = 'NF'
      AND ABS(r.final_grade - p.nf_by_subject[r.subject_name]::NUMBER(5,2)) > t.params:tolerance::FLOAT
    UNION ALL
    -- Recibos de luz y agua
    SELECT application_id, NULL, check_code, service_type, check_message,
           OBJECT_CONSTRUCT('service_type', service_type, 'bills_found', bills_found)
    FROM UTILITY_BILL_CHECKS
    WHERE check_code <> 'OK'
    UNION ALL
    -- Constancias sin responsable
    SELECT application_id, NULL, 'CONSTANCIA_SIN_ASIGNAR', source_file_path,
           'La constancia ' || SPLIT_PART(source_file_path, '/', 2) ||
           ' (líquido ' || COALESCE(net_salary::STRING, '?') || ') no se pudo asignar a un responsable',
           OBJECT_CONSTRUCT('file', source_file_path, 'evidence', evidence, 'scores', scores)
    FROM INCOME_PROOF_MATCHES
    WHERE match_method = 'SIN_ASIGNAR'
    UNION ALL
    -- Montos no convertibles (misma lógica que 99_checks)
    SELECT application_id, NULL, 'MONTO_NO_LEGIBLE', declared_income_id,
           'Monto declarado ilegible para ' || declared_income_id || ': "' || declared_amount_raw || '"',
           OBJECT_CONSTRUCT('file', source_file_path, 'evidence', evidence, 'raw_value', declared_amount_raw)
    FROM DECLARED_INCOME
    WHERE declared_amount IS NULL AND declared_amount_raw IS NOT NULL
      AND declared_amount_raw <> 'NOT_FOUND' AND income_source <> 'REMESA'
    UNION ALL
    SELECT application_id, NULL, 'MONTO_NO_LEGIBLE', source_file_path,
           'Salario líquido ilegible en ' || SPLIT_PART(source_file_path, '/', 2) || ': "' || net_salary_raw || '"',
           OBJECT_CONSTRUCT('file', source_file_path, 'evidence', evidence, 'raw_value', net_salary_raw)
    FROM INCOME_PROOFS
    WHERE net_salary IS NULL AND net_salary_raw IS NOT NULL AND net_salary_raw <> 'NOT_FOUND'
    UNION ALL
    SELECT application_id, NULL, 'MONTO_NO_LEGIBLE', source_file_path,
           'Monto ilegible en recibo ' || SPLIT_PART(source_file_path, '/', 2) || ': "' || amount_due_raw || '"',
           OBJECT_CONSTRUCT('file', source_file_path, 'evidence', evidence, 'raw_value', amount_due_raw)
    FROM UTILITY_BILLS
    WHERE amount_due IS NULL AND amount_due_raw IS NOT NULL AND amount_due_raw <> 'NOT_FOUND'
    UNION ALL
    -- Remesa declarada sin monto
    SELECT application_id, NULL, 'REMESA_SIN_MONTO', declared_income_id,
           'La familia declara recibir remesa' ||
           COALESCE(' de ' || relationship, '') || ' pero no indica un monto legible',
           OBJECT_CONSTRUCT('file', source_file_path, 'evidence', evidence, 'raw_value', declared_amount_raw)
    FROM DECLARED_INCOME
    WHERE income_source = 'REMESA' AND declared_amount IS NULL
    UNION ALL
    -- Estudiante sin nombre
    SELECT application_id, student_id, 'ESTUDIANTE_SIN_NOMBRE', student_id,
           'No se extrajo el nombre del estudiante ' || student_id || ' (' ||
           COALESCE(grade_level, '?') || ') del formulario',
           OBJECT_CONSTRUCT('file', source_file_path, 'grade_next_year', grade_level)
    FROM STUDENTS
    WHERE NULLIF(TRIM(full_name), '') IS NULL OR full_name ILIKE 'None'
    UNION ALL
    -- Entrevista: el ingreso confirmado difiere del verificado (solo alerta)
    SELECT i.application_id, NULL, 'INGRESO_ENTREVISTA_DIFIERE', i.interview_id,
           'Ingreso confirmado en entrevista $' || i.confirmed_family_income::STRING ||
           ' vs verificado $' || v.verified_income::STRING ||
           ' (' || ROUND(ABS(i.confirmed_family_income - v.verified_income) * 100
                        / NULLIF(v.verified_income, 0), 1)::STRING || ' %)',
           OBJECT_CONSTRUCT('file', i.source_file, 'interviewer', i.interviewer,
                            'interview_date', i.interview_date,
                            'confirmed_family_income', i.confirmed_family_income,
                            'verified_income', v.verified_income,
                            'declared_net_income', v.declared_net_income)
    FROM PARENT_INTERVIEWS i
    JOIN VERIFIED_INCOME v ON v.application_id = i.application_id
    JOIN ALERT_TYPES t ON t.issue_code = 'INGRESO_ENTREVISTA_DIFIERE'
    WHERE i.confirmed_family_income IS NOT NULL
      AND ABS(i.confirmed_family_income - v.verified_income) * 100
          / NULLIF(v.verified_income, 0) > t.params:threshold_pct::FLOAT
    UNION ALL
    -- Entrevista: la situación familiar no coincide con el formulario
    SELECT i.application_id, NULL, 'SITUACION_NO_COINCIDE', i.interview_id,
           'En la entrevista del ' || COALESCE(i.interview_date::STRING, '?') ||
           ' se indicó que la situación familiar no coincide con el formulario' ||
           COALESCE(': ' || NULLIF(TRIM(i.notes), ''), ''),
           OBJECT_CONSTRUCT('file', i.source_file, 'interviewer', i.interviewer,
                            'interview_date', i.interview_date, 'notes', i.notes)
    FROM PARENT_INTERVIEWS i
    WHERE i.family_situation_matches = FALSE
    UNION ALL
    -- Visita (etapa 3): ingreso del informe vs verificado (solo avisa; no cambia el verificado)
    SELECT h.application_id, NULL, 'INGRESO_VISITA_DIFIERE', h.source_file_path,
           'Ingreso líquido en el informe de visita $' || h.visit_income::STRING ||
           ' vs verificado $' || v.verified_income::STRING || ' (' ||
           ROUND(ABS(h.visit_income - v.verified_income) * 100 / NULLIF(v.verified_income, 0), 1)::STRING || ' %)',
           OBJECT_CONSTRUCT('file', h.source_file_path, 'evidence', h.evidence:income,
                            'visit_income', h.visit_income, 'verified_income', v.verified_income,
                            'guardian_1', OBJECT_CONSTRUCT('tipo', h.guardian_1_employment_type, 'liquido', h.guardian_1_net_income),
                            'guardian_2', OBJECT_CONSTRUCT('tipo', h.guardian_2_employment_type, 'liquido', h.guardian_2_net_income))
    FROM HOME_VISITS h
    JOIN VERIFIED_INCOME v ON v.application_id = h.application_id
    JOIN ALERT_TYPES t ON t.issue_code = 'INGRESO_VISITA_DIFIERE'
    WHERE h.visit_income IS NOT NULL
      AND ABS(h.visit_income - v.verified_income) * 100 / NULLIF(v.verified_income, 0) > t.params:threshold_pct::FLOAT
    UNION ALL
    -- Visita: egresos del informe (suma SQL de la tabla de gastos) vs declarados en el formulario
    SELECT h.application_id, NULL, 'EGRESOS_VISITA_DIFIEREN', h.source_file_path,
           'Egresos en el informe de visita $' || h.expenses_total::STRING ||
           ' vs declarados $' || a.declared_total_expenses::STRING || ' (' ||
           ROUND(ABS(h.expenses_total - a.declared_total_expenses) * 100 / NULLIF(a.declared_total_expenses, 0), 1)::STRING || ' %)',
           OBJECT_CONSTRUCT('file', h.source_file_path, 'evidence', h.evidence:expenses,
                            'visit_expenses', h.expenses_total, 'declared_expenses', a.declared_total_expenses,
                            'items', h.expenses)
    FROM HOME_VISITS h
    JOIN SCHOLARSHIP_APPLICATIONS a ON a.application_id = h.application_id
    JOIN ALERT_TYPES t ON t.issue_code = 'EGRESOS_VISITA_DIFIEREN'
    WHERE h.expenses_total IS NOT NULL
      AND ABS(h.expenses_total - a.declared_total_expenses) * 100 / NULLIF(a.declared_total_expenses, 0) > t.params:threshold_pct::FLOAT
    UNION ALL
    -- Visita: habitabilidad del informe vs nivel más frecuente en las fotos (AI_COMPLETE con visión)
    SELECT h.application_id, NULL, 'HABITABILIDAD_NO_COINCIDE', h.source_file_path,
           'El informe indica habitabilidad "' || h.habitability || '" y las fotos muestran mayormente "' ||
           p.photo_level || '" (' || p.n_level || ' de ' || p.n_photos || ' fotos)',
           OBJECT_CONSTRUCT('file', h.source_file_path, 'evidence', h.evidence:housing,
                            'report_habitability', h.habitability, 'photo_level', p.photo_level,
                            'photos_with_level', p.n_level, 'photos_analyzed', p.n_photos)
    FROM HOME_VISITS h
    JOIN (-- Nivel más frecuente en las fotos (empate: orden alfabético)
          SELECT application_id, lvl AS photo_level, COUNT(*) AS n_level,
                 SUM(COUNT(*)) OVER (PARTITION BY application_id) AS n_photos
          FROM (SELECT application_id, habitability_level AS lvl FROM STG_HOME_PHOTOS)
          WHERE lvl IS NOT NULL
          GROUP BY application_id, lvl
          QUALIFY ROW_NUMBER() OVER (PARTITION BY application_id ORDER BY COUNT(*) DESC, lvl) = 1) p
      ON p.application_id = h.application_id
    JOIN ALERT_TYPES t ON t.issue_code = 'HABITABILIDAD_NO_COINCIDE'
    WHERE h.habitability IS NOT NULL
      AND NOT ARRAY_CONTAINS(p.photo_level::VARIANT, t.params:report_to_photo[h.habitability])
    UNION ALL
    -- Hermanos: el de grado menor paga una cuota actual mayor
    SELECT y.application_id, y.student_id, 'CUOTA_HERMANOS_INCONSISTENTE', y.student_id,
           COALESCE(y.full_name, y.student_id) || ' (' || y.grade_level || ') tiene cuota $' ||
           y.current_fee::STRING || ', mayor que ' || COALESCE(o.full_name, o.student_id) ||
           ' (' || o.grade_level || ', $' || o.current_fee::STRING || ')',
           OBJECT_CONSTRUCT('file', y.source_file_path,
                            'younger', y.student_id, 'younger_fee', y.current_fee,
                            'older', o.student_id, 'older_fee', o.current_fee)
    FROM STUDENTS y
    JOIN STUDENTS o
      ON o.application_id = y.application_id AND o.student_id <> y.student_id
     AND o.grade_number > y.grade_number
    WHERE y.current_fee > o.current_fee
    QUALIFY ROW_NUMBER() OVER (PARTITION BY y.student_id ORDER BY o.grade_number DESC) = 1
)
-- Contexto común de la evidencia:
--   * alertas de estudiante  -> dónde aparece en el formulario (archivo + cita con página)
--   * documentos faltantes   -> qué documentos sí se recibieron (para confirmar la ausencia)
, docs_received AS (
    SELECT application_id,
           ARRAY_AGG(OBJECT_CONSTRUCT('file', SPLIT_PART(file_path, '/', 2), 'doc_type', doc_type))
               WITHIN GROUP (ORDER BY doc_type, file_path) AS docs
    FROM STG_DOCUMENT_TYPES
    GROUP BY application_id
),
with_student AS (
    SELECT a.*,
           IFF(a.student_id IS NULL, a.evidence,
               OBJECT_INSERT(OBJECT_INSERT(OBJECT_INSERT(a.evidence,
                   'student_name',  st.full_name, TRUE),
                   'form_file',     f.file_path, TRUE),
                   'form_evidence', f.r:students_evidence::STRING, TRUE)) AS ev
    FROM alerts a
    LEFT JOIN STUDENTS st ON st.student_id = a.student_id
    LEFT JOIN STG_FORM_EXTRACTED f ON f.application_id = a.application_id
)
SELECT a.application_id || '|' || a.issue_code || '|' || COALESCE(a.subject, '-') AS alert_key,
       MD5(a.application_id || '|' || a.issue_code || '|' || COALESCE(a.subject, '-')) AS task_id,
       s.institution_id, a.application_id, a.student_id, a.issue_code,
       t.priority, t.stage, a.message,
       IFF(a.issue_code ILIKE '%FALTANTE',
           OBJECT_INSERT(a.ev, 'docs_received', d.docs, TRUE), a.ev) AS evidence
FROM with_student a
JOIN SCHOLARSHIP_APPLICATIONS s ON s.application_id = a.application_id
JOIN ALERT_TYPES t ON t.issue_code = a.issue_code AND t.active
LEFT JOIN docs_received d ON d.application_id = a.application_id;

------------------------------------------------------------------------------
-- 3. Sincronización con la cola de revisión humana
------------------------------------------------------------------------------
-- * Alerta nueva                       -> INSERT PENDING (+ fila en AGENT_ACTION_LOG)
-- * Sigue vigente y PENDING            -> actualiza mensaje, evidencia y prioridad
-- * Era AUTO_RESOLVED y reaparece      -> vuelve a PENDING
-- * Ya no aparece y estaba PENDING     -> AUTO_RESOLVED por PIPELINE
--   (excepto códigos manuales, p. ej. COMMITTEE_REVIEW: solo los cierra una persona)
-- * RESOLVED / DISMISSED por una persona -> no se tocan
CREATE OR REPLACE PROCEDURE SP_SYNC_REVIEW_QUEUE(P_INSTITUTION_ID STRING)
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    v_run_id    STRING DEFAULT UUID_STRING();
    v_started   TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
    v_current   INT DEFAULT 0;
    v_new       INT DEFAULT 0;
    v_updated   INT DEFAULT 0;
    v_auto      INT DEFAULT 0;
    v_detail    VARIANT;
BEGIN
    CREATE OR REPLACE TEMPORARY TABLE current_alerts AS
        SELECT * FROM TRIAGE_ALERTS WHERE institution_id = :P_INSTITUTION_ID;
    v_current := (SELECT COUNT(*) FROM current_alerts);

    BEGIN TRANSACTION;

    -- Bitácora del agente: solo alertas que no existían en la cola.
    INSERT INTO AGENT_ACTION_LOG (log_id, application_id, evidence_summary, agent_decision,
                                  action_executed, execution_outcome)
        SELECT UUID_STRING(), c.application_id,
               OBJECT_CONSTRUCT('issue_code', c.issue_code, 'task_id', c.task_id, 'evidence', c.evidence),
               'ALERT_' || c.issue_code, 'ENQUEUE_REVIEW', 'PENDING'
        FROM current_alerts c
        WHERE NOT EXISTS (SELECT 1 FROM AGENT_REVIEW_QUEUE q WHERE q.task_id = c.task_id);
    v_new := SQLROWCOUNT;

    MERGE INTO AGENT_REVIEW_QUEUE q
    USING current_alerts c ON q.task_id = c.task_id
    WHEN MATCHED AND q.status IN ('PENDING', 'AUTO_RESOLVED') THEN UPDATE SET
        priority = c.priority, issue_code = c.issue_code,
        discrepancy_reason = c.message, evidence = c.evidence,
        status = 'PENDING', resolved_by = NULL, resolved_at = NULL, resolution_notes = NULL
    WHEN NOT MATCHED THEN INSERT
        (task_id, application_id, priority, issue_code, discrepancy_reason, evidence, status)
        VALUES (c.task_id, c.application_id, c.priority, c.issue_code, c.message, c.evidence, 'PENDING');
    v_updated := SQLROWCOUNT - v_new;

    UPDATE AGENT_REVIEW_QUEUE q
       SET status = 'AUTO_RESOLVED', resolved_by = 'PIPELINE', resolved_at = CURRENT_TIMESTAMP(),
           resolution_notes = 'La alerta ya no se detecta en la corrida ' || :v_run_id
     WHERE q.status = 'PENDING'
       AND q.application_id IN (SELECT application_id FROM SCHOLARSHIP_APPLICATIONS
                                WHERE institution_id = :P_INSTITUTION_ID)
       AND NOT EXISTS (SELECT 1 FROM current_alerts c WHERE c.task_id = q.task_id)
       AND NOT EXISTS (SELECT 1 FROM ALERT_TYPES t
                       WHERE t.issue_code = q.issue_code AND t.manual);
    v_auto := SQLROWCOUNT;

    COMMIT;

    v_detail := OBJECT_CONSTRUCT('current_alerts', v_current, 'new', v_new,
                                 'refreshed', v_updated, 'auto_resolved', v_auto);
    INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
        SELECT :v_run_id, 'SYNC_REVIEW_QUEUE', 'OK', :v_current, :v_detail, :v_started;
    RETURN v_detail;
EXCEPTION
    WHEN OTHER THEN
        ROLLBACK;
        INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
            SELECT :v_run_id, 'SYNC_REVIEW_QUEUE', 'ERROR', 0,
                   OBJECT_CONSTRUCT('sqlerrm', :SQLERRM), :v_started;
        RAISE;
END;
$$;

-- Operación:
--   CALL SP_SYNC_REVIEW_QUEUE('EXTERNADO_SJ');
--   Resolver una alerta a mano:
--     UPDATE AGENT_REVIEW_QUEUE SET status = 'RESOLVED', resolved_by = CURRENT_USER(),
--            resolved_at = CURRENT_TIMESTAMP(), resolution_notes = '...' WHERE task_id = '...';
