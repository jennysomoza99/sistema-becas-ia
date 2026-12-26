USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Paso 4: configuración de extracción por institución y tipo de documento.
-- Patrón metric_catalog del lab 1: las preguntas viven en una tabla, no en el SQL.
-- El paso 05 hace JOIN con esta tabla y pasa response_format a AI_EXTRACT.
-- Para cambiar un prompt: inserta una NUEVA versión y desactiva la anterior;
-- cada corrida guarda en EXTRACTION_RUNS qué versión usó.
--
-- Convenciones de todos los prompts:
--   * Valores como TEXTO tal cual están escritos ("$1630.-"); SQL los normaliza.
--   * NOT_FOUND si el dato no aparece. Nunca inferir.
--   * Campos *_evidence: "Página N: <cita textual>", usando el marcador [Página N]
--     del texto. Así el agente puede citar la página.

CREATE TABLE IF NOT EXISTS DOC_TYPE_CONFIG (
    institution_id   VARCHAR(30),
    form_template_id VARCHAR(50),
    doc_type         VARCHAR(50),
    version          INT,
    active           BOOLEAN,
    ai_function      VARCHAR(30),
    response_format  VARIANT,
    page_hints       VARIANT,     -- documentación: en qué página suele estar cada sección
    notes            STRING,
    created_at       TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
    -- A qué documentos YA extraídos (con otra versión) se aplica esta versión al activarla:
    --   NEW_ONLY      solo documentos nuevos, con MD5 nuevo o con error. Lo ya extraído se conserva.
    --   ACTIVE_CYCLE  además, re-extrae las solicitudes del ciclo activo que NO estén cerradas
    --                 (TRIAGE_DECISIONS.is_closed). Ciclo activo = MAX(scholarship_year) de COVERAGE_RULES.
    --   ALL           re-extrae todo el histórico (solo para evaluación; ignora ciclo y cierre).
    reextract_scope  VARCHAR(20) DEFAULT 'NEW_ONLY'
);
-- Sin DEFAULT: con IF NOT EXISTS + DEFAULT, Snowflake falla si la columna ya existe.
ALTER TABLE DOC_TYPE_CONFIG ADD COLUMN IF NOT EXISTS reextract_scope VARCHAR(20);

-- Equivalencia de materias de la boleta -> materias canónicas del programa.
CREATE TABLE IF NOT EXISTS SUBJECT_MAPPING (
    institution_id    VARCHAR(30),
    source_pattern    STRING,      -- patrón ILIKE sobre el nombre en la boleta
    canonical_subject STRING,
    priority          INT DEFAULT 10   -- si varios patrones coinciden, gana el menor
);
-- Sin DEFAULT (ver nota en DOC_TYPE_CONFIG); el MERGE siguiente asigna la prioridad.
ALTER TABLE SUBJECT_MAPPING ADD COLUMN IF NOT EXISTS priority INT;

MERGE INTO SUBJECT_MAPPING t
USING (
    SELECT column1 AS institution_id, column2 AS source_pattern, column3 AS canonical_subject,
           column4 AS priority
    FROM VALUES
      ('EXTERNADO_SJ', '%LENGUA%',      'Lenguaje',    10),
      ('EXTERNADO_SJ', '%MATEM%',       'Matemáticas', 10),
      ('EXTERNADO_SJ', '%CIUDADAN%',    'Sociales',    10),  -- "CV Ciudadanía y Valores"
      ('EXTERNADO_SJ', '%SOCIAL%',      'Sociales',     1),  -- "Estudios Sociales" (escuelas públicas); gana sobre %CIENCIA% en "Ciencias Sociales"
      ('EXTERNADO_SJ', '%CIENCIA%',     'Ciencias',    10),  -- "CN Ciencia y Tecnología", "Ciencia, Salud y Medio Ambiente"
      ('EXTERNADO_SJ', '%INGL%',        'Inglés',      10)
) s ON t.institution_id = s.institution_id AND t.source_pattern = s.source_pattern
WHEN MATCHED THEN UPDATE SET canonical_subject = s.canonical_subject, priority = s.priority
WHEN NOT MATCHED THEN INSERT (institution_id, source_pattern, canonical_subject, priority)
    VALUES (s.institution_id, s.source_pattern, s.canonical_subject, s.priority);

-- Servicios básicos cuyo recibo es obligatorio por institución.
-- Los que no aparecen (internet, teléfono) son opcionales y nunca generan alerta.
CREATE TABLE IF NOT EXISTS REQUIRED_UTILITY_SERVICES (
    institution_id VARCHAR(30),
    service_type   VARCHAR(20),   -- mismo valor que UTILITY_BILLS.service_type
    required       BOOLEAN DEFAULT TRUE
);

MERGE INTO REQUIRED_UTILITY_SERVICES t
USING (
    SELECT column1 AS institution_id, column2 AS service_type, column3 AS required
    FROM VALUES
      ('EXTERNADO_SJ', 'luz',  TRUE),
      ('EXTERNADO_SJ', 'agua', TRUE)
) s ON t.institution_id = s.institution_id AND t.service_type = s.service_type
WHEN MATCHED THEN UPDATE SET required = s.required
WHEN NOT MATCHED THEN INSERT (institution_id, service_type, required)
    VALUES (s.institution_id, s.service_type, s.required);

