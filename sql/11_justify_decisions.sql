USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Paso 11: justificación de la decisión del triaje con AI_COMPLETE.
-- Requiere: 01, 04 (INSTITUTIONS y prompt 'justificacion'), 05a, 05b, 09, 10.
--
-- La IA solo REDACTA. La acción, la etapa y el % los decidió SP_DECIDE_TRIAGE (SQL).
-- Flujo:  TRIAGE_DECISIONS -> JUSTIFICATION_INPUTS (prompt armado, sin IA)
--         -> SP_JUSTIFY_DECISIONS (AI_COMPLETE) -> RAW_JUSTIFICATION_RESULTS -> TRIAGE_DECISIONS.justification
--
-- Dos formas, según la acción (TRIAGE_ACTIONS.justification_mode, en 07):
--   TEMPLATE  plantilla SQL de 2-3 líneas (etapas intermedias). Sin IA, sin costo.
--   AI        AI_COMPLETE (sugerencia final y casos que el comité debe resolver). La IA redacta
--             sugerencia, ingreso y cobertura; el párrafo de alertas lo agrega SQL (alerts_text).
-- Cuándo se llama a la IA (una llamada por solicitud):
--   * la acción tiene justification_mode = 'AI', y
--   * decision_hash <> justification_hash (la decisión cambió o nunca se justificó), y
--   * no hay un texto válido para ese decision_hash (de cualquier versión: se reutiliza), y
--   * no hay ya un intento para ese decision_hash y esa versión del prompt (válido o no).
--   Un intento inválido NO se reintenta solo: para reintentar, borra su fila en
--   RAW_JUSTIFICATION_RESULTS o sube la versión del prompt.
-- ⚠ Tarifas: https://docs.snowflake.com/en/user-guide/snowflake-cortex/aisql-cost

