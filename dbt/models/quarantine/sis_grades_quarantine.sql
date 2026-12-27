-- Registros apartados: no llegan al mart ni al agente. Se revisan y corrigen en el SIS.
select
    grade_row_id,
    institution_id,
    student_code,
    academic_year,
    term,
    subject_name,
    grade,
    exported_at,
    rejection_reason,
    current_timestamp() as quarantined_at
from {{ ref('stg_sis_grades') }}
where rejection_reason is not null