------------------------------------------------------------------------------
-- Versión 1 de los prompts del Externado de San José
------------------------------------------------------------------------------
MERGE INTO DOC_TYPE_CONFIG t
USING (
    -- 1. Formulario socioeconómico
    SELECT 'EXTERNADO_SJ' AS institution_id, 'EXTERNADO_SJ_FORM' AS form_template_id,
           'formulario_socioeconomico' AS doc_type, 1 AS version, TRUE AS active,
           'AI_EXTRACT' AS ai_function,
           PARSE_JSON($${
  "schema": {
    "type": "object",
    "properties": {
      "form_number":         {"type": "string", "description": "Número del cuestionario en la portada, junto a 'No.'. Solo el número."},
      "scholarship_year":    {"type": "string", "description": "Año del cuestionario en la portada (ciclo al que aplican), 4 dígitos."},
      "submission_deadline": {"type": "string", "description": "Fecha límite de entrega de la portada en formato YYYY-MM-DD. NOT_FOUND si no aparece."},
      "is_new_student":      {"type": "string", "description": "SI si en la portada aparece 'Nuevo ingreso'; de lo contrario NO."},

      "students": {
        "type": "object",
        "description": "PRIMERA tabla de estudiantes, con columnas 'Nombres', 'Grado que cursará en 2027' y 'Cuota actual'. Solo filas con nombre o grado. NO uses la tabla 'Grado que cursó en el año 2026'.",
        "column_ordering": ["student_name", "grade_next_year", "current_fee_raw"],
        "properties": {
          "student_name":    {"type": "array", "description": "Nombre del estudiante"},
          "grade_next_year": {"type": "array", "description": "Grado que cursará en 2027, tal como está escrito"},
          "current_fee_raw": {"type": "array", "description": "Cuota actual tal como está escrita"}
        }
      },
      "students_evidence": {"type": "string", "description": "Página N: cita de las filas de la tabla 'Grado que cursará en 2027'."},

      "prior_grades": {
        "type": "object",
        "description": "Tabla de DATOS DEL ESTUDIANTE con la columna 'Grado que cursó en el año 2026'. Solo se usa para verificar que la boleta adjunta corresponda.",
        "column_ordering": ["student_name", "grade_prior_year"],
        "properties": {
          "student_name":     {"type": "array", "description": "Nombre del estudiante"},
          "grade_prior_year": {"type": "array", "description": "Grado que cursó en 2026"}
        }
      },

      "father_status":           {"type": "string", "description": "Sección DATOS DEL PADRE: 'fallecido' si dice fallecido, 'ausente' si indica que no vive con la familia o no aporta, 'presente' si hay datos, NOT_FOUND si la sección está vacía."},
      "father_gross_salary_raw": {"type": "string", "description": "Sección DATOS DEL PADRE, respuesta a '¿Cuál es su salario sin descuentos?' tal como está escrita (es el salario BRUTO). NOT_FOUND si está vacía."},
      "father_employment_type":  {"type": "string", "description": "Sección DATOS DEL PADRE: formal (empleado con patrono), informal (ingresos variables o sin patrono), negocio_propio, desempleado, fallecido o NOT_FOUND."},
      "father_evidence":         {"type": "string", "description": "Página N: cita textual de la sección DATOS DEL PADRE sobre su estado, empleo y salario."},

      "mother_status":           {"type": "string", "description": "Sección DATOS DE LA MADRE: 'fallecida', 'ausente', 'presente' o NOT_FOUND, con el mismo criterio que para el padre."},
      "mother_gross_salary_raw": {"type": "string", "description": "Sección DATOS DE LA MADRE, respuesta a '¿Cuál es su salario sin descuentos?' tal como está escrita (salario BRUTO). NOT_FOUND si está vacía."},
      "mother_employment_type":  {"type": "string", "description": "Sección DATOS DE LA MADRE: formal, informal, negocio_propio, desempleado, fallecida o NOT_FOUND."},
      "mother_evidence":         {"type": "string", "description": "Página N: cita textual de la sección DATOS DE LA MADRE sobre su estado, empleo y salario."},

      "declared_total_income_raw": {"type": "string", "description": "Respuesta a '¿Cuál es el ingreso total mensual del grupo familiar?' tal como está escrita. NOT_FOUND si está vacía."},
      "family_net_income_raw":     {"type": "string", "description": "Cuadro de ingresos y egresos, fila 'Ingreso familiar Neto' (ingreso CON descuentos), tal como está escrito. NOT_FOUND si está vacía."},
      "total_expenses_raw":        {"type": "string", "description": "Cuadro de ingresos y egresos, fila 'Total, de egresos', tal como está escrito. NOT_FOUND si está vacía."},
      "balance_raw":               {"type": "string", "description": "Cuadro de ingresos y egresos, fila 'Saldo (ingreso neto menos total de egresos)', tal como está escrito. NOT_FOUND si está vacía."},
      "income_table_evidence":     {"type": "string", "description": "Página N: cita textual de las filas 'Ingreso familiar Neto', 'Total, de egresos' y 'Saldo' del cuadro de ingresos y egresos."},

      "family_notes": {"type": "string", "description": "Página N: cita textual de cualquier nota sobre fallecimiento, abandono, desempleo, enfermedad o remesas. NOT_FOUND si no hay."}
    }
  }
}$$) AS response_format,
           PARSE_JSON('{"students": 3, "prior_grades": 4, "father": 5, "mother": 6, "family": 7, "income_table": 8}') AS page_hints,
           'v1: bruto por padre/madre (págs. 5-6) separado del neto familiar (pág. 8); hermanos desde la primera tabla (pág. 3).' AS notes

    UNION ALL
    -- 2. Constancia de ingresos (una persona por constancia)
    SELECT 'EXTERNADO_SJ', 'EXTERNADO_SJ_FORM', 'constancia_ingresos', 1, TRUE, 'AI_EXTRACT',
           PARSE_JSON($${
  "schema": {
    "type": "object",
    "properties": {
      "employee_name":        {"type": "string", "description": "Nombre de la persona a quien se refiere la constancia. NOT_FOUND si está tachado o en blanco."},
      "employee_gender_hint": {"type": "string", "description": "'masculino' si dice Señor/Licenciado/el, 'femenino' si dice Señora/Licenciada/la, NOT_FOUND si no se distingue."},
      "employer":             {"type": "string", "description": "Nombre de la empresa o institución que emite la constancia."},
      "job_title":            {"type": "string", "description": "Cargo que desempeña."},
      "employment_start":     {"type": "string", "description": "Fecha desde la que trabaja, YYYY-MM-DD si es posible. NOT_FOUND si no aparece."},
      "gross_salary_raw":     {"type": "string", "description": "Salario o ingreso mensual ANTES de descuentos (sueldo base, ingreso mensual o total de ingreso promedio), tal como está escrito."},
      "total_deductions_raw": {"type": "string", "description": "Total de descuentos (ISSS, AFP, renta, préstamos), tal como está escrito. NOT_FOUND si no aparece."},
      "net_salary_raw":       {"type": "string", "description": "Salario LÍQUIDO después de descuentos: la línea 'Total a pagar', 'Líquido a recibir' o equivalente, tal como está escrita. NOT_FOUND si la constancia no la indica. NO es el salario bruto."},
      "net_salary_evidence":  {"type": "string", "description": "Página N: cita textual de la línea del salario líquido y de la línea del bruto."}
    }
  }
}$$),
           PARSE_JSON('{"all": 1}'),
           'v1: el verificado usa net_salary (líquido). Si falta, el paso 06 lo marca para revisión.'

    UNION ALL
    -- 3. Boleta de notas (una por estudiante)
    SELECT 'EXTERNADO_SJ', 'EXTERNADO_SJ_FORM', 'boleta_notas', 1, TRUE, 'AI_EXTRACT',
           PARSE_JSON($${
  "schema": {
    "type": "object",
    "properties": {
      "student_name":   {"type": "string", "description": "Nombre del estudiante en la boleta. NOT_FOUND si no aparece."},
      "grade_section":  {"type": "string", "description": "Grado y sección que aparece en la boleta (por ejemplo '9M'), tal como está escrito."},
      "school_year":    {"type": "string", "description": "Año lectivo de la boleta, 4 dígitos. NOT_FOUND si no aparece."},
      "school_name":    {"type": "string", "description": "Nombre del centro educativo que emite la boleta."},
      "grades": {
        "type": "object",
        "description": "Tabla de calificaciones: una fila por asignatura con las notas de cada trimestre y la nota final.",
        "column_ordering": ["subject_name", "term_1", "term_2", "term_3", "final_grade"],
        "properties": {
          "subject_name": {"type": "array", "description": "Nombre completo de la asignatura, incluido su código si aparece (por ejemplo 'CV Ciudadanía y Valores')"},
          "term_1":       {"type": "array", "description": "Nota del trimestre I"},
          "term_2":       {"type": "array", "description": "Nota del trimestre II"},
          "term_3":       {"type": "array", "description": "Nota del trimestre III"},
          "final_grade":  {"type": "array", "description": "Nota final (N.F.)"}
        }
      },
      "grades_evidence": {"type": "string", "description": "Página N: cita del encabezado de la boleta (nombre, grado y año)."}
    }
  }
}$$),
           PARSE_JSON('{"all": 1}'),
           'v1: materias canónicas vía SUBJECT_MAPPING; grado/año se comparan con prior_grades del formulario.'

    UNION ALL
    -- 4. Recibo de servicio (luz, agua, internet, teléfono)
    SELECT 'EXTERNADO_SJ', 'EXTERNADO_SJ_FORM', 'recibo_servicio', 1, TRUE, 'AI_EXTRACT',
           PARSE_JSON($${
  "schema": {
    "type": "object",
    "properties": {
      "service_type":   {"type": "string", "description": "Tipo de servicio: luz, agua, internet, telefono u otro."},
      "provider":       {"type": "string", "description": "Empresa que emite el recibo."},
      "account_holder": {"type": "string", "description": "Nombre del titular del servicio. NOT_FOUND si no aparece."},
      "service_address":{"type": "string", "description": "Dirección del servicio tal como aparece."},
      "billing_period": {"type": "string", "description": "Mes o periodo facturado, tal como aparece."},
      "amount_due_raw": {"type": "string", "description": "Total a pagar del periodo, tal como está escrito. NO el saldo anterior ni la mora."},
      "amount_evidence":{"type": "string", "description": "Página N: cita textual de la línea del total a pagar."}
    }
  }
}$$),
           PARSE_JSON('{"all": 1}'),
           'v1: los recibos solo prueban la entrega de luz y agua (REQUIRED_UTILITY_SERVICES); el monto es informativo.'
) s
ON  t.institution_id = s.institution_id
AND t.doc_type       = s.doc_type
AND t.version        = s.version
WHEN MATCHED THEN UPDATE SET
    form_template_id = s.form_template_id, active = s.active, ai_function = s.ai_function,
    response_format = s.response_format, page_hints = s.page_hints, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, page_hints, notes)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, s.active, s.ai_function,
            s.response_format, s.page_hints, s.notes);

