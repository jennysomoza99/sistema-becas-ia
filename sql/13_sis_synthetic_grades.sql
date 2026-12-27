-- =====================================================================
-- 13_sis_synthetic_grades.sql
-- Registro académico oficial del colegio (sistema de gestión escolar, SIS).
-- Datos SINTÉTICOS para el requisito de volumen (>= 1M filas vía dbt).
--
-- Utilidad para el agente: para estudiantes ACTIVOS, R3/R9 pueden usar las
-- notas oficiales y la boleta extraída por IA se compara contra el registro.
--
-- Grano de RAW_SIS_GRADES: estudiante x año x periodo x materia
--   15,000 estudiantes x 4 años (2023-2026) x 4 periodos (T1,T2,T3,NF)
--   x 5 materias = 1,200,000 filas limpias
--   + ~1,000 filas defectuosas a propósito (cuarentena en dbt).
-- Sin IA. Determinista (generador = HASH de la clave): re-ejecutar produce los mismos datos.
-- =====================================================================
USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- ---------------------------------------------------------------------
-- 1. Estudiantes del SIS. grade_2023 en 1..8 para que en 2026 llegue a 11 como máximo.
--    ability = promedio "real" del estudiante; subject offsets dan variedad por materia.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE SIS_STUDENTS AS
WITH n AS (
    SELECT SEQ4() + 1 AS i
    FROM TABLE(GENERATOR(ROWCOUNT => 15000))
),
first_names AS (
    SELECT ARRAY_CONSTRUCT('José','María','Carlos','Ana','Luis','Sofía','Diego','Valeria','Javier','Gabriela',
                           'Andrés','Camila','Ricardo','Fernanda','Miguel','Daniela','Mario','Andrea','Óscar','Paola') AS a
),
last_names AS (
    SELECT ARRAY_CONSTRUCT('Hernández','López','Martínez','García','Rodríguez','Pérez','Flores','Ramírez','Rivera','Cruz',
                           'Gómez','Morales','Alvarado','Castillo','Mejía','Ayala','Romero','Portillo','Guevara','Chávez') AS a
)
SELECT
    'EXTERNADO_SJ'                                             AS institution_id,
    'EXT-' || LPAD(n.i::STRING, 6, '0')                       AS student_code,
    f.a[MOD(n.i * 7, 20)]::STRING || ' ' ||
    l.a[MOD(n.i * 13, 20)]::STRING || ' ' ||
    l.a[MOD(n.i * 17 + 3, 20)]::STRING                        AS full_name,
    1 + MOD(n.i, 8)                                           AS grade_2023,
    -- habilidad entre 4.5 y 9.8; la mayoría alrededor de 7.6
    LEAST(9.8, GREATEST(4.5, NORMAL(7.6, 1.0, HASH(n.i, 'ability'))))::NUMBER(4,2) AS ability
FROM n, first_names f, last_names l;

-- ---------------------------------------------------------------------
-- 2. Notas crudas (como las exportaría el SIS).
--    T1..T3 = ability + sesgo de materia + ruido; NF = promedio T1..T3 (1 decimal).
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE RAW_SIS_GRADES (
    grade_row_id     NUMBER,
    institution_id   VARCHAR(30),
    student_code     VARCHAR(20),
    academic_year    INT,
    grade_number     INT,
    term             VARCHAR(5),
    subject_name     VARCHAR(50),
    grade            NUMBER(5,2),
    source_system    VARCHAR(30),
    exported_at      TIMESTAMP_NTZ
);

