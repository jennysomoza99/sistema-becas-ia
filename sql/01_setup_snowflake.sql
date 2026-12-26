USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE DATABASE BOOTCAMP;
USE SCHEMA STUDENT_JENNYSOMOZA;

-- Paso 1: stages y tablas de datos limpios y de decisiones. Se ejecuta UNA vez (idempotente).
-- Capas del modelo:
--   RAW (02a, 05a)        = lo que llegó tal cual: archivos, texto OCR, respuestas crudas de IA
--   Datos limpios (aquí)  = filas tipadas que usa el triaje; las llena SP_LOAD_TABLES (05b)
--   Decisiones (aquí)     = trabajo humano y del agente
--   Configuración (04, 05a, 07) y evaluación (03)

------------------------------------------------------------------------------
-- 1. Stages para archivos no estructurados (cifrado compatible con Cortex)
------------------------------------------------------------------------------
CREATE STAGE IF NOT EXISTS APPLICATION_DOCS_STAGE
  DIRECTORY = (ENABLE = TRUE)
  ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE');

-- Archivos en espera (p. ej. visita y fotos que se suben en la etapa 3 de la demo).
CREATE STAGE IF NOT EXISTS HOME_PHOTOS_STAGE
  DIRECTORY = (ENABLE = TRUE)
  ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE');

