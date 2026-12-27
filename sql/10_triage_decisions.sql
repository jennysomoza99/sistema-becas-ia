USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Paso 10: decisión del triaje -> TRIAGE_DECISIONS (tabla creada en 01). Sin IA.
-- Requiere: 01, 05a (REPORT_CARD_CHECKS, VERIFIED_INCOME), 05b, 07, 08, 09, 14 (STG_SIS_PRIOR_YEAR).
--
-- R3/R9: estudiantes activos enlazados al SIS usan las notas oficiales del año anterior
-- (mart de dbt); si no hay registro oficial, la boleta verificada (check_code = OK).
-- Solicitudes ya cerradas (TRIAGE_DECISIONS.is_closed) NO se re-evalúan: su decisión y su
-- justificación quedan congeladas (nunca más IA). Reabrir = poner is_closed = FALSE a mano.
--
-- Por solicitud evalúa las reglas de ELIGIBILITY_RULES, lee la cola de revisión
-- (AGENT_REVIEW_QUEUE + ALERT_TYPES.blocks_stage), calcula la cobertura y elige UNA acción.
-- La decisión es SQL determinista: la IA solo redactará la justificación después
-- (SP_JUSTIFY_DECISIONS), nunca decide.
--
-- Resultado por regla: PASS | FAIL | EXCEPTED | NO_DATA | N/A | NOT_REACHED
--   EXCEPTED = FAIL con excepción activa en APPLICATION_EXCEPTIONS (y la regla la admite).
--
-- Estados de la cola:
--   PENDING bloquea (según blocks_stage) | RESOLVED, DISMISSED, AUTO_RESOLVED desbloquean
--   REJECTED detiene la solicitud (motivo = resolution_notes)
--
-- Acción (gana la primera que se cumpla); final_stage = etapa en la que está o se detuvo:
--   0. Alguna alerta REJECTED                         -> COMMITTEE_REJECTED     (etapa actual)
--   0b. Alerta PENDING con blocks_stage = 0           -> WAIT_COMMITTEE         (etapa actual)
--       (p. ej. COMMITTEE_REVIEW, revisión manual del comité)
--   1. R5 FAIL sin excepción                          -> ESCALATE_INCOME_LIMIT  (1)
--   2. Otra regla FAIL sin excepción                  -> NOT_ELIGIBLE           (1)
--   3. Alerta PENDING con blocks_stage = 1            -> REQUEST_DOC_CORRECTION (1)
--   4. Sin entrevista                                 -> WAIT_INTERVIEW         (1)
--   5. SITUACION_NO_COINCIDE PENDING                  -> ESCALATE_INTERVIEW     (2)
--   6. Faltantes PENDING (blocks_stage = 2) o reglas
--      sin datos después de la entrevista             -> QUARANTINE_INCOMPLETE  (2)
--   7. Sin visita (informe + fotos)                   -> WAIT_HOME_VISIT        (2)
--   8. Visita completa                                -> SUGGEST_SCHOLARSHIP    (3)
-- Cobertura, coverage_final e is_closed (resultado final; no se re-extrae con IA) se leen
-- de TRIAGE_ACTIONS (07) por acción. El ORDEN de las acciones sí es lógica de este SP.

CREATE OR REPLACE PROCEDURE SP_DECIDE_TRIAGE(P_INSTITUTION_ID STRING)
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    v_run_id    STRING DEFAULT UUID_STRING();
    v_started   TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
    v_apps      INT DEFAULT 0;
    v_changed   INT DEFAULT 0;
    v_frozen    INT DEFAULT 0;
    v_by_action VARIANT;
    v_unknown   VARIANT;
    v_detail    VARIANT;
