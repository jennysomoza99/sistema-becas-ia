# Scholarship Triage Agent · Snowflake AI Bootcamp Capstone

An AI agent built entirely on Snowflake that triages scholarship applications for a private school
in El Salvador (Colegio Externado de San José). Families submit scanned forms, report cards, income
certificates, utility bills and, later, a home-visit report with photos. The agent reads every
document with Cortex AI, checks the program rules, raises alerts for a human reviewer, decides the
next action for each application and writes a cited justification for the scholarship committee.

**The AI reads and writes; SQL decides.** Every decision is deterministic and auditable. The AI only
extracts data from documents and drafts the justification text, and both outputs are validated in
SQL before they are used.

---

## 1. Problem

Each year the school's committee reviews hundreds of applications by hand. Each one has 5 to 10 scanned
documents in Spanish, with different formats, handwriting and photos. Staff must:

- verify the declared income against the income certificates;
- check the academic rules (average, failed subjects, grade restrictions);
- detect missing or wrong documents;
- calculate how much tuition coverage the family needs;
- move each application through 3 stages: documents → parent interview → home visit.

This is slow and error-prone, and it is hard to explain afterwards why a family got a given coverage.

## 2. Solution

| Stage | What the agent does | Result |
|---|---|---|
| 1 · Documents | Parses and extracts every document, verifies income, checks eligibility rules R1–R5, R9 | Request a correction, escalate, mark not eligible, or wait for the interview |
| 2 · Interview | Loads the parent interview (Google Form CSV) and compares it with the form | Escalate if the family situation does not match, or wait for the home visit |
| 3 · Home visit | Extracts the visit report, analyzes the house photos, compares income, expenses and habitability | Suggest a scholarship with a final coverage % |

Every step writes to an action log. Alerts go to a **human review queue**. A reviewer can resolve,
dismiss or reject an alert, or approve an exception to a rule, and the agent recalculates.

## 3. Architecture

```mermaid
flowchart LR
    subgraph SRC["Sources"]
        direction TB
        DOCS["Scanned documents<br/>PDF · JPG"]
        PHOTOS["Home photos"]
        CSV["Interview CSV"]
        SIS[("School records<br/>1.2M rows")]
    end

    subgraph AI["Cortex AI · new files only"]
        direction TB
        PARSE["AI_PARSE_DOCUMENT"]
        EXTRACT["AI_EXTRACT<br/>versioned prompts"]
        VISION["AI_COMPLETE<br/>photo analysis"]
    end

    subgraph DBT["dbt"]
        direction TB
        MART["Staging → Quarantine → Mart<br/>23 tests"]
    end

    subgraph AGENT["Triage agent · SQL"]
        direction TB
        TABLES["Clean tables"]
        RULES["Rules & alerts"]
        DECIDE["Decision<br/>+ action log"]
        JUSTIFY["Justification<br/>template or AI_COMPLETE"]
    end

    subgraph UI["Committee"]
        direction TB
        APP["Streamlit app"]
        HUMAN["Human review<br/>alerts · exceptions"]
    end

    DOCS --> PARSE --> EXTRACT --> TABLES
    PHOTOS --> VISION --> TABLES
    CSV --> TABLES
    SIS --> MART --> RULES
    TABLES --> RULES --> DECIDE --> JUSTIFY --> APP
    APP --> HUMAN
    HUMAN -. recalculate .-> DECIDE

    classDef src fill:#EEF2F7,stroke:#8A9BB0,color:#1F2D3D
    classDef ai fill:#E8F1FB,stroke:#4A90D9,color:#1F2D3D
    classDef sql fill:#EAF6EE,stroke:#4CAF7A,color:#1F2D3D
    classDef dbt fill:#FFF4E5,stroke:#F0A04B,color:#1F2D3D
    classDef ui fill:#F3EEFA,stroke:#8E6CC8,color:#1F2D3D
    class DOCS,PHOTOS,CSV,SIS src
    class PARSE,EXTRACT,VISION ai
    class TABLES,RULES,DECIDE,JUSTIFY sql
    class MART dbt
    class APP,HUMAN ui
```

`SP_RUN_PIPELINE('EXTERNADO_SJ')` runs the 10 steps in order:
inventory → parse → photos → classify → extract → interviews → load → review queue → decide → justify.
The task `PIPELINE_HOURLY_TASK` can schedule it; it is suspended for the demo.

