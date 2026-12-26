USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Paso 5a: objetos de clasificación y extracción. Se ejecuta UNA vez (idempotente).
-- Requiere: 01 (tablas limpias), 02a (RAW_PARSED_PAGES), 04 (DOC_TYPE_CONFIG, SUBJECT_MAPPING).
-- Contiene:
--   * DOC_TYPE_RULES                     configuración de clasificación sin IA
--   * RAW_DOCUMENT_CLASSIFICATION,
--     RAW_EXTRACTION_RUNS,
--     RAW_EXTRACTION_RESULTS             salida cruda de la IA (historial, nunca se sobrescribe)
--   * Vistas STG_*                       staging: abren el texto/JSON crudo; las lee 05b
--   * VERIFIED_INCOME                    vista del ingreso verificado por persona (datos limpios)
-- Las tablas limpias que se cargan desde aquí están en 01_setup_snowflake.sql.

------------------------------------------------------------------------------
-- 1. Reglas de clasificación (sin IA), por institución
------------------------------------------------------------------------------
-- Se aplican al encabezado de la página 1 (STG_DOCUMENT_HEADER).
-- Si las reglas activas apuntan a UN solo doc_type -> 'RULE'.
-- Si no coincide ninguna o coinciden varios tipos -> AI_CLASSIFY decide.
-- Ojo: "Total a pagar" aparece en constancias Y recibos; por eso no es regla.
CREATE TABLE IF NOT EXISTS DOC_TYPE_RULES (
    institution_id  VARCHAR(30),
    doc_type        VARCHAR(50),
    pattern         STRING,       -- patrón ILIKE
    active          BOOLEAN DEFAULT TRUE,
    notes           STRING
);

MERGE INTO DOC_TYPE_RULES t
USING (
    SELECT column1 AS institution_id, column2 AS doc_type, column3 AS pattern, column4 AS notes
    FROM VALUES
      ('EXTERNADO_SJ', 'formulario_socioeconomico', '%Cuestionario Socioecon%',        'Portada del formulario'),
      ('EXTERNADO_SJ', 'informe_visita',            '%Cuestionario Visita%',           'Portada del informe de visita'),
      ('EXTERNADO_SJ', 'informe_visita',            '%visita domiciliar%',             NULL),
      ('EXTERNADO_SJ', 'constancia_ingresos',       '%hacemos constar%',               'Fórmula típica de constancia laboral'),
      ('EXTERNADO_SJ', 'boleta_notas',              '%CALIFICACIONES%',                'INFORME DE CALIFICACIONES FINALES'),
      ('EXTERNADO_SJ', 'recibo_servicio',           '%kwh%',                           'Luz'),
      ('EXTERNADO_SJ', 'recibo_servicio',           '%Acueductos%',                    'Agua (ANDA)'),
      ('EXTERNADO_SJ', 'recibo_servicio',           '%Documento tributario electr%',   'Factura electrónica (agua, internet)'),
      ('EXTERNADO_SJ', 'recibo_servicio',           '%FACTURA ELECTR%',                NULL),
      ('EXTERNADO_SJ', 'recibo_servicio',           '%Recibo de internet%',            NULL)
) s ON t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.pattern = s.pattern
WHEN MATCHED THEN UPDATE SET notes = s.notes
WHEN NOT MATCHED THEN INSERT (institution_id, doc_type, pattern, active, notes)
    VALUES (s.institution_id, s.doc_type, s.pattern, TRUE, s.notes);

