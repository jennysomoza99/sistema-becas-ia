# Prompt history

All prompts live in `DOC_TYPE_CONFIG` (one row per institution, document type and version).
`sql/04_doc_type_config.sql` only defines the **active** version of each prompt; older versions
stay in the table, inactive, so every extraction and justification can be traced to the exact
prompt that produced it (`RAW_EXTRACTION_RUNS.config_version`, `RAW_JUSTIFICATION_RESULTS.config_version`).

Changing a prompt = insert `version + 1`, deactivate the previous one, and choose
`reextract_scope`:

| `reextract_scope` | Re-runs AI on documents already extracted with an older version? |
|---|---|
| `NEW_ONLY` (default) | No. Only new or changed files (new MD5) use the new version. |
| `ACTIVE_CYCLE` | Yes, for open applications of the current scholarship year. Closed applications never re-run AI. |
| `ALL` | Yes, everything (evaluation only). |

## Socioeconomic form (`formulario_socioeconomico`, AI_EXTRACT) — active: v3

| Version | Change | Why |
|---|---|---|
| v1 | Gross income per parent (pp. 5-6) separated from the family net income (p. 8); siblings from the first table (p. 3). | First version. |
| v2 | Guardians 1/2 with name, relationship, employer and job; working-sibling contributions (p. 7); remittances (p. 8). | The guardian is not always the father/mother (grandparents, uncles, tutors), and income from siblings and remittances was being missed. |
| v3 | Same fields as v2, without hard-coded years ("grade in 2027" → "grade next year"). | The form is reused every year. `NEW_ONLY`, so forms already extracted with v2 were **not** re-extracted. |

## Justification (`justificacion`, AI_COMPLETE) — active: v11

The AI only **writes** the justification. The action, stage and coverage are decided by SQL
(`SP_DECIDE_TRIAGE`). Each answer is validated in SQL before it is published: valid JSON, same
action, same coverage, citations to real files, word limit, balance amount and forbidden phrases.

| Version | Change | Why (issue found while testing) |
|---|---|---|
| v1 | Justification with citations; AI does not decide. | First version. |
| v2 | Breakdown of verified income and explanation of the coverage calculation. | APP_023: income was attributed to the wrong document. |
| v3 | `cobertura_pct` required (`-1` = no coverage). | The model omitted the coverage field, so the control could not compare it. |
| v4 | SQL templates for intermediate stages; AI only for final/escalation actions; suggestion tone; 200 words. | Intermediate stages do not need AI (cost), and stage 1 must read as a suggestion, not a decision. |
| v5 | Which actions use AI moved out of the prompt into `TRIAGE_ACTIONS`. | Configuration belongs in a table, not in the prompt. |
| v6 | Strict word limit; alerts grouped by priority. | APP_133: 231 words and a wrong alert count. |
| v7 | Coverage explained only with the official calculation. | APP_023: the model recalculated the balance with home-visit expenses. |
| v8 | Suggestion tone in the final stage; no internal codes; forbidden phrases ("se asigna", "cobertura final"...). | APP_023: text said the scholarship "is assigned" and showed task IDs. |
| v9 | Removed "se asigna" from the prompt's own instruction; target 170 words. | Root cause of v8 rejections was the prompt itself. |
| v10 | The alerts paragraph is built by SQL, not by the AI; target 130 words. | Texts kept exceeding 200 words (201, 201, 217). |
| v11 | Actions without coverage must not mention "suggested" or "provisional" coverage. | APP_133 (escalation) talked about a provisional coverage it does not have. |

## Other documents — active: v1

| Document | AI function | Notes |
|---|---|---|
| Report card (`boleta_notas`) | AI_EXTRACT | Subjects mapped to the program's 5 core subjects via `SUBJECT_MAPPING`. |
| Income certificate (`constancia_ingresos`) | AI_EXTRACT | Verified income uses the net salary. |
| Utility bills (`recibo_servicio`) | AI_EXTRACT | Bills prove delivery of required services; the amount is informative. |
| Home visit report (`informe_visita`) | AI_EXTRACT | Expenses extracted as a table; SQL computes the total. |
