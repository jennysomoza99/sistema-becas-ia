# Demo script (about 7 minutes)

App: open `streamlit/streamlit_app.py` in the Workspace with role `AI_AGENTS_JENNYSOMOZA9912497` and click **Run**.
No step of this demo calls AI, except the optional step 6b.

## 1. The problem (30 s)
- The committee of Colegio Externado de San José reviews every scholarship application by hand: 5 to 10
  scanned documents in Spanish per family, 3 stages (documents → parent interview → home visit).
- The agent reads the documents with Cortex AI, applies the program rules in SQL, sends doubtful cases
  to a human and writes a cited justification. **The AI reads and writes; SQL decides.**

## 2. Architecture (45 s)
- Show the Mermaid diagram in `README.md`.
- One call runs the 10 steps: `CALL SP_RUN_PIPELINE('EXTERNADO_SJ');`. Re-running it costs nothing
  when there are no new files: MD5 fingerprints, versioned prompts and frozen closed applications.

## 3. Applications tab (1 min 30 s)
1. The header shows the last pipeline update, the number of applications, how many are closed and
   the pending alerts.
2. The table shows the 3 real cases and 3 different outcomes. Click a row to open it.
3. **APP_023 · Suggest scholarship (stage 3, 80 %).**
   - Justification: cited text written by AI and validated in SQL. It is in Spanish, for the committee.
   - Coverage: income, expenses, balance, reserve and fees give the 80 %.
   - Rules: the colored result column; the evaluated value; the grades come from the **official school record**.
   - Alerts for this application: home-visit income and expenses differ. They are informational and
     do not block the decision.
4. **APP_128 · Request document correction.** A new student submitted a report card from this same
   school. The justification comes from a SQL template, with no AI.
5. **APP_133 · Escalate: income over limit.** Verified income is $1,629.82, above the $1,600 limit.
   Two siblings; grades taken from the school record (the family did not attach report cards).

## 4. Traceability tab (45 s)
- Pick APP_023: every data point with its file, page and quote.
- The official school record built with dbt (average and grades by subject), and the documents received.

## 5. Agent history tab (45 s)
- APP_023 timeline: first decision "Waiting for parent interview" → "Waiting for home visit" →
  "Suggest scholarship". The application moved through the 3 stages as documents arrived.
- Alerts sent to human review, and alerts closed automatically by the agent when the issue disappeared.
- Pipeline runs: each step with its result.

## 6. Human in the loop, live (1 min 30 s)
**a) Approve an exception (no AI).**
1. Select APP_133 → Applications → *Approve an exception* → R5 · Family.
2. Reason: "Committee approves income exception: two children in the program." Click **Approve exception**.
3. Review queue tab → **Recalculate decisions**.
4. Back on Applications, APP_133 is no longer escalated: R5 shows "Exception approved" (yellow) and the
   action changes to **Waiting for parent interview**. Stage 1 is complete; it reaches stage 2 when the
   interview is recorded, and the family must bring the missing water bill. The new action uses a template,
   so there is no AI cost.

**b) Optional: update justification.** This is only needed if the new action is justified with AI.
The app shows a warning and asks for confirmation before making 1 AI call.

**c) Review an alert.** Review queue tab → pick APP_133 "Younger sibling pays a higher fee" →
**Dismiss**, with a note → it appears in Agent history under the reviewer's name.

## 7. Data at scale with dbt (45 s)
- `RAW_SIS_GRADES`: 1,201,060 rows (student × year × term × subject).
- `dbt build`: PASS=23 (4 models + 19 data tests), 1,000 bad rows go to quarantine, and the mart has 60,003 rows
  (`docs/dbt_build_output.txt`).
- The R3/R9 thresholds come from `ELIGIBILITY_RULES` per institution, not from the code.

## 8. Evaluation (45 s)
- Labeling & evaluation tab: 85 extracted fields labeled by a person; **94.1 %** accuracy.
- Report cards and utility bills: 100 %. Errors: dates, counts and amounts. The ones that affect a rule were
  corrected with `MANUAL_CORRECTIONS`, which keeps the AI value for audit.
- Decisions: 3 / 3 match the ground truth.

## 9. Close (15 s)
- Cost controls: AI only for new files, templates instead of AI for intermediate stages, validated
  justifications, closed applications never call AI again.
- Next steps: row access policies for several institutions, and synthetic documents for a larger evaluation.

---

## After recording: undo the live changes

```sql
USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
-- 6a: deactivate the demo exception
UPDATE APPLICATION_EXCEPTIONS SET active = FALSE
 WHERE application_id = 'APP_133' AND rule_id = 'R5' AND active;
-- 6c: reopen the dismissed alert
UPDATE AGENT_REVIEW_QUEUE
   SET status = 'PENDING', resolved_by = NULL, resolved_at = NULL, resolution_notes = NULL
 WHERE application_id = 'APP_133' AND issue_code = 'CUOTA_HERMANOS_INCONSISTENTE';
CALL SP_SYNC_REVIEW_QUEUE('EXTERNADO_SJ');
CALL SP_DECIDE_TRIAGE('EXTERNADO_SJ');
-- APP_133 returns to "Escalate: income over limit". Check that its decision_hash equals justification_hash
-- (the earlier validated text applies) BEFORE calling the next line; if they differ, it makes 1 AI call.
SELECT decision_hash = justification_hash AS justification_still_valid FROM TRIAGE_DECISIONS WHERE application_id = 'APP_133';
-- Only if FALSE: CALL SP_JUSTIFY_DECISIONS('EXTERNADO_SJ', 'APP_133');  -- reuses a validated text for the same hash if one exists
```