------------------------------------------------------------------------------
-- 2. Datos limpios (los llena SP_LOAD_TABLES desde la extracción)
------------------------------------------------------------------------------
-- Una fila por formulario (familia). Lo DECLARADO; lo verificado se calcula en el triaje.
CREATE TABLE IF NOT EXISTS SCHOLARSHIP_APPLICATIONS (
  application_id          VARCHAR(20) PRIMARY KEY,
  institution_id          VARCHAR(30),
  form_template_id        VARCHAR(50),
  scholarship_year        INT,            -- año de la portada (ciclo al que aplican)
  application_date        DATE,
  is_new_student          BOOLEAN,
  declared_net_income     NUMBER(10,2),   -- cuadro de ingresos y egresos (con descuentos)
  declared_total_income   NUMBER(10,2),   -- "ingreso total mensual del grupo familiar"
  declared_total_expenses NUMBER(10,2),
  declared_balance        NUMBER(10,2),   -- saldo escrito por la familia
  family_notes            VARCHAR(1000),
  source_file_path        STRING,
  loaded_at               TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Una fila por estudiante del formulario (hermanos = varias filas).
CREATE TABLE IF NOT EXISTS STUDENTS (
  student_id        VARCHAR(30) PRIMARY KEY,   -- <application_id>_S<n>
  application_id    VARCHAR(20),
  full_name         VARCHAR(100),
  grade_level       VARCHAR(20),               -- grado 2027 tal como está escrito
  grade_number      INT,                       -- grado 2027 numérico (6, 7, 8...)
  prior_grade_level VARCHAR(20),               -- grado 2026, solo para validar la boleta
  current_fee       NUMBER(10,2),
  source_file_path  STRING,
  loaded_at         TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Notas de la boleta: una fila por estudiante, materia y periodo (T1, T2, T3, NF).
CREATE TABLE IF NOT EXISTS ACADEMIC_RECORDS (
  record_id           VARCHAR(40) PRIMARY KEY,
  application_id      VARCHAR(20),
  student_id          VARCHAR(30),             -- NULL si la boleta no se pudo asignar
  academic_year       INT,
  term                VARCHAR(5),
  subject_name        VARCHAR(50),             -- materia canónica del programa
  source_subject_name VARCHAR(100),            -- como aparece en la boleta
  final_grade         NUMBER(5,2),
  card_student_name   VARCHAR(100),
  card_grade_section  VARCHAR(20),
  evidence            STRING,
  source_file_path    STRING,
  loaded_at           TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Todas las fuentes de ingreso DECLARADAS del hogar (formulario):
--   RESPONSABLE      hojas "Datos del padre" (responsable_1, pág. 5) y "Datos de la madre"
--                    (responsable_2, pág. 6); puede ser abuelo/a, tío/a, hermano/a, tutor.
--   APORTE_FAMILIAR  hermanos que trabajan y aportan (pág. 7)
--   REMESA           ayuda mensual de familiar en el extranjero (pág. 8)
CREATE TABLE IF NOT EXISTS DECLARED_INCOME (
  declared_income_id  VARCHAR(40),             -- APP_xxx_R1 | _R2 | _H<n> | _REM; clave para MANUAL_CORRECTIONS
  application_id      VARCHAR(20),
  income_source       VARCHAR(20),             -- RESPONSABLE | APORTE_FAMILIAR | REMESA
  guardian_slot       VARCHAR(20),             -- responsable_1 | responsable_2 | NULL
  full_name           VARCHAR(200),
  relationship        VARCHAR(30),             -- padre, madre, abuela, tio, hermano...
  member_status       VARCHAR(20),             -- presente | fallecido | ausente | NOT_FOUND
  employment_type     VARCHAR(30),
  employer            VARCHAR(200),
  job_title           VARCHAR(200),
  declared_amount_raw VARCHAR(200),
  declared_amount     NUMBER(10,2),            -- salario bruto, aporte o remesa mensual
  evidence            STRING,
  source_file_path    STRING,
  loaded_at           TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Una fila por constancia de ingresos. net_salary = líquido (lo que usa el verificado).
CREATE TABLE IF NOT EXISTS INCOME_PROOFS (
  application_id        VARCHAR(20),
  source_file_path      STRING,
  employee_name         VARCHAR(100),
  gender_hint           VARCHAR(20),
  employer              VARCHAR(200),
  job_title             VARCHAR(200),
  gross_salary_raw      VARCHAR(200),
  gross_salary          NUMBER(10,2),
  net_salary_raw        VARCHAR(200),
  net_salary            NUMBER(10,2),
  evidence              STRING,
  loaded_at             TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Una fila por recibo de servicio.
CREATE TABLE IF NOT EXISTS UTILITY_BILLS (
  application_id    VARCHAR(20),
  source_file_path  STRING,
  service_type      VARCHAR(30),
  provider          VARCHAR(200),
  account_holder    VARCHAR(200),
  service_address   VARCHAR(500),
  billing_period    VARCHAR(100),
  amount_due_raw    VARCHAR(100),
  amount_due        NUMBER(10,2),
  evidence          STRING,
  loaded_at         TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

------------------------------------------------------------------------------
-- 3. Decisiones y trabajo humano
------------------------------------------------------------------------------
-- Etapa 2: la llena SP_LOAD_TABLES desde el formulario de entrevista (Google Forms,
-- ver 08_interviews_ingest.sql). Su existencia = entrevista hecha. Nadie escribe aquí a mano.
CREATE TABLE IF NOT EXISTS PARENT_INTERVIEWS (
  interview_id              VARCHAR(40) DEFAULT UUID_STRING(),
  application_id            VARCHAR(20),
  interview_date            DATE,
  interviewer               VARCHAR(100),   -- lista desplegable del formulario
  interviewer_email         VARCHAR(200),   -- capturado por el formulario
  attendees                 VARCHAR(200),   -- madre, padre, tutor...
  family_income_confirmed BOOLEAN,        -- ¿se confirmó el ingreso familiar declarado?
  confirmed_family_income   NUMBER(10,2),   -- monto del ingreso familiar confirmado
  family_situation_matches  BOOLEAN,        -- ¿coincide con el formulario socioeconómico?
  notes                     VARCHAR(2000),
  source_file               STRING,
  created_at                TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Excepciones aprobadas por el comité. Cada una anula UNA regla de ELIGIBILITY_RULES.
CREATE TABLE IF NOT EXISTS APPLICATION_EXCEPTIONS (
  exception_id    VARCHAR(40) DEFAULT UUID_STRING(),
  application_id  VARCHAR(20),
  student_id      VARCHAR(30),               -- NULL = aplica a toda la familia
  rule_id         VARCHAR(10),
  reason          VARCHAR(500),
  approved_by     VARCHAR(100),
  approved_at     TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP(),
  active          BOOLEAN DEFAULT TRUE
);

-- Correcciones manuales de valores leídos por la IA. SP_LOAD_TABLES las aplica
-- encima de la extracción; el valor original de la IA queda en ai_value.
CREATE TABLE IF NOT EXISTS MANUAL_CORRECTIONS (
  correction_id   VARCHAR(40) DEFAULT UUID_STRING(),
  target_table    VARCHAR(50),               -- p. ej. SCHOLARSHIP_APPLICATIONS
  key_column      VARCHAR(50),               -- p. ej. APPLICATION_ID o SOURCE_FILE_PATH
  key_value       VARCHAR(500),
  field_name      VARCHAR(50),               -- p. ej. DECLARED_NET_INCOME
  ai_value        VARCHAR(500),
  corrected_value VARCHAR(500),
  corrected_by    VARCHAR(100),
  reason          VARCHAR(500),
  active          BOOLEAN DEFAULT TRUE,
  created_at      TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Bandeja de trabajo del comité: cada fila es algo que una persona debe revisar o corregir.
CREATE TABLE IF NOT EXISTS AGENT_REVIEW_QUEUE (
  task_id            VARCHAR(64) PRIMARY KEY,   -- MD5(alert_key) del triaje
  application_id     VARCHAR(20),
  priority           VARCHAR(15),            -- ALTA | MEDIA | BAJA
  issue_code         VARCHAR(50),            -- p. ej. BOLETA_NO_CORRESPONDE
  discrepancy_reason VARCHAR(500),
  evidence           VARIANT,                -- citas: archivo y página
  assigned_to        VARCHAR(50),
  status             VARCHAR(20) DEFAULT 'PENDING',
  created_at         TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
  resolved_by        VARCHAR(50),
  resolved_at        TIMESTAMP_LTZ,
  resolution_notes   VARCHAR(500)
);

-- Informe de visita domiciliar (etapa 3). Lo carga SP_LOAD_TABLES desde AI_EXTRACT.
-- visit_income y expenses_total los calcula SQL (la IA no suma).
CREATE TABLE IF NOT EXISTS HOME_VISITS (
  application_id             VARCHAR(20),
  source_file_path           STRING,
  visit_date                 DATE,
  evaluator                  VARCHAR(200),
  household_members          INT,
  guardian_1_employment_type VARCHAR(30),
  guardian_1_net_income_raw  STRING,
  guardian_1_net_income      NUMBER(10,2),
  guardian_2_employment_type VARCHAR(30),
  guardian_2_net_income_raw  STRING,
  guardian_2_net_income      NUMBER(10,2),
  visit_income               NUMBER(10,2),      -- responsable 1 + responsable 2
  expenses                   VARIANT,           -- [{concepto, monto}] de la tabla de gastos
  expenses_total             NUMBER(10,2),
  has_debts                  VARCHAR(10),
  habitability               VARCHAR(30),       -- Buena | Regular | Hacinamiento | Riesgo
  basic_services             STRING,
  housing_tenure             VARCHAR(30),
  income_stability           VARCHAR(30),
  evaluator_consistency      VARCHAR(30),
  evaluator_notes            STRING,
  evidence                   VARIANT,           -- citas "Página N:" por sección
  loaded_at                  TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Decisión del triaje: una fila por solicitud (estado actual). La llena SP_DECIDE_TRIAGE (10).
-- El historial de cambios queda en AGENT_ACTION_LOG (cuando cambia decision_hash).
-- is_closed = la solicitud tiene resultado final (SUGGEST_SCHOLARSHIP, NOT_ELIGIBLE o
-- COMMITTEE_REJECTED): ningún cambio de prompt vuelve a correr IA sobre sus documentos.
CREATE TABLE IF NOT EXISTS TRIAGE_DECISIONS (
  application_id     VARCHAR(20) PRIMARY KEY,
  institution_id     VARCHAR(30),
  run_id             VARCHAR(64),
  final_stage        INT,                    -- etapa en la que está o se detuvo
  agent_action       VARCHAR(40),            -- ver lista en 10 (incluye WAIT_COMMITTEE)
  coverage_pct       INT,                    -- NULL si la acción no calcula cobertura
  coverage_final     BOOLEAN,                -- TRUE solo en SUGGEST_SCHOLARSHIP
  is_closed          BOOLEAN,
  blocking_reason    VARCHAR(1000),
  rules              VARIANT,                -- resultado por regla y estudiante
  coverage_detail    VARIANT,
  open_alerts        VARIANT,
  human_decisions    VARIANT,                -- alertas resueltas/rechazadas por personas
  decision_hash      VARCHAR(32),
  justification      STRING,                 -- la redacta SP_JUSTIFY_DECISIONS (AI_COMPLETE)
  justification_hash VARCHAR(32),            -- decision_hash con el que se redactó
  justification_source VARCHAR(10),          -- TEMPLATE (SQL, sin IA) | AI (AI_COMPLETE)
  decided_at         TIMESTAMP_LTZ
);
ALTER TABLE TRIAGE_DECISIONS ADD COLUMN IF NOT EXISTS justification_source VARCHAR(10);

-- Bitácora de acciones del agente.
CREATE TABLE IF NOT EXISTS AGENT_ACTION_LOG (
  log_id            VARCHAR(64) PRIMARY KEY,
  application_id    VARCHAR(20),
  evidence_summary  VARIANT,
  agent_decision    VARCHAR(50),
  action_executed   VARCHAR(200),
  execution_outcome VARCHAR(200),
  logged_at         TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);
