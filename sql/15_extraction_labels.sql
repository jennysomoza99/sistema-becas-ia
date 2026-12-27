-- =====================================================================
-- 15_extraction_labels.sql
-- Ground truth humano de la extracción (AI_EXTRACT) para los casos reales,
-- y exactitud por campo. Sin IA.
--
-- 1. EXTRACTION_GROUND_TRUTH: una fila por documento y campo que usa el agente,
--    prellenada con el valor que leyó la IA (último resultado válido por archivo).
-- 2. Una persona etiqueta cada fila en la app (pestaña "Labeling"):
--    is_correct = TRUE, o FALSE + true_value con el valor correcto.
-- 3. EXTRACTION_ACCURACY / EXTRACTION_ERRORS: exactitud sobre lo etiquetado.
--
-- Re-ejecutable: agrega campos nuevos y actualiza ai_value, sin borrar etiquetas.
-- =====================================================================
USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

CREATE TABLE IF NOT EXISTS EXTRACTION_GROUND_TRUTH (
    label_key       VARCHAR(400) PRIMARY KEY,  -- file_path | field_name
    application_id  VARCHAR(20),
    doc_type        VARCHAR(50),
    file_path       STRING,
    field_name      VARCHAR(100),              -- p. ej. students[1].grade_next_year
    field_group     VARCHAR(50),               -- income | expenses | student | grades | ...
    ai_value        STRING,                    -- valor tal cual lo devolvió la IA
    is_correct      BOOLEAN,                   -- NULL = sin etiquetar
    true_value      STRING,                    -- valor correcto cuando is_correct = FALSE
    note            STRING,
    labeled_by      VARCHAR(100),
    labeled_at      TIMESTAMP_LTZ
);

-- ---------------------------------------------------------------------
-- Campos a etiquetar: solo los que usa el agente (reglas, ingresos, cobertura, alertas).
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW STG_EXTRACTION_LABEL_CANDIDATES AS
WITH latest AS (
    SELECT r.application_id, r.doc_type, r.file_path, r.raw_result:response AS resp
    FROM RAW_EXTRACTION_RESULTS r
    JOIN RAW_STAGE_INVENTORY i ON i.file_path = r.file_path      -- solo archivos vigentes
    WHERE r.raw_result:error::STRING IS NULL
    QUALIFY ROW_NUMBER() OVER (PARTITION BY r.file_path ORDER BY r.created_at DESC) = 1
),
scalar_fields AS (
    SELECT column1 AS doc_type, column2 AS field_name, column3 AS field_group
    FROM VALUES
      ('formulario_socioeconomico', 'form_number',                 'identity'),
      ('formulario_socioeconomico', 'is_new_student',              'student'),
      ('formulario_socioeconomico', 'guardian_1_gross_salary_raw', 'income'),
      ('formulario_socioeconomico', 'guardian_2_gross_salary_raw', 'income'),
      ('formulario_socioeconomico', 'remittance_amount_raw',       'income'),
      ('formulario_socioeconomico', 'declared_total_income_raw',   'income'),
      ('formulario_socioeconomico', 'total_expenses_raw',          'expenses'),
      ('formulario_socioeconomico', 'balance_raw',                 'expenses'),
      ('constancia_ingresos',       'employee_name',               'identity'),
      ('constancia_ingresos',       'gross_salary_raw',            'income'),
      ('constancia_ingresos',       'net_salary_raw',              'income'),
      ('boleta_notas',              'student_name',                'identity'),
      ('boleta_notas',              'grade_section',               'student'),
      ('boleta_notas',              'school_name',                 'identity'),
      ('recibo_servicio',           'service_type',                'utility'),
      ('informe_visita',            'visit_date',                  'home_visit'),
      ('informe_visita',            'household_members',           'home_visit'),
      ('informe_visita',            'guardian_1_net_income_raw',   'income'),
      ('informe_visita',            'guardian_2_net_income_raw',   'income'),
      ('informe_visita',            'habitability',                'home_visit'),
      ('informe_visita',            'housing_tenure',              'home_visit')
),
scalars AS (
    SELECT l.application_id, l.doc_type, l.file_path, f.field_name, f.field_group,
           l.resp[f.field_name]::STRING AS ai_value
    FROM latest l
    JOIN scalar_fields f ON f.doc_type = l.doc_type
),
-- Formulario: tabla de estudiantes (columnas paralelas) + grado del año anterior
students AS (
    SELECT l.application_id, l.doc_type, l.file_path,
           'students[' || (n.index + 1) || '].' || c.col AS field_name, 'student' AS field_group,
           l.resp:students[c.col][n.index]::STRING AS ai_value
    FROM latest l,
         LATERAL FLATTEN(l.resp:students:student_name) n,
         (SELECT column1 AS col FROM VALUES ('student_name'), ('grade_next_year'), ('current_fee_raw')) c
    WHERE l.doc_type = 'formulario_socioeconomico'
),
prior_grades AS (
    SELECT l.application_id, l.doc_type, l.file_path,
           'prior_grades[' || (n.index + 1) || '].grade_prior_year' AS field_name, 'student' AS field_group,
           n.value::STRING AS ai_value
    FROM latest l, LATERAL FLATTEN(l.resp:prior_grades:grade_prior_year) n
    WHERE l.doc_type = 'formulario_socioeconomico'
),
-- Boleta: nota final por materia (filas con nota)
grades AS (
    SELECT l.application_id, l.doc_type, l.file_path,
           'final_grade: ' || l.resp:grades:subject_name[n.index]::STRING AS field_name, 'grades' AS field_group,
           n.value::STRING AS ai_value
    FROM latest l, LATERAL FLATTEN(l.resp:grades:final_grade) n
    WHERE l.doc_type = 'boleta_notas'
      AND n.value::STRING NOT IN ('None', 'NOT_FOUND', '')
)
SELECT file_path || '|' || field_name AS label_key, * FROM scalars
UNION ALL SELECT file_path || '|' || field_name, * FROM students
UNION ALL SELECT file_path || '|' || field_name, * FROM prior_grades
UNION ALL SELECT file_path || '|' || field_name, * FROM grades;

