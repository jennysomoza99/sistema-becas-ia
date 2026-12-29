# Scholarship Triage Agent · Snowflake AI Bootcamp Capstone

**Demo video:** https://youtu.be/UdUl6N73wys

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

Each year the school's committee reviews hundreds of applications by hand, and the process takes up to 2 months. Each one has 5 to 10 scanned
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

![Architecture of the scholarship triage agent on Snowflake](docs/Arquitectura.png)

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

**dbt build: PASS=23 ERROR=0 (4 models + 19 data tests).** The tests cover unique keys, not null, relationships, accepted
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

### Data sources

| Data | Source | How to reproduce |
|---|---|---|
| Scholarship documents (3 real applications) | Provided by the school, anonymized. Not published in this repository because they contain family data | Upload any application folder to `APPLICATION_DOCS_STAGE` (`APP_xxx/…`) and run `CALL SP_RUN_PIPELINE('EXTERNADO_SJ');` |
| Home-visit photos | Provided with the home-visit report | Upload to `HOME_PHOTOS_STAGE` |
| Parent interviews | Google Form export (CSV) | Upload to `INTERVIEW_RESPONSES_STAGE` |
| School records (1.2M rows) | **Synthetic generator:** `sql/13_sis_synthetic_grades.sql` (deterministic, the same rows on every run) + `sql/14_sis_link.sql` | Run both scripts, then `dbt build --project-dir dbt` |

### What happens when a quality check fails

1. **Bad rows are quarantined, not dropped.** The 1,000 bad rows are excluded from the mart and kept in
   `SIS_GRADES_QUARANTINE` with their reason:

   ```sql
   SELECT rejection_reason, COUNT(*) FROM SIS_GRADES_QUARANTINE GROUP BY 1;
   -- NOTA_FUERA_DE_RANGO 300 | DUPLICADO 300 | ESTUDIANTE_INEXISTENTE 200 | NOTA_NULA 200
   ```

2. **A failing test stops the build.** During development, the test
   `value_between_mart_student_yearly_grades_subjects_count__5__5` **failed with 500 rows**: some
   student-years had fewer than 5 subjects. The test exposed a bug: a bad copy of a grade (null or out of
   range) was winning the duplicate check, so the valid original was dropped. The fix lets only valid rows
   compete in de-duplication (`stg_sis_grades.sql`). After the fix, the build passes with
   `PASS=23 ERROR=0` (`docs/dbt_build_output.txt`), and the reconciliation test `assert_no_rows_lost`
   proves that valid + quarantined = raw.

3. **AI output that fails validation is not published.** A justification that breaks a check (word limit,
   wrong action or coverage, forbidden phrase, unknown citation) is stored with `is_valid = FALSE` in
   `RAW_JUSTIFICATION_RESULTS` and never reaches the committee. This happened several times while tuning
   the prompt; see `docs/prompt_history.md`.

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

### Sample agent action

APP_023, when its home-visit report and photos arrived (from `AGENT_ACTION_LOG`):

| Field | Value |
|---|---|
| `logged_at` | 2026-12-25 23:50 |
| `action_executed` | `DECIDE_TRIAGE` |
| `agent_decision` | `SUGGEST_SCHOLARSHIP` |
| `execution_outcome` | `DECISION_CHANGED` |
| `evidence_summary` | `{"previous_action": "WAIT_HOME_VISIT", "final_stage": 3, "coverage_pct": 80, "decision_hash": "7515f7e1…", "run_id": "1de3a544…"}` |

The same event appears in the app (**Agent history** tab) as
"Decision updated: Waiting for home visit → Suggest scholarship". The **Applications** tab shows the
evidence behind it: rules, coverage breakdown, a cited justification and the alerts.

```sql
SELECT logged_at, action_executed, agent_decision, execution_outcome, evidence_summary
FROM AGENT_ACTION_LOG WHERE application_id = 'APP_023' ORDER BY logged_at;
```

**Demo data route: traceability.** In the **Traceability** tab every extracted field is traced back to
its source file, page and verbatim quote (for example, the habitability "Buena" →
`APP_023/doc_visita_domiciliar.pdf`, page 5).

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

