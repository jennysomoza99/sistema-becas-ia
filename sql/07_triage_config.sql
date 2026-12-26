USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Paso 7: configuración del triaje por institución y año. Se ejecuta UNA vez (idempotente).
-- Todo lo que el comité podría cambiar vive aquí, no en el código:
--   TUITION_FEES        cuotas de la pág. 3 del formulario
--   COVERAGE_RULES      reserva, niveles de apoyo y redondeo
--   ELIGIBILITY_RULES   reglas de la pág. 2 que se verifican con documentos
-- Y las excepciones aprobadas (APPLICATION_EXCEPTIONS, creada en 01).

------------------------------------------------------------------------------
-- 1. Cuotas 2027 (pág. 3: "Colegiaturas")
------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS TUITION_FEES (
    institution_id   VARCHAR(30),
    scholarship_year INT,
    level_name       VARCHAR(30),
    min_grade        INT,          -- grado numérico; bachillerato = 10, 11, 12
    max_grade        INT,
    enrollment_fee   NUMBER(10,2),
    monthly_fee      NUMBER(10,2),
    months           INT
);

MERGE INTO TUITION_FEES t
USING (
    SELECT column1 AS institution_id, column2 AS scholarship_year, column3 AS level_name,
           column4 AS min_grade, column5 AS max_grade, column6 AS enrollment_fee,
           column7 AS monthly_fee, column8 AS months
    FROM VALUES
      ('EXTERNADO_SJ', 2027, 'Sexto grado',   6,  6, 280.00, 193.00,  9),
      ('EXTERNADO_SJ', 2027, 'Tercer ciclo',  7,  9, 290.00, 201.00,  9),
      ('EXTERNADO_SJ', 2027, 'Bachillerato', 10, 12, 320.00, 208.00, 10)
) s ON t.institution_id = s.institution_id AND t.scholarship_year = s.scholarship_year
   AND t.level_name = s.level_name
WHEN MATCHED THEN UPDATE SET
    min_grade = s.min_grade, max_grade = s.max_grade, enrollment_fee = s.enrollment_fee,
    monthly_fee = s.monthly_fee, months = s.months
WHEN NOT MATCHED THEN INSERT VALUES
    (s.institution_id, s.scholarship_year, s.level_name, s.min_grade, s.max_grade,
     s.enrollment_fee, s.monthly_fee, s.months);

------------------------------------------------------------------------------
-- 2. Reglas de cobertura
------------------------------------------------------------------------------
-- Cálculo (por familia):
--   saldo            = ingreso_verificado - egresos_declarados
--   excedente        = MAX(saldo - reserve_amount, 0)
--   apoyo_necesario  = 1 - excedente / SUMA(cuotas mensuales de los hermanos)
-- Redondeo de apoyo_necesario a un nivel:
--   >= 80%                      -> 80% (máximo; la familia complementa el resto)
--   entre dos niveles           -> el más cercano; empate (p. ej. 57.5%) -> el mayor
--   entre zero_below y 35%      -> 35%
--   < zero_below (20%)          -> 0% (no requiere apoyo)
-- La misma cobertura se aplica a la matrícula.
-- Cuota por estudiante: TUITION_FEES según el grado 2027; si el grado no está en la
-- tabla (p. ej. 5°), se usa su cuota actual del formulario y se marca para el comité.
CREATE TABLE IF NOT EXISTS COVERAGE_RULES (
    institution_id   VARCHAR(30),
    scholarship_year INT,
    reserve_amount   NUMBER(10,2),
    coverage_levels  ARRAY,        -- niveles de apoyo en %
    zero_below_pct   NUMBER(5,2),  -- apoyo necesario por debajo de esto -> 0%
    notes            STRING
);

