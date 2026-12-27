USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Paso 4: configuración de extracción por institución y tipo de documento.
-- Patrón metric_catalog del lab 1: las preguntas viven en una tabla, no en el SQL.
-- El paso 05 hace JOIN con esta tabla y pasa response_format a AI_EXTRACT.
-- Para cambiar un prompt: agrega una NUEVA versión (version + 1) y desactiva la anterior;
-- cada corrida guarda en RAW_EXTRACTION_RUNS qué versión usó. reextract_scope decide si
-- la versión nueva vuelve a extraer documentos ya procesados (ver DOC_TYPE_CONFIG).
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

-- Equivalencia de materias de la boleta -> materias canónicas del programa.
CREATE TABLE IF NOT EXISTS SUBJECT_MAPPING (
    institution_id    VARCHAR(30),
    source_pattern    STRING,      -- patrón ILIKE sobre el nombre en la boleta
    canonical_subject STRING,
    priority          INT DEFAULT 10   -- si varios patrones coinciden, gana el menor
);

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
-- Prompts vigentes del Externado de San José (una versión activa por tipo)
------------------------------------------------------------------------------
-- AI_EXTRACT: SP_EXTRACT_DOCUMENTS (05b) pasa response_format tal cual.
-- AI_COMPLETE (justificacion): SP_JUSTIFY_DECISIONS (11) lee de response_format el modelo,
--   la plantilla del prompt, el esquema de salida, el límite de palabras y las frases
--   prohibidas. Marcadores de la plantilla:
--     {institution_name} <- INSTITUTIONS.display_name
--     {decision}         <- fila de TRIAGE_DECISIONS (acción, reglas, cobertura)
--     {evidence}         <- fuentes con archivo y página
-- La evolución de cada prompt y el motivo de cada cambio está en docs/prompt_history.md.
MERGE INTO DOC_TYPE_CONFIG t
USING (
    -- formulario_socioeconomico v3 (AI_EXTRACT)
    SELECT 'EXTERNADO_SJ' AS institution_id, 'EXTERNADO_SJ_FORM' AS form_template_id,
           'formulario_socioeconomico' AS doc_type, 3 AS version, 'AI_EXTRACT' AS ai_function,
           PARSE_JSON($$
{
  "schema": {
    "properties": {
      "balance_raw": {
        "description": "Cuadro de ingresos y egresos, fila 'Saldo (ingreso neto menos total de egresos)', tal como está escrito. NOT_FOUND si está vacía.",
        "type": "string"
      },
      "declared_total_income_raw": {
        "description": "Respuesta a '¿Cuál es el ingreso total mensual del grupo familiar?' tal como está escrita. NOT_FOUND si está vacía.",
        "type": "string"
      },
      "family_net_income_raw": {
        "description": "Cuadro de ingresos y egresos, fila 'Ingreso familiar Neto' (ingreso CON descuentos), tal como está escrito. NOT_FOUND si está vacía.",
        "type": "string"
      },
      "family_notes": {
        "description": "Página N: cita textual de cualquier nota sobre fallecimiento, abandono, desempleo o enfermedad. NOT_FOUND si no hay.",
        "type": "string"
      },
      "form_number": {
        "description": "Número del cuestionario en la portada, junto a 'No.'. Solo el número.",
        "type": "string"
      },
      "guardian_1_employer": {
        "description": "Sección DATOS DEL PADRE: respuesta a '¿Dónde trabaja?' tal como está escrita. NOT_FOUND si está vacía.",
        "type": "string"
      },
      "guardian_1_employment_type": {
        "description": "Sección DATOS DEL PADRE: formal (empleado con patrono), informal (ingresos variables o sin patrono), negocio_propio, desempleado, fallecido o NOT_FOUND.",
        "type": "string"
      },
      "guardian_1_evidence": {
        "description": "Página N: cita textual de la sección DATOS DEL PADRE sobre nombre, empleo, puesto y salario. Siempre inicia con 'Página N:'.",
        "type": "string"
      },
      "guardian_1_gross_salary_raw": {
        "description": "Sección DATOS DEL PADRE: respuesta a '¿Cuál es su salario sin descuentos?' tal como está escrita (salario BRUTO). NOT_FOUND si está vacía.",
        "type": "string"
      },
      "guardian_1_job_title": {
        "description": "Sección DATOS DEL PADRE: respuesta a '¿Qué puesto desempeña?' o profesión. NOT_FOUND si está vacía.",
        "type": "string"
      },
      "guardian_1_name": {
        "description": "Sección titulada DATOS DEL PADRE (responsable 1): nombre y apellidos escritos. NOT_FOUND si están vacíos o solo dice 'Fallecido'.",
        "type": "string"
      },
      "guardian_1_relationship": {
        "description": "Sección DATOS DEL PADRE: parentesco con el estudiante de quien llenó la sección: padre, madre, abuelo, abuela, tio, tia, hermano, hermana, tutor u otro. Usa 'padre' si no se indica otro parentesco y hay datos. NOT_FOUND si la sección está vacía.",
        "type": "string"
      },
      "guardian_1_status": {
        "description": "Sección DATOS DEL PADRE: 'fallecido' si dice fallecido, 'ausente' si no vive con la familia o no aporta, 'presente' si hay datos, NOT_FOUND si está vacía.",
        "type": "string"
      },
      "guardian_2_employer": {
        "description": "Sección DATOS DE LA MADRE: respuesta a '¿Dónde trabaja?' tal como está escrita. NOT_FOUND si está vacía.",
        "type": "string"
      },
      "guardian_2_employment_type": {
        "description": "Sección DATOS DE LA MADRE: formal, informal, negocio_propio, desempleado, fallecido o NOT_FOUND.",
        "type": "string"
      },
      "guardian_2_evidence": {
        "description": "Página N: cita textual de la sección DATOS DE LA MADRE sobre nombre, empleo, puesto y salario. Siempre inicia con 'Página N:'.",
        "type": "string"
      },
      "guardian_2_gross_salary_raw": {
        "description": "Sección DATOS DE LA MADRE: respuesta a '¿Cuál es su salario sin descuentos?' tal como está escrita (salario BRUTO). NOT_FOUND si está vacía.",
        "type": "string"
      },
      "guardian_2_job_title": {
        "description": "Sección DATOS DE LA MADRE: respuesta a '¿Qué puesto desempeña?' o profesión. NOT_FOUND si está vacía.",
        "type": "string"
      },
      "guardian_2_name": {
        "description": "Sección titulada DATOS DE LA MADRE (responsable 2): nombre y apellidos escritos. NOT_FOUND si están vacíos o solo dice 'Fallecida'.",
        "type": "string"
      },
      "guardian_2_relationship": {
        "description": "Sección DATOS DE LA MADRE: parentesco con el estudiante de quien llenó la sección: madre, padre, abuela, abuelo, tia, tio, hermana, hermano, tutor u otro. Usa 'madre' si no se indica otro parentesco y hay datos. NOT_FOUND si la sección está vacía.",
        "type": "string"
      },
      "guardian_2_status": {
        "description": "Sección DATOS DE LA MADRE: 'fallecido' si dice fallecida, 'ausente' si no vive con la familia o no aporta, 'presente' si hay datos, NOT_FOUND si está vacía.",
        "type": "string"
      },
      "income_table_evidence": {
        "description": "Página N: cita textual de las filas 'Ingreso familiar Neto', 'Total, de egresos' y 'Saldo' del cuadro de ingresos y egresos.",
        "type": "string"
      },
      "is_new_student": {
        "description": "SI si en la portada aparece 'Nuevo ingreso'; de lo contrario NO.",
        "type": "string"
      },
      "prior_grades": {
        "column_ordering": [
          "student_name",
          "grade_prior_year"
        ],
        "description": "Tabla de DATOS DEL ESTUDIANTE con la columna 'Grado que cursó en el año ...' (año anterior al ciclo). Solo se usa para verificar que la boleta adjunta corresponda.",
        "properties": {
          "grade_prior_year": {
            "description": "Grado que cursó el año anterior al ciclo",
            "type": "array"
          },
          "student_name": {
            "description": "Nombre del estudiante",
            "type": "array"
          }
        },
        "type": "object"
      },
      "receives_remittance": {
        "description": "Respuesta a '¿Envían alguna ayuda a su familia?' (familiar en el extranjero): SI, NO o NOT_FOUND si está vacía.",
        "type": "string"
      },
      "remittance_amount_raw": {
        "description": "Respuesta a '¿con cuánto ayudan mensualmente?' tal como está escrita. NOT_FOUND si está vacía o solo tiene puntos.",
        "type": "string"
      },
      "remittance_evidence": {
        "description": "Página N: cita textual de las preguntas sobre familiar en Estados Unidos y ayuda mensual.",
        "type": "string"
      },
      "remittance_relationship": {
        "description": "Respuesta a '¿Qué parentesco tiene?' del familiar en el extranjero. NOT_FOUND si está vacía.",
        "type": "string"
      },
      "scholarship_year": {
        "description": "Año del cuestionario en la portada (ciclo al que aplican), 4 dígitos.",
        "type": "string"
      },
      "sibling_contributions": {
        "column_ordering": [
          "contributor_name",
          "workplace",
          "contribution_raw"
        ],
        "description": "Final de la sección DATOS DE LA FAMILIA: respuesta a 'Si alguno de sus hermanos o hermanas trabajan, mencione dónde y el aporte económico que dan a la familia'. Una fila por hermano que aporta. Vacío si no hay respuesta.",
        "properties": {
          "contribution_raw": {
            "description": "Aporte económico mensual tal como está escrito",
            "type": "array"
          },
          "contributor_name": {
            "description": "Nombre o parentesco del hermano/hermana que aporta",
            "type": "array"
          },
          "workplace": {
            "description": "Dónde trabaja",
            "type": "array"
          }
        },
        "type": "object"
      },
      "sibling_contributions_evidence": {
        "description": "Página N: cita textual de la respuesta sobre hermanos que trabajan. NOT_FOUND si está vacía.",
        "type": "string"
      },
      "students": {
        "column_ordering": [
          "student_name",
          "grade_next_year",
          "current_fee_raw"
        ],
        "description": "PRIMERA tabla de estudiantes, con columnas 'Nombres', 'Grado que cursará en ...' (año del ciclo) y 'Cuota actual'. Solo filas con nombre o grado. NO uses la tabla 'Grado que cursó en el año ...' (año anterior al ciclo).",
        "properties": {
          "current_fee_raw": {
            "description": "Cuota actual tal como está escrita",
            "type": "array"
          },
          "grade_next_year": {
            "description": "Grado que cursará en el año del ciclo (columna 'Grado que cursará en ...'), tal como está escrito",
            "type": "array"
          },
          "student_name": {
            "description": "Nombre del estudiante",
            "type": "array"
          }
        },
        "type": "object"
      },
      "students_evidence": {
        "description": "Página N: cita de las filas de la tabla 'Grado que cursará en ...' (año del ciclo).",
        "type": "string"
      },
      "submission_deadline": {
        "description": "Fecha límite de entrega de la portada en formato YYYY-MM-DD. NOT_FOUND si no aparece.",
        "type": "string"
      },
      "total_expenses_raw": {
        "description": "Cuadro de ingresos y egresos, fila 'Total, de egresos', tal como está escrito. NOT_FOUND si está vacía.",
        "type": "string"
      }
    },
    "type": "object"
  }
}
$$) AS response_format,
           PARSE_JSON($$
{
  "family_and_siblings": 7,
  "guardian_1": 5,
  "guardian_2": 6,
  "prior_grades": 4,
  "remittances_and_income_table": 8,
  "students": 3
}
$$) AS page_hints,
           'Formulario socioeconómico (8 págs.): estudiantes, responsables, ingresos y egresos, aportes de hermanos y remesas. Sin años fijos en el texto.' AS notes,
           'NEW_ONLY' AS reextract_scope
    UNION ALL
    -- constancia_ingresos v1 (AI_EXTRACT)
    SELECT 'EXTERNADO_SJ' AS institution_id, 'EXTERNADO_SJ_FORM' AS form_template_id,
           'constancia_ingresos' AS doc_type, 1 AS version, 'AI_EXTRACT' AS ai_function,
           PARSE_JSON($$
{
  "schema": {
    "properties": {
      "employee_gender_hint": {
        "description": "'masculino' si dice Señor/Licenciado/el, 'femenino' si dice Señora/Licenciada/la, NOT_FOUND si no se distingue.",
        "type": "string"
      },
      "employee_name": {
        "description": "Nombre de la persona a quien se refiere la constancia. NOT_FOUND si está tachado o en blanco.",
        "type": "string"
      },
      "employer": {
        "description": "Nombre de la empresa o institución que emite la constancia.",
        "type": "string"
      },
      "employment_start": {
        "description": "Fecha desde la que trabaja, YYYY-MM-DD si es posible. NOT_FOUND si no aparece.",
        "type": "string"
      },
      "gross_salary_raw": {
        "description": "Salario o ingreso mensual ANTES de descuentos (sueldo base, ingreso mensual o total de ingreso promedio), tal como está escrito.",
        "type": "string"
      },
      "job_title": {
        "description": "Cargo que desempeña.",
        "type": "string"
      },
      "net_salary_evidence": {
        "description": "Página N: cita textual de la línea del salario líquido y de la línea del bruto.",
        "type": "string"
      },
      "net_salary_raw": {
        "description": "Salario LÍQUIDO después de descuentos: la línea 'Total a pagar', 'Líquido a recibir' o equivalente, tal como está escrita. NOT_FOUND si la constancia no la indica. NO es el salario bruto.",
        "type": "string"
      },
      "total_deductions_raw": {
        "description": "Total de descuentos (ISSS, AFP, renta, préstamos), tal como está escrito. NOT_FOUND si no aparece.",
        "type": "string"
      }
    },
    "type": "object"
  }
}
$$) AS response_format,
           PARSE_JSON($$
{
  "all": 1
}
$$) AS page_hints,
           'Constancia de ingresos: el verificado usa el salario líquido. Si falta, se marca para revisión.' AS notes,
           'NEW_ONLY' AS reextract_scope
    UNION ALL
    -- boleta_notas v1 (AI_EXTRACT)
    SELECT 'EXTERNADO_SJ' AS institution_id, 'EXTERNADO_SJ_FORM' AS form_template_id,
           'boleta_notas' AS doc_type, 1 AS version, 'AI_EXTRACT' AS ai_function,
           PARSE_JSON($$
{
  "schema": {
    "properties": {
      "grade_section": {
        "description": "Grado y sección que aparece en la boleta (por ejemplo '9M'), tal como está escrito.",
        "type": "string"
      },
      "grades": {
        "column_ordering": [
          "subject_name",
          "term_1",
          "term_2",
          "term_3",
          "final_grade"
        ],
        "description": "Tabla de calificaciones: una fila por asignatura con las notas de cada trimestre y la nota final.",
        "properties": {
          "final_grade": {
            "description": "Nota final (N.F.)",
            "type": "array"
          },
          "subject_name": {
            "description": "Nombre completo de la asignatura, incluido su código si aparece (por ejemplo 'CV Ciudadanía y Valores')",
            "type": "array"
          },
          "term_1": {
            "description": "Nota del trimestre I",
            "type": "array"
          },
          "term_2": {
            "description": "Nota del trimestre II",
            "type": "array"
          },
          "term_3": {
            "description": "Nota del trimestre III",
            "type": "array"
          }
        },
        "type": "object"
      },
      "grades_evidence": {
        "description": "Página N: cita del encabezado de la boleta (nombre, grado y año).",
        "type": "string"
      },
      "school_name": {
        "description": "Nombre del centro educativo que emite la boleta.",
        "type": "string"
      },
      "school_year": {
        "description": "Año lectivo de la boleta, 4 dígitos. NOT_FOUND si no aparece.",
        "type": "string"
      },
      "student_name": {
        "description": "Nombre del estudiante en la boleta. NOT_FOUND si no aparece.",
        "type": "string"
      }
    },
    "type": "object"
  }
}
$$) AS response_format,
           PARSE_JSON($$
{
  "all": 1
}
$$) AS page_hints,
           'Boleta de notas: materias canónicas vía SUBJECT_MAPPING; grado y año se comparan con el formulario.' AS notes,
           'NEW_ONLY' AS reextract_scope
    UNION ALL
    -- recibo_servicio v1 (AI_EXTRACT)
    SELECT 'EXTERNADO_SJ' AS institution_id, 'EXTERNADO_SJ_FORM' AS form_template_id,
           'recibo_servicio' AS doc_type, 1 AS version, 'AI_EXTRACT' AS ai_function,
           PARSE_JSON($$
{
  "schema": {
    "properties": {
      "account_holder": {
        "description": "Nombre del titular del servicio. NOT_FOUND si no aparece.",
        "type": "string"
      },
      "amount_due_raw": {
        "description": "Total a pagar del periodo, tal como está escrito. NO el saldo anterior ni la mora.",
        "type": "string"
      },
      "amount_evidence": {
        "description": "Página N: cita textual de la línea del total a pagar.",
        "type": "string"
      },
      "billing_period": {
        "description": "Mes o periodo facturado, tal como aparece.",
        "type": "string"
      },
      "provider": {
        "description": "Empresa que emite el recibo.",
        "type": "string"
      },
      "service_address": {
        "description": "Dirección del servicio tal como aparece.",
        "type": "string"
      },
      "service_type": {
        "description": "Tipo de servicio: luz, agua, internet, telefono u otro.",
        "type": "string"
      }
    },
    "type": "object"
  }
}
$$) AS response_format,
           PARSE_JSON($$
{
  "all": 1
}
$$) AS page_hints,
           'Recibos: prueban la entrega de los servicios obligatorios (REQUIRED_UTILITY_SERVICES); el monto es informativo.' AS notes,
           'NEW_ONLY' AS reextract_scope
    UNION ALL
    -- informe_visita v1 (AI_EXTRACT)
    SELECT 'EXTERNADO_SJ' AS institution_id, 'EXTERNADO_SJ_FORM' AS form_template_id,
           'informe_visita' AS doc_type, 1 AS version, 'AI_EXTRACT' AS ai_function,
           PARSE_JSON($$
{
  "schema": {
    "properties": {
      "basic_services": {
        "description": "Servicios básicos marcados (agua, luz, sanitario, tren de aseo, internet...), separados por coma.",
        "type": "string"
      },
      "evaluator": {
        "description": "Nombre de la persona que realizó la visita o evaluación (sección final). NOT_FOUND si no aparece.",
        "type": "string"
      },
      "evaluator_consistency": {
        "description": "Consistencia del nivel de vida con los ingresos declarados según el evaluador: Alta, Media o Baja.",
        "type": "string"
      },
      "evaluator_notes": {
        "description": "Página N: cita textual de las observaciones o conclusión del evaluador.",
        "type": "string"
      },
      "expenses": {
        "column_ordering": [
          "concept",
          "amount_raw"
        ],
        "description": "Tabla de gastos del mes: una fila por concepto que tenga un monto escrito mayor que cero. Omite filas vacías o en cero. NO incluyas filas de total.",
        "properties": {
          "amount_raw": {
            "description": "Monto mensual tal como está escrito",
            "type": "array"
          },
          "concept": {
            "description": "Concepto del gasto",
            "type": "array"
          }
        },
        "type": "object"
      },
      "expenses_evidence": {
        "description": "Página N: cita de la tabla de gastos del mes.",
        "type": "string"
      },
      "guardian_1_employment_type": {
        "description": "Tabla de situación laboral, fila del papá o responsable 1: formal, informal, negocio_propio, desempleado o NOT_FOUND.",
        "type": "string"
      },
      "guardian_1_net_income_raw": {
        "description": "Tabla de situación laboral, fila del papá o responsable 1: ingreso mensual líquido tal como está escrito. NOT_FOUND si está vacío.",
        "type": "string"
      },
      "guardian_2_employment_type": {
        "description": "Tabla de situación laboral, fila de la mamá o responsable 2: formal, informal, negocio_propio, desempleado o NOT_FOUND.",
        "type": "string"
      },
      "guardian_2_net_income_raw": {
        "description": "Tabla de situación laboral, fila de la mamá o responsable 2: ingreso mensual líquido tal como está escrito. NOT_FOUND si está vacío.",
        "type": "string"
      },
      "habitability": {
        "description": "Condición de habitabilidad marcada: Buena, Regular, Hacinamiento o Riesgo. NOT_FOUND si no hay marca.",
        "type": "string"
      },
      "has_debts": {
        "description": "Respuesta sobre préstamos o deudas: SI, NO o NOT_FOUND.",
        "type": "string"
      },
      "household_evidence": {
        "description": "Página N: cita de las filas de la tabla de personas que viven en la vivienda.",
        "type": "string"
      },
      "household_members": {
        "description": "Cantidad de personas con nombre en la tabla de personas que viven en la vivienda. Solo el número.",
        "type": "string"
      },
      "housing_evidence": {
        "description": "Página N: cita de la sección de vivienda (tenencia, habitaciones, servicios y habitabilidad).",
        "type": "string"
      },
      "housing_tenure": {
        "description": "Tenencia de la vivienda marcada: Propia, Alquilada, Prestada u Otra.",
        "type": "string"
      },
      "income_evidence": {
        "description": "Página N: cita textual de la tabla de situación laboral (ocupación, tipo de empleo e ingreso líquido).",
        "type": "string"
      },
      "income_stability": {
        "description": "Estabilidad de los ingresos según el evaluador: Estable, Variable o Muy variable.",
        "type": "string"
      },
      "visit_date": {
        "description": "Fecha en que se realizó la visita (sección final o portada), formato YYYY-MM-DD. NOT_FOUND si no aparece.",
        "type": "string"
      }
    },
    "type": "object"
  }
}
$$) AS response_format,
           PARSE_JSON($$
{
  "employment": 3,
  "evaluator": 8,
  "expenses": 4,
  "household": 2,
  "housing": 5,
  "vulnerability": 6
}
$$) AS page_hints,
           'Informe de visita domiciliar; los gastos se extraen como tabla y la suma la hace SQL.' AS notes,
           'NEW_ONLY' AS reextract_scope
    UNION ALL
    -- justificacion v11 (AI_COMPLETE)
    SELECT 'EXTERNADO_SJ' AS institution_id, 'EXTERNADO_SJ_FORM' AS form_template_id,
           'justificacion' AS doc_type, 11 AS version, 'AI_COMPLETE' AS ai_function,
           PARSE_JSON($$
{
  "forbidden_phrases": [
    "se asigna",
    "se otorga",
    "se aprueba",
    "cobertura final",
    "es final"
  ],
  "max_words": 200,
  "model": "claude-sonnet-4-5",
  "no_coverage_phrases": [
    "cobertura sugerida",
    "cobertura provisional"
  ],
  "output_schema": {
    "properties": {
      "accion": {
        "type": "string"
      },
      "citas": {
        "items": {
          "properties": {
            "archivo": {
              "type": "string"
            },
            "dato": {
              "type": "string"
            },
            "pagina": {
              "description": "Página; omitir si la fuente no tiene página",
              "type": "number"
            }
          },
          "required": [
            "archivo",
            "dato"
          ],
          "type": "object"
        },
        "type": "array"
      },
      "cobertura_pct": {
        "description": "cobertura_pct de la decisión; -1 si la decisión no tiene cobertura",
        "type": "number"
      },
      "justificacion": {
        "type": "string"
      }
    },
    "required": [
      "accion",
      "cobertura_pct",
      "justificacion",
      "citas"
    ],
    "type": "object"
  },
  "prompt": "Eres asistente del comité de becas de {institution_name}.\nRedacta la justificación de una SUGERENCIA para el comité, calculada por reglas. No es una decisión final: usa lenguaje de sugerencia (\"se sugiere\", \"se recomienda\") y nunca digas que la beca se asignó o aprobó.\nNO cambies la acción, la etapa ni el porcentaje; no evalúes si la decisión es correcta.\n\nReglas de redacción:\n- Español claro, tono institucional, máximo {max_words} palabras.\n- Empieza describiendo la acción sugerida.\n- NO enumeres las alertas abiertas: el sistema agrega al final un párrafo con todas ellas. Si hay alertas, basta con decir que el comité debe revisarlas.\n- Escribe alrededor de {target_words} palabras. Límite estricto: {max_words} palabras. Cuenta las palabras antes de responder; si pasas el límite, resume (un texto más largo se rechaza).\n- Explica: (1) qué se sugiere, (2) por qué (reglas y alertas determinantes), (3) qué sigue para el comité.\n- Cita cada dato como [archivo, pág. N] usando SOLO las fuentes del bloque Evidencia; si la fuente no tiene página, cita [archivo]. Si un dato no tiene fuente, no lo menciones.\n- Menciona las excepciones aprobadas y su motivo.\n- Explica el ingreso verificado con su desglose (ingreso_verificado.desglose): cada fuente, su monto y si viene de constancia o es declarado, citando el archivo y la página de esa fuente.\n- La cobertura ya está calculada: explícala usando ÚNICAMENTE los valores de calculo_cobertura (verified_income, declared_expenses, balance, reserve, surplus, total_monthly_fees, needed_pct), copiados tal cual. No recalcules nada ni uses otros montos (por ejemplo, los egresos o ingresos del informe de visita) para el saldo; esos datos solo se mencionan como hallazgos o alertas.\n- Explica la cobertura con calculo_cobertura: saldo = ingreso verificado - egresos; si el saldo menos la reserva no es positivo, la familia necesita el 100 % y se sugiere el nivel máximo.\n- Si cobertura_pct es nulo, la acción NO sugiere ningún porcentaje: no hables de cobertura sugerida ni provisional. Puedes mencionar la necesidad calculada (needed_pct) solo como dato para el comité.\n- Si la cobertura es provisional, dilo explícitamente. Si cobertura_final es verdadera, escribe \"cobertura sugerida (definitiva, sujeta a aprobación del comité)\"; nunca digas que la cobertura o la beca \"se asigna\", \"se otorga\" o \"es final\".\n- No incluyas códigos internos ni identificadores técnicos (task_id, hashes); nombra las alertas por su descripción.\n- En el campo cobertura_pct devuelve exactamente el valor cobertura_pct de la decisión; si es nulo, devuelve -1.\n\nDecisión: {decision}\nEvidencia: {evidence}",
  "target_words": 130
}
$$) AS response_format,
           NULL AS page_hints,
           'Justificación (AI_COMPLETE): la IA solo redacta; acción, etapa y cobertura vienen de SP_DECIDE_TRIAGE. Controles en SP_JUSTIFY_DECISIONS.' AS notes,
           'NEW_ONLY' AS reextract_scope
) s ON t.institution_id = s.institution_id AND t.doc_type = s.doc_type AND t.version = s.version
WHEN MATCHED THEN UPDATE SET
    form_template_id = s.form_template_id, active = TRUE, ai_function = s.ai_function,
    response_format = s.response_format, page_hints = s.page_hints, notes = s.notes,
    reextract_scope = s.reextract_scope
WHEN NOT MATCHED THEN INSERT
    (institution_id, form_template_id, doc_type, version, active, ai_function,
     response_format, page_hints, notes, reextract_scope)
    VALUES (s.institution_id, s.form_template_id, s.doc_type, s.version, TRUE, s.ai_function,
            s.response_format, s.page_hints, s.notes, s.reextract_scope);

-- Versiones anteriores (si existen) quedan como historial, inactivas.
UPDATE DOC_TYPE_CONFIG SET active = FALSE
WHERE institution_id = 'EXTERNADO_SJ' AND active
  AND NOT ((doc_type = 'formulario_socioeconomico' AND version = 3) OR
          (doc_type = 'constancia_ingresos' AND version = 1) OR
          (doc_type = 'boleta_notas' AND version = 1) OR
          (doc_type = 'recibo_servicio' AND version = 1) OR
          (doc_type = 'informe_visita' AND version = 1) OR
          (doc_type = 'justificacion' AND version = 11));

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