------------------------------------------------------------------------------
-- Versión 2 del formulario socioeconómico (2026-12-24)
------------------------------------------------------------------------------
-- Cambios respecto a v1:
--   * Las hojas "Datos del padre" (pág. 5) y "Datos de la madre" (pág. 6) son
--     RESPONSABLE 1 y RESPONSABLE 2: quien las llena puede ser abuelo/a, tío/a,
--     hermano/a mayor o tutor. Se extrae nombre, parentesco, empleador y puesto
--     para asignar constancias por nombre/empleador/puesto (no por género).
--   * Aportes de hermanos (final de pág. 7) y remesas (inicio de pág. 8).
-- Al activarla, SP_EXTRACT_DOCUMENTS vuelve a extraer SOLO los formularios.
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT 'EXTERNADO_SJ' AS institution_id, 'EXTERNADO_SJ_FORM' AS form_template_id,
           'formulario_socioeconomico' AS doc_type, 2 AS version, TRUE AS active,
           'AI_EXTRACT' AS ai_function,
           PARSE_JSON($${
  "schema": {
    "type": "object",
    "properties": {
      "form_number":         {"type": "string", "description": "Número del cuestionario en la portada, junto a 'No.'. Solo el número."},
      "scholarship_year":    {"type": "string", "description": "Año del cuestionario en la portada (ciclo al que aplican), 4 dígitos."},
      "submission_deadline": {"type": "string", "description": "Fecha límite de entrega de la portada en formato YYYY-MM-DD. NOT_FOUND si no aparece."},
      "is_new_student":      {"type": "string", "description": "SI si en la portada aparece 'Nuevo ingreso'; de lo contrario NO."},

      "students": {
        "type": "object",
        "description": "PRIMERA tabla de estudiantes, con columnas 'Nombres', 'Grado que cursará en 2027' y 'Cuota actual'. Solo filas con nombre o grado. NO uses la tabla 'Grado que cursó en el año 2026'.",
        "column_ordering": ["student_name", "grade_next_year", "current_fee_raw"],
        "properties": {
          "student_name":    {"type": "array", "description": "Nombre del estudiante"},
          "grade_next_year": {"type": "array", "description": "Grado que cursará en 2027, tal como está escrito"},
          "current_fee_raw": {"type": "array", "description": "Cuota actual tal como está escrita"}
        }
      },
      "students_evidence": {"type": "string", "description": "Página N: cita de las filas de la tabla 'Grado que cursará en 2027'."},

      "prior_grades": {
        "type": "object",
        "description": "Tabla de DATOS DEL ESTUDIANTE con la columna 'Grado que cursó en el año 2026'. Solo se usa para verificar que la boleta adjunta corresponda.",
        "column_ordering": ["student_name", "grade_prior_year"],
        "properties": {
          "student_name":     {"type": "array", "description": "Nombre del estudiante"},
          "grade_prior_year": {"type": "array", "description": "Grado que cursó en 2026"}
        }
      },

      "guardian_1_name":            {"type": "string", "description": "Sección titulada DATOS DEL PADRE (responsable 1): nombre y apellidos escritos. NOT_FOUND si están vacíos o solo dice 'Fallecido'."},
      "guardian_1_relationship":    {"type": "string", "description": "Sección DATOS DEL PADRE: parentesco con el estudiante de quien llenó la sección: padre, madre, abuelo, abuela, tio, tia, hermano, hermana, tutor u otro. Usa 'padre' si no se indica otro parentesco y hay datos. NOT_FOUND si la sección está vacía."},
      "guardian_1_status":          {"type": "string", "description": "Sección DATOS DEL PADRE: 'fallecido' si dice fallecido, 'ausente' si no vive con la familia o no aporta, 'presente' si hay datos, NOT_FOUND si está vacía."},
      "guardian_1_employer":        {"type": "string", "description": "Sección DATOS DEL PADRE: respuesta a '¿Dónde trabaja?' tal como está escrita. NOT_FOUND si está vacía."},
      "guardian_1_job_title":       {"type": "string", "description": "Sección DATOS DEL PADRE: respuesta a '¿Qué puesto desempeña?' o profesión. NOT_FOUND si está vacía."},
      "guardian_1_employment_type": {"type": "string", "description": "Sección DATOS DEL PADRE: formal (empleado con patrono), informal (ingresos variables o sin patrono), negocio_propio, desempleado, fallecido o NOT_FOUND."},
      "guardian_1_gross_salary_raw":{"type": "string", "description": "Sección DATOS DEL PADRE: respuesta a '¿Cuál es su salario sin descuentos?' tal como está escrita (salario BRUTO). NOT_FOUND si está vacía."},
      "guardian_1_evidence":        {"type": "string", "description": "Página N: cita textual de la sección DATOS DEL PADRE sobre nombre, empleo, puesto y salario. Siempre inicia con 'Página N:'."},

      "guardian_2_name":            {"type": "string", "description": "Sección titulada DATOS DE LA MADRE (responsable 2): nombre y apellidos escritos. NOT_FOUND si están vacíos o solo dice 'Fallecida'."},
      "guardian_2_relationship":    {"type": "string", "description": "Sección DATOS DE LA MADRE: parentesco con el estudiante de quien llenó la sección: madre, padre, abuela, abuelo, tia, tio, hermana, hermano, tutor u otro. Usa 'madre' si no se indica otro parentesco y hay datos. NOT_FOUND si la sección está vacía."},
      "guardian_2_status":          {"type": "string", "description": "Sección DATOS DE LA MADRE: 'fallecido' si dice fallecida, 'ausente' si no vive con la familia o no aporta, 'presente' si hay datos, NOT_FOUND si está vacía."},
      "guardian_2_employer":        {"type": "string", "description": "Sección DATOS DE LA MADRE: respuesta a '¿Dónde trabaja?' tal como está escrita. NOT_FOUND si está vacía."},
      "guardian_2_job_title":       {"type": "string", "description": "Sección DATOS DE LA MADRE: respuesta a '¿Qué puesto desempeña?' o profesión. NOT_FOUND si está vacía."},
      "guardian_2_employment_type": {"type": "string", "description": "Sección DATOS DE LA MADRE: formal, informal, negocio_propio, desempleado, fallecido o NOT_FOUND."},
      "guardian_2_gross_salary_raw":{"type": "string", "description": "Sección DATOS DE LA MADRE: respuesta a '¿Cuál es su salario sin descuentos?' tal como está escrita (salario BRUTO). NOT_FOUND si está vacía."},
      "guardian_2_evidence":        {"type": "string", "description": "Página N: cita textual de la sección DATOS DE LA MADRE sobre nombre, empleo, puesto y salario. Siempre inicia con 'Página N:'."},

      "sibling_contributions": {
        "type": "object",
        "description": "Final de la sección DATOS DE LA FAMILIA: respuesta a 'Si alguno de sus hermanos o hermanas trabajan, mencione dónde y el aporte económico que dan a la familia'. Una fila por hermano que aporta. Vacío si no hay respuesta.",
        "column_ordering": ["contributor_name", "workplace", "contribution_raw"],
        "properties": {
          "contributor_name": {"type": "array", "description": "Nombre o parentesco del hermano/hermana que aporta"},
          "workplace":        {"type": "array", "description": "Dónde trabaja"},
          "contribution_raw": {"type": "array", "description": "Aporte económico mensual tal como está escrito"}
        }
      },
      "sibling_contributions_evidence": {"type": "string", "description": "Página N: cita textual de la respuesta sobre hermanos que trabajan. NOT_FOUND si está vacía."},

      "receives_remittance":     {"type": "string", "description": "Respuesta a '¿Envían alguna ayuda a su familia?' (familiar en el extranjero): SI, NO o NOT_FOUND si está vacía."},
      "remittance_relationship": {"type": "string", "description": "Respuesta a '¿Qué parentesco tiene?' del familiar en el extranjero. NOT_FOUND si está vacía."},
      "remittance_amount_raw":   {"type": "string", "description": "Respuesta a '¿con cuánto ayudan mensualmente?' tal como está escrita. NOT_FOUND si está vacía o solo tiene puntos."},
      "remittance_evidence":     {"type": "string", "description": "Página N: cita textual de las preguntas sobre familiar en Estados Unidos y ayuda mensual."},

      "declared_total_income_raw": {"type": "string", "description": "Respuesta a '¿Cuál es el ingreso total mensual del grupo familiar?' tal como está escrita. NOT_FOUND si está vacía."},
      "family_net_income_raw":     {"type": "string", "description": "Cuadro de ingresos y egresos, fila 'Ingreso familiar Neto' (ingreso CON descuentos), tal como está escrito. NOT_FOUND si está vacía."},
      "total_expenses_raw":        {"type": "string", "description": "Cuadro de ingresos y egresos, fila 'Total, de egresos', tal como está escrito. NOT_FOUND si está vacía."},
      "balance_raw":               {"type": "string", "description": "Cuadro de ingresos y egresos, fila 'Saldo (ingreso neto menos total de egresos)', tal como está escrito. NOT_FOUND si está vacía."},
      "income_table_evidence":     {"type": "string", "description": "Página N: cita textual de las filas 'Ingreso familiar Neto', 'Total, de egresos' y 'Saldo' del cuadro de ingresos y egresos."},

      "family_notes": {"type": "string", "description": "Página N: cita textual de cualquier nota sobre fallecimiento, abandono, desempleo o enfermedad. NOT_FOUND si no hay."}
    }
  }
}$$) AS response_format,
           PARSE_JSON('{"students": 3, "prior_grades": 4, "guardian_1": 5, "guardian_2": 6, "family_and_siblings": 7, "remittances_and_income_table": 8}') AS page_hints,
           'v2: responsables 1/2 con nombre, parentesco, empleador y puesto; aportes de hermanos (pág. 7); remesas (pág. 8).' AS notes
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET
    form_template_id = s.form_template_id, active = s.active, ai_function = s.ai_function,
    response_format = s.response_format, page_hints = s.page_hints, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, page_hints, notes)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, s.active, s.ai_function,
            s.response_format, s.page_hints, s.notes);

