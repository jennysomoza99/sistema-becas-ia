-- Una fila por estudiante y año, solo con notas finales (NF) válidas.
-- Los umbrales de R3 y R9 se leen de ELIGIBILITY_RULES por institución.
with valid_nf as (
    select *
    from {{ ref('stg_sis_grades') }}
    where rejection_reason is null
      and term = 'NF'
),

thresholds as (
    select
        institution_id,
        max(iff(rule_id = 'R3', params:min_average::number(5,2),   null)) as r3_min_average,
        max(iff(rule_id = 'R9', params:passing_grade::number(5,2), null)) as r9_passing_grade
    from {{ source('sis', 'eligibility_rules') }}
    where active and rule_id in ('R3', 'R9')
    group by institution_id
)

select
    g.institution_id,
    g.student_code,
    g.academic_year,
    max(g.grade_number)                         as grade_number,
    count(*)                                    as subjects_count,
    round(avg(g.grade), 2)                      as avg_final_grade,
    min(g.grade)                                as min_final_grade,
    count_if(g.grade < t.r9_passing_grade)      as failed_subjects,
    max(t.r3_min_average)                       as r3_min_average,
    max(t.r9_passing_grade)                     as r9_passing_grade,
    round(avg(g.grade), 2) >= max(t.r3_min_average)        as r3_pass,
    count_if(g.grade < t.r9_passing_grade) = 0              as r9_pass
from valid_nf g
left join thresholds t
    on t.institution_id = g.institution_id
group by g.institution_id, g.student_code, g.academic_year
