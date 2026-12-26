USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Consultas de revisión. No modifican nada; ejecútalas cuando quieras inspeccionar.

------------------------------------------------------------------------------
-- 0. Antes de ejecutar el pipeline: ¿qué se procesaría con IA? (espera 0 si no hay nada nuevo)
------------------------------------------------------------------------------
-- Archivos que SP_PARSE_DOCUMENTS parsearía (AI_PARSE_DOCUMENT).
SELECT i.file_path FROM RAW_STAGE_INVENTORY i
WHERE i.processing_route = 'DOCUMENT_OCR'
  AND NOT EXISTS (SELECT 1 FROM RAW_PARSED_PAGES p
                  WHERE p.file_path = i.file_path AND p.file_md5 = i.file_md5);

-- Documentos que SP_CLASSIFY_DOCUMENTS mandaría a AI_CLASSIFY (sin regla o con conflicto).
WITH pending AS (
    SELECT h.* FROM STG_DOCUMENT_HEADER h
    WHERE NOT EXISTS (SELECT 1 FROM RAW_DOCUMENT_CLASSIFICATION k
                      WHERE k.file_path = h.file_path AND k.file_md5 = h.file_md5)
)
SELECT p.file_path, COUNT(DISTINCT r.doc_type) AS matching_types
FROM pending p
LEFT JOIN DOC_TYPE_RULES r
  ON r.institution_id = 'EXTERNADO_SJ' AND r.active AND p.header_text ILIKE r.pattern
GROUP BY p.file_path
HAVING COUNT(DISTINCT r.doc_type) <> 1;

-- Documentos que SP_EXTRACT_DOCUMENTS mandaría a AI_EXTRACT, con el motivo
-- (NUEVO | REEXTRACT_ACTIVE_CYCLE | REEXTRACT_ALL). Misma vista que usa el procedimiento.
SELECT application_id, SPLIT_PART(file_path, '/', 2) AS file, doc_type, config_version,
       reextract_scope, reason
FROM STG_EXTRACTION_QUEUE
ORDER BY reason, application_id;

------------------------------------------------------------------------------
-- 1. Bitácora del pipeline: últimas ejecuciones por paso
------------------------------------------------------------------------------
SELECT step, status, rows_processed, detail, started_at, finished_at
FROM PIPELINE_RUN_LOG
ORDER BY finished_at DESC
LIMIT 30;

------------------------------------------------------------------------------
-- 2. Ingesta (02)
------------------------------------------------------------------------------
SELECT processing_route, COUNT(*) AS files, COUNT(DISTINCT application_id) AS applications
FROM RAW_STAGE_INVENTORY GROUP BY 1;

SELECT file_path, parse_error FROM RAW_PARSED_PAGES WHERE parse_error IS NOT NULL;   -- espera 0
SELECT application_id, file_name, MAX(page_count) AS pages, SUM(LENGTH(content)) AS characters
FROM RAW_PARSED_PAGES GROUP BY 1, 2 ORDER BY 1, 2;

------------------------------------------------------------------------------
-- 3. Clasificación (05)
------------------------------------------------------------------------------
SELECT application_id, SPLIT_PART(file_path, '/', 2) AS file_name, doc_type, classification_method
FROM STG_DOCUMENT_TYPES
ORDER BY application_id, doc_type;

SELECT classification_method, COUNT(*) AS documents FROM STG_DOCUMENT_TYPES GROUP BY 1;

------------------------------------------------------------------------------
-- 4. Extracción (05)
------------------------------------------------------------------------------
-- Errores de AI_EXTRACT en la última corrida (espera 0).
SELECT application_id, doc_type, SPLIT_PART(file_path, '/', 2) AS file_name,
       raw_result:error::STRING AS error
FROM RAW_EXTRACTION_RESULTS
WHERE run_id = (SELECT run_id FROM RAW_EXTRACTION_RESULTS ORDER BY created_at DESC LIMIT 1)
  AND raw_result:error::STRING IS NOT NULL;