-- La v1 queda como historial (los resultados que produjo siguen en RAW_EXTRACTION_RESULTS).
UPDATE DOC_TYPE_CONFIG SET active = FALSE
WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'formulario_socioeconomico' AND version = 1;

------------------------------------------------------------------------------
-- Versión 3 del formulario socioeconómico (2026-12-24): prompts sin año
------------------------------------------------------------------------------
-- Mismo esquema y claves que v2; solo cambia el texto: "Grado que cursará en 2027"
-- -> "el año del ciclo", para que la plantilla sirva en 2028, 2029... sin editarla.
-- reextract_scope = NEW_ONLY: NO vuelve a extraer los formularios ya extraídos con v2
-- (costo 0 hoy); se usa con los formularios nuevos.
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT institution_id, form_template_id, doc_type, 3 AS version, ai_function,
           PARSE_JSON(
               REPLACE(REPLACE(REPLACE(REPLACE(response_format::STRING,
                   'Grado que cursará en 2027, tal como',
                   'Grado que cursará en el año del ciclo (columna \'Grado que cursará en ...\'), tal como'),
                   '\'Grado que cursará en 2027\'',
                   '\'Grado que cursará en ...\' (año del ciclo)'),
                   '\'Grado que cursó en el año 2026\'',
                   '\'Grado que cursó en el año ...\' (año anterior al ciclo)'),
                   'Grado que cursó en 2026',
                   'Grado que cursó el año anterior al ciclo')) AS response_format,
           page_hints,
           'v3: igual que v2, sin años fijos en los prompts.' AS notes
    FROM DOC_TYPE_CONFIG
    WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'formulario_socioeconomico' AND version = 2
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET
    form_template_id = s.form_template_id, ai_function = s.ai_function,
    response_format = s.response_format, page_hints = s.page_hints, notes = s.notes,
    reextract_scope = 'NEW_ONLY'
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, page_hints, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, TRUE, s.ai_function,
            s.response_format, s.page_hints, s.notes, 'NEW_ONLY');