## 4. Data

### Real applications (documents provided by the school, anonymized)

| Application | What it demonstrates | Agent action | Stage | Coverage |
|---|---|---|---|---|
| APP_023 | Complete case: form, report card, income certificate, bills, interview, home visit and 7 photos | Suggest scholarship | 3 | 80 % |
| APP_128 | A new student submitted a report card from this same school (not allowed) | Request document correction | 1 | — |
| APP_133 | Two siblings; verified income $1,629.82 is above the $1,600 limit | Escalate: income over limit (committee decides) | 1 | — |

All 3 match the expected outcome in `GROUND_TRUTH` (action, stage and coverage).

### Structured data at scale: school records + dbt (1M+ rows)

The school's information system (SIS) holds the official grades of every enrolled student. For active
students, the agent uses these grades for rules R3 and R9 instead of the scanned report card. It also
raises an alert if a submitted report card does not match the official record. The SIS data is
synthetic (`sql/13_sis_synthetic_grades.sql`, deterministic) plus the real applicants' records
(`sql/14_sis_link.sql`).

**Grain of `RAW_SIS_GRADES`:** one row per student × school year (2023–2026) × term (T1, T2, T3, final) × core subject (5).
15,000 students × 4 × 4 × 5 = 1,200,000 clean rows, plus 1,000 bad rows injected on purpose
(300 out of range, 200 unknown student, 300 duplicates, 200 null grades), plus 60 rows for the real applicants.

| dbt model | Type | Rows |
|---|---|---|
| `stg_sis_grades` | view | 1,201,060 (every raw row, with a rejection reason or NULL) |
| `sis_grades_quarantine` | table | 1,000 |
| `mart_student_yearly_grades` | table | 60,003 (student × year; R3/R9 thresholds read from `ELIGIBILITY_RULES` per institution) |

**dbt build: 23 / 23 tests passed.** The tests cover unique keys, not null, relationships, accepted
values, the 0–10 range, 5 subjects per student-year, and a reconciliation test (valid + quarantined = raw).
Full output: [`docs/dbt_build_output.txt`](docs/dbt_build_output.txt).

Count query:

```sql
SELECT 'RAW_SIS_GRADES' AS object, COUNT(*) AS row_count FROM RAW_SIS_GRADES
UNION ALL SELECT 'STG_SIS_GRADES (valid)', COUNT_IF(rejection_reason IS NULL) FROM STG_SIS_GRADES
UNION ALL SELECT 'SIS_GRADES_QUARANTINE', COUNT(*) FROM SIS_GRADES_QUARANTINE
UNION ALL SELECT 'MART_STUDENT_YEARLY_GRADES', COUNT(*) FROM MART_STUDENT_YEARLY_GRADES;
-- 1,201,060 | 1,200,060 | 1,000 | 60,003
```

## 5. Agent actions and human in the loop

| Action | When |
|---|---|
| Request document correction | A wrong document was submitted (e.g. report card from the wrong grade or school) |
| Escalate: income over limit | Verified income is above the program limit (R5); the committee decides |
| Not eligible | Another rule fails and no exception was approved |
| Waiting for parent interview / home visit | The current stage is complete |
| Incomplete after interview | Documents still missing after the interview |
| Escalate: interview contradicts form | The interview does not confirm the family situation |
| Waiting for committee review | A committee member opened a manual review |
| Suggest scholarship | All 3 stages complete; the final coverage % is suggested |
| Rejected by committee | A reviewer rejected the application |

- **Action log:** `AGENT_ACTION_LOG` keeps every new or changed decision (with the previous action and
  the evidence) and every alert sent to review. `PIPELINE_RUN_LOG` keeps each step of each run.
- **Review queue:** `AGENT_REVIEW_QUEUE` holds one task per alert, with priority, message and evidence
  (file, page and the compared values). An alert closes automatically when it disappears, for example
  when the missing document arrives.
- **Human decisions:** from the Streamlit app a reviewer resolves, dismisses or rejects alerts and
  approves exceptions to a specific rule (`APPLICATION_EXCEPTIONS`), then clicks "Recalculate decisions".

## 6. Streamlit app (`streamlit/`)

