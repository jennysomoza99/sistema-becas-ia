select
    institution_id,
    student_code,
    trim(full_name)  as full_name,
    grade_2023
from {{ source('sis', 'sis_students') }}