-- Una sola versión activa: v3. v1 y v2 quedan como historial.
UPDATE DOC_TYPE_CONFIG SET active = (version = 3)
WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'formulario_socioeconomico';

-- Versiones anteriores a reextract_scope: se tratan como NEW_ONLY.
UPDATE DOC_TYPE_CONFIG SET reextract_scope = 'NEW_ONLY' WHERE reextract_scope IS NULL;

-- Verificación: v3 ya no menciona años (espera 0).
SELECT REGEXP_COUNT(response_format::STRING, '202[0-9]') AS year_mentions
FROM DOC_TYPE_CONFIG
WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'formulario_socioeconomico' AND version = 3;

------------------------------------------------------------------------------
-- Informe de visita domiciliar (etapa 3), versión 1 (2026-12-26)
------------------------------------------------------------------------------
-- Documento escaneado y escrito a mano (8 págs.). Cada bloque lleva su cita "Página N:".
-- Los gastos se extraen como TABLA y la suma la hace SQL (HOME_VISITS.expenses_total):
-- la IA no suma. Lo usan HOME_VISITS (05b) y las alertas de consistencia (09).
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT 'EXTERNADO_SJ' AS institution_id, 'EXTERNADO_SJ_FORM' AS form_template_id,
           'informe_visita' AS doc_type, 1 AS version, TRUE AS active, 'AI_EXTRACT' AS ai_function,
           PARSE_JSON($${
  "schema": {
    "type": "object",
    "properties": {
      "visit_date":  {"type": "string", "description": "Fecha en que se realizó la visita (sección final o portada), formato YYYY-MM-DD. NOT_FOUND si no aparece."},
      "evaluator":   {"type": "string", "description": "Nombre de la persona que realizó la visita o evaluación (sección final). NOT_FOUND si no aparece."},

      "household_members":  {"type": "string", "description": "Cantidad de personas con nombre en la tabla de personas que viven en la vivienda. Solo el número."},
      "household_evidence": {"type": "string", "description": "Página N: cita de las filas de la tabla de personas que viven en la vivienda."},

      "guardian_1_employment_type": {"type": "string", "description": "Tabla de situación laboral, fila del papá o responsable 1: formal, informal, negocio_propio, desempleado o NOT_FOUND."},
      "guardian_1_net_income_raw":  {"type": "string", "description": "Tabla de situación laboral, fila del papá o responsable 1: ingreso mensual líquido tal como está escrito. NOT_FOUND si está vacío."},
      "guardian_2_employment_type": {"type": "string", "description": "Tabla de situación laboral, fila de la mamá o responsable 2: formal, informal, negocio_propio, desempleado o NOT_FOUND."},
      "guardian_2_net_income_raw":  {"type": "string", "description": "Tabla de situación laboral, fila de la mamá o responsable 2: ingreso mensual líquido tal como está escrito. NOT_FOUND si está vacío."},
      "income_evidence":            {"type": "string", "description": "Página N: cita textual de la tabla de situación laboral (ocupación, tipo de empleo e ingreso líquido)."},

      "expenses": {
        "type": "object",
        "description": "Tabla de gastos del mes: una fila por concepto que tenga un monto escrito mayor que cero. Omite filas vacías o en cero. NO incluyas filas de total.",
        "column_ordering": ["concept", "amount_raw"],
        "properties": {
          "concept":    {"type": "array", "description": "Concepto del gasto"},
          "amount_raw": {"type": "array", "description": "Monto mensual tal como está escrito"}
        }
      },
      "expenses_evidence": {"type": "string", "description": "Página N: cita de la tabla de gastos del mes."},
      "has_debts":         {"type": "string", "description": "Respuesta sobre préstamos o deudas: SI, NO o NOT_FOUND."},

      "habitability":     {"type": "string", "description": "Condición de habitabilidad marcada: Buena, Regular, Hacinamiento o Riesgo. NOT_FOUND si no hay marca."},
      "basic_services":   {"type": "string", "description": "Servicios básicos marcados (agua, luz, sanitario, tren de aseo, internet...), separados por coma."},
      "housing_tenure":   {"type": "string", "description": "Tenencia de la vivienda marcada: Propia, Alquilada, Prestada u Otra."},
      "housing_evidence": {"type": "string", "description": "Página N: cita de la sección de vivienda (tenencia, habitaciones, servicios y habitabilidad)."},

      "income_stability":      {"type": "string", "description": "Estabilidad de los ingresos según el evaluador: Estable, Variable o Muy variable."},
      "evaluator_consistency": {"type": "string", "description": "Consistencia del nivel de vida con los ingresos declarados según el evaluador: Alta, Media o Baja."},
      "evaluator_notes":       {"type": "string", "description": "Página N: cita textual de las observaciones o conclusión del evaluador."}
    }
  }
}$$) AS response_format,
           PARSE_JSON('{"household": 2, "employment": 3, "expenses": 4, "housing": 5, "vulnerability": 6, "evaluator": 8}') AS page_hints,
           'v1: informe de visita; gastos como tabla (la suma la hace SQL).' AS notes
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET
    form_template_id = s.form_template_id, ai_function = s.ai_function,
    response_format = s.response_format, page_hints = s.page_hints, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, page_hints, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, s.active, s.ai_function,
            s.response_format, s.page_hints, s.notes, 'NEW_ONLY');