| Tab | Content |
|---|---|
| Applications | Decision per application. The detail view shows the justification, coverage breakdown, rules (colored by result), exception approval and alerts |
| Review queue | Filter and review alerts; resolve, dismiss, reject or reopen them; recalculate decisions; update a justification (AI, with confirmation) |
| Agent history | Timeline of agent decisions and human reviews; pipeline runs |
| Traceability | Every data point with its source file, page and quote, the official school record and the documents received |
| Labeling & evaluation | Human labeling of the extracted fields and accuracy results |

## 7. AI usage and cost controls

| Function | Used for |
|---|---|
| `AI_PARSE_DOCUMENT` | Text and layout of every page |
| `AI_EXTRACT` | Structured fields per document type, with prompts stored in a table |
| `AI_COMPLETE` (vision) | Habitability level of the home photos |
| `AI_COMPLETE` (`claude-sonnet-4-5`) | Justification text, only for final or escalation actions |

Cost controls:

- **Only new files use AI.** An MD5 fingerprint per file skips files already parsed or extracted.
- **Versioned prompts** (`DOC_TYPE_CONFIG`) with `reextract_scope`. A new prompt version applies only
  to new documents unless you choose otherwise. See [`docs/prompt_history.md`](docs/prompt_history.md)
  for the 11 iterations of the justification prompt and why each one was needed.
- **Closed applications are frozen.** They are never re-evaluated and never call AI again.
- **Templates instead of AI.** Intermediate actions use SQL templates (free). AI is used only for
  "suggest scholarship", "not eligible" and the escalations (`TRIAGE_ACTIONS.justification_mode`).
- **Reuse.** If the same decision was already justified, the validated text is reused instead of
  calling AI again.
- **Validation before publishing.** A justification is published only if it is valid JSON, has the same
  action and coverage as SQL, cites real files, stays within 200 words, states the correct balance and
  contains no forbidden phrases. Every attempt is stored in `RAW_JUSTIFICATION_RESULTS`.
- **Inspect before you pay.** `STG_EXTRACTION_QUEUE` and `JUSTIFICATION_INPUTS` show exactly what would
  be sent to AI.

## 8. Evaluation

**Decisions vs. ground truth.** 3 / 3 applications match the expected action, stage and coverage
(`sql/99_checks.sql`, section 7).

**Extraction accuracy.** `AI_EXTRACT` output is compared with human labels, field by field, for the
85 fields the agent uses across the 3 real applications. The fields are income, expenses, students
and grades, report card grades, utility bills and the home visit. Labels are entered in the app and
stored in `EXTRACTION_GROUND_TRUTH`. Accuracy is computed in `EXTRACTION_ACCURACY` and the errors are
listed in `EXTRACTION_ERRORS` (`sql/15_extraction_labels.sql`).

**Overall: 80 / 85 fields correct, 94.1 %.**

| Document type | Labeled | Correct | Accuracy |
|---|---|---|---|
| Report card | 22 | 22 | 100 % |
| Utility bills | 7 | 7 | 100 % |
| Socioeconomic form | 41 | 39 | 95.1 % |
| Income certificate | 9 | 8 | 88.9 % |
| Home visit report | 6 | 4 | 66.7 % |

| Field group | Labeled | Accuracy |
|---|---|---|
| Report card grades | 16 | 100 % |
| Expenses | 6 | 100 % |
| Utility bills | 7 | 100 % |
| Students (names, grades, fees) | 22 | 95.5 % |
| Income | 20 | 95.0 % |
| Identity (names, form number, school) | 10 | 90.0 % |
| Home visit | 4 | 50.0 % |

The 5 errors and how the system handles them:

| Application | Field | AI value | True value | Handling |
|---|---|---|---|---|
| APP_023 | Home visit: date | 2016-11-30 | 2026-11-30 | Fixed with `MANUAL_CORRECTIONS`; the AI value is kept for audit |
| APP_023 | Home visit: household members | 1 | 4 | Fixed with `MANUAL_CORRECTIONS` |
| APP_023 | Income certificate: employee name | "Mujer Mujer le Mujer" | (anonymized, empty) | Not used in any rule |
| APP_133 | Form: guardian 2 declared salary | $1250 | $750 | Fixed with `MANUAL_CORRECTIONS`; verified income uses $750 (the mother has no income certificate) |
| APP_133 | Form: student 2 current fee | $103 | $168 | The "younger sibling pays a higher fee" alert is valid with either value. Grade 5 has no official 2027 fee, so the coverage calculation uses this value; it does not change the action (income over limit) but should be corrected with `MANUAL_CORRECTIONS` before the committee sets a coverage |