------------------------------------------------------------------------------
-- 2. Salida cruda de la IA (RAW, con historial)
------------------------------------------------------------------------------
-- Una fila cada vez que un archivo se clasifica (nuevo o con MD5 distinto).
CREATE TABLE IF NOT EXISTS RAW_DOCUMENT_CLASSIFICATION (
    run_id                STRING,
    application_id        STRING,
    file_path             STRING,
    file_md5              STRING,
    doc_type              STRING,
    classification_method STRING,     -- RULE | AI_CLASSIFY
    raw_result            VARIANT,    -- reglas que coincidieron, o respuesta de AI_CLASSIFY
    classified_at         TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Una fila por corrida y tipo de documento: qué versión de prompt se usó.
CREATE TABLE IF NOT EXISTS RAW_EXTRACTION_RUNS (
    run_id           STRING,
    step             STRING,
    institution_id   STRING,
    doc_type         STRING,
    config_version   INT,
    ai_function      STRING,
    response_format  VARIANT,     -- snapshot exacto de las preguntas usadas
    created_at       TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- JSON exacto que devolvió AI_EXTRACT. Es lo que cuesta: se guarda para poder
-- recargar las tablas limpias (SP_LOAD_TABLES) sin volver a llamar a la IA.
CREATE TABLE IF NOT EXISTS RAW_EXTRACTION_RESULTS (
    run_id         STRING,
    application_id STRING,
    file_path      STRING,
    file_md5       STRING,
    doc_type       STRING,
    config_version INT,
    raw_result     VARIANT,
    created_at     TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

------------------------------------------------------------------------------
-- 3. Función de montos
------------------------------------------------------------------------------
-- Convierte texto a número:
--   un solo monto                     "$1630.-"                           -> 1630
--   el mismo monto repetido           "400 dólares. $400"                 -> 400
--   componentes con "+" (se suman)    "$1,254.19 + salario variable $511.97" -> 1766.16
--   montos distintos sin "+"          "$300 o $400"                       -> NULL (revisión manual)
CREATE OR REPLACE FUNCTION PARSE_MONEY(s STRING)
RETURNS NUMBER(10,2)
AS $$
    CASE
        WHEN ARRAY_SIZE(REGEXP_SUBSTR_ALL(REPLACE(s, ',', ''), '[0-9]+([.][0-9]+)?')) = 0 THEN NULL
        WHEN ARRAY_SIZE(ARRAY_DISTINCT(
                 TRANSFORM(REGEXP_SUBSTR_ALL(REPLACE(s, ',', ''), '[0-9]+([.][0-9]+)?'),
                           x -> TRY_TO_NUMBER(x::STRING, 10, 2)))) = 1
            THEN TRY_TO_NUMBER(REGEXP_SUBSTR(REPLACE(s, ',', ''), '[0-9]+([.][0-9]+)?'), 10, 2)
        WHEN CONTAINS(s, '+')
            THEN REDUCE(REGEXP_SUBSTR_ALL(REPLACE(s, ',', ''), '[0-9]+([.][0-9]+)?'),
                        0::NUMBER(10,2), (acc, x) -> acc + TRY_TO_NUMBER(x::STRING, 10, 2))
        ELSE NULL
    END
$$;

------------------------------------------------------------------------------
-- 4. Vistas de staging (STG_*): abren el texto y el JSON crudo
------------------------------------------------------------------------------
-- Texto completo por documento con marcadores [Página n]; AI_EXTRACT lo lee
-- completo y cita la página en su evidencia. Solo documentos sin errores de parseo.
CREATE OR REPLACE VIEW STG_DOCUMENT_TEXT AS
SELECT application_id, file_name, file_path, file_md5,
       MAX(page_count) AS page_count,
       LISTAGG('[Página ' || page_number || ']\n' || COALESCE(content, ''), '\n\n')
           WITHIN GROUP (ORDER BY page_number) AS document_text
FROM RAW_PARSED_PAGES
GROUP BY application_id, file_name, file_path, file_md5
HAVING COUNT_IF(parse_error IS NOT NULL) = 0;

-- Encabezado de la página 1: suficiente para reconocer el tipo de documento.
CREATE OR REPLACE VIEW STG_DOCUMENT_HEADER AS
SELECT application_id, file_name, file_path, file_md5,
       LEFT(REGEXP_REPLACE(content, '\\s+', ' '), 1500) AS header_text
FROM RAW_PARSED_PAGES
WHERE page_number = 1 AND parse_error IS NULL AND content IS NOT NULL;

-- Clasificación VIGENTE de cada archivo que sigue en el stage.
CREATE OR REPLACE VIEW STG_DOCUMENT_TYPES AS
SELECT c.application_id, c.file_path, c.file_md5, c.doc_type, c.classification_method
FROM RAW_DOCUMENT_CLASSIFICATION c
JOIN RAW_STAGE_INVENTORY i ON i.file_path = c.file_path AND i.file_md5 = c.file_md5
QUALIFY ROW_NUMBER() OVER (PARTITION BY c.file_path ORDER BY c.classified_at DESC) = 1;

-- Fotos de la visita que siguen en el stage, con el nivel de habitabilidad ya leído
-- del JSON de AI_COMPLETE (puede venir envuelto en ```json ... ```).
-- Si se quita una foto del stage (p. ej. al reiniciar la demo), deja de contar.
CREATE OR REPLACE VIEW STG_HOME_PHOTOS AS
SELECT p.application_id, p.file_name, p.file_path, p.file_md5, p.visual_analysis_json,
       LOWER(TRY_PARSE_JSON(REGEXP_SUBSTR(p.visual_analysis_json, '\\{.*\\}', 1, 1, 's')):nivel_habitabilidad::STRING)
           AS habitability_level,
       p.analyzed_at
FROM RAW_PARSED_PHOTOS p
JOIN RAW_STAGE_INVENTORY i ON i.file_path = p.file_path AND i.file_md5 = p.file_md5
WHERE p.visual_analysis_json IS NOT NULL;

-- Última extracción válida por documento que sigue en el stage.
-- Ojo: AI_EXTRACT devuelve "error": null (nulo JSON); ::STRING lo convierte en NULL de SQL.
CREATE OR REPLACE VIEW STG_EXTRACTED_LATEST AS
SELECT e.application_id, e.file_path, e.file_md5, e.doc_type, e.config_version, e.run_id,
       e.raw_result:response AS r
FROM RAW_EXTRACTION_RESULTS e
JOIN RAW_STAGE_INVENTORY i ON i.file_path = e.file_path AND i.file_md5 = e.file_md5
WHERE e.raw_result:error::STRING IS NULL
QUALIFY ROW_NUMBER() OVER (PARTITION BY e.file_path, e.doc_type ORDER BY e.created_at DESC) = 1;

CREATE OR REPLACE VIEW STG_FORM_EXTRACTED AS
SELECT * FROM STG_EXTRACTED_LATEST WHERE doc_type = 'formulario_socioeconomico';

-- Notas de la boleta, solo las 5 materias del programa (SUBJECT_MAPPING).
-- Asignación al estudiante de la misma solicitud:
--   * un solo estudiante -> ese;  * varios -> nombre más parecido (JAROWINKLER >= 85);
--   * sin coincidencia -> student_id NULL (el triaje lo manda a revisión).
-- Requiere que SCHOLARSHIP_APPLICATIONS y STUDENTS ya estén cargadas (SP_LOAD_TABLES lo garantiza).
CREATE OR REPLACE VIEW STG_REPORT_CARD_GRADES AS
WITH cards AS (
    SELECT e.application_id, e.file_path, e.r,
           g.index AS row_idx,
           TRIM(g.value::STRING) AS source_subject_name
    FROM STG_EXTRACTED_LATEST e,
         LATERAL FLATTEN(INPUT => e.r:grades:subject_name) g
    WHERE e.doc_type = 'boleta_notas'
),
mapped AS (
    SELECT c.*, m.canonical_subject
    FROM cards c
    JOIN SCHOLARSHIP_APPLICATIONS a ON a.application_id = c.application_id
    JOIN SUBJECT_MAPPING m
      ON m.institution_id = a.institution_id
     AND c.source_subject_name ILIKE m.source_pattern
    -- una sola materia canónica por fila de la boleta (ej. "Ciencias Sociales" -> Sociales)
    QUALIFY ROW_NUMBER() OVER (PARTITION BY c.file_path, c.row_idx ORDER BY m.priority, m.source_pattern) = 1
),
student_match AS (
    SELECT c.file_path, s.student_id,
           COUNT(*) OVER (PARTITION BY c.file_path) AS candidates,
           JAROWINKLER_SIMILARITY(UPPER(c.card_name), UPPER(s.full_name)) AS name_score
    FROM (SELECT DISTINCT application_id, file_path, r:student_name::STRING AS card_name FROM cards) c
    JOIN STUDENTS s ON s.application_id = c.application_id
    QUALIFY ROW_NUMBER() OVER (PARTITION BY c.file_path ORDER BY name_score DESC) = 1
)
SELECT m.application_id, m.file_path,
       IFF(sm.candidates = 1 OR sm.name_score >= 85, sm.student_id, NULL) AS student_id,
       m.r:student_name::STRING  AS card_student_name,
       m.r:grade_section::STRING AS card_grade_section,
       TRY_TO_NUMBER(m.r:school_year::STRING) AS academic_year,
       m.r:grades_evidence::STRING AS evidence,
       m.canonical_subject AS subject_name,
       m.source_subject_name,
       p.value:term::STRING AS term,
       TRY_TO_NUMBER(REPLACE(p.value:grade_raw::STRING, ',', '.'), 5, 2) AS final_grade
FROM mapped m
LEFT JOIN student_match sm ON sm.file_path = m.file_path,
-- Una fila por periodo (T1, T2, T3, NF) de cada materia.
LATERAL FLATTEN(INPUT => ARRAY_CONSTRUCT(
    OBJECT_CONSTRUCT('term', 'T1', 'grade_raw', m.r:grades:term_1[m.row_idx]),
    OBJECT_CONSTRUCT('term', 'T2', 'grade_raw', m.r:grades:term_2[m.row_idx]),
    OBJECT_CONSTRUCT('term', 'T3', 'grade_raw', m.r:grades:term_3[m.row_idx]),
    OBJECT_CONSTRUCT('term', 'NF', 'grade_raw', m.r:grades:final_grade[m.row_idx])
)) p;

------------------------------------------------------------------------------
-- 5. Asignación de constancias a responsables (cascada, sin usar género)
------------------------------------------------------------------------------
-- Normaliza nombres de personas y empresas para compararlos:
-- mayúsculas, sin tildes, sin "S.A. DE C.V." ni signos, espacios simples.
CREATE OR REPLACE FUNCTION NORM_TEXT(s STRING)
RETURNS STRING
AS $$
    NULLIF(TRIM(REGEXP_REPLACE(
        REGEXP_REPLACE(
            ' ' || REGEXP_REPLACE(TRANSLATE(UPPER(s), 'ÁÉÍÓÚÜÑ', 'AEIOUUN'), '[^A-Z0-9]+', ' ') || ' ',
            ' S ?A( DE C ?V)? ', ' '),
        ' +', ' ')), '')
$$;

-- Similitud 0-100: 100 si uno contiene al otro ("Z PLASTIC" en "Z PLASTIC SA DE CV").
CREATE OR REPLACE FUNCTION TEXT_SIMILARITY(a STRING, b STRING)
RETURNS NUMBER
AS $$
    CASE
        WHEN NORM_TEXT(a) IS NULL OR NORM_TEXT(b) IS NULL THEN 0
        WHEN CONTAINS(NORM_TEXT(a), NORM_TEXT(b)) OR CONTAINS(NORM_TEXT(b), NORM_TEXT(a)) THEN 100
        ELSE JAROWINKLER_SIMILARITY(NORM_TEXT(a), NORM_TEXT(b))
    END
$$;

-- Para cada constancia, el responsable (1 o 2) de la misma solicitud, en este orden:
--   1. NOMBRE        similitud >= 85
--   2. EMPLEADOR     similitud >= 80  ("¿Dónde trabaja?" vs. empresa que emite)
--   3. PUESTO        similitud >= 80  ("¿Qué puesto desempeña?" vs. cargo)
--   4. UNICO_FORMAL  solo un responsable tiene empleo formal
--   5. SIN_ASIGNAR   matched_slot NULL -> el triaje la manda a revisión
CREATE OR REPLACE VIEW INCOME_PROOF_MATCHES AS
WITH guardians AS (
    SELECT application_id, guardian_slot, full_name, employer, job_title, employment_type
    FROM DECLARED_INCOME
    WHERE income_source = 'RESPONSABLE'
      AND COALESCE(member_status, '') NOT IN ('fallecido', 'fallecida', 'ausente')
),
pairs AS (
    SELECT p.application_id, p.source_file_path, g.guardian_slot,
           IFF(p.employee_name ILIKE '%mujer%' OR p.employee_name ILIKE '%redact%', 0,
               TEXT_SIMILARITY(p.employee_name, g.full_name)) AS name_score,
           TEXT_SIMILARITY(p.employer,  g.employer)  AS employer_score,
           TEXT_SIMILARITY(p.job_title, g.job_title) AS title_score
    FROM INCOME_PROOFS p
    JOIN guardians g ON g.application_id = p.application_id
),
best AS (
    SELECT *,
           CASE WHEN name_score     >= 85 THEN 'NOMBRE'
                WHEN employer_score >= 80 THEN 'EMPLEADOR'
                WHEN title_score    >= 80 THEN 'PUESTO' END AS method,
           CASE WHEN name_score     >= 85 THEN name_score
                WHEN employer_score >= 80 THEN employer_score
                WHEN title_score    >= 80 THEN title_score END AS score
    FROM pairs
    QUALIFY ROW_NUMBER() OVER (
        PARTITION BY source_file_path
        ORDER BY IFF(name_score >= 85, 1, IFF(employer_score >= 80, 2, IFF(title_score >= 80, 3, 9))),
                 GREATEST(name_score, employer_score, title_score) DESC) = 1
),
single_formal AS (
    SELECT application_id, ANY_VALUE(guardian_slot) AS guardian_slot
    FROM guardians WHERE employment_type = 'formal'
    GROUP BY application_id HAVING COUNT(*) = 1
)
SELECT p.application_id, p.source_file_path, p.net_salary, p.evidence,
       COALESCE(IFF(b.method IS NOT NULL, b.guardian_slot, NULL), sf.guardian_slot) AS matched_slot,
       COALESCE(b.method, IFF(sf.guardian_slot IS NOT NULL, 'UNICO_FORMAL', 'SIN_ASIGNAR')) AS match_method,
       b.score AS match_score,
       OBJECT_CONSTRUCT('name', b.name_score, 'employer', b.employer_score, 'job_title', b.title_score) AS scores
FROM INCOME_PROOFS p
LEFT JOIN best b ON b.source_file_path = p.source_file_path
LEFT JOIN single_formal sf ON sf.application_id = p.application_id;

------------------------------------------------------------------------------
-- 6. Ingreso verificado del hogar (lee tablas limpias)
------------------------------------------------------------------------------
-- Por cada fuente de DECLARED_INCOME:
--   RESPONSABLE con constancia asignada -> líquido de la(s) constancia(s)
--   RESPONSABLE sin constancia          -> lo declarado
--   RESPONSABLE fallecido / ausente     -> 0
--   APORTE_FAMILIAR y REMESA            -> lo declarado (no hay constancia posible)
-- Si no hay ninguna fuente con monto, se usa el neto del cuadro de ingresos (pág. 8).
-- Constancias SIN_ASIGNAR quedan en unmatched_proofs (no se suman) para revisión.
CREATE OR REPLACE VIEW VERIFIED_INCOME AS
WITH proof_by_slot AS (
    SELECT application_id, matched_slot, SUM(net_salary) AS net_salary,
           ARRAY_AGG(OBJECT_CONSTRUCT('file', source_file_path, 'method', match_method)) AS proofs
    FROM INCOME_PROOF_MATCHES
    WHERE matched_slot IS NOT NULL
    GROUP BY application_id, matched_slot
),
sources AS (
    SELECT d.application_id, d.declared_income_id, d.income_source, d.guardian_slot, d.relationship,
           CASE
               WHEN d.income_source = 'RESPONSABLE' AND p.net_salary IS NOT NULL THEN 'CONSTANCIA_LIQUIDO'
               WHEN d.member_status IN ('fallecido', 'fallecida', 'ausente') THEN 'NO_APORTA'
               WHEN d.declared_amount IS NOT NULL THEN 'DECLARADO'
               ELSE 'SIN_DATO'
           END AS amount_basis,
           CASE
               WHEN d.income_source = 'RESPONSABLE' AND p.net_salary IS NOT NULL THEN p.net_salary
               WHEN d.member_status IN ('fallecido', 'fallecida', 'ausente') THEN 0
               ELSE COALESCE(d.declared_amount, 0)
           END AS verified_amount,
           p.proofs
    FROM DECLARED_INCOME d
    LEFT JOIN proof_by_slot p
      ON p.application_id = d.application_id AND p.matched_slot = d.guardian_slot
)
SELECT a.application_id,
       a.declared_net_income,
       a.declared_total_expenses,
       IFF(COUNT_IF(s.amount_basis IN ('CONSTANCIA_LIQUIDO', 'DECLARADO')) > 0,
           SUM(s.verified_amount), a.declared_net_income)               AS verified_income,
       IFF(COUNT_IF(s.amount_basis IN ('CONSTANCIA_LIQUIDO', 'DECLARADO')) > 0,
           'POR_FUENTE', 'NETO_FORMULARIO')                              AS method,
       ARRAY_AGG(OBJECT_CONSTRUCT('id', s.declared_income_id, 'source', s.income_source,
                                  'relationship', s.relationship, 'basis', s.amount_basis,
                                  'amount', s.verified_amount, 'proofs', s.proofs)) AS detail,
       ANY_VALUE(u.unmatched_proofs) AS unmatched_proofs
FROM SCHOLARSHIP_APPLICATIONS a
LEFT JOIN sources s ON s.application_id = a.application_id
LEFT JOIN (SELECT application_id, ARRAY_AGG(source_file_path) AS unmatched_proofs
           FROM INCOME_PROOF_MATCHES WHERE matched_slot IS NULL GROUP BY application_id) u
  ON u.application_id = a.application_id
GROUP BY a.application_id, a.declared_net_income, a.declared_total_expenses;

------------------------------------------------------------------------------
-- 7. Verificación de boletas contra el formulario (sin IA)
------------------------------------------------------------------------------
-- Una fila por estudiante. check_code:
--   OK                        la boleta coincide con el grado del año anterior (grade_prior_year)
--   BOLETA_FALTANTE           no hay boleta asignada al estudiante
--   BOLETA_GRADO_NO_COINCIDE  el grado de la boleta (p. ej. 9M) no es el grado del año anterior del formulario
--   BOLETA_NUEVO_INGRESO_COLEGIO_PROPIO  es nuevo ingreso pero la boleta la emitió la propia
--                             institución (debería ser de su colegio anterior)
--   BOLETA_SIN_ASIGNAR        hay boleta en la solicitud pero no se pudo asignar a un estudiante
-- El triaje convierte cualquier código distinto de OK en una alerta de AGENT_REVIEW_QUEUE.
CREATE OR REPLACE VIEW REPORT_CARD_CHECKS AS
WITH cards AS (
    SELECT application_id, student_id, source_file_path,
           ANY_VALUE(card_grade_section) AS card_grade_section,
           ANY_VALUE(academic_year)      AS academic_year,
           ANY_VALUE(evidence)           AS evidence,
           TRY_TO_NUMBER(REGEXP_SUBSTR(ANY_VALUE(card_grade_section), '[0-9]+')) AS card_grade_number
    FROM ACADEMIC_RECORDS
    GROUP BY application_id, student_id, source_file_path
),
issuer AS (
    -- ¿La boleta la emitió la misma institución? (encabezado de la pág. 1)
    SELECT p.file_path,
           p.content ILIKE '%EXTERNADO DE SAN JOS%' AS issued_by_institution
    FROM RAW_PARSED_PAGES p
    WHERE p.page_number = 1
)
SELECT s.application_id, s.student_id, s.full_name,
       s.grade_level AS grade_next_year, s.prior_grade_level AS grade_prior_year, a.is_new_student,
       c.source_file_path AS report_card_file, c.card_grade_section, c.academic_year, c.evidence,
       TRY_TO_NUMBER(REGEXP_SUBSTR(s.prior_grade_level, '[0-9]+')) AS form_grade_prior_year_number,
       c.card_grade_number,
       i.issued_by_institution,
       CASE
           WHEN c.source_file_path IS NULL THEN 'BOLETA_FALTANTE'
           WHEN a.is_new_student AND i.issued_by_institution THEN 'BOLETA_NUEVO_INGRESO_COLEGIO_PROPIO'
           WHEN c.card_grade_number IS NOT NULL
            AND TRY_TO_NUMBER(REGEXP_SUBSTR(s.prior_grade_level, '[0-9]+')) IS NOT NULL
            AND c.card_grade_number <> TRY_TO_NUMBER(REGEXP_SUBSTR(s.prior_grade_level, '[0-9]+'))
               THEN 'BOLETA_GRADO_NO_COINCIDE'
           ELSE 'OK'
       END AS check_code,
       CASE
           WHEN c.source_file_path IS NULL THEN
               'No se adjuntó boleta para ' || COALESCE(s.full_name, s.student_id)
           WHEN a.is_new_student AND i.issued_by_institution THEN
               'Estudiante de nuevo ingreso con boleta emitida por la propia institución (grado ' ||
               c.card_grade_section || '); se espera la boleta de su colegio anterior (' ||
               COALESCE(s.prior_grade_level, '?') || ' en ' || (a.scholarship_year - 1)::STRING || ')'
           WHEN c.card_grade_number <> TRY_TO_NUMBER(REGEXP_SUBSTR(s.prior_grade_level, '[0-9]+')) THEN
               'La boleta es de ' || c.card_grade_section || ' pero el formulario indica ' ||
               s.prior_grade_level || ' en ' || (a.scholarship_year - 1)::STRING
       END AS check_message
FROM STUDENTS s
JOIN SCHOLARSHIP_APPLICATIONS a ON a.application_id = s.application_id
LEFT JOIN cards c ON c.student_id = s.student_id
LEFT JOIN issuer i ON i.file_path = c.source_file_path
UNION ALL
-- Boletas que no se pudieron asignar a ningún estudiante.
SELECT c.application_id, NULL, NULL, NULL, NULL, NULL,
       c.source_file_path, c.card_grade_section, c.academic_year, c.evidence,
       NULL, c.card_grade_number, NULL,
       'BOLETA_SIN_ASIGNAR',
       'La boleta ' || SPLIT_PART(c.source_file_path, '/', 2) || ' no se pudo asignar a un estudiante de la solicitud'
FROM cards c
WHERE c.student_id IS NULL;

------------------------------------------------------------------------------
-- 8. Verificación de recibos de servicios obligatorios (sin IA)
------------------------------------------------------------------------------
-- Una fila por solicitud y servicio obligatorio (REQUIRED_UTILITY_SERVICES). check_code:
--   OK                      hay al menos un recibo de ese servicio
--   RECIBO_<SERVICIO>_FALTANTE  no se adjuntó (p. ej. RECIBO_AGUA_FALTANTE)
-- Los recibos solo prueban la entrega; monto y período son informativos.
-- El triaje convierte cualquier código distinto de OK en una alerta de AGENT_REVIEW_QUEUE.
CREATE OR REPLACE VIEW UTILITY_BILL_CHECKS AS
SELECT a.application_id, a.institution_id, r.service_type,
       COUNT(b.source_file_path) AS bills_found,
       LISTAGG(b.source_file_path, ', ') AS source_file_path,
       SUM(b.amount_due)                 AS amount_due,
       LISTAGG(b.billing_period, ' | ')  AS billing_period,
       IFF(COUNT(b.source_file_path) > 0, 'OK',
           'RECIBO_' || UPPER(r.service_type) || '_FALTANTE') AS check_code,
       IFF(COUNT(b.source_file_path) > 0, NULL,
           'No se encontró recibo de ' || r.service_type || ' en la solicitud') AS check_message
FROM SCHOLARSHIP_APPLICATIONS a
JOIN REQUIRED_UTILITY_SERVICES r
  ON r.institution_id = a.institution_id AND r.required
LEFT JOIN UTILITY_BILLS b
  ON b.application_id = a.application_id AND b.service_type = r.service_type
GROUP BY a.application_id, a.institution_id, r.service_type;