------------------------------------------------------------------------------
-- Instituciones: datos que cambian de un colegio a otro (no van en el código)
------------------------------------------------------------------------------
--   display_name    nombre que usan los prompts ({institution_name})
--   issuer_pattern  patrón ILIKE del encabezado de una boleta emitida por la propia
--                   institución (pendiente: que REPORT_CARD_CHECKS en 05a lo lea de aquí)
CREATE TABLE IF NOT EXISTS INSTITUTIONS (
    institution_id VARCHAR(30) PRIMARY KEY,
    display_name   VARCHAR(200),
    issuer_pattern VARCHAR(200),
    active         BOOLEAN DEFAULT TRUE
);

MERGE INTO INSTITUTIONS t
USING (
    SELECT 'EXTERNADO_SJ' AS institution_id, 'Colegio Externado de San José' AS display_name,
           '%EXTERNADO DE SAN JOS%' AS issuer_pattern
) s ON t.institution_id = s.institution_id
WHEN MATCHED THEN UPDATE SET display_name = s.display_name, issuer_pattern = s.issuer_pattern
WHEN NOT MATCHED THEN INSERT (institution_id, display_name, issuer_pattern)
    VALUES (s.institution_id, s.display_name, s.issuer_pattern);

------------------------------------------------------------------------------
-- Prompt de justificación (AI_COMPLETE), versión 1. Lo usará SP_JUSTIFY_DECISIONS.
------------------------------------------------------------------------------
-- La IA solo REDACTA: la acción, la etapa y el % ya los decidió SP_DECIDE_TRIAGE.
-- response_format guarda modelo, plantilla y esquema de salida (versionados aquí):
--   {institution_name} <- INSTITUTIONS.display_name
--   {decision}         <- fila de TRIAGE_DECISIONS (acción, reglas, cobertura, alertas)
--   {evidence}         <- fuentes con archivo y, si existe, página
-- SP_EXTRACT_DOCUMENTS ignora esta fila (solo lee ai_function = 'AI_EXTRACT').
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT 'EXTERNADO_SJ' AS institution_id, 'EXTERNADO_SJ_FORM' AS form_template_id,
           'justificacion' AS doc_type, 1 AS version, 'AI_COMPLETE' AS ai_function,
           PARSE_JSON($${
  "model": "claude-sonnet-4-5",
  "max_words": 150,
  "prompt": "Eres asistente del comité de becas de {institution_name}.\nRedacta la justificación de una decisión que YA fue tomada por reglas.\nNO cambies la acción, la etapa ni el porcentaje; no evalúes si la decisión es correcta.\n\nReglas de redacción:\n- Español claro, tono institucional, máximo {max_words} palabras.\n- Explica: (1) qué se decidió, (2) por qué (reglas y alertas determinantes), (3) qué falta o qué sigue.\n- Cita cada dato como [archivo, pág. N] usando SOLO las fuentes del bloque Evidencia; si la fuente no tiene página, cita [archivo]. Si un dato no tiene fuente, no lo menciones.\n- Menciona las excepciones aprobadas y su motivo.\n- Si la cobertura es provisional, dilo explícitamente.\n\nDecisión: {decision}\nEvidencia: {evidence}",
  "output_schema": {
    "type": "object",
    "properties": {
      "accion":        {"type": "string"},
      "cobertura_pct": {"type": "number", "description": "Porcentaje de la decisión; omitir si la decisión no tiene cobertura"},
      "justificacion": {"type": "string"},
      "citas": {
        "type": "array",
        "items": {
          "type": "object",
          "properties": {
            "archivo": {"type": "string"},
            "pagina":  {"type": "number", "description": "Página; omitir si la fuente no tiene página"},
            "dato":    {"type": "string"}
          },
          "required": ["archivo", "dato"]
        }
      }
    },
    "required": ["accion", "justificacion", "citas"]
  }
}$$) AS response_format,
           'v1: justificación con citas; la IA no decide. Controles en SQL: acción y % deben coincidir.' AS notes
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET
    form_template_id = s.form_template_id, ai_function = s.ai_function,
    response_format = s.response_format, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, TRUE, s.ai_function,
            s.response_format, s.notes, 'NEW_ONLY');

-- Versión 2 de la justificación (2026-12-24): misma plantilla + instrucciones para
-- explicar la composición del ingreso verificado y el cálculo de la cobertura.
-- Motivo: en la prueba de APP_023 (v1) el texto atribuyó $666.90 a la constancia y a la
-- pág. 6 (madre declara $400), cuando son $366.90 de constancia + $300 declarados (pág. 5).
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT institution_id, form_template_id, doc_type, 2 AS version, ai_function,
           OBJECT_INSERT(response_format, 'prompt',
               REPLACE(response_format:prompt::STRING,
                   '- Si la cobertura es provisional, dilo explícitamente.',
                   '- Explica el ingreso verificado con su desglose (ingreso_verificado.desglose): cada fuente, su monto y si viene de constancia o es declarado, citando el archivo y la página de esa fuente.\n- Explica la cobertura con calculo_cobertura: saldo = ingreso verificado - egresos; si el saldo menos la reserva no es positivo, la familia necesita el 100 % y se asigna el nivel máximo.\n- Si la cobertura es provisional, dilo explícitamente.'),
               TRUE) AS response_format,
           'v2: + desglose del ingreso verificado y explicación del cálculo de cobertura.' AS notes
    FROM DOC_TYPE_CONFIG
    WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'justificacion' AND version = 1
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET response_format = s.response_format, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, TRUE, s.ai_function,
            s.response_format, s.notes, 'NEW_ONLY');


-- Versión 3 de la justificación (2026-12-24): cobertura_pct OBLIGATORIA; -1 si la
-- decisión no tiene cobertura. Motivo: en la prueba de APP_023 (v2) el modelo omitió el
-- campo opcional y el control de % la rechazó aunque el texto decía 80 %.
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT institution_id, form_template_id, doc_type, 3 AS version, ai_function,
           OBJECT_INSERT(
               OBJECT_INSERT(response_format, 'prompt',
                   REPLACE(response_format:prompt::STRING,
                       '- Si la cobertura es provisional, dilo explícitamente.',
                       '- Si la cobertura es provisional, dilo explícitamente.\n- En el campo cobertura_pct devuelve exactamente el valor cobertura_pct de la decisión; si es nulo, devuelve -1.'),
                   TRUE),
               'output_schema',
               OBJECT_INSERT(
                   OBJECT_INSERT(response_format:output_schema, 'required',
                                 ARRAY_CONSTRUCT('accion', 'cobertura_pct', 'justificacion', 'citas'), TRUE),
                   'properties',
                   OBJECT_INSERT(response_format:output_schema:properties, 'cobertura_pct',
                                 PARSE_JSON('{"type": "number", "description": "cobertura_pct de la decisión; -1 si la decisión no tiene cobertura"}'),
                                 TRUE),
                   TRUE),
               TRUE) AS response_format,
           'v3: v2 + cobertura_pct obligatoria (-1 = sin cobertura).' AS notes
    FROM DOC_TYPE_CONFIG
    WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'justificacion' AND version = 2
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET response_format = s.response_format, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, TRUE, s.ai_function,
            s.response_format, s.notes, 'NEW_ONLY');