BEGIN
    --------------------------------------------------------------------------
    -- 1. Reglas: una fila por regla y estudiante (STUDENT) o por solicitud (FAMILY)
    --------------------------------------------------------------------------
    CREATE OR REPLACE TEMPORARY TABLE tmp_rules AS
    WITH apps AS (
        SELECT * FROM SCHOLARSHIP_APPLICATIONS WHERE institution_id = :P_INSTITUTION_ID
    ),
    rules AS (
        SELECT * FROM ELIGIBILITY_RULES WHERE institution_id = :P_INSTITUTION_ID AND active
    ),
    -- Notas finales (NF) solo de boletas verificadas (check_code = OK).
    grades AS (
        SELECT c.student_id, c.report_card_file,
               COUNT(DISTINCT r.subject_name) AS n_subjects,
               ROUND(AVG(r.final_grade), 2)    AS avg_nf,
               MIN(r.final_grade)              AS min_nf
        FROM REPORT_CARD_CHECKS c
        JOIN ACADEMIC_RECORDS r
          ON r.student_id = c.student_id AND r.source_file_path = c.report_card_file
         AND r.term = 'NF'
        WHERE c.check_code = 'OK'
        GROUP BY c.student_id, c.report_card_file
    ),
    student_base AS (
        SELECT s.application_id, s.student_id, s.full_name, s.grade_number,
               c.form_grade_prior_year_number AS prior_grade_number,
               c.check_code AS card_check, a.is_new_student,
               g.report_card_file,
               -- Fuente de notas: SIS (oficial) > boleta verificada
               CASE WHEN p.student_id IS NOT NULL THEN 'SIS'
                    WHEN g.avg_nf IS NOT NULL     THEN 'BOLETA' END AS grades_source,
               p.student_code AS sis_student_code,
               COALESCE(p.subjects_count,  g.n_subjects) AS n_subjects,
               COALESCE(p.avg_final_grade, g.avg_nf)     AS avg_nf,
               COALESCE(p.min_final_grade, g.min_nf)     AS min_nf
        FROM STUDENTS s
        JOIN apps a ON a.application_id = s.application_id
        LEFT JOIN REPORT_CARD_CHECKS c ON c.student_id = s.student_id
        LEFT JOIN grades g ON g.student_id = s.student_id
        LEFT JOIN STG_SIS_PRIOR_YEAR p ON p.student_id = s.student_id
    ),
    student_rules AS (
        SELECT b.application_id, b.student_id, r.rule_id, r.stage, r.exceptionable,
               CASE r.rule_id
                   WHEN 'R1' THEN CASE
                       WHEN NOT b.is_new_student THEN 'N/A'
                       WHEN b.grade_number IS NULL THEN 'NO_DATA'
                       WHEN b.grade_number BETWEEN r.params:min_grade::INT AND r.params:max_grade::INT THEN 'PASS'
                       ELSE 'FAIL' END
                   WHEN 'R2' THEN CASE
                       WHEN b.is_new_student THEN 'N/A'
                       WHEN b.prior_grade_number IS NULL THEN 'NO_DATA'
                       WHEN b.prior_grade_number >= r.params:min_prior_grade::INT THEN 'PASS'
                       ELSE 'FAIL' END
                   WHEN 'R3' THEN CASE
                       WHEN b.avg_nf IS NULL THEN 'NO_DATA'
                       WHEN b.avg_nf >= r.params:min_average::FLOAT THEN 'PASS'
                       ELSE 'FAIL' END
                   WHEN 'R9' THEN CASE
                       WHEN b.min_nf IS NULL THEN 'NO_DATA'
                       WHEN b.min_nf >= r.params:passing_grade::FLOAT THEN 'PASS'
                       ELSE 'FAIL' END
               END AS raw_result,
               OBJECT_CONSTRUCT('student_name', b.full_name,
                                'grade_next_year', b.grade_number,
                                'grade_prior_year', b.prior_grade_number,
                                'is_new_student', b.is_new_student,
                                'report_card_check', b.card_check,
                                'report_card_file', b.report_card_file,
                                'grades_source', b.grades_source,
                                'sis_student_code', b.sis_student_code,
                                'n_subjects_nf', b.n_subjects,
                                'avg_nf', b.avg_nf, 'min_nf', b.min_nf,
                                'params', r.params) AS detail
        FROM student_base b
        JOIN rules r ON r.scope = 'STUDENT'
    ),
    family_base AS (
        SELECT a.application_id,
               (SELECT COUNT(*) FROM STUDENTS s WHERE s.application_id = a.application_id) AS n_students,
               v.verified_income, v.method AS income_method,
               EXISTS (SELECT 1 FROM PARENT_INTERVIEWS i WHERE i.application_id = a.application_id) AS has_interview,
               EXISTS (SELECT 1 FROM STG_DOCUMENT_TYPES d
                       WHERE d.application_id = a.application_id AND d.doc_type = 'informe_visita') AS has_visit_report,
               (SELECT COUNT(*) FROM STG_HOME_PHOTOS p
                WHERE p.application_id = a.application_id) AS n_photos
        FROM apps a
        LEFT JOIN VERIFIED_INCOME v ON v.application_id = a.application_id
    ),
    family_rules AS (
        SELECT f.application_id, NULL AS student_id, r.rule_id, r.stage, r.exceptionable,
               CASE r.rule_id
                   WHEN 'R4' THEN IFF(f.n_students <= r.params:max_students::INT, 'PASS', 'FAIL')
                   WHEN 'R5' THEN CASE
                       WHEN f.verified_income IS NULL THEN 'NO_DATA'
                       WHEN f.verified_income <= r.params:max_income::FLOAT THEN 'PASS'
                       ELSE 'FAIL' END
                   -- R8 (etapa 3): informe de visita Y al menos una foto analizada.
                   WHEN 'R8' THEN CASE
                       WHEN f.has_visit_report AND f.n_photos > 0 THEN 'PASS'
                       WHEN NOT f.has_interview THEN 'NOT_REACHED'
                       ELSE 'NO_DATA' END
               END AS raw_result,
               OBJECT_CONSTRUCT('n_students', f.n_students,
                                'verified_income', f.verified_income,
                                'income_method', f.income_method,
                                'has_interview', f.has_interview,
                                'has_visit_report', f.has_visit_report,
                                'n_photos', f.n_photos,
                                'params', r.params) AS detail
        FROM family_base f
        JOIN rules r ON r.scope = 'FAMILY'
    ),
    all_rules AS (
        SELECT * FROM student_rules
        UNION ALL
        SELECT * FROM family_rules
    )
    SELECT r.application_id, r.student_id, r.rule_id, r.stage,
           IFF(r.raw_result = 'FAIL' AND r.exceptionable AND x.exception_id IS NOT NULL,
               'EXCEPTED', r.raw_result) AS result,
           IFF(x.exception_id IS NOT NULL,
               OBJECT_INSERT(r.detail, 'exception',
                             OBJECT_CONSTRUCT('exception_id', x.exception_id, 'reason', x.reason,
                                              'approved_by', x.approved_by, 'approved_at', x.approved_at), TRUE),
               r.detail) AS detail
    FROM all_rules r
    LEFT JOIN APPLICATION_EXCEPTIONS x
      ON x.application_id = r.application_id AND x.rule_id = r.rule_id AND x.active
     AND (x.student_id = r.student_id OR (x.student_id IS NULL AND r.student_id IS NULL))
    WHERE r.raw_result IS NOT NULL;

    --------------------------------------------------------------------------
    -- 2. Estado de la cola por solicitud
    --------------------------------------------------------------------------
    CREATE OR REPLACE TEMPORARY TABLE tmp_queue AS
    SELECT q.application_id,
           COUNT_IF(q.status = 'REJECTED')                                    AS n_rejected,
           COUNT_IF(q.status = 'PENDING' AND t.blocks_stage = 0)              AS n_committee,
           LISTAGG(IFF(q.status = 'PENDING' AND t.blocks_stage = 0, q.discrepancy_reason, NULL), '; ')
               WITHIN GROUP (ORDER BY q.task_id)                              AS committee_reason,
           COUNT_IF(q.status = 'PENDING' AND t.blocks_stage = 1)              AS n_block1,
           COUNT_IF(q.status = 'PENDING' AND q.issue_code = 'SITUACION_NO_COINCIDE') AS n_situacion,
           COUNT_IF(q.status = 'PENDING' AND t.blocks_stage = 2
                    AND q.issue_code <> 'SITUACION_NO_COINCIDE')              AS n_block2,
           LISTAGG(IFF(q.status = 'REJECTED', q.issue_code || ': ' || COALESCE(q.resolution_notes, 'sin motivo'), NULL), '; ')
               WITHIN GROUP (ORDER BY q.issue_code, q.task_id)                AS rejected_reason,
           LISTAGG(IFF(q.status = 'PENDING' AND t.blocks_stage = 1, q.discrepancy_reason, NULL), '; ')
               WITHIN GROUP (ORDER BY q.issue_code, q.task_id)                AS block1_reason,
           LISTAGG(IFF(q.status = 'PENDING' AND t.blocks_stage = 2, q.discrepancy_reason, NULL), '; ')
               WITHIN GROUP (ORDER BY q.issue_code, q.task_id)                AS block2_reason,
           ARRAY_AGG(IFF(q.status = 'PENDING',
                         OBJECT_CONSTRUCT('task_id', q.task_id, 'issue_code', q.issue_code,
                                          'priority', q.priority, 'blocks_stage', t.blocks_stage,
                                          'message', q.discrepancy_reason), NULL))
               WITHIN GROUP (ORDER BY q.issue_code, q.task_id)                AS open_alerts,
           ARRAY_AGG(IFF(q.status IN ('RESOLVED', 'DISMISSED', 'REJECTED'),
                         OBJECT_CONSTRUCT('task_id', q.task_id, 'issue_code', q.issue_code,
                                          'status', q.status, 'resolved_by', q.resolved_by,
                                          'resolved_at', q.resolved_at, 'notes', q.resolution_notes), NULL))
               WITHIN GROUP (ORDER BY q.issue_code, q.task_id)                AS human_decisions
    FROM AGENT_REVIEW_QUEUE q
    LEFT JOIN ALERT_TYPES t ON t.issue_code = q.issue_code
    GROUP BY q.application_id;

    --------------------------------------------------------------------------
    -- 3. Cobertura (provisional hasta la etapa 3)
    --------------------------------------------------------------------------
    CREATE OR REPLACE TEMPORARY TABLE tmp_coverage AS
    WITH fees AS (
        SELECT s.application_id, s.student_id, s.grade_number,
               f.monthly_fee AS fee_next_year, s.current_fee,
               COALESCE(f.monthly_fee, s.current_fee) AS fee_used,
               IFF(f.monthly_fee IS NOT NULL, 'TUITION_FEES', 'CUOTA_ACTUAL') AS fee_source
        FROM STUDENTS s
        JOIN SCHOLARSHIP_APPLICATIONS a ON a.application_id = s.application_id
        LEFT JOIN TUITION_FEES f
          ON f.institution_id = a.institution_id AND f.scholarship_year = a.scholarship_year
         AND s.grade_number BETWEEN f.min_grade AND f.max_grade
        WHERE a.institution_id = :P_INSTITUTION_ID
    ),
    fam AS (
        SELECT a.application_id, a.institution_id, a.scholarship_year,
               v.verified_income, v.declared_total_expenses AS expenses,
               c.reserve_amount, c.zero_below_pct,
               SUM(f.fee_used) AS total_fees,
               ARRAY_AGG(OBJECT_CONSTRUCT('student_id', f.student_id, 'grade', f.grade_number,
                                          'fee', f.fee_used, 'source', f.fee_source))
                   WITHIN GROUP (ORDER BY f.student_id) AS fees
        FROM SCHOLARSHIP_APPLICATIONS a
        LEFT JOIN VERIFIED_INCOME v ON v.application_id = a.application_id
        LEFT JOIN COVERAGE_RULES c
          ON c.institution_id = a.institution_id AND c.scholarship_year = a.scholarship_year
        LEFT JOIN fees f ON f.application_id = a.application_id
        WHERE a.institution_id = :P_INSTITUTION_ID
        GROUP BY 1, 2, 3, 4, 5, 6, 7
    ),
    calc AS (
        SELECT *,
               verified_income - expenses                         AS balance,
               GREATEST(verified_income - expenses - reserve_amount, 0) AS surplus
        FROM fam
    ),
    pct AS (
        SELECT *,
               LEAST(GREATEST((1 - surplus / NULLIF(total_fees, 0)) * 100, 0), 100) AS needed_pct
        FROM calc
    )
    SELECT application_id,
           ROUND_COVERAGE(needed_pct, zero_below_pct) AS coverage_pct,
           OBJECT_CONSTRUCT('verified_income', verified_income, 'declared_expenses', expenses,
                            'balance', balance, 'reserve', reserve_amount, 'surplus', surplus,
                            'total_monthly_fees', total_fees, 'fees', fees,
                            'needed_pct', ROUND(needed_pct, 2), 'zero_below_pct', zero_below_pct) AS coverage_detail
    FROM pct;

    --------------------------------------------------------------------------
    -- 4. Acción por solicitud
    --------------------------------------------------------------------------
    CREATE OR REPLACE TEMPORARY TABLE tmp_decisions AS
    WITH r AS (
        SELECT application_id,
               COUNT_IF(rule_id = 'R5' AND result = 'FAIL')                    AS r5_fail,
               COUNT_IF(rule_id <> 'R5' AND result = 'FAIL')                   AS other_fail,
               COUNT_IF(stage = 1 AND result = 'NO_DATA')                      AS no_data_s1,
               MAX(IFF(rule_id = 'R8', result, NULL))                          AS r8,
               BOOLOR_AGG(rule_id = 'R8' AND detail:has_interview::BOOLEAN)    AS has_interview,
               LISTAGG(IFF(result = 'FAIL', rule_id || COALESCE(' (' || student_id || ')', ''), NULL), ', ')
                   WITHIN GROUP (ORDER BY rule_id, student_id)                 AS failed_rules,
               LISTAGG(IFF(result = 'NO_DATA', rule_id || COALESCE(' (' || student_id || ')', ''), NULL), ', ')
                   WITHIN GROUP (ORDER BY rule_id, student_id)                 AS no_data_rules,
               ARRAY_AGG(OBJECT_CONSTRUCT('rule_id', rule_id, 'student_id', student_id,
                                          'result', result, 'detail', detail))
                   WITHIN GROUP (ORDER BY rule_id, student_id)                 AS rules
        FROM tmp_rules
        GROUP BY application_id
    ),
    base AS (
        SELECT a.application_id, a.institution_id, r.* EXCLUDE (application_id),
               COALESCE(q.n_rejected, 0) AS n_rejected, COALESCE(q.n_committee, 0) AS n_committee,
               q.committee_reason, COALESCE(q.n_block1, 0) AS n_block1,
               COALESCE(q.n_situacion, 0) AS n_situacion, COALESCE(q.n_block2, 0) AS n_block2,
               q.rejected_reason, q.block1_reason, q.block2_reason,
               COALESCE(q.open_alerts, ARRAY_CONSTRUCT())     AS open_alerts,
               COALESCE(q.human_decisions, ARRAY_CONSTRUCT()) AS human_decisions,
               c.coverage_pct AS coverage_calc, c.coverage_detail,
               CASE WHEN r.r8 = 'PASS' THEN 3 WHEN r.has_interview THEN 2 ELSE 1 END AS current_stage
        FROM SCHOLARSHIP_APPLICATIONS a
        JOIN r ON r.application_id = a.application_id
        LEFT JOIN tmp_queue q ON q.application_id = a.application_id
        LEFT JOIN tmp_coverage c ON c.application_id = a.application_id
        WHERE a.institution_id = :P_INSTITUTION_ID
    ),
    act AS (
        SELECT b.*,
               CASE
                   WHEN n_rejected > 0  THEN 'COMMITTEE_REJECTED'
                   WHEN n_committee > 0 THEN 'WAIT_COMMITTEE'
                   WHEN r5_fail > 0     THEN 'ESCALATE_INCOME_LIMIT'
                   WHEN other_fail > 0  THEN 'NOT_ELIGIBLE'
                   WHEN n_block1 > 0    THEN 'REQUEST_DOC_CORRECTION'
                   WHEN NOT has_interview THEN 'WAIT_INTERVIEW'
                   WHEN n_situacion > 0 THEN 'ESCALATE_INTERVIEW'
                   WHEN n_block2 > 0 OR no_data_s1 > 0 THEN 'QUARANTINE_INCOMPLETE'
                   WHEN r8 <> 'PASS'    THEN 'WAIT_HOME_VISIT'
                   ELSE 'SUGGEST_SCHOLARSHIP'
               END AS agent_action
        FROM base b
    )
    SELECT application_id, institution_id, agent_action,
           CASE agent_action
               WHEN 'COMMITTEE_REJECTED'     THEN current_stage
               WHEN 'WAIT_COMMITTEE'         THEN current_stage
               WHEN 'ESCALATE_INCOME_LIMIT'  THEN 1
               WHEN 'NOT_ELIGIBLE'           THEN 1
               WHEN 'REQUEST_DOC_CORRECTION' THEN 1
               WHEN 'WAIT_INTERVIEW'         THEN 1
               WHEN 'SUGGEST_SCHOLARSHIP'     THEN 3
               ELSE 2
           END AS final_stage,
           -- Cobertura, % final y cierre: configuración por acción en TRIAGE_ACTIONS (07).
           -- Acción que no esté en la tabla: sin cobertura y sin cerrar (se reporta en el log).
           IFF(COALESCE(ta.computes_coverage, FALSE), coverage_calc, NULL) AS coverage_pct,
           COALESCE(ta.coverage_is_final, FALSE) AS coverage_final,
           COALESCE(ta.ta_closed, FALSE) AS is_closed,
           ta.ta_action IS NULL AS unknown_action,
           CASE agent_action
               WHEN 'COMMITTEE_REJECTED'     THEN 'Rechazado por el comité: ' || rejected_reason
               WHEN 'WAIT_COMMITTEE'         THEN 'En revisión del comité: ' || committee_reason
               WHEN 'ESCALATE_INCOME_LIMIT'  THEN 'Ingreso verificado $' || coverage_detail:verified_income::STRING ||
                                                  ' supera el límite de R5 sin excepción aprobada'
               WHEN 'NOT_ELIGIBLE'           THEN 'Reglas no cumplidas sin excepción: ' || failed_rules
               WHEN 'REQUEST_DOC_CORRECTION' THEN 'Documento a corregir: ' || block1_reason
               WHEN 'WAIT_INTERVIEW'         THEN 'Pendiente la entrevista' ||
                                                  COALESCE('. Debe traer: ' || NULLIF(block2_reason, ''), '')
               WHEN 'ESCALATE_INTERVIEW'     THEN 'La entrevista no confirma la situación familiar declarada'
               WHEN 'QUARANTINE_INCOMPLETE'  THEN 'Incompleto después de la entrevista' ||
                                                  COALESCE(': ' || NULLIF(block2_reason, ''), '') ||
                                                  COALESCE('. Reglas sin datos: ' || NULLIF(no_data_rules, ''), '')
               WHEN 'WAIT_HOME_VISIT'        THEN 'Pendiente la visita domiciliar (informe y fotos)'
           END AS blocking_reason,
           rules, coverage_detail, open_alerts, human_decisions,
           MD5(TO_JSON(OBJECT_CONSTRUCT(
               'action', agent_action, 'coverage', coverage_calc, 'rules', rules,
               'open_alerts', open_alerts, 'human_decisions', human_decisions))) AS decision_hash
    FROM act
    LEFT JOIN (SELECT institution_id AS ta_inst, agent_action AS ta_action, computes_coverage,
                      coverage_is_final, is_closed AS ta_closed
               FROM TRIAGE_ACTIONS WHERE active) ta
      ON ta.ta_inst = act.institution_id AND ta.ta_action = act.agent_action;
    -- Congelar solicitudes cerradas: no se actualizan ni se vuelven a justificar.
    DELETE FROM tmp_decisions d
     USING TRIAGE_DECISIONS t
     WHERE t.application_id = d.application_id AND t.is_closed;
    v_frozen := SQLROWCOUNT;
    v_apps := (SELECT COUNT(*) FROM tmp_decisions);

    --------------------------------------------------------------------------
    -- 5. Guardar: bitácora si cambió la decisión, luego MERGE (conserva la justificación)
    --------------------------------------------------------------------------
    BEGIN TRANSACTION;

    INSERT INTO AGENT_ACTION_LOG (log_id, application_id, evidence_summary, agent_decision,
                                  action_executed, execution_outcome)
        SELECT UUID_STRING(), d.application_id,
               OBJECT_CONSTRUCT('run_id', :v_run_id, 'final_stage', d.final_stage,
                                'coverage_pct', d.coverage_pct, 'blocking_reason', d.blocking_reason,
                                'previous_action', t.agent_action, 'previous_hash', t.decision_hash,
                                'decision_hash', d.decision_hash),
               d.agent_action, 'DECIDE_TRIAGE',
               IFF(t.application_id IS NULL, 'NEW_DECISION', 'DECISION_CHANGED')
        FROM tmp_decisions d
        LEFT JOIN TRIAGE_DECISIONS t ON t.application_id = d.application_id
        WHERE t.decision_hash IS DISTINCT FROM d.decision_hash;
    v_changed := SQLROWCOUNT;

    MERGE INTO TRIAGE_DECISIONS t
    USING tmp_decisions d ON t.application_id = d.application_id
    WHEN MATCHED AND t.decision_hash IS DISTINCT FROM d.decision_hash THEN UPDATE SET
        institution_id = d.institution_id, run_id = :v_run_id, final_stage = d.final_stage,
        agent_action = d.agent_action, coverage_pct = d.coverage_pct,
        coverage_final = d.coverage_final, is_closed = d.is_closed,
        blocking_reason = d.blocking_reason, rules = d.rules, coverage_detail = d.coverage_detail,
        open_alerts = d.open_alerts, human_decisions = d.human_decisions,
        decision_hash = d.decision_hash, decided_at = CURRENT_TIMESTAMP()
    WHEN NOT MATCHED THEN INSERT
        (application_id, institution_id, run_id, final_stage, agent_action, coverage_pct,
         coverage_final, is_closed, blocking_reason, rules, coverage_detail, open_alerts,
         human_decisions, decision_hash, decided_at)
        VALUES (d.application_id, d.institution_id, :v_run_id, d.final_stage, d.agent_action,
                d.coverage_pct, d.coverage_final, d.is_closed, d.blocking_reason, d.rules,
                d.coverage_detail, d.open_alerts, d.human_decisions, d.decision_hash,
                CURRENT_TIMESTAMP());

    COMMIT;

    v_by_action := (SELECT OBJECT_AGG(agent_action, n::VARIANT)
                    FROM (SELECT agent_action, COUNT(*) AS n FROM tmp_decisions GROUP BY agent_action));
    v_unknown := (SELECT ARRAY_AGG(DISTINCT agent_action) FROM tmp_decisions WHERE unknown_action);
    v_detail := OBJECT_CONSTRUCT('applications', v_apps, 'changed', v_changed,
                                 'frozen_closed', v_frozen, 'by_action', v_by_action,
                                 'unknown_actions', v_unknown);
    INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
        SELECT :v_run_id, 'DECIDE_TRIAGE', 'OK', :v_apps, :v_detail, :v_started;
    RETURN v_detail;
EXCEPTION
    WHEN OTHER THEN
        ROLLBACK;
        INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
            SELECT :v_run_id, 'DECIDE_TRIAGE', 'ERROR', 0,
                   OBJECT_CONSTRUCT('sqlerrm', :SQLERRM), :v_started;
        RAISE;
END;
$$;

-- Operación:
--   CALL SP_DECIDE_TRIAGE('EXTERNADO_SJ');
--   SELECT application_id, final_stage, agent_action, coverage_pct, blocking_reason FROM TRIAGE_DECISIONS;
--   Rechazo del comité (detiene la solicitud):
--     UPDATE AGENT_REVIEW_QUEUE SET status = 'REJECTED', resolved_by = CURRENT_USER(),
--            resolved_at = CURRENT_TIMESTAMP(), resolution_notes = '<motivo>' WHERE task_id = '...';