MERGE INTO EXTRACTION_GROUND_TRUTH t
USING STG_EXTRACTION_LABEL_CANDIDATES s ON t.label_key = s.label_key
WHEN MATCHED AND t.ai_value IS DISTINCT FROM s.ai_value THEN UPDATE SET ai_value = s.ai_value
WHEN NOT MATCHED THEN INSERT (label_key, application_id, doc_type, file_path, field_name, field_group, ai_value)
    VALUES (s.label_key, s.application_id, s.doc_type, s.file_path, s.field_name, s.field_group, s.ai_value);

-- ---------------------------------------------------------------------
-- Exactitud (solo filas etiquetadas). Una fila es acierto si la persona la marcó
-- correcta, o si el valor verdadero coincide con el de la IA al normalizar
-- (mayúsculas, acentos, espacios, "$" y "dólares"; números con tolerancia 0.01).
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW EXTRACTION_LABEL_RESULTS AS
WITH n AS (
    SELECT g.*,
           TRIM(REGEXP_REPLACE(UPPER(TRANSLATE(COALESCE(ai_value, ''),   'áéíóúÁÉÍÓÚñÑ', 'aeiouAEIOUnN')), '\\s+', ' ')) AS ai_norm,
           TRIM(REGEXP_REPLACE(UPPER(TRANSLATE(COALESCE(true_value, ''), 'áéíóúÁÉÍÓÚñÑ', 'aeiouAEIOUnN')), '\\s+', ' ')) AS true_norm,
           TRY_TO_NUMBER(REGEXP_SUBSTR(REPLACE(ai_value, ',', ''),   '-?[0-9]+(\\.[0-9]+)?'), 12, 2) AS ai_num,
           TRY_TO_NUMBER(REGEXP_SUBSTR(REPLACE(true_value, ',', ''), '-?[0-9]+(\\.[0-9]+)?'), 12, 2) AS true_num
    FROM EXTRACTION_GROUND_TRUTH g
    WHERE is_correct IS NOT NULL
)
SELECT application_id, doc_type, file_path, field_name, field_group, ai_value, true_value, note,
       labeled_by, labeled_at,
       is_correct
       OR ai_norm = true_norm
       OR (ai_num IS NOT NULL AND true_num IS NOT NULL AND ABS(ai_num - true_num) <= 0.01
           AND field_group IN ('income', 'expenses', 'grades')) AS is_match
FROM n;

CREATE OR REPLACE VIEW EXTRACTION_ACCURACY AS
SELECT 'ALL' AS level, 'ALL' AS name,
       COUNT(*) AS labeled, COUNT_IF(is_match) AS correct,
       ROUND(100 * COUNT_IF(is_match) / NULLIF(COUNT(*), 0), 1) AS accuracy_pct
FROM EXTRACTION_LABEL_RESULTS
UNION ALL
SELECT 'DOC_TYPE', doc_type, COUNT(*), COUNT_IF(is_match),
       ROUND(100 * COUNT_IF(is_match) / NULLIF(COUNT(*), 0), 1)
FROM EXTRACTION_LABEL_RESULTS GROUP BY doc_type
UNION ALL
SELECT 'FIELD_GROUP', field_group, COUNT(*), COUNT_IF(is_match),
       ROUND(100 * COUNT_IF(is_match) / NULLIF(COUNT(*), 0), 1)
FROM EXTRACTION_LABEL_RESULTS GROUP BY field_group;

CREATE OR REPLACE VIEW EXTRACTION_ERRORS AS
SELECT application_id, doc_type, SPLIT_PART(file_path, '/', 2) AS file_name, field_name,
       ai_value, true_value, note
FROM EXTRACTION_LABEL_RESULTS
WHERE NOT is_match;

-- Verificación
SELECT doc_type, COUNT(*) AS fields, COUNT(is_correct) AS labeled
FROM EXTRACTION_GROUND_TRUTH GROUP BY doc_type ORDER BY doc_type;
SELECT * FROM EXTRACTION_ACCURACY ORDER BY level, name;