- **Digital application form.** The school's own socioeconomic form could be captured digitally (a web
  form), so it would no longer need AI to be read. It is kept as a scanned document on purpose, to
  connect document AI with the rest of the pipeline. AI remains necessary for the documents the school
  does not control: income certificates, utility bills, report cards from other schools and home photos.
- **Multiple institutions.** The configuration is already per institution (rules, prompts, fees,
  actions). For production: one role per institution, a **row access policy** on `institution_id`,
  and the Streamlit app with caller's rights, so each committee only sees its own students.
- **Orchestration.** dbt runs when new SIS grades arrive. In production it would be a task
  (`EXECUTE DBT PROJECT`) that runs before the agent's task.
- **Language.** Documents, alert details and justifications are in Spanish, which is the language of
  the school. The app is in English.
- **Small evaluation set.** 3 real cases. Next step: synthetic documents, whose ground truth is known
  by construction.

## 11. Design considerations

### Scope

| In scope (this version) | Out of scope (for now) |
|---|---|
| Document extraction for the current cycle (form, report card, income certificate, bills, home-visit report and photos) | Award notifications to families |
| Eligibility rules, verified income and coverage % per family | Tuition discounts and payments |
| Review queue, exceptions and committee app | Sharing data across institutions |
| Official school records (1.2M grade rows) through dbt | Migrating the full historical archive of paper applications |

### Data flow

1. Files are uploaded to Snowflake internal stages (`APPLICATION_DOCS_STAGE`, `HOME_PHOTOS_STAGE`,
   `INTERVIEW_RESPONSES_STAGE`).
2. `RAW_STAGE_INVENTORY` records each file and its MD5. Only new or changed files continue.
3. `AI_PARSE_DOCUMENT` → `RAW_PARSED_PAGES`. SQL classifies each document (`RAW_DOCUMENT_CLASSIFICATION`).
   `AI_EXTRACT` → `RAW_EXTRACTION_RESULTS`. Photos: `AI_COMPLETE` → `RAW_PARSED_PHOTOS`.
4. `SP_LOAD_TABLES` builds clean tables (`SCHOLARSHIP_APPLICATIONS`, `STUDENTS`, `DECLARED_INCOME`,
   `INCOME_PROOFS`, `UTILITY_BILLS`, `ACADEMIC_RECORDS`, `PARENT_INTERVIEWS`, `HOME_VISITS`) and applies
   `MANUAL_CORRECTIONS` on top of the AI values.
5. dbt turns `RAW_SIS_GRADES` into `MART_STUDENT_YEARLY_GRADES`, which the rules read for active students.
6. `TRIAGE_ALERTS` → `AGENT_REVIEW_QUEUE`; `SP_DECIDE_TRIAGE` → `TRIAGE_DECISIONS` + `AGENT_ACTION_LOG`;
   `SP_JUSTIFY_DECISIONS` → justification.
7. The Streamlit app reads these tables and writes the human decisions back (queue status, exceptions).

All processing, including the AI models (Cortex AI), runs inside Snowflake. Documents never leave the account.

### Low-quality input and contradictions

| Situation | What the agent does |
|---|---|
| A field cannot be read (AI returns `NOT_FOUND`) | The rule that needs it becomes *Missing data*. After the interview the application goes to *Incomplete after interview* and is never auto-decided |
| An amount cannot be converted to a number | `MONTO_NO_LEGIBLE` alert for human review |
| A required document is missing (report card, water or electricity bill) | Alert that blocks stage 2. The justification lists what the family must bring to the interview |
| A wrong document (e.g. report card from another grade or from this same school for a new student) | Blocks stage 1 → *Request document correction* |
| The interview contradicts the form | Blocks the application → *Escalate: interview contradicts form* |
| Home-visit income or expenses differ from the form by more than 15 % | Informational alerts for the reviewer |
| The habitability marked in the visit report does not match the level AI assigns to most photos | Informational alert `HABITABILIDAD_NO_COINCIDE` |
| Report card differs from the official school record | Alert; the rules use the official record |
| A value read by AI is wrong | Corrected in `MANUAL_CORRECTIONS`, which keeps the AI value, the corrected value, who corrected it and why |

