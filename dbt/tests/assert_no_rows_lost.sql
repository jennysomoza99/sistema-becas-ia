-- Conciliación: válidas + cuarentena = total crudo. Falla si se pierde o duplica alguna fila.
with counts as (
    select
        (select count(*) from {{ source('sis', 'raw_sis_grades') }})                              as raw_rows,
        (select count(*) from {{ ref('stg_sis_grades') }} where rejection_reason is null)          as valid_rows,
        (select count(*) from {{ ref('sis_grades_quarantine') }})                                  as quarantined_rows
)
select *
from counts
where raw_rows != valid_rows + quarantined_rows