MERGE INTO COVERAGE_RULES t
USING (
    SELECT 'EXTERNADO_SJ' AS institution_id, 2027 AS scholarship_year,
           100.00 AS reserve_amount, ARRAY_CONSTRUCT(80, 65, 50, 35) AS coverage_levels,
           20.00 AS zero_below_pct,
           'Reserva de $100 sobre el saldo; redondeo al nivel más cercano, empate hacia arriba.' AS notes
) s ON t.institution_id = s.institution_id AND t.scholarship_year = s.scholarship_year
WHEN MATCHED THEN UPDATE SET
    reserve_amount = s.reserve_amount, coverage_levels = s.coverage_levels,
    zero_below_pct = s.zero_below_pct, notes = s.notes
WHEN NOT MATCHED THEN INSERT VALUES
    (s.institution_id, s.scholarship_year, s.reserve_amount, s.coverage_levels,
     s.zero_below_pct, s.notes);

-- Función de redondeo, reutilizable por el triaje y la evaluación.
-- needed_pct en porcentaje (0-100).
CREATE OR REPLACE FUNCTION ROUND_COVERAGE(needed_pct FLOAT, zero_below_pct FLOAT)
RETURNS INT
AS $$
    CASE
        WHEN needed_pct IS NULL                 THEN NULL
        WHEN needed_pct >= 80                   THEN 80
        WHEN needed_pct >= 72.5                 THEN 80   -- punto medio 65-80
        WHEN needed_pct >= 57.5                 THEN 65   -- punto medio 50-65
        WHEN needed_pct >= 42.5                 THEN 50   -- punto medio 35-50
        WHEN needed_pct >= zero_below_pct       THEN 35
        ELSE 0
    END
$$;

------------------------------------------------------------------------------
-- 3. Reglas de elegibilidad (pág. 2) verificables con documentos
------------------------------------------------------------------------------
-- Fuera de alcance (las valida el comité): solicitud escrita, entrega en agosto,
-- participación en actividades y conducta.
CREATE TABLE IF NOT EXISTS ELIGIBILITY_RULES (
    institution_id  VARCHAR(30),
    rule_id         VARCHAR(10),
    scope           VARCHAR(10),    -- STUDENT | FAMILY
    stage           INT,            -- etapa en la que se evalúa
    description     VARCHAR(500),
    params          VARIANT,
    exceptionable   BOOLEAN,        -- ¿el comité puede aprobar una excepción?
    active          BOOLEAN DEFAULT TRUE
);

MERGE INTO ELIGIBILITY_RULES t
USING (
    SELECT column1 AS institution_id, column2 AS rule_id, column3 AS scope, column4 AS stage,
           column5 AS description, PARSE_JSON(column6) AS params, column7 AS exceptionable
    FROM VALUES
      -- R1 se evalúa sobre el grado del ciclo (grade_next_year) y solo a nuevo ingreso.
      ('EXTERNADO_SJ', 'R1', 'STUDENT', 1, 'Nuevo ingreso solo para tercer ciclo (7° a 9°)',
       '{"min_grade": 7, "max_grade": 9, "applies_to": "NEW"}', TRUE),
      -- R2 se evalúa sobre el grado del año anterior (grade_prior_year) y solo a activos.
      ('EXTERNADO_SJ', 'R2', 'STUDENT', 1, 'Estudiantes activos que cursaron sexto grado o superior el año anterior',
       '{"min_prior_grade": 6, "applies_to": "ACTIVE"}', TRUE),
      ('EXTERNADO_SJ', 'R3', 'STUDENT', 1, 'Promedio mínimo de 7 en las 5 materias básicas (nota final)',
       '{"min_average": 7}', TRUE),
      ('EXTERNADO_SJ', 'R4', 'FAMILY',  1, 'Máximo 2 hijos por familia en el programa',
       '{"max_students": 2}', TRUE),
      ('EXTERNADO_SJ', 'R5', 'FAMILY',  1, 'Ingreso familiar verificado no mayor a $1,600',
       '{"max_income": 1600}', TRUE),
      ('EXTERNADO_SJ', 'R8', 'FAMILY',  3, 'Visita domiciliar realizada (informe y fotos)',
       '{}', FALSE),
      ('EXTERNADO_SJ', 'R9', 'STUDENT', 1, 'Sin materias reprobadas (nota final menor a la mínima de aprobación)',
       '{"passing_grade": 6}', TRUE)
) s ON t.institution_id = s.institution_id AND t.rule_id = s.rule_id
WHEN MATCHED THEN UPDATE SET
    scope = s.scope, stage = s.stage, description = s.description,
    params = s.params, exceptionable = s.exceptionable