AI_EXTRACT does not return a confidence score. Instead, low-quality input is detected through
`NOT_FOUND` values, failed conversions and cross-document checks.

### Human authority over decisions

- The agent **suggests**; it never awards. The final action is "Suggest scholarship", and the coverage is
  "suggested, subject to committee approval".
- Exceptions to rules, rejections and alert resolutions are human actions only, with the user and a
  reason recorded.
- Income above the limit and contradictory interviews are always escalated to the committee.

### Reproducibility

- Every extraction stores the prompt version used (`RAW_EXTRACTION_RUNS`). Every justification stores the
  prompt, model, version, raw answer and validation result (`RAW_JUSTIFICATION_RESULTS`).
- Every decision stores the result of each rule, the rule parameters, the coverage calculation, the
  open alerts and the human decisions, plus a `decision_hash` (`TRIAGE_DECISIONS`). Every change is
  logged in `AGENT_ACTION_LOG`. Closed applications are frozen.
- Prompts are versioned in `DOC_TYPE_CONFIG` (`docs/prompt_history.md`), and the code and dbt models
  are versioned in Git.
- Gap: rule parameters (`ELIGIBILITY_RULES`, `COVERAGE_RULES`) are updated in place. They are
  snapshotted inside each decision, but a versioned rules table would be the next step.

### Privacy, ethics and fairness

- **In place:**
  - the sample documents are anonymized;
  - processing stays inside Snowflake;
  - access goes through a dedicated role;
  - every human action is attributed to a user.
- **Fairness by design:**
  - decisions use only program rules (grades, verified income, documents, home visit);
  - no rule uses gender, address or other personal attributes (a gender hint is only used to match an
    income certificate to the right guardian);
  - the AI writes text but does not decide.
- **Next steps for production:**
  - masking policies on names and income for roles that do not need them;
  - row access policies per institution;
  - explicit family consent for photos;
  - periodic bias audits of outcomes (coverage by grade level and by family composition).

### User roles

| Role | What the system provides |
|---|---|
| Scholarship committee | Applications tab: decision, justification, coverage breakdown and rules; approves exceptions and rejects applications |
| Social outreach coordinator | Review queue: prioritized alerts with evidence; records the interview and home visit; resolves or dismisses alerts |
| Reviewer of extracted data | Traceability tab: compare each value with its source quote. Labeling tab: mark values Correct / Wrong to **measure** accuracy (`EXTRACTION_GROUND_TRUTH`; it does not change decisions). To **fix** a value the agent uses, add it to `MANUAL_CORRECTIONS` (currently with SQL; an in-app correction form is a next step) |
| Data engineer / admin | Prompts, rules, fees and actions as configuration tables; pipeline runs and the dbt project |

### Success metrics

| Metric | Result in this prototype | Target for a pilot |
|---|---|---|
| Extraction accuracy (labeled fields) | 94.1 % (80 / 85) | ≥ 95 % |
| Decisions matching the expected outcome | 3 / 3 | ≥ 95 % on a labeled sample |
| Decisions with a cited justification and a full rule trace | 100 % | 100 % |
| AI calls when nothing changed | 0 | 0 |
| Time to complete the review process | Today, up to 2 months (manual process) | Measure in a pilot; the agent processes an application's documents in one pipeline run |

Baseline: the school's manual process currently takes up to 2 months to complete. The pilot should
measure the new end-to-end time against that baseline.

### Terminology

- **Coverage %:** the share of the monthly tuition the scholarship covers. The program's coverage
  categories correspond to the levels produced by `ROUND_COVERAGE` (`COVERAGE_RULES`).
- **OCR (optical character recognition):** done here by `AI_PARSE_DOCUMENT`.
- **LLM (large language model):** used through Cortex `AI_EXTRACT` and `AI_COMPLETE`.
- **dbt (data build tool):** SQL transformations with tests.
- **SIS (student information system):** the school's official academic records.

## 12. Repository structure

```
sql/         Snowflake objects and procedures (run order above)
dbt/         dbt project: staging, quarantine and mart for the school records
streamlit/   Committee app (Streamlit in Snowflake)
docs/        dbt build output, prompt history, demo script
```
