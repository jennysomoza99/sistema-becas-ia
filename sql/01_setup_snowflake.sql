USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE DATABASE BOOTCAMP;
USE SCHEMA STUDENT_JENNYSOMOZA;

-- 1. Stages para archivos no estructurados (con cifrado compatible con Cortex)
CREATE STAGE IF NOT EXISTS APPLICATION_DOCS_STAGE
  DIRECTORY = (ENABLE = TRUE)
  ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE');

CREATE STAGE IF NOT EXISTS HOME_PHOTOS_STAGE
  DIRECTORY = (ENABLE = TRUE)
  ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE');

-- 2. Tablas crudas estructuradas (+1.2M filas)
CREATE TABLE IF NOT EXISTS RAW_STUDENTS (
  student_id VARCHAR(20) PRIMARY KEY,
  full_name VARCHAR(100),
  grade_level VARCHAR(20),
  school_campus VARCHAR(50),
  enrollment_year INT
);

CREATE TABLE IF NOT EXISTS RAW_ACADEMIC_RECORDS (
  record_id VARCHAR(30) PRIMARY KEY,
  student_id VARCHAR(20),
  academic_year INT,
  term VARCHAR(20),
  subject_name VARCHAR(50),
  final_grade NUMBER(5,2)
);

CREATE TABLE IF NOT EXISTS RAW_SCHOLARSHIP_APPLICATIONS (
  application_id VARCHAR(20) PRIMARY KEY,
  student_id VARCHAR(20),
  application_date DATE,
  declared_monthly_income NUMBER(10,2),
  requested_category VARCHAR(5),
  has_approved_exception BOOLEAN,
  loaded_at TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

-- 3. Tablas operativas del Agente
CREATE TABLE IF NOT EXISTS AGENT_REVIEW_QUEUE (
  task_id VARCHAR(30) PRIMARY KEY,
  application_id VARCHAR(20),
  priority VARCHAR(15),
  assigned_to VARCHAR(50),
  discrepancy_reason VARCHAR(500),
  status VARCHAR(20) DEFAULT 'PENDING',
  created_at TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE TABLE IF NOT EXISTS AGENT_ACTION_LOG (
  log_id VARCHAR(30) PRIMARY KEY,
  application_id VARCHAR(20),
  evidence_summary VARIANT,
  agent_decision VARCHAR(50),
  action_executed VARCHAR(200),
  execution_outcome VARCHAR(200),
  logged_at TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);