-- Respuesta cruda vigente de cada documento.
SELECT application_id, doc_type, config_version, SPLIT_PART(file_path, '/', 2) AS file_name, r
FROM STG_EXTRACTED_LATEST ORDER BY application_id, doc_type;

------------------------------------------------------------------------------
-- 5. Tablas limpias. Con los 3 casos reales espera: 3 solicitudes, 4 estudiantes
--    (APP_133 trae 2 hermanas), scholarship_year = 2027, notas solo de APP_023 y APP_128.
------------------------------------------------------------------------------
SELECT a.application_id, a.institution_id, a.scholarship_year, a.application_date,
       a.is_new_student, a.declared_net_income, a.declared_total_expenses, a.declared_balance,
       COUNT(s.student_id) AS students,
       LISTAGG(s.full_name || ' (' || s.grade_level || ', 2026: ' || COALESCE(s.prior_grade_level, '?') || ')', ', ') AS student_list
FROM SCHOLARSHIP_APPLICATIONS a
LEFT JOIN STUDENTS s ON s.application_id = a.application_id
GROUP BY ALL
ORDER BY a.application_id;

SELECT * FROM DECLARED_INCOME ORDER BY declared_income_id;

-- Cómo se asignó cada constancia a un responsable (NOMBRE / EMPLEADOR / PUESTO / UNICO_FORMAL / SIN_ASIGNAR).
SELECT application_id, SPLIT_PART(source_file_path, '/', 2) AS file_name, net_salary,
       matched_slot, match_method, scores
FROM INCOME_PROOF_MATCHES ORDER BY application_id;
SELECT * FROM INCOME_PROOFS   ORDER BY application_id;
SELECT * FROM UTILITY_BILLS   ORDER BY application_id, service_type;

-- Ingreso verificado por persona vs. ground truth.
SELECT v.application_id, v.method, v.verified_income, g.true_verified_income,
       v.verified_income - g.true_verified_income AS diff, v.detail, v.unmatched_proofs
FROM VERIFIED_INCOME v
LEFT JOIN GROUND_TRUTH g ON g.application_id = v.application_id
ORDER BY v.application_id;

-- Notas finales por boleta; student_id NULL = boleta sin estudiante asignado.
SELECT application_id, student_id, card_student_name, card_grade_section, academic_year,
       COUNT(DISTINCT subject_name) AS subjects,
       ROUND(AVG(IFF(term = 'NF', final_grade, NULL)), 2) AS avg_final_grade,
       MIN(IFF(term = 'NF', final_grade, NULL)) AS min_final_grade
FROM ACADEMIC_RECORDS
GROUP BY ALL
ORDER BY application_id;

-- Valores que la IA devolvió pero SQL no pudo convertir a número (revisar / MANUAL_CORRECTIONS).
SELECT application_id, 'DECLARED_INCOME' AS source, declared_income_id AS item, declared_amount_raw AS raw_value, evidence
FROM DECLARED_INCOME
WHERE declared_amount IS NULL AND declared_amount_raw IS NOT NULL AND declared_amount_raw <> 'NOT_FOUND'
UNION ALL
SELECT application_id, 'INCOME_PROOFS', source_file_path, net_salary_raw, evidence
FROM INCOME_PROOFS
WHERE net_salary IS NULL AND net_salary_raw IS NOT NULL AND net_salary_raw <> 'NOT_FOUND'
UNION ALL
SELECT application_id, 'UTILITY_BILLS', source_file_path, amount_due_raw, evidence
FROM UTILITY_BILLS
WHERE amount_due IS NULL AND amount_due_raw IS NOT NULL AND amount_due_raw <> 'NOT_FOUND';

-- Correcciones manuales activas.
SELECT * FROM MANUAL_CORRECTIONS WHERE active ORDER BY created_at DESC;

