-- Cada fila cruda con su motivo de rechazo (NULL = válida).
-- Prioridad: nula > fuera de rango > estudiante inexistente > duplicada.
with raw as (
    select * from {{ source('sis', 'raw_sis_grades') }}
),

flagged as (
    select
        r.grade_row_id,
        r.institution_id,
        r.student_code,
        r.academic_year,
        r.grade_number,
        r.term,
        r.subject_name,
        r.grade,
        r.exported_at,
        -- duplicados: misma clave natural; se conserva la exportación más reciente.
        -- Solo compiten filas que pasan las demás validaciones (una copia mala no desplaza a la válida).
        iff(r.grade between 0 and 10 and s.student_code is not null,
            row_number() over (
                partition by r.institution_id, r.student_code, r.academic_year, r.term, r.subject_name,
                             (r.grade between 0 and 10 and s.student_code is not null)
                order by r.exported_at desc, r.grade_row_id desc
            ), 1) as dup_rank,
        s.student_code is not null as student_exists
    from raw r
    left join {{ ref('stg_sis_students') }} s
        on s.institution_id = r.institution_id
       and s.student_code   = r.student_code
)

select
    grade_row_id,
    institution_id,
    student_code,
    academic_year,
    grade_number,
    term,
    subject_name,
    grade,
    exported_at,
    case
        when grade is null                    then 'NOTA_NULA'
        when grade < 0 or grade > 10          then 'NOTA_FUERA_DE_RANGO'
        when not student_exists               then 'ESTUDIANTE_INEXISTENTE'
        when dup_rank > 1                     then 'DUPLICADO'
    end as rejection_reason
from flagged