INSERT INTO RAW_SIS_GRADES
WITH years AS (
    SELECT column1 AS academic_year FROM VALUES (2023),(2024),(2025),(2026)
),
subjects AS (
    SELECT column1 AS subject_name, column2 AS bias
    FROM VALUES ('Lenguaje', 0.2), ('Matemáticas', -0.4), ('Sociales', 0.3),
                ('Ciencias', -0.1), ('Inglés', 0.0)
),
terms AS (
    SELECT column1 AS term FROM VALUES ('T1'),('T2'),('T3')
),
partial AS (
    SELECT s.institution_id, s.student_code, y.academic_year,
           s.grade_2023 + (y.academic_year - 2023) AS grade_number,
           t.term, sub.subject_name,
           ROUND(LEAST(10, GREATEST(0,
               s.ability + sub.bias + NORMAL(0, 0.6, HASH(s.student_code, y.academic_year, sub.subject_name, t.term))
           )), 1) AS grade
    FROM SIS_STUDENTS s
    CROSS JOIN years y
    CROSS JOIN subjects sub
    CROSS JOIN terms t
),
final AS (
    SELECT institution_id, student_code, academic_year, grade_number,
           'NF' AS term, subject_name, ROUND(AVG(grade), 1) AS grade
    FROM partial
    GROUP BY 1,2,3,4,5,6
)
SELECT ROW_NUMBER() OVER (ORDER BY student_code, academic_year, subject_name, term) AS grade_row_id,
       institution_id, student_code, academic_year, grade_number, term, subject_name, grade,
       'SIS_EXPORT' AS source_system,
       TIMESTAMP_NTZ_FROM_PARTS(academic_year, 12, 15, 8, 0, 0) AS exported_at
FROM (SELECT * FROM partial UNION ALL SELECT * FROM final);

-- ---------------------------------------------------------------------
-- 3. Registros defectuosos a propósito (los detecta y aparta dbt):
--    a) 300 notas fuera de rango (> 10 o < 0) -> error de digitación
--    b) 200 notas de estudiantes que no existen en SIS_STUDENTS
--    c) 300 filas duplicadas (misma clave natural, reexportadas)
--    d) 200 notas nulas
-- ---------------------------------------------------------------------
INSERT INTO RAW_SIS_GRADES
SELECT 2000000 + ROW_NUMBER() OVER (ORDER BY grade_row_id), institution_id, student_code, academic_year,
       grade_number, term, subject_name,
       IFF(MOD(grade_row_id, 2) = 0, grade * 10, -grade),     -- 7.5 -> 75 (coma omitida) o negativa
       'SIS_EXPORT', exported_at
FROM RAW_SIS_GRADES
WHERE grade_row_id < 2000000 AND MOD(grade_row_id, 4000) = 17;

INSERT INTO RAW_SIS_GRADES
SELECT 3000000 + ROW_NUMBER() OVER (ORDER BY grade_row_id), institution_id,
       'EXT-9' || LPAD((ROW_NUMBER() OVER (ORDER BY grade_row_id))::STRING, 5, '0'),
       academic_year, grade_number, term, subject_name, grade, 'SIS_EXPORT', exported_at
FROM RAW_SIS_GRADES
WHERE grade_row_id < 2000000 AND MOD(grade_row_id, 6000) = 29;

INSERT INTO RAW_SIS_GRADES
SELECT 4000000 + ROW_NUMBER() OVER (ORDER BY grade_row_id), institution_id, student_code, academic_year,
       grade_number, term, subject_name, grade, 'SIS_EXPORT', DATEADD(day, 1, exported_at)
FROM RAW_SIS_GRADES
WHERE grade_row_id < 2000000 AND MOD(grade_row_id, 4000) = 1999;

INSERT INTO RAW_SIS_GRADES
SELECT 5000000 + ROW_NUMBER() OVER (ORDER BY grade_row_id), institution_id, student_code, academic_year,
       grade_number, term, subject_name, NULL, 'SIS_EXPORT', exported_at
FROM RAW_SIS_GRADES
WHERE grade_row_id < 2000000 AND MOD(grade_row_id, 6000) = 3001;

-- ---------------------------------------------------------------------
-- 4. Verificación
-- ---------------------------------------------------------------------
SELECT COUNT(*) AS total_rows,
       COUNT_IF(grade_row_id < 2000000)                 AS clean_rows,
       COUNT_IF(grade_row_id >= 2000000)                AS injected_bad_rows,
       COUNT(DISTINCT student_code)                     AS students,
       MIN(academic_year) AS first_year, MAX(academic_year) AS last_year
FROM RAW_SIS_GRADES;