WHEN NOT MATCHED THEN INSERT (institution_id, rule_id, scope, stage, description, params, exceptionable, active)
    VALUES (s.institution_id, s.rule_id, s.scope, s.stage, s.description, s.params, s.exceptionable, TRUE);

------------------------------------------------------------------------------
-- 4. Excepciones aprobadas por el comité (casos reales)
------------------------------------------------------------------------------
-- R1 para Julián: nuevo ingreso a 6° (fuera de tercer ciclo); padre fallecido.
-- R2 para Blanca: cursó 4° (va a 5°); se permitió evaluarla por cupos adicionales.
-- R5 (ingreso) NO tiene excepción en APP_133: el caso se escala.
MERGE INTO APPLICATION_EXCEPTIONS t
USING (
    SELECT column1 AS application_id, column2 AS student_id, column3 AS rule_id,
           column4 AS reason, column5 AS approved_by
    FROM VALUES
      ('APP_128', 'APP_128_S1', 'R1', 'Padre fallecido; solo cuenta con el ingreso de la madre', 'Comité de becas'),
      ('APP_133', 'APP_133_S2', 'R2', 'Cupos adicionales disponibles para evaluar a 5° grado',   'Comité de becas')
) s ON t.application_id = s.application_id AND t.student_id = s.student_id AND t.rule_id = s.rule_id
WHEN MATCHED THEN UPDATE SET reason = s.reason, approved_by = s.approved_by, active = TRUE
WHEN NOT MATCHED THEN INSERT (application_id, student_id, rule_id, reason, approved_by)
    VALUES (s.application_id, s.student_id, s.rule_id, s.reason, s.approved_by);

------------------------------------------------------------------------------
-- 5. Acciones del triaje (una fila por institución y acción)
------------------------------------------------------------------------------
-- El ORDEN en que se eligen las acciones es lógica de SP_DECIDE_TRIAGE (10).
-- Aquí vive lo configurable de cada acción:
--   justification_mode  TEMPLATE (plantilla SQL, sin IA) | AI (AI_COMPLETE)   -> 11
--   template_phrase     frase de la plantilla                                   -> 11
--   computes_coverage   ¿se muestra el % sugerido?                              -> 10
--   coverage_is_final   ¿el % es final? (solo la sugerencia final)              -> 10
--   is_closed           ¿resultado final? (no se re-extrae con IA)              -> 10, 05b
-- Ver:     SELECT * FROM TRIAGE_ACTIONS WHERE institution_id = 'EXTERNADO_SJ';
-- Cambiar: UPDATE TRIAGE_ACTIONS SET justification_mode = 'AI'
--          WHERE institution_id = 'EXTERNADO_SJ' AND agent_action = '...';
CREATE TABLE IF NOT EXISTS TRIAGE_ACTIONS (
    institution_id     VARCHAR(30),
    agent_action       VARCHAR(40),
    description        VARCHAR(500),
    justification_mode VARCHAR(10),
    template_phrase    VARCHAR(300),
    computes_coverage  BOOLEAN,
    coverage_is_final  BOOLEAN,
    is_closed          BOOLEAN,
    active             BOOLEAN DEFAULT TRUE,
    PRIMARY KEY (institution_id, agent_action)
);