------------------------------------------------------------------------------
-- 1. Bitácora RAW: cada respuesta de la IA, con el prompt exacto que recibió
------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS RAW_JUSTIFICATION_RESULTS (
    run_id          VARCHAR(64),
    application_id  VARCHAR(20),
    decision_hash   VARCHAR(32),
    config_version  INT,
    model           VARCHAR(50),
    prompt          STRING,
    raw_result      VARIANT,
    is_valid        BOOLEAN,
    check_detail    VARIANT,     -- por qué no es válida (acción, %, citas)
    created_at      TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

------------------------------------------------------------------------------
-- 2. Entrada de la IA: decisión + evidencia + prompt ya armado (sin IA)
------------------------------------------------------------------------------
-- Consulta esta vista para ver EXACTAMENTE qué recibiría la IA antes de pagar.
-- Evidencia: citas que AI_EXTRACT guardó ("Página N: ..."), por archivo de la solicitud.
CREATE OR REPLACE VIEW JUSTIFICATION_INPUTS AS
WITH cfg AS (
    SELECT institution_id, version AS config_version,
           response_format:model::STRING      AS model,
           response_format:max_words::STRING  AS max_words,
           COALESCE(response_format:target_words::STRING, response_format:max_words::STRING) AS target_words,
           response_format:prompt::STRING     AS prompt_template,
           response_format:output_schema      AS output_schema,
           COALESCE(response_format:forbidden_phrases, ARRAY_CONSTRUCT()) AS forbidden_phrases,
           COALESCE(response_format:no_coverage_phrases, ARRAY_CONSTRUCT()) AS no_coverage_phrases
    FROM DOC_TYPE_CONFIG
    WHERE active AND doc_type = 'justificacion' AND ai_function = 'AI_COMPLETE'
),
ev_raw AS (
    -- Formulario: estudiantes, responsables, cuadro de ingresos y notas de la familia
    SELECT f.application_id, f.file_path, k.value::STRING AS dato, GET(f.r, k.value::STRING)::STRING AS texto
    FROM STG_FORM_EXTRACTED f,
         LATERAL FLATTEN(INPUT => ARRAY_CONSTRUCT('students_evidence', 'guardian_1_evidence',
                         'guardian_2_evidence', 'sibling_contributions_evidence',
                         'remittance_evidence', 'income_table_evidence', 'family_notes')) k
    UNION ALL
    -- Boletas (una cita por archivo)
    SELECT application_id, source_file_path, 'boleta de notas', ANY_VALUE(evidence)
    FROM ACADEMIC_RECORDS GROUP BY application_id, source_file_path
    UNION ALL
    -- Constancias de ingresos
    SELECT application_id, source_file_path, 'constancia de ingresos', evidence FROM INCOME_PROOFS
    UNION ALL
    -- Recibos de servicios
    SELECT application_id, source_file_path, 'recibo de ' || COALESCE(service_type, 'servicio'), evidence
    FROM UTILITY_BILLS
    UNION ALL
    -- Informe de visita (etapa 3): una cita por sección
    SELECT h.application_id, h.source_file_path, 'informe de visita: ' || k.key, k.value::STRING
    FROM HOME_VISITS h, LATERAL FLATTEN(INPUT => h.evidence) k
),
-- Visita y fotos (etapa 3) para la sugerencia final.
visit AS (
    SELECT h.application_id,
           OBJECT_CONSTRUCT('archivo', SPLIT_PART(h.source_file_path, '/', 2),
                            'fecha', h.visit_date, 'evaluador', h.evaluator,
                            'personas_hogar', h.household_members,
                            'ingreso_liquido_visita', h.visit_income,
                            'egresos_visita', h.expenses_total,
                            'habitabilidad', h.habitability, 'tenencia', h.housing_tenure,
                            'servicios', h.basic_services, 'estabilidad_ingresos', h.income_stability,
                            'consistencia_evaluador', h.evaluator_consistency) AS visita
    FROM HOME_VISITS h
),
photos AS (
    SELECT application_id, OBJECT_AGG(lvl, n::VARIANT) AS fotos
    FROM (SELECT application_id,
                 COALESCE(habitability_level, 'sin_lectura') AS lvl,
                 COUNT(*) AS n
          FROM STG_HOME_PHOTOS GROUP BY 1, 2)
    GROUP BY application_id
),
ev AS (
    SELECT application_id,
           ARRAY_AGG(OBJECT_CONSTRUCT(
               'archivo', SPLIT_PART(file_path, '/', 2),
               'pagina',  TRY_TO_NUMBER(REGEXP_SUBSTR(texto, 'P[áa]gina\\s*([0-9]+)', 1, 1, 'ie', 1)),
               'dato',    dato,
               'cita',    LEFT(texto, 300)))
               WITHIN GROUP (ORDER BY file_path, dato) AS evidence
    FROM ev_raw
    WHERE NULLIF(TRIM(texto), '') IS NOT NULL AND texto <> 'NOT_FOUND'
    GROUP BY application_id
),
-- Reglas compactas: resultado + valor que decide + umbral. El detalle del estudiante y
-- de la familia va UNA sola vez (bloques estudiantes y familia), no repetido por regla.
rules_flat AS (
    SELECT d.application_id, d.institution_id, f.value AS v
    FROM TRIAGE_DECISIONS d, LATERAL FLATTEN(INPUT => d.rules) f
),
rules_described AS (
    SELECT r.application_id,
           ARRAY_AGG(OBJECT_CONSTRUCT(
               'regla', r.v:rule_id::STRING, 'descripcion', e.description,
               'estudiante', r.v:student_id::STRING, 'resultado', r.v:result::STRING,
               'valor', CASE r.v:rule_id::STRING
                            WHEN 'R1' THEN r.v:detail:grade_next_year
                            WHEN 'R2' THEN r.v:detail:grade_prior_year
                            WHEN 'R3' THEN r.v:detail:avg_nf
                            WHEN 'R9' THEN r.v:detail:min_nf
                            WHEN 'R4' THEN r.v:detail:n_students
                            WHEN 'R5' THEN r.v:detail:verified_income
                            WHEN 'R8' THEN OBJECT_CONSTRUCT('informe_visita', r.v:detail:has_visit_report,
                                                            'fotos', r.v:detail:n_photos)
                        END,
               'umbral', OBJECT_DELETE(r.v:detail:params, 'applies_to'),
               'excepcion', IFF(r.v:detail:exception IS NULL, NULL,
                                OBJECT_CONSTRUCT('motivo', r.v:detail:exception:reason,
                                                 'aprobada_por', r.v:detail:exception:approved_by))))
               WITHIN GROUP (ORDER BY r.v:rule_id::STRING, r.v:student_id::STRING) AS rules,
           -- Detalle del estudiante una vez (se toma de su fila de R3, que siempre existe).
           ARRAY_AGG(IFF(r.v:rule_id::STRING = 'R3',
               OBJECT_CONSTRUCT('estudiante', r.v:student_id::STRING,
                                'nombre', r.v:detail:student_name,
                                'nuevo_ingreso', r.v:detail:is_new_student,
                                'grado_ciclo', r.v:detail:grade_next_year,
                                'grado_anterior', r.v:detail:grade_prior_year,
                                'boleta', SPLIT_PART(r.v:detail:report_card_file::STRING, '/', 2),
                                'verificacion_boleta', r.v:detail:report_card_check,
                                'promedio_nf', r.v:detail:avg_nf, 'minima_nf', r.v:detail:min_nf), NULL))
               WITHIN GROUP (ORDER BY r.v:student_id::STRING) AS students,
           -- Detalle de la familia una vez (de su fila de R5).
           ARRAY_AGG(IFF(r.v:rule_id::STRING = 'R5',
               OBJECT_CONSTRUCT('estudiantes', r.v:detail:n_students,
                                'ingreso_verificado', r.v:detail:verified_income,
                                'metodo_ingreso', r.v:detail:income_method,
                                'entrevista', r.v:detail:has_interview,
                                'informe_visita', r.v:detail:has_visit_report,
                                'fotos', r.v:detail:n_photos), NULL))[0] AS family
    FROM rules_flat r
    LEFT JOIN ELIGIBILITY_RULES e
      ON e.institution_id = r.institution_id AND e.rule_id = r.v:rule_id::STRING
    GROUP BY r.application_id
),
-- Desglose del ingreso verificado (VERIFIED_INCOME.detail): fuente, monto, base y archivo.
-- Constancia -> su archivo; declarado -> formulario con la página de DECLARED_INCOME.evidence.
income AS (
    SELECT x.application_id,
           ARRAY_AGG(OBJECT_CONSTRUCT(
               'fuente',     x.value:source::STRING,
               'parentesco', x.value:relationship::STRING,
               'monto',      x.value:amount,
               'base',       x.value:basis::STRING,
               'archivo',    COALESCE(SPLIT_PART(x.value:proofs[0]:file::STRING, '/', 2),
                                      SPLIT_PART(di.source_file_path, '/', 2)),
               'pagina',     IFF(x.value:proofs[0] IS NOT NULL, 1,
                                 TRY_TO_NUMBER(REGEXP_SUBSTR(di.evidence, 'P[áa]gina\\s*([0-9]+)', 1, 1, 'ie', 1)))))
               WITHIN GROUP (ORDER BY x.value:id::STRING) AS breakdown,
           ANY_VALUE(x.verified_income) AS total
    FROM (SELECT v.application_id, v.verified_income, f.value
          FROM VERIFIED_INCOME v, LATERAL FLATTEN(INPUT => v.detail) f) x
    LEFT JOIN DECLARED_INCOME di ON di.declared_income_id = x.value:id::STRING
    GROUP BY x.application_id
),
payload AS (
    SELECT d.application_id, d.institution_id, d.decision_hash, d.justification_hash,
           d.justification_source, d.agent_action, d.coverage_pct, d.final_stage,
           d.blocking_reason, d.open_alerts,
           OBJECT_CONSTRUCT(
               'solicitud', d.application_id, 'accion', d.agent_action, 'etapa', d.final_stage,
               'cobertura_pct', d.coverage_pct, 'cobertura_final', d.coverage_final,
               'motivo', d.blocking_reason,
               'estudiantes', rd.students, 'familia', rd.family, 'reglas', rd.rules,
               'ingreso_verificado', OBJECT_CONSTRUCT('total', inc.total, 'desglose', inc.breakdown),
               'calculo_cobertura', d.coverage_detail,
               'visita', vi.visita, 'fotos_por_habitabilidad', ph.fotos,
               -- Sin task_id: es un código interno y la IA lo copiaba al texto.
               'alertas_abiertas', TRANSFORM(d.open_alerts, x -> OBJECT_DELETE(x, 'task_id')),
               'decisiones_comite', TRANSFORM(d.human_decisions, x -> OBJECT_DELETE(x, 'task_id'))) AS decision,
           COALESCE(ev.evidence, ARRAY_CONSTRUCT()) AS evidence
    FROM TRIAGE_DECISIONS d
    LEFT JOIN rules_described rd ON rd.application_id = d.application_id
    LEFT JOIN ev ON ev.application_id = d.application_id
    LEFT JOIN income inc ON inc.application_id = d.application_id
    LEFT JOIN visit vi ON vi.application_id = d.application_id
    LEFT JOIN photos ph ON ph.application_id = d.application_id
)
-- mode y frase de la plantilla: TRIAGE_ACTIONS (07). Acción sin fila -> TEMPLATE con su código.
-- template_text: 2-3 líneas armadas en SQL (sin IA).
SELECT p.application_id, p.institution_id, p.decision_hash, p.justification_hash,
       p.agent_action, p.coverage_pct, p.evidence,
       c.config_version, c.model, c.output_schema, TRY_TO_NUMBER(c.max_words) AS max_words,
       p.decision:calculo_cobertura:balance::FLOAT AS balance, c.forbidden_phrases,
       -- Sin cobertura (coverage_pct NULL) también se prohíben estas frases.
       IFF(p.coverage_pct IS NULL, ARRAY_CAT(c.forbidden_phrases, c.no_coverage_phrases),
           c.forbidden_phrases) AS blocked_phrases,
       IFF(ta.justification_mode = 'AI', 'AI', 'TEMPLATE') AS mode,
       'Etapa ' || p.final_stage || ': ' ||
           COALESCE(ta.template_phrase, p.agent_action) || '.' ||
           IFF(p.coverage_pct IS NULL, '',
               ' Cobertura sugerida (provisional): ' || p.coverage_pct || ' %, sujeta a ' ||
               IFF(p.final_stage = 1, 'entrevista y visita domiciliar', 'visita domiciliar') || '.') ||
           '\nMotivo: ' || COALESCE(p.blocking_reason, '-') || '.' ||
           -- Alertas que no estén ya en el motivo (evita repetir la misma frase).
           '\nOtras alertas abiertas: ' ||
           COALESCE(NULLIF(ARRAY_TO_STRING(TRANSFORM(
                        FILTER(p.open_alerts, a -> NOT CONTAINS(COALESCE(p.blocking_reason, ''), a:message::STRING)),
                        a -> a:message::STRING || ' (' || a:priority::STRING || ')'), '; '), ''),
                    'ninguna') || '.' AS template_text,
       REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(c.prompt_template,
           '{institution_name}', i.display_name),
           '{max_words}',        c.max_words),
           '{target_words}',     c.target_words),
           '{decision}',         TO_JSON(p.decision)),
           '{evidence}',         TO_JSON(p.evidence)) AS prompt,
       -- Párrafo de alertas armado en SQL (lo agrega el SP al texto de la IA): agrupado por
       -- prioridad, con la descripción de cada alerta y sin códigos internos.
       'Alertas abiertas: ' ||
           COALESCE(NULLIF(ARRAY_TO_STRING(ARRAY_COMPACT(ARRAY_CONSTRUCT(
               NULLIF('ALTA: ' || ARRAY_TO_STRING(TRANSFORM(FILTER(p.open_alerts, x -> x:priority::STRING = 'ALTA'),
                                                           x -> x:message::STRING), '; '), 'ALTA: '),
               NULLIF('MEDIA: ' || ARRAY_TO_STRING(TRANSFORM(FILTER(p.open_alerts, x -> x:priority::STRING = 'MEDIA'),
                                                            x -> x:message::STRING), '; '), 'MEDIA: '),
               NULLIF('BAJA: ' || ARRAY_TO_STRING(TRANSFORM(FILTER(p.open_alerts, x -> x:priority::STRING = 'BAJA'),
                                                           x -> x:message::STRING), '; '), 'BAJA: '))), '. '), ''),
                    'ninguna') || '.' AS alerts_text,
       -- Pendiente si la decisión cambió, o si su texto es de IA y la acción ahora usa plantilla.
       p.decision_hash IS DISTINCT FROM p.justification_hash
         OR (p.justification_source = 'AI'
             AND COALESCE(ta.justification_mode, 'TEMPLATE') <> 'AI') AS needs_justification