------------------------------------------------------------------------------
-- 6. Triaje: alertas y cola de revisión (09)
------------------------------------------------------------------------------
-- Alertas vigentes (lo que detectan las verificaciones ahora mismo).
SELECT application_id, priority, issue_code, message FROM TRIAGE_ALERTS
ORDER BY application_id, DECODE(priority, 'ALTA', 1, 'MEDIA', 2, 3);

-- Cola pendiente por solicitud y prioridad.
SELECT application_id,
       COUNT_IF(priority = 'ALTA')  AS alta,
       COUNT_IF(priority = 'MEDIA') AS media,
       COUNT_IF(priority = 'BAJA')  AS baja,
       LISTAGG(issue_code, ', ') WITHIN GROUP (ORDER BY issue_code) AS issues
FROM AGENT_REVIEW_QUEUE
WHERE status = 'PENDING'
GROUP BY application_id
ORDER BY alta DESC, application_id;

-- Historial: resueltas por persona o auto-resueltas por el pipeline.
SELECT application_id, issue_code, status, resolved_by, resolved_at, resolution_notes
FROM AGENT_REVIEW_QUEUE WHERE status <> 'PENDING' ORDER BY resolved_at DESC;

------------------------------------------------------------------------------
-- 7. Decisión del triaje (10) contra GROUND_TRUTH
------------------------------------------------------------------------------
-- Cobertura sugerida = la final si coverage_final, si no 0 (así está el GT de los casos
-- que se detienen). APP_023 coincide en acción/etapa solo después de la demo (etapas 2 y 3).
SELECT d.application_id,
       d.final_stage,  g.expected_final_stage,
       d.agent_action, g.expected_agent_action,
       d.coverage_pct, d.coverage_final,
       IFF(d.coverage_final, d.coverage_pct, 0) AS suggested_coverage, g.expected_coverage_pct,
       d.final_stage = g.expected_final_stage
         AND d.agent_action = g.expected_agent_action
         AND IFF(d.coverage_final, d.coverage_pct, 0) = g.expected_coverage_pct AS matches_gt,
       d.blocking_reason
FROM TRIAGE_DECISIONS d
LEFT JOIN GROUND_TRUTH g ON g.application_id = d.application_id
ORDER BY d.application_id;

-- Resultado por regla y estudiante.
SELECT d.application_id, r.value:rule_id::STRING AS rule_id, r.value:student_id::STRING AS student_id,
       r.value:result::STRING AS result, r.value:detail:exception:reason::STRING AS exception_reason
FROM TRIAGE_DECISIONS d, LATERAL FLATTEN(INPUT => d.rules) r
ORDER BY 1, 2, 3;

-- Historial de cambios de decisión.
SELECT application_id, agent_decision, execution_outcome,
       evidence_summary:previous_action::STRING AS previous_action, logged_at
FROM AGENT_ACTION_LOG WHERE action_executed = 'DECIDE_TRIAGE' ORDER BY logged_at DESC;

-- Acciones sin configurar en TRIAGE_ACTIONS (espera 0 filas). Una acción sin fila no
-- calcula cobertura, no cierra la solicitud y se justifica con plantilla genérica.
SELECT d.institution_id, d.agent_action, COUNT(*) AS applications
FROM TRIAGE_DECISIONS d
LEFT JOIN TRIAGE_ACTIONS a
  ON a.institution_id = d.institution_id AND a.agent_action = d.agent_action AND a.active
WHERE a.agent_action IS NULL
GROUP BY 1, 2;

-- Configuración vigente de acciones y cuántas solicitudes hay en cada una.
SELECT a.agent_action, a.justification_mode, a.computes_coverage, a.coverage_is_final, a.is_closed,
       COUNT(d.application_id) AS applications
FROM TRIAGE_ACTIONS a
LEFT JOIN TRIAGE_DECISIONS d
  ON d.institution_id = a.institution_id AND d.agent_action = a.agent_action
WHERE a.institution_id = 'EXTERNADO_SJ'
GROUP BY 1, 2, 3, 4, 5
ORDER BY 1;