-- Versión 4 de la justificación (2026-12-26):
--   * ai_actions: acciones que se justifican con AI_COMPLETE. Las demás usan la plantilla
--     SQL (sin IA, sin costo) con la frase de templates.<acción>.
--   * El texto es una SUGERENCIA para el comité, no una decisión; máximo 200 palabras.
--   * Empieza por la acción sugerida y menciona todas las alertas abiertas.
-- (Desde v5, ai_actions y templates se configuran en TRIAGE_ACTIONS, en 07.)
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT institution_id, form_template_id, doc_type, 4 AS version, ai_function,
           OBJECT_INSERT(OBJECT_INSERT(OBJECT_INSERT(OBJECT_INSERT(response_format,
               'max_words', 200, TRUE),
               'ai_actions', ARRAY_CONSTRUCT('ESCALATE_INCOME_LIMIT', 'ESCALATE_INTERVIEW',
                                             'NOT_ELIGIBLE', 'SUGGEST_SCHOLARSHIP'), TRUE),
               'templates', PARSE_JSON('{
                   "WAIT_INTERVIEW":         "requisitos completos; en espera de la entrevista",
                   "WAIT_HOME_VISIT":        "entrevista completa; en espera de la visita domiciliar",
                   "REQUEST_DOC_CORRECTION": "se solicita corregir documentación",
                   "QUARANTINE_INCOMPLETE":  "documentación incompleta después de la entrevista",
                   "WAIT_COMMITTEE":         "en revisión del comité",
                   "COMMITTEE_REJECTED":     "rechazada por el comité"}'), TRUE),
               'prompt',
               REPLACE(REPLACE(response_format:prompt::STRING,
                   'Redacta la justificación de una decisión que YA fue tomada por reglas.',
                   'Redacta la justificación de una SUGERENCIA para el comité, calculada por reglas. No es una decisión final: usa lenguaje de sugerencia ("se sugiere", "se recomienda") y nunca digas que la beca se asignó o aprobó.'),
                   '- Explica: (1) qué se decidió,',
                   '- Empieza describiendo la acción sugerida.\n- Menciona todas las alertas abiertas.\n- Explica: (1) qué se sugiere,'),
               TRUE) AS response_format,
           'v4: plantilla SQL para acciones intermedias; IA solo en ai_actions; tono de sugerencia; 200 palabras.' AS notes
    FROM DOC_TYPE_CONFIG
    WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'justificacion' AND version = 3
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET response_format = s.response_format, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, TRUE, s.ai_function,
            s.response_format, s.notes, 'NEW_ONLY');


-- Versión 5 de la justificación (2026-12-26): igual a v4 SIN ai_actions ni templates.
-- Qué acciones usan IA y la frase de cada plantilla ahora viven en TRIAGE_ACTIONS (07).
-- No re-redacta nada: solo cambia de dónde se lee la configuración.
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT institution_id, form_template_id, doc_type, 5 AS version, ai_function,
           OBJECT_DELETE(response_format, 'ai_actions', 'templates') AS response_format,
           'v5: v4 sin ai_actions/templates (pasan a TRIAGE_ACTIONS).' AS notes
    FROM DOC_TYPE_CONFIG
    WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'justificacion' AND version = 4
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET response_format = s.response_format, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, TRUE, s.ai_function,
            s.response_format, s.notes, 'NEW_ONLY');


-- Versión 6 de la justificación (2026-12-26): refuerza el largo y las prioridades.
-- Motivo: APP_133 (v4) tuvo 231 palabras (límite 200) y dijo "cuatro alertas altas" (eran 3 + 1 baja).
-- SP_JUSTIFY_DECISIONS rechaza textos con más de max_words palabras.
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT institution_id, form_template_id, doc_type, 6 AS version, ai_function,
           OBJECT_INSERT(response_format, 'prompt',
               REPLACE(response_format:prompt::STRING,
                   '- Menciona todas las alertas abiertas.',
                   '- Menciona todas las alertas abiertas, agrupadas por la prioridad que trae cada una (ALTA, MEDIA, BAJA); no cambies su prioridad ni su número.\n- Límite estricto: {max_words} palabras. Cuenta las palabras antes de responder; si pasas el límite, resume (un texto más largo se rechaza).'),
               TRUE) AS response_format,
           'v6: v5 + límite estricto de palabras y alertas agrupadas por su prioridad.' AS notes
    FROM DOC_TYPE_CONFIG
    WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'justificacion' AND version = 5
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET response_format = s.response_format, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, TRUE, s.ai_function,
            s.response_format, s.notes, 'NEW_ONLY');


-- Versión 7 de la justificación (2026-12-26): la cobertura se explica SOLO con calculo_cobertura.
-- Motivo: en APP_023 (v6) el texto calculó el saldo con los egresos del informe de visita
-- ($493.97) en vez de los declarados ($639.00) y dio una explicación que no corresponde al 80 %.
-- Los datos de la visita y sus alertas se mencionan como hallazgos, nunca para recalcular.
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT institution_id, form_template_id, doc_type, 7 AS version, ai_function,
           OBJECT_INSERT(response_format, 'prompt',
               REPLACE(response_format:prompt::STRING,
                   '- Explica la cobertura con calculo_cobertura:',
                   '- La cobertura ya está calculada: explícala usando ÚNICAMENTE los valores de calculo_cobertura (verified_income, declared_expenses, balance, reserve, surplus, total_monthly_fees, needed_pct), copiados tal cual. No recalcules nada ni uses otros montos (por ejemplo, los egresos o ingresos del informe de visita) para el saldo; esos datos solo se mencionan como hallazgos o alertas.\n- Explica la cobertura con calculo_cobertura:'),
               TRUE) AS response_format,
           'v7: v6 + cobertura explicada solo con calculo_cobertura (sin recalcular con datos de la visita).' AS notes
    FROM DOC_TYPE_CONFIG
    WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'justificacion' AND version = 6
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET response_format = s.response_format, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, TRUE, s.ai_function,
            s.response_format, s.notes, 'NEW_ONLY');