FROM payload p
JOIN cfg c          ON c.institution_id = p.institution_id
JOIN INSTITUTIONS i ON i.institution_id = p.institution_id
LEFT JOIN TRIAGE_ACTIONS ta
  ON ta.institution_id = p.institution_id AND ta.agent_action = p.agent_action AND ta.active;

------------------------------------------------------------------------------
-- 3. Procedimiento
------------------------------------------------------------------------------
-- P_APPLICATION_ID: NULL = todas las pendientes; un id = solo esa (para probar con 1 llamada).
CREATE OR REPLACE PROCEDURE SP_JUSTIFY_DECISIONS(P_INSTITUTION_ID STRING, P_APPLICATION_ID STRING)
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    v_run_id   STRING DEFAULT UUID_STRING();
    v_started  TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP();
    v_todo     INT DEFAULT 0;
    v_templates INT DEFAULT 0;
    v_reused   INT DEFAULT 0;
    v_valid    INT DEFAULT 0;
    v_invalid  INT DEFAULT 0;
    v_detail   VARIANT;
    v_model    STRING;
    v_sql      STRING;
    invalid_model EXCEPTION (-20001, 'Modelo no válido en DOC_TYPE_CONFIG (justificacion)');
BEGIN
    --------------------------------------------------------------------------
    -- a) Plantilla (sin IA): se escribe directo, siempre válida.
    --------------------------------------------------------------------------
    CREATE OR REPLACE TEMPORARY TABLE tmp_templates AS
    SELECT j.*
    FROM JUSTIFICATION_INPUTS j
    WHERE j.institution_id = :P_INSTITUTION_ID
      AND (:P_APPLICATION_ID IS NULL OR j.application_id = :P_APPLICATION_ID)
      AND j.needs_justification AND j.mode = 'TEMPLATE';
    v_templates := (SELECT COUNT(*) FROM tmp_templates);

    IF (v_templates > 0) THEN
        BEGIN TRANSACTION;
        INSERT INTO RAW_JUSTIFICATION_RESULTS
            (run_id, application_id, decision_hash, config_version, model, prompt,
             raw_result, is_valid, check_detail)
        SELECT :v_run_id, application_id, decision_hash, config_version, 'TEMPLATE', NULL,
               OBJECT_CONSTRUCT('accion', agent_action, 'cobertura_pct', coverage_pct,
                                'justificacion', template_text),
               TRUE, OBJECT_CONSTRUCT('mode', 'TEMPLATE')
        FROM tmp_templates;

        UPDATE TRIAGE_DECISIONS t
           SET justification = m.template_text,
               justification_hash = m.decision_hash,
               justification_source = 'TEMPLATE'
          FROM tmp_templates m
         WHERE t.application_id = m.application_id AND t.decision_hash = m.decision_hash;
        COMMIT;
    END IF;

    --------------------------------------------------------------------------
    -- b) IA: primero se REUTILIZA el último texto ya validado para el mismo decision_hash,
    --    de CUALQUIER versión del prompt (p. ej. al repetir la demo o después de mejorar el
    --    prompt): una solicitud ya justificada no vuelve a pagar IA mientras su decisión no
    --    cambie. Para aplicar un prompt nuevo a propósito: marcarla pendiente y borrar sus
    --    resultados válidos en RAW_JUSTIFICATION_RESULTS.
    --------------------------------------------------------------------------
    UPDATE TRIAGE_DECISIONS t
       SET justification = r.raw_result:justificacion::STRING || '\n\n' || r.alerts_text,
           justification_hash = r.decision_hash,
           justification_source = 'AI'
      FROM (SELECT j.application_id, r.decision_hash, r.raw_result, j.alerts_text
            FROM JUSTIFICATION_INPUTS j
            JOIN RAW_JUSTIFICATION_RESULTS r
              ON r.application_id = j.application_id AND r.decision_hash = j.decision_hash
             AND r.is_valid AND r.model <> 'TEMPLATE'
            WHERE j.institution_id = :P_INSTITUTION_ID
              AND (:P_APPLICATION_ID IS NULL OR j.application_id = :P_APPLICATION_ID)
              AND j.needs_justification AND j.mode = 'AI'
            -- Preferir la versión activa; si no hay, la más reciente válida.
            QUALIFY ROW_NUMBER() OVER (PARTITION BY j.application_id
                                       ORDER BY (r.config_version = j.config_version) DESC, r.created_at DESC) = 1) r
     WHERE t.application_id = r.application_id AND t.decision_hash = r.decision_hash;
    v_reused := SQLROWCOUNT;

    -- Luego, IA solo si no hay ningún intento (válido o no) para ese hash y versión.
    CREATE OR REPLACE TEMPORARY TABLE tmp_to_justify AS
    SELECT j.*
    FROM JUSTIFICATION_INPUTS j
    WHERE j.institution_id = :P_INSTITUTION_ID
      AND (:P_APPLICATION_ID IS NULL OR j.application_id = :P_APPLICATION_ID)
      AND j.needs_justification AND j.mode = 'AI'
      AND NOT EXISTS (SELECT 1 FROM RAW_JUSTIFICATION_RESULTS r
                      WHERE r.application_id = j.application_id
                        AND r.decision_hash = j.decision_hash
                        AND r.config_version = j.config_version);
    v_todo := (SELECT COUNT(*) FROM tmp_to_justify);

    IF (v_todo > 0) THEN
        -- AI_COMPLETE exige el modelo como texto literal: se lee de la configuración,
        -- se valida (solo letras, números, '.', '-') y se arma la consulta.
        v_model := (SELECT ANY_VALUE(model) FROM tmp_to_justify);
        IF (NOT REGEXP_LIKE(v_model, '^[a-z0-9.-]+$')) THEN
            RAISE invalid_model;
        END IF;

        -- Una llamada a AI_COMPLETE por solicitud.
        v_sql := 'CREATE OR REPLACE TEMPORARY TABLE tmp_answers AS
            SELECT t.application_id, t.decision_hash, t.config_version, t.model, t.prompt,
                   t.agent_action, t.coverage_pct, t.evidence, t.max_words, t.balance, t.forbidden_phrases,
                   t.alerts_text, t.blocked_phrases,
                   TRY_PARSE_JSON(AI_COMPLETE(
                       model            => ''' || v_model || ''',
                       prompt           => t.prompt,
                       model_parameters => {''temperature'': 0},
                       response_format  => {''type'': ''json'', ''schema'': t.output_schema}
                   )::STRING) AS raw_result
            FROM tmp_to_justify t';
        EXECUTE IMMEDIATE :v_sql;

        -- Controles en SQL: la IA no puede cambiar la decisión, inventar fuentes, pasarse del largo, cambiar el saldo ni usar frases de decisión.
        CREATE OR REPLACE TEMPORARY TABLE tmp_checked AS
        WITH cites AS (
            SELECT a.application_id,
                   COUNT_IF(NOT ARRAY_CONTAINS(c.value:archivo::STRING::VARIANT,
                                               TRANSFORM(a.evidence, e -> e:archivo))) AS unknown_files,
                   ARRAY_AGG(IFF(NOT ARRAY_CONTAINS(c.value:archivo::STRING::VARIANT,
                                                    TRANSFORM(a.evidence, e -> e:archivo)),
                                 c.value:archivo::STRING, NULL)) AS unknown_list
            FROM tmp_answers a,
                 LATERAL FLATTEN(INPUT => a.raw_result:citas, OUTER => TRUE) c
            GROUP BY a.application_id
        )
        SELECT a.*,
               a.raw_result IS NOT NULL                                              AS ok_json,
               a.raw_result:accion::STRING = a.agent_action                           AS ok_action,
               -- cobertura_pct es obligatoria en el prompt y vale -1 cuando la decisión no tiene cobertura.
               COALESCE(TRY_TO_NUMBER(a.raw_result:cobertura_pct::STRING) = COALESCE(a.coverage_pct, -1), FALSE) AS ok_coverage,
               COALESCE(c.unknown_files, 0) = 0                                       AS ok_citations,
               -- Largo: palabras del texto <= max_words de la versión activa del prompt.
               REGEXP_COUNT(COALESCE(a.raw_result:justificacion::STRING, ''), '\\S+')   AS n_words,
               COALESCE(n_words <= a.max_words, FALSE)                                AS ok_length,
               -- Saldo: si el texto menciona un monto junto a "saldo", debe ser calculo_cobertura.balance
               -- (se compara el valor absoluto: "-$25.65" y "$-25.65" son el mismo saldo).
               TRY_TO_NUMBER(REPLACE(REGEXP_SUBSTR(a.raw_result:justificacion::STRING,
                   'saldo[^$0-9]{0,40}-?\\$?\\s*-?([0-9][0-9,]*([.][0-9]+)?)', 1, 1, 'ie', 1), ',', ''), 12, 2) AS text_balance,
               text_balance IS NULL OR ABS(text_balance - ABS(a.balance)) <= 0.01     AS ok_balance,
               -- Tono: el texto no puede contener frases de decisión (forbidden_phrases del prompt).
               FILTER(a.blocked_phrases,
                      f -> CONTAINS(LOWER(COALESCE(a.raw_result:justificacion::STRING, '')), LOWER(f::STRING))) AS found_phrases,
               ARRAY_SIZE(found_phrases) = 0                                          AS ok_phrases,
               OBJECT_CONSTRUCT('ok_json', ok_json, 'ok_action', ok_action,
                                'ok_coverage', ok_coverage, 'ok_citations', ok_citations,
                                'ok_length', ok_length, 'n_words', n_words,
                                'ok_balance', ok_balance, 'text_balance', text_balance,
                                'balance', a.balance,
                                'ok_phrases', ok_phrases, 'found_phrases', found_phrases,
                                'max_words', a.max_words,
                                'unknown_files', c.unknown_list)                      AS check_detail
        FROM tmp_answers a
        LEFT JOIN cites c ON c.application_id = a.application_id;

        BEGIN TRANSACTION;

        INSERT INTO RAW_JUSTIFICATION_RESULTS
            (run_id, application_id, decision_hash, config_version, model, prompt,
             raw_result, is_valid, check_detail)
        SELECT :v_run_id, application_id, decision_hash, config_version, model, prompt,
               raw_result, ok_json AND ok_action AND ok_coverage AND ok_citations AND ok_length AND ok_balance AND ok_phrases,
               check_detail
        FROM tmp_checked;

        -- Solo las válidas se publican en TRIAGE_DECISIONS.
        UPDATE TRIAGE_DECISIONS t
           SET justification = c.raw_result:justificacion::STRING || '\n\n' || c.alerts_text,
               justification_hash = c.decision_hash,
               justification_source = 'AI'
          FROM tmp_checked c
         WHERE t.application_id = c.application_id
           AND t.decision_hash = c.decision_hash
           AND c.ok_json AND c.ok_action AND c.ok_coverage AND c.ok_citations AND c.ok_length AND c.ok_balance AND c.ok_phrases;
        v_valid := SQLROWCOUNT;

        COMMIT;
        v_invalid := v_todo - v_valid;
    END IF;

    v_detail := OBJECT_CONSTRUCT('templates', v_templates, 'reused', v_reused, 'ai_calls', v_todo,
                                 'valid', v_valid, 'invalid', v_invalid);
    INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
        SELECT :v_run_id, 'JUSTIFY_DECISIONS', IFF(:v_invalid > 0, 'WARNING', 'OK'),
               :v_templates + :v_todo, :v_detail, :v_started;
    RETURN v_detail;
EXCEPTION
    WHEN OTHER THEN
        ROLLBACK;
        INSERT INTO PIPELINE_RUN_LOG (run_id, step, status, rows_processed, detail, started_at)
            SELECT :v_run_id, 'JUSTIFY_DECISIONS', 'ERROR', 0,
                   OBJECT_CONSTRUCT('sqlerrm', :SQLERRM), :v_started;
        RAISE;
END;
$$;

-- Operación (⚠ cada solicitud pendiente = 1 llamada a AI_COMPLETE):
--   Ver qué se enviaría, sin IA:
--     SELECT application_id, needs_justification, model, prompt FROM JUSTIFICATION_INPUTS;
--   Probar con una sola solicitud:  CALL SP_JUSTIFY_DECISIONS('EXTERNADO_SJ', 'APP_023');
--   Todas las pendientes:           CALL SP_JUSTIFY_DECISIONS('EXTERNADO_SJ', NULL);
--   Revisar resultados:
--     SELECT application_id, is_valid, check_detail, raw_result FROM RAW_JUSTIFICATION_RESULTS ORDER BY created_at DESC;
