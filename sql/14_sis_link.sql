-- =====================================================================
-- 14_sis_link.sql
-- Enlace entre los estudiantes de las solicitudes (STUDENTS) y el registro
-- académico oficial del colegio (SIS = Student Information System).
-- Sin IA.
--
-- Requiere: 13 (SIS sintético) y el proyecto dbt construido
--           (MART_STUDENT_YEARLY_GRADES, STG_SIS_GRADES).
-- Lo usan:  09 (BOLETA_FALTANTE / BOLETA_NO_COINCIDE_REGISTRO) y 10 (R3, R9).
--
-- Orden al cargar notas nuevas del SIS: 13/carga -> dbt build -> pipeline del agente.
-- =====================================================================
USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- ---------------------------------------------------------------------
-- 1. Enlace solicitud -> SIS. Solo estudiantes ACTIVOS (los de nuevo ingreso
--    no están en el SIS). En la operación real lo confirma la secretaría.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS STUDENT_SIS_LINK (
    student_id      VARCHAR(30) PRIMARY KEY,   -- STUDENTS.student_id (<application_id>_S<n>)
    institution_id  VARCHAR(30),
    student_code    VARCHAR(20),               -- SIS_STUDENTS.student_code
    linked_by       VARCHAR(100),
    linked_at       TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

-- ---------------------------------------------------------------------
-- 2. Demo: los estudiantes activos de las solicitudes reales en el SIS.
--    APP_023_S1: NF 2026 igual a su boleta (sin alerta).
--    APP_133_S1/S2: notas oficiales 2026 (la familia no adjuntó boleta).
--    Re-ejecutable: borra y vuelve a insertar sus filas. Ejecutar DESPUÉS de 13.
-- ---------------------------------------------------------------------
DELETE FROM SIS_STUDENTS   WHERE student_code IN ('EXT-015001', 'EXT-015002', 'EXT-015003');
DELETE FROM RAW_SIS_GRADES WHERE student_code IN ('EXT-015001', 'EXT-015002', 'EXT-015003');

INSERT INTO SIS_STUDENTS (institution_id, student_code, full_name, grade_2023, ability)
VALUES ('EXTERNADO_SJ', 'EXT-015001', 'Estudiante APP_023_S1', 5, 7.40),   -- 8° en 2026
       ('EXTERNADO_SJ', 'EXT-015002', 'María Gómez',           4, 8.00),   -- 7° en 2026
       ('EXTERNADO_SJ', 'EXT-015003', 'Blanca Gómez',          1, 7.20);   -- 4° en 2026

-- NF por materia; T1/T2/T3 = NF -0.2 / NF / NF +0.2 (promedian la NF).
INSERT INTO RAW_SIS_GRADES
WITH nf AS (
    SELECT column1 AS student_code, column2 AS grade_number, column3 AS subject_name, column4 AS nf
    FROM VALUES
      ('EXT-015001', 8, 'Lenguaje', 7.0), ('EXT-015001', 8, 'Matemáticas', 7.0),
      ('EXT-015001', 8, 'Sociales', 9.0), ('EXT-015001', 8, 'Ciencias',    7.0),
      ('EXT-015001', 8, 'Inglés',   7.0),
      ('EXT-015002', 7, 'Lenguaje', 8.0), ('EXT-015002', 7, 'Matemáticas', 7.5),
      ('EXT-015002', 7, 'Sociales', 8.5), ('EXT-015002', 7, 'Ciencias',    7.8),
      ('EXT-015002', 7, 'Inglés',   8.2),
      ('EXT-015003', 4, 'Lenguaje', 7.2), ('EXT-015003', 4, 'Matemáticas', 6.8),
      ('EXT-015003', 4, 'Sociales', 7.6), ('EXT-015003', 4, 'Ciencias',    7.0),
      ('EXT-015003', 4, 'Inglés',   7.4)
),
terms AS (
    SELECT column1 AS term, column2 AS delta
    FROM VALUES ('T1', -0.2), ('T2', 0.0), ('T3', 0.2), ('NF', 0.0)
)
SELECT 1200000 + ROW_NUMBER() OVER (ORDER BY n.student_code, n.subject_name, t.term) AS grade_row_id,
       'EXTERNADO_SJ', n.student_code, 2026, n.grade_number, t.term, n.subject_name,
       n.nf + t.delta, 'SIS_EXPORT', TIMESTAMP_NTZ_FROM_PARTS(2026, 12, 15, 8, 0, 0)
FROM nf n CROSS JOIN terms t;

MERGE INTO STUDENT_SIS_LINK t
USING (
    SELECT column1 AS student_id, column2 AS student_code
    FROM VALUES ('APP_023_S1', 'EXT-015001'), ('APP_133_S1', 'EXT-015002'), ('APP_133_S2', 'EXT-015003')
) s ON t.student_id = s.student_id
WHEN MATCHED THEN UPDATE SET student_code = s.student_code
WHEN NOT MATCHED THEN INSERT (student_id, institution_id, student_code, linked_by)
    VALUES (s.student_id, 'EXTERNADO_SJ', s.student_code, 'SECRETARIA (demo)');

-- ---------------------------------------------------------------------
-- 3. Notas oficiales del año anterior al de la beca (lo que evalúan R3/R9).
--    Lee el mart de dbt (agregado) y STG_SIS_GRADES (detalle por materia).
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW STG_SIS_PRIOR_YEAR AS
WITH nf AS (
    SELECT institution_id, student_code, academic_year,
           OBJECT_AGG(subject_name, grade::VARIANT) AS nf_by_subject
    FROM STG_SIS_GRADES
    WHERE term = 'NF' AND rejection_reason IS NULL
    GROUP BY institution_id, student_code, academic_year
)
SELECT l.student_id, s.application_id, l.student_code, m.academic_year,
       m.subjects_count, m.avg_final_grade, m.min_final_grade, m.failed_subjects,
       nf.nf_by_subject
FROM STUDENT_SIS_LINK l
JOIN STUDENTS s                  ON s.student_id = l.student_id
JOIN SCHOLARSHIP_APPLICATIONS a  ON a.application_id = s.application_id
JOIN MART_STUDENT_YEARLY_GRADES m
  ON m.institution_id = l.institution_id
 AND m.student_code   = l.student_code
 AND m.academic_year  = a.scholarship_year - 1
LEFT JOIN nf
  ON nf.institution_id = m.institution_id
 AND nf.student_code   = m.student_code
 AND nf.academic_year  = m.academic_year;

-- Verificación
SELECT * FROM STG_SIS_PRIOR_YEAR ORDER BY student_id;
