USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Ground truth: respuesta esperada por solicitud, etiquetada a mano, para medir
-- la precisión del pipeline (extracción + triaje). Es de evaluación, no RAW.
-- Los casos sintéticos se agregan aquí al generarse sus PDFs.
CREATE TABLE IF NOT EXISTS GROUND_TRUTH (
  application_id VARCHAR(20) PRIMARY KEY,
  -- Verdad de Etapa 1 (documentos)
  true_verified_income NUMBER(10,2),      -- por persona: líquido de constancia, si no, lo declarado
  true_total_expenses NUMBER(10,2),       -- total de egresos de la familia (formulario); los recibos solo prueban entrega
  stage_1_docs_complete BOOLEAN,
  -- Verdad de Etapa 2 (registro administrativo)
  true_parent_interview_done BOOLEAN,
  -- Verdad de Etapa 3 (visita domiciliar y fotos; NULL si no llegó a Etapa 3)
  true_home_visit_present BOOLEAN,
  true_habitability_level VARCHAR(20),    -- 'precario', 'estandar', 'alto' o NULL
  -- Resultado esperado del pipeline/agente
  expected_final_stage INT,
  expected_agent_action VARCHAR(50),      -- SUGGEST_SCHOLARSHIP | ESCALATE_INCOME_LIMIT |
                                          -- QUARANTINE_INCOMPLETE | REQUEST_DOC_CORRECTION
  expected_coverage_pct INT,              -- 80, 65, 50, 35 o 0
  notes VARCHAR(300)
);

-- Casos reales. MERGE: re-ejecutable sin duplicar.
MERGE INTO GROUND_TRUTH t
USING (
    SELECT column1 AS application_id, column2 AS true_verified_income, column3 AS true_total_expenses,
           column4 AS stage_1_docs_complete, column5 AS true_parent_interview_done,
           column6 AS true_home_visit_present, column7 AS true_habitability_level,
           column8 AS expected_final_stage, column9 AS expected_agent_action,
           column10 AS expected_coverage_pct, column11 AS notes
    FROM VALUES
    ('APP_023', 666.90, 639.00, TRUE, TRUE, TRUE, 'estandar', 3, 'SUGGEST_SCHOLARSHIP', 80,
     'Completó las 3 etapas; evidencia consistente para beca 80%'),
    ('APP_128', 582.56, 545.00, FALSE, FALSE, FALSE, NULL, 1, 'REQUEST_DOC_CORRECTION', 0,
     'Etapa 1: la boleta adjunta (9M) no corresponde a Julián (5° en 2026, nuevo ingreso a 6°). Excepción R1 aprobada (padre fallecido)'),
    ('APP_133', 1629.82, 1655.47, TRUE, FALSE, FALSE, NULL, 1, 'ESCALATE_INCOME_LIMIT', 0,
     'Etapa 1: ingreso sobre $1,600 sin excepción. Además faltan boletas. Excepción R2 para Blanca (5°, cupos adicionales)')
) s ON t.application_id = s.application_id
WHEN MATCHED THEN UPDATE SET
    true_verified_income = s.true_verified_income, true_total_expenses = s.true_total_expenses,
    stage_1_docs_complete = s.stage_1_docs_complete, true_parent_interview_done = s.true_parent_interview_done,
    true_home_visit_present = s.true_home_visit_present, true_habitability_level = s.true_habitability_level,
    expected_final_stage = s.expected_final_stage, expected_agent_action = s.expected_agent_action,
    expected_coverage_pct = s.expected_coverage_pct, notes = s.notes
WHEN NOT MATCHED THEN INSERT VALUES
    (s.application_id, s.true_verified_income, s.true_total_expenses, s.stage_1_docs_complete,
     s.true_parent_interview_done, s.true_home_visit_present, s.true_habitability_level,
     s.expected_final_stage, s.expected_agent_action, s.expected_coverage_pct, s.notes);