-- Versión 8 de la justificación (2026-12-26): tono de sugerencia también en la etapa final.
-- Motivo: en APP_023 (v7) el texto dijo "se asigna el nivel máximo" y "Esta es una cobertura
-- final", que suena a decisión tomada. cobertura_final = TRUE solo significa que ya no es
-- provisional (completó las 3 etapas); la decisión es del comité.
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT institution_id, form_template_id, doc_type, 8 AS version, ai_function,
           -- forbidden_phrases: SP_JUSTIFY_DECISIONS rechaza el texto si contiene alguna.
           OBJECT_INSERT(OBJECT_INSERT(response_format, 'forbidden_phrases',
               ARRAY_CONSTRUCT('se asigna', 'se otorga', 'se aprueba', 'cobertura final', 'es final'), TRUE),
               'prompt',
               REPLACE(response_format:prompt::STRING,
                   '- Si la cobertura es provisional, dilo explícitamente.',
                   '- Si la cobertura es provisional, dilo explícitamente. Si cobertura_final es verdadera, escribe "cobertura sugerida (definitiva, sujeta a aprobación del comité)"; nunca digas que la cobertura o la beca "se asigna", "se otorga" o "es final".\n- No incluyas códigos internos ni identificadores técnicos (task_id, hashes); nombra las alertas por su descripción.'),
               TRUE) AS response_format,
           'v8: v7 + tono de sugerencia en la etapa final y sin códigos internos.' AS notes
    FROM DOC_TYPE_CONFIG
    WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'justificacion' AND version = 7
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET response_format = s.response_format, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, TRUE, s.ai_function,
            s.response_format, s.notes, 'NEW_ONLY');


-- Versión 9 de la justificación (2026-12-26):
--   * Quita "se asigna el nivel máximo" de la instrucción de cobertura (venía de v2 y el
--     modelo la copiaba): ahora dice "se sugiere el nivel máximo".
--   * Meta de 170 palabras (target_words); el control sigue rechazando más de max_words (200).
-- Motivo: en APP_023 (v8) dos respuestas se rechazaron por "se asigna" y por 201 palabras.
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT institution_id, form_template_id, doc_type, 9 AS version, ai_function,
           OBJECT_INSERT(OBJECT_INSERT(response_format, 'target_words', 170, TRUE), 'prompt',
               REPLACE(REPLACE(response_format:prompt::STRING,
                   'la familia necesita el 100 % y se asigna el nivel máximo.',
                   'la familia necesita el 100 % y se sugiere el nivel máximo.'),
                   '- Límite estricto: {max_words} palabras.',
                   '- Escribe alrededor de {target_words} palabras. Límite estricto: {max_words} palabras.'),
               TRUE) AS response_format,
           'v9: v8 sin "se asigna" en la instrucción de cobertura y meta de 170 palabras.' AS notes
    FROM DOC_TYPE_CONFIG
    WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'justificacion' AND version = 8
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET response_format = s.response_format, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, TRUE, s.ai_function,
            s.response_format, s.notes, 'NEW_ONLY');


-- Versión 10 de la justificación (2026-12-26): las alertas las escribe SQL, no la IA.
-- Motivo: con v8/v9 el texto de APP_023 se pasó de 200 palabras 3 veces (201, 201, 217);
-- el párrafo de alertas ocupaba ~60 palabras. SP_JUSTIFY_DECISIONS agrega alerts_text al
-- final, así que la IA solo redacta sugerencia, ingreso y cobertura (meta 130 palabras).
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT institution_id, form_template_id, doc_type, 10 AS version, ai_function,
           OBJECT_INSERT(OBJECT_INSERT(response_format, 'target_words', 130, TRUE), 'prompt',
               REPLACE(REPLACE(response_format:prompt::STRING,
                   '- Menciona todas las alertas abiertas, agrupadas por la prioridad que trae cada una (ALTA, MEDIA, BAJA); no cambies su prioridad ni su número.',
                   '- NO enumeres las alertas abiertas: el sistema agrega al final un párrafo con todas ellas. Si hay alertas, basta con decir que el comité debe revisarlas.'),
                   '(3) qué falta o qué sigue.',
                   '(3) qué sigue para el comité.'),
               TRUE) AS response_format,
           'v10: v9 sin párrafo de alertas (lo arma SQL) y meta de 130 palabras.' AS notes
    FROM DOC_TYPE_CONFIG
    WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'justificacion' AND version = 9
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET response_format = s.response_format, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, TRUE, s.ai_function,
            s.response_format, s.notes, 'NEW_ONLY');


-- Versión 11 de la justificación (2026-12-26): acciones sin cobertura.
-- Motivo: en APP_133 (ESCALATE_INCOME_LIMIT, coverage_pct vacío) el texto dijo "Esta es una
-- cobertura provisional". Sin cobertura no hay % sugerido; el 100 % es solo la necesidad calculada.
-- no_coverage_phrases: SP_JUSTIFY_DECISIONS las rechaza cuando coverage_pct es NULL.
MERGE INTO DOC_TYPE_CONFIG t
USING (
    SELECT institution_id, form_template_id, doc_type, 11 AS version, ai_function,
           OBJECT_INSERT(OBJECT_INSERT(response_format, 'no_coverage_phrases',
               ARRAY_CONSTRUCT('cobertura sugerida', 'cobertura provisional'), TRUE), 'prompt',
               REPLACE(response_format:prompt::STRING,
                   '- Si la cobertura es provisional, dilo explícitamente.',
                   '- Si cobertura_pct es nulo, la acción NO sugiere ningún porcentaje: no hables de cobertura sugerida ni provisional. Puedes mencionar la necesidad calculada (needed_pct) solo como dato para el comité.\n- Si la cobertura es provisional, dilo explícitamente.'),
               TRUE) AS response_format,
           'v11: v10 + acciones sin cobertura no hablan de cobertura sugerida ni provisional.' AS notes
    FROM DOC_TYPE_CONFIG
    WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'justificacion' AND version = 10
) s
ON  t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET response_format = s.response_format, notes = s.notes
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, TRUE, s.ai_function,
            s.response_format, s.notes, 'NEW_ONLY');

UPDATE DOC_TYPE_CONFIG SET active = (version = 11)
WHERE institution_id = 'EXTERNADO_SJ' AND doc_type = 'justificacion';

------------------------------------------------------------------------------
-- Validación: exactamente UNA versión activa por institución y tipo (espera 0 filas).
------------------------------------------------------------------------------
SELECT institution_id, doc_type, COUNT(*) AS active_versions
FROM DOC_TYPE_CONFIG WHERE active
GROUP BY 1, 2 HAVING COUNT(*) <> 1;

-- Resumen: 4 tipos de documento (AI_EXTRACT) + justificación (AI_COMPLETE).
SELECT institution_id, doc_type, version, active,
       ARRAY_SIZE(OBJECT_KEYS(response_format:schema:properties)) AS fields, notes
FROM DOC_TYPE_CONFIG ORDER BY institution_id, doc_type, version;