MERGE INTO TRIAGE_ACTIONS t
USING (
    SELECT column1 AS institution_id, column2 AS agent_action, column3 AS description,
           column4 AS justification_mode, column5 AS template_phrase,
           column6 AS computes_coverage, column7 AS coverage_is_final, column8 AS is_closed
    FROM VALUES
      ('EXTERNADO_SJ', 'COMMITTEE_REJECTED',     'El comité rechazó la solicitud',                         'TEMPLATE', 'rechazada por el comité',                                  FALSE, FALSE, TRUE),
      ('EXTERNADO_SJ', 'WAIT_COMMITTEE',         'En revisión manual del comité',                          'TEMPLATE', 'en revisión del comité',                                   FALSE, FALSE, FALSE),
      ('EXTERNADO_SJ', 'ESCALATE_INCOME_LIMIT',  'Ingreso verificado sobre el límite; decide el comité',   'AI',       'se escala al comité por ingreso sobre el límite',          FALSE, FALSE, FALSE),
      ('EXTERNADO_SJ', 'NOT_ELIGIBLE',           'No cumple una regla de elegibilidad sin excepción',      'AI',       'no cumple los requisitos de elegibilidad',                 FALSE, FALSE, TRUE),
      ('EXTERNADO_SJ', 'REQUEST_DOC_CORRECTION', 'Documento equivocado que la familia debe corregir',      'TEMPLATE', 'se solicita corregir documentación',                       FALSE, FALSE, FALSE),
      ('EXTERNADO_SJ', 'WAIT_INTERVIEW',         'Etapa 1 completa; falta la entrevista',                  'TEMPLATE', 'requisitos completos; en espera de la entrevista',         TRUE,  FALSE, FALSE),
      ('EXTERNADO_SJ', 'ESCALATE_INTERVIEW',     'La entrevista no confirma la situación familiar',        'AI',       'se escala al comité por discrepancia en la entrevista',    TRUE,  FALSE, FALSE),
      ('EXTERNADO_SJ', 'QUARANTINE_INCOMPLETE',  'Faltan documentos o datos después de la entrevista',     'TEMPLATE', 'documentación incompleta después de la entrevista',        TRUE,  FALSE, FALSE),
      ('EXTERNADO_SJ', 'WAIT_HOME_VISIT',        'Etapa 2 completa; falta la visita domiciliar',           'TEMPLATE', 'entrevista completa; en espera de la visita domiciliar',   TRUE,  FALSE, FALSE),
      ('EXTERNADO_SJ', 'SUGGEST_SCHOLARSHIP',    'Completó las 3 etapas; sugerencia final de beca',        'AI',       'se sugiere la beca',                                       TRUE,  TRUE,  TRUE)
) s ON t.institution_id = s.institution_id AND t.agent_action = s.agent_action
WHEN MATCHED THEN UPDATE SET
    description = s.description, justification_mode = s.justification_mode,
    template_phrase = s.template_phrase, computes_coverage = s.computes_coverage,
    coverage_is_final = s.coverage_is_final, is_closed = s.is_closed
WHEN NOT MATCHED THEN INSERT
    (institution_id, agent_action, description, justification_mode, template_phrase,
     computes_coverage, coverage_is_final, is_closed)
    VALUES (s.institution_id, s.agent_action, s.description, s.justification_mode,
            s.template_phrase, s.computes_coverage, s.coverage_is_final, s.is_closed);

------------------------------------------------------------------------------
-- 6. Revisión
------------------------------------------------------------------------------
SELECT * FROM TUITION_FEES ORDER BY min_grade;
SELECT * FROM COVERAGE_RULES;
SELECT rule_id, scope, stage, description, params, exceptionable FROM ELIGIBILITY_RULES ORDER BY rule_id;
SELECT application_id, student_id, rule_id, reason FROM APPLICATION_EXCEPTIONS WHERE active;
SELECT * FROM TRIAGE_ACTIONS ORDER BY institution_id, agent_action;

-- Prueba del redondeo con los ejemplos acordados (espera: 80, 80, 65, 65, 50, 35, 0).
SELECT needed, ROUND_COVERAGE(needed, 20) AS coverage
FROM VALUES (87.5), (75), (60), (57.5), (55), (25), (15) AS v(needed);