Takeaways:

- Report cards (including the grades table) and utility bills were 100 % correct, and so were all
  expense totals.
- The errors are dates, counts, amounts and names; 4 of the 5 are single fields of the form, the
  certificate or the visit report.
- None of the 5 errors changed an agent decision: all 3 decisions still match the ground truth.
  The 3 errors that affect a rule (visit date, household members, declared salary) were caught and
  fixed through `MANUAL_CORRECTIONS`, which keeps the original AI value for audit. One error (a fee used
  in a provisional coverage calculation) was found only through labeling. This shows why labeled
  evaluation matters even when the decisions are right. Rules also rely on
  verified sources (income certificates, official school records), and alerts route doubtful values
  to a human reviewer.

> With 3 applications this demonstrates the evaluation method, not a statistically significant accuracy.

## 9. How to run

Run the scripts in Snowflake as role `AI_AGENTS_JENNYSOMOZA9912497`, warehouse `COMPUTE_WH`, schema
`BOOTCAMP.STUDENT_JENNYSOMOZA`.

| Order | File | Purpose |
|---|---|---|
| 1 | `sql/01_setup_snowflake.sql` | Stages and core tables |
| 2 | `sql/02a_ingest_objects.sql`, `sql/02b_ingest_procedures.sql` | File inventory, document parsing, photo analysis |
| 3 | `sql/03_ground_truth.sql` | Expected outcomes for the real cases |
| 4 | `sql/04_doc_type_config.sql` | Institutions, subject mapping, active prompts |
| 5 | `sql/05a_extraction_objects.sql`, `sql/05b_extraction_procedures.sql` | Classification, extraction, clean tables |
| 6 | `sql/07_triage_config.sql` | Fees, coverage rules, eligibility rules, actions |
| 7 | `sql/08_interviews_ingest.sql` | Parent interview CSV |
| 8 | `sql/09_triage_alerts.sql` | Alerts and review queue |
| 9 | `sql/13_sis_synthetic_grades.sql`, then `dbt build`, then `sql/14_sis_link.sql`, then `dbt build` again | School records and dbt mart |
| 10 | `sql/10_triage_decisions.sql`, `sql/11_justify_decisions.sql` | Decision and justification |
| 11 | `sql/06_pipeline_task.sql` | `SP_RUN_PIPELINE` and the (suspended) task |
| 12 | `CALL SP_RUN_PIPELINE('EXTERNADO_SJ');` | Run the agent |
| 13 | `sql/15_extraction_labels.sql` | Labeling table and accuracy views |
| — | `sql/99_checks.sql`, `sql/12_demo_app023.sql` | Checks and the stage-by-stage demo for APP_023 |

**dbt** (from the repository root, with `profiles.yml` for profile `sistema_becas`):

```bash
dbt build --project-dir dbt
```

**Streamlit:** open `streamlit/streamlit_app.py` in a Snowflake Workspace and click **Run**, with role
`AI_AGENTS_JENNYSOMOZA9912497`.

## 10. Limitations and next steps

- **Multiple institutions.** The configuration is already per institution (rules, prompts, fees,
  actions). For production: one role per institution, a **row access policy** on `institution_id`,
  and the Streamlit app with caller's rights, so each committee only sees its own students.
- **Orchestration.** dbt runs when new SIS grades arrive. In production it would be a task
  (`EXECUTE DBT PROJECT`) that runs before the agent's task.
- **Language.** Documents, alert details and justifications are in Spanish, which is the language of
  the school. The app is in English.
- **Small evaluation set.** 3 real cases. Next step: synthetic documents, whose ground truth is known
  by construction.

## 11. Repository structure

```
sql/         Snowflake objects and procedures (run order above)
dbt/         dbt project: staging, quarantine and mart for the school records
streamlit/   Committee app (Streamlit in Snowflake)
docs/        dbt build output, prompt history, demo script
```
