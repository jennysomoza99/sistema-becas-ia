"""Scholarship triage - Colegio Externado de San José.

Committee dashboard: agent decisions and justifications, human review queue,
agent history and traceability back to the source documents.

The app never calls AI on its own. The only action that can use AI is
"Update justification", and it requires an explicit confirmation.
Source documents (and therefore justifications and alert details) are in Spanish.
"""
import json
import os

import pandas as pd
import streamlit as st

DB = "BOOTCAMP.STUDENT_JENNYSOMOZA"
INSTITUTION = "EXTERNADO_SJ"
APP_ROLE = "AI_AGENTS_JENNYSOMOZA9912497"   # owner of the project tables

st.set_page_config(page_title="Scholarship triage", layout="wide")
conn = st.connection("snowflake", ttl=os.getenv("SNOWFLAKE_CONNECTION_TTL"))
session = conn.session()
# The procedures run with caller's rights and use unqualified table names: set the schema.
session.use_schema(DB)

# The app runs with the role chosen when it is launched (it cannot switch roles itself).
current_role = session.sql("SELECT CURRENT_ROLE()").collect()[0][0]
if current_role != APP_ROLE:
    st.error(f"The app is running with role **{current_role}**, which cannot read the project tables. "
             f"Run it with role **{APP_ROLE}**.")
    st.stop()

# ---------------------------------------------------------------------------
# Labels (internal codes -> English)
# ---------------------------------------------------------------------------
ACTIONS = {
    "SUGGEST_SCHOLARSHIP":    "Suggest scholarship",
    "ESCALATE_INCOME_LIMIT":  "Escalate: income over limit",
    "ESCALATE_INTERVIEW":     "Escalate: interview contradicts form",
    "NOT_ELIGIBLE":           "Not eligible",
    "REQUEST_DOC_CORRECTION": "Request document correction",
    "WAIT_INTERVIEW":         "Waiting for parent interview",
    "QUARANTINE_INCOMPLETE":  "Incomplete after interview",
    "WAIT_HOME_VISIT":        "Waiting for home visit",
    "WAIT_COMMITTEE":         "Waiting for committee review",
    "COMMITTEE_REJECTED":     "Rejected by committee",
}
ACTION_HELP = {
    "SUGGEST_SCHOLARSHIP":    "All 3 stages completed; final coverage suggestion for the committee.",
    "ESCALATE_INCOME_LIMIT":  "Verified income is above the program limit; the committee decides.",
    "ESCALATE_INTERVIEW":     "The parent interview does not confirm the family situation in the form.",
    "NOT_ELIGIBLE":           "An eligibility rule is not met and no exception was approved.",
    "REQUEST_DOC_CORRECTION": "A wrong document was submitted; the family must correct it.",
    "WAIT_INTERVIEW":         "Stage 1 complete; the parent interview is pending.",
    "QUARANTINE_INCOMPLETE":  "Documents or data are still missing after the interview.",
    "WAIT_HOME_VISIT":        "Stage 2 complete; the home visit (report and photos) is pending.",
    "WAIT_COMMITTEE":         "A committee member opened a manual review.",
    "COMMITTEE_REJECTED":     "The committee rejected the application.",
}
STAGES = {1: "1 · Documents", 2: "2 · Interview", 3: "3 · Home visit"}

RULES = {
    "R1": "New students: only grades 7 to 9",
    "R2": "Returning students: grade 6 or higher last year",
    "R3": "Minimum average of 7 in the 5 core subjects (final grade)",
    "R4": "Maximum 2 children per family in the program",
    "R5": "Verified family income at or below the limit",
    "R8": "Home visit completed (report and photos)",
    "R9": "No failed subjects (final grade)",
}
RESULTS = {
    "PASS": "Passed", "FAIL": "Failed", "EXCEPTED": "Exception approved",
    "NO_DATA": "Missing data", "N/A": "Not applicable", "NOT_REACHED": "Not reached yet",
}
ALERTS = {
    "BOLETA_FALTANTE":                     "Report card missing",
    "BOLETA_GRADO_NO_COINCIDE":            "Report card grade does not match the form",
    "BOLETA_NO_COINCIDE_REGISTRO":         "Report card differs from the school's official record",
    "BOLETA_NUEVO_INGRESO_COLEGIO_PROPIO": "New student submitted a report card from this school",
    "BOLETA_SIN_ASIGNAR":                  "Report card not matched to a student",
    "COMMITTEE_REVIEW":                    "Manual committee review",
    "CONSTANCIA_SIN_ASIGNAR":              "Income certificate not matched to a guardian",
    "CUOTA_HERMANOS_INCONSISTENTE":        "Younger sibling pays a higher fee",
    "EGRESOS_VISITA_DIFIEREN":             "Home-visit expenses differ from the form",
    "ESTUDIANTE_SIN_NOMBRE":               "Student name not found in the form",
    "HABITABILIDAD_NO_COINCIDE":           "Home-visit habitability differs from the photos",
    "INGRESO_ENTREVISTA_DIFIERE":          "Interview income differs from verified income",
    "INGRESO_VISITA_DIFIERE":              "Home-visit income differs from verified income",
    "MONTO_NO_LEGIBLE":                    "Amount read by AI could not be converted to a number",
    "RECIBO_AGUA_FALTANTE":                "Water bill missing",
    "RECIBO_LUZ_FALTANTE":                 "Electricity bill missing",
    "REMESA_SIN_MONTO":                    "Remittance declared without an amount",
    "SITUACION_NO_COINCIDE":               "Interview contradicts the family situation in the form",
}
PRIORITY = {"ALTA": "High", "MEDIA": "Medium", "BAJA": "Low"}
QUEUE_STATUS = {"PENDING": "Pending", "RESOLVED": "Resolved", "DISMISSED": "Dismissed",
                "REJECTED": "Rejected", "AUTO_RESOLVED": "Auto-resolved by the agent"}
STEPS = {
    "REFRESH_INVENTORY":  "Detect new files",
    "PARSE_DOCUMENTS":    "Read documents (AI_PARSE_DOCUMENT)",
    "CLASSIFY_DOCUMENTS": "Classify documents",
    "EXTRACT_DOCUMENTS":  "Extract fields with AI (AI_EXTRACT)",
    "ANALYZE_PHOTOS":     "Analyze home photos with AI",
    "LOAD_TABLES":        "Load structured tables",
    "INGEST_INTERVIEWS":  "Load parent interviews",
    "SYNC_REVIEW_QUEUE":  "Update the review queue",
    "DECIDE_TRIAGE":      "Decide the triage action",
    "JUSTIFY_DECISIONS":  "Write justifications",
}
EVIDENCE = {
    "students_evidence":              "Students (names, grades, fees)",
    "guardian_1_evidence":            "Guardian 1: job and income",
    "guardian_2_evidence":            "Guardian 2: job and income",
    "income_table_evidence":          "Family income and expenses table",
    "remittance_evidence":            "Remittances from abroad",
    "sibling_contributions_evidence": "Contributions from working siblings",
    "family_notes":                   "Family notes",
    "boleta de notas":                "Report card",
    "constancia de ingresos":         "Income certificate",
    "recibo de agua":                 "Water bill",
    "recibo de luz":                  "Electricity bill",
    "recibo de internet":             "Internet bill",
    "informe de visita: evaluator":   "Home visit: evaluator",
    "informe de visita: expenses":    "Home visit: expenses",
    "informe de visita: household":   "Home visit: household members",
    "informe de visita: housing":     "Home visit: housing conditions",
    "informe de visita: income":      "Home visit: income",
}
DOC_TYPES = {"formulario_socioeconomico": "Socioeconomic application form", "boleta_notas": "Report card",
             "constancia_ingresos": "Income certificate", "recibo_servicio": "Utility bill",
             "informe_visita": "Home visit report"}

# Pastel cell colors (readable text)
GREEN, YELLOW, RED, GREY = "#DDF2E3", "#FFF3C4", "#F8D7DA", "#ECEFF1"
RESULT_COLOR = {"Passed": GREEN, "Exception approved": YELLOW, "Missing data": YELLOW,
                "Failed": RED, "Not applicable": GREY, "Not reached yet": GREY}
PRIORITY_COLOR = {"High": RED, "Medium": YELLOW, "Low": GREEN}


def color_by(mapping):
    return lambda v: f"background-color: {mapping[v]}" if v in mapping else ""


def styled(df: pd.DataFrame, column: str, mapping: dict):
    """Pastel background on one column (Styler.map in pandas >= 2.1, applymap before)."""
    sty = df.style
    fn = getattr(sty, "map", None) or sty.applymap
    return fn(color_by(mapping), subset=[column])


def as_obj(v):
    """VARIANT values arrive as JSON text from Snowpark."""
    if v is None or (isinstance(v, float) and pd.isna(v)):
        return None
    if isinstance(v, str):
        try:
            return json.loads(v)
        except ValueError:
            return v
    return v


def money(v):
    return "—" if v is None else f"${float(v):,.2f}"


def safe_md(text: str) -> str:
    """Escape $ so Streamlit does not render amounts as LaTeX."""
    return (text or "").replace("$", r"\$")


# ---------------------------------------------------------------------------
# Data loaders (small tables: one row per application / alert)
# ---------------------------------------------------------------------------
@st.cache_data(ttl=60)
def load_decisions() -> pd.DataFrame:
    return session.sql(f"""
        SELECT d.application_id, d.final_stage, d.agent_action, d.coverage_pct, d.coverage_final,
               d.is_closed, d.blocking_reason, d.justification, d.justification_source,
               d.justification_hash = d.decision_hash AS justification_up_to_date,
               d.rules, d.coverage_detail, d.decided_at,
               (SELECT LISTAGG(COALESCE(s.full_name, s.student_id), ', ') WITHIN GROUP (ORDER BY s.student_id)
                  FROM {DB}.STUDENTS s WHERE s.application_id = d.application_id) AS students
        FROM {DB}.TRIAGE_DECISIONS d
        WHERE d.institution_id = ?
        ORDER BY d.application_id""", params=[INSTITUTION]).to_pandas()


@st.cache_data(ttl=60)
def load_queue() -> pd.DataFrame:
    return session.sql(f"""
        SELECT q.task_id, q.application_id, q.priority, q.issue_code, q.discrepancy_reason,
               q.status, q.evidence, q.created_at, q.resolved_by, q.resolved_at, q.resolution_notes,
               COALESCE(d.is_closed, FALSE) AS is_closed, t.blocks_stage
        FROM {DB}.AGENT_REVIEW_QUEUE q
        JOIN {DB}.SCHOLARSHIP_APPLICATIONS a ON a.application_id = q.application_id
        LEFT JOIN {DB}.TRIAGE_DECISIONS d ON d.application_id = q.application_id
        LEFT JOIN {DB}.ALERT_TYPES t ON t.issue_code = q.issue_code
        WHERE a.institution_id = ?
        ORDER BY q.application_id, DECODE(q.priority, 'ALTA', 1, 'MEDIA', 2, 3), q.issue_code""",
        params=[INSTITUTION]).to_pandas()


@st.cache_data(ttl=300)
def load_rule_config() -> pd.DataFrame:
    return session.sql(f"""
        SELECT rule_id, scope, stage, exceptionable, params
        FROM {DB}.ELIGIBILITY_RULES WHERE institution_id = ? AND active""",
        params=[INSTITUTION]).to_pandas()


def reviewer_note(r) -> str:
    if r["STATUS"] == "AUTO_RESOLVED":
        return "Closed automatically: the agent no longer detects this issue (e.g. the document arrived)."
    if r["STATUS"] == "PENDING":
        return ("Informational only: it does not block the decision." if pd.isna(r["BLOCKS_STAGE"])
                else "Waiting for a reviewer.")
    return r["RESOLUTION_NOTES"] or ""


def reviewer(r) -> str:
    if r["STATUS"] == "AUTO_RESOLVED":
        return "Agent"
    return r["RESOLVED_BY"] or ""


def clear_and_rerun():
    st.cache_data.clear()
    st.rerun()


with st.spinner("Loading applications..."):
    dec = load_decisions()
    queue = load_queue()
    rule_cfg = load_rule_config().set_index("RULE_ID")

dec["ACTION"] = dec["AGENT_ACTION"].map(ACTIONS).fillna(dec["AGENT_ACTION"])
dec["STAGE"] = dec["FINAL_STAGE"].map(STAGES)
dec["STATUS"] = dec["IS_CLOSED"].map({True: "Closed", False: "Open"})
queue["ALERT"] = queue["ISSUE_CODE"].map(ALERTS).fillna(queue["ISSUE_CODE"])
queue["PRIORITY_L"] = queue["PRIORITY"].map(PRIORITY)
queue["STATUS_L"] = queue["STATUS"].map(QUEUE_STATUS)
queue["REVIEWER"] = queue.apply(reviewer, axis=1)
queue["NOTE"] = queue.apply(reviewer_note, axis=1)
WIDE = {c: st.column_config.TextColumn(c, width="large")
        for c in ["Detail (from Spanish documents)", "Reviewer note", "What happened", "Note"]}

# ---------------------------------------------------------------------------
# Sidebar: search and filters (shared by every tab)
# ---------------------------------------------------------------------------
with st.sidebar:
    st.header("Find applications")
    search = st.text_input("Search", placeholder="Application ID or student name")
    f_action = st.multiselect("Agent action", sorted(dec["ACTION"].unique()))
    f_stage = st.multiselect("Stage", [STAGES[k] for k in sorted(STAGES)])
    f_status = st.segmented_control("Status", ["Open", "Closed"], selection_mode="multi")

filtered = dec
if search:
    s = search.strip().lower()
    filtered = filtered[filtered["APPLICATION_ID"].str.lower().str.contains(s, regex=False)
                        | filtered["STUDENTS"].fillna("").str.lower().str.contains(s, regex=False)]
if f_action:
    filtered = filtered[filtered["ACTION"].isin(f_action)]
if f_stage:
    filtered = filtered[filtered["STAGE"].isin(f_stage)]
if f_status:
    filtered = filtered[filtered["STATUS"].isin(f_status)]

app_ids = list(filtered["APPLICATION_ID"])
if "selected_app" not in st.session_state or st.session_state.selected_app not in list(dec["APPLICATION_ID"]):
    st.session_state.selected_app = app_ids[0] if app_ids else None

with st.sidebar:
    st.caption(f"{len(filtered)} of {len(dec)} applications match.")
    if app_ids:
        idx = app_ids.index(st.session_state.selected_app) if st.session_state.selected_app in app_ids else 0
        st.session_state.selected_app = st.selectbox(
            "Selected application", app_ids, index=idx,
            format_func=lambda a: f"{a} · {dec.set_index('APPLICATION_ID').loc[a, 'ACTION']}")

selected = st.session_state.selected_app

# ---------------------------------------------------------------------------
# Header
# ---------------------------------------------------------------------------
st.title("Scholarship triage · Colegio Externado de San José")

last = session.sql(f"""
    SELECT step, status, finished_at FROM {DB}.PIPELINE_RUN_LOG
    ORDER BY finished_at DESC LIMIT 1""").to_pandas()
c1, c2, c3, c4 = st.columns(4)
if not last.empty:
    c1.metric("Last pipeline update", str(last["FINISHED_AT"][0])[:16],
              f'{STEPS.get(last["STEP"][0], last["STEP"][0])} · {last["STATUS"][0]}', delta_color="off")
c2.metric("Applications", len(dec))
c3.metric("Closed", int(dec["IS_CLOSED"].sum()))
c4.metric("Pending alerts", int((queue["STATUS"] == "PENDING").sum()))

tab_apps, tab_queue, tab_log, tab_trace, tab_eval = st.tabs(
    ["Applications", "Review queue", "Agent history", "Traceability", "Labeling & evaluation"])

# ---------------------------------------------------------------------------
# 1. Applications
# ---------------------------------------------------------------------------
with tab_apps:
    st.subheader("Agent decision per application")
    st.caption("Click a row to open its details.")
    table = filtered.assign(
        COVERAGE=filtered.apply(
            lambda r: "—" if pd.isna(r["COVERAGE_PCT"]) else
            f"{int(r['COVERAGE_PCT'])} % ({'suggested' if r['COVERAGE_FINAL'] else 'provisional'})", axis=1),
        DECIDED=filtered["DECIDED_AT"].astype(str).str[:16])
    table = table[["APPLICATION_ID", "STUDENTS", "STAGE", "ACTION", "COVERAGE", "STATUS", "DECIDED"]]
    table.columns = ["Application", "Students", "Stage", "Agent action", "Coverage", "Status", "Decided at"]
    event = st.dataframe(table, hide_index=True, use_container_width=True,
                         on_select="rerun", selection_mode="single-row", key="apps_table")
    rows = event.selection.rows if event else []
    if rows:
        clicked = table.iloc[rows[0]]["Application"]
        if st.session_state.get("last_click") != clicked:
            st.session_state.last_click = clicked
            st.session_state.selected_app = clicked
            st.rerun()

    if selected:
        row = dec[dec["APPLICATION_ID"] == selected].iloc[0]
        st.divider()
        st.subheader(f"{selected} · {row['ACTION']}")
        st.caption(ACTION_HELP.get(row["AGENT_ACTION"], ""))
        if row["IS_CLOSED"]:
            st.info("Closed application: the decision and justification are frozen (no new AI calls).")
        if not row["JUSTIFICATION_UP_TO_DATE"]:
            st.warning("The justification does not match the current decision. "
                       "Use 'Update justification' in the Review queue tab.")

        left, right = st.columns([3, 2], gap="large")
        with left:
            st.markdown("#### Justification")
            st.caption("Written in Spanish for the school committee. "
                       f"Source: {'AI (validated)' if row['JUSTIFICATION_SOURCE'] == 'AI' else 'template'}.")
            st.markdown(safe_md(row["JUSTIFICATION"]) or "_No justification yet._")
        with right:
            st.markdown("#### Coverage")
            cov = as_obj(row["COVERAGE_DETAIL"]) or {}
            if not pd.isna(row["COVERAGE_PCT"]):
                label = "Suggested coverage" if row["COVERAGE_FINAL"] else "Provisional coverage"
                st.metric(label, f"{int(row['COVERAGE_PCT'])} %")
            else:
                st.caption("No coverage is computed for this action.")
            if cov:
                st.table(pd.DataFrame([
                    ("Verified monthly income", money(cov.get("verified_income"))),
                    ("Declared monthly expenses", money(cov.get("declared_expenses"))),
                    ("Balance (income - expenses)", money(cov.get("balance"))),
                    ("Family reserve", money(cov.get("reserve"))),
                    ("Surplus available for fees", money(cov.get("surplus"))),
                    ("Total monthly fees", money(cov.get("total_monthly_fees"))),
                    ("Coverage needed", f"{cov.get('needed_pct', '—')} %"),
                    ("Minimum need to qualify (below it, no scholarship)", f"{cov.get('zero_below_pct', '—')} %"),
                ], columns=["Item", "Value"]).set_index("Item"))
                fees = cov.get("fees") or []
                if fees:
                    st.caption("Monthly fee per student")
                    st.dataframe(pd.DataFrame([{
                        "Student": f.get("student_id"), "Grade next year": f.get("grade"),
                        "Monthly fee": money(f.get("fee")),
                        "Fee source": "Fee table" if f.get("source") == "TUITION_FEES" else "Current fee"}
                        for f in fees]), hide_index=True, use_container_width=True)

        st.markdown("#### Eligibility rules")
        rules = as_obj(row["RULES"]) or []

        def evaluated(r):
            d = r.get("detail") or {}
            rid = r.get("rule_id")
            src = {"SIS": "official school record", "BOLETA": "report card"}.get(d.get("grades_source"), "")
            if rid == "R1":
                return f"Grade next year: {d.get('grade_next_year')} ({'new' if d.get('is_new_student') else 'returning'} student)"
            if rid == "R2":
                return f"Grade last year: {d.get('grade_prior_year')}"
            if rid == "R3":
                return "—" if d.get("avg_nf") is None else f"Average: {d['avg_nf']}" + (f" ({src})" if src else "")
            if rid == "R9":
                return "—" if d.get("min_nf") is None else f"Lowest grade: {d['min_nf']}" + (f" ({src})" if src else "")
            if rid == "R4":
                return f"Children in program: {d.get('n_students')}"
            if rid == "R5":
                return f"Verified income: {money(d.get('verified_income'))}"
            if rid == "R8":
                return (f"Visit report: {'yes' if d.get('has_visit_report') else 'no'} · "
                        f"photos: {d.get('n_photos', 0)}")
            return ""

        rule_rows = pd.DataFrame([{
            "Applies to": r.get("student_id") or "Family",
            "Rule": f"{r.get('rule_id')} · {RULES.get(r.get('rule_id'), '')}",
            "Value evaluated": evaluated(r),
            "Result": RESULTS.get(r.get("result"), r.get("result")),
            "Exception": ((r.get("detail") or {}).get("exception") or {}).get("reason") or "",
            "_rule_id": r.get("rule_id"), "_student": r.get("student_id"), "_raw": r.get("result"),
        } for r in rules])
        if not rule_rows.empty:
            rule_rows["_order"] = rule_rows["Applies to"].eq("Family")
            rule_rows = rule_rows.sort_values(["_order", "Applies to", "_rule_id"])
            shown = rule_rows[["Applies to", "Rule", "Value evaluated", "Result", "Exception"]]
            st.dataframe(styled(shown, "Result", RESULT_COLOR), hide_index=True, use_container_width=True)

            # Exceptions are approved on the specific rule that failed.
            st.markdown("#### Approve an exception")
            failed = rule_rows[(rule_rows["_raw"] == "FAIL")
                               & rule_rows["_rule_id"].map(lambda x: bool(rule_cfg["EXCEPTIONABLE"].get(x, False)))]
            if failed.empty:
                st.caption("Exceptions apply to eligibility rules that failed and allow an exception "
                           "(ELIGIBILITY_RULES.exceptionable). None in this application. "
                           "Document problems are alerts: review them in the Review queue tab.")
            for _, fr in failed.iterrows():
                rule_id, student = fr["_rule_id"], fr["_student"]
                with st.container(border=True):
                    st.markdown(f"**{rule_id} · {RULES.get(rule_id, '')}** — {student or 'Family'} · "
                                f"{fr['Value evaluated']}")
                    if row["IS_CLOSED"]:
                        st.caption("Closed application: exceptions no longer change its decision.")
                    reason = st.text_input("Reason for the exception", key=f"exc_{rule_id}_{student}")
                    if st.button("Approve exception", key=f"excbtn_{rule_id}_{student}"):
                        if not reason.strip():
                            st.error("Write the reason for the exception.")
                        else:
                            session.sql(f"""INSERT INTO {DB}.APPLICATION_EXCEPTIONS
                                            (application_id, student_id, rule_id, reason, approved_by)
                                            SELECT ?, ?, ?, ?, CURRENT_USER()""",
                                        params=[selected, student, rule_id, reason.strip()]).collect()
                            st.success("Exception recorded. Use 'Recalculate decisions' in the Review queue tab.")

        st.markdown("#### Alerts for this application")
        app_alerts = queue[queue["APPLICATION_ID"] == selected]
        if app_alerts.empty:
            st.caption("No alerts.")
        else:
            at = app_alerts[["PRIORITY_L", "ALERT", "STATUS_L", "REVIEWER", "NOTE"]]
            at.columns = ["Priority", "Alert", "Status", "Reviewed by", "Note"]
            st.dataframe(styled(at, "Priority", PRIORITY_COLOR), hide_index=True,
                         use_container_width=True, column_config=WIDE)

# ---------------------------------------------------------------------------
# 2. Review queue (human in the loop)
# ---------------------------------------------------------------------------
with tab_queue:
    st.subheader("Review queue")
    st.caption("Alerts raised by the agent. A person resolves, dismisses or rejects them; "
               "then 'Recalculate decisions' lets the agent take the decision into account.")
    q1, q2, q3 = st.columns(3)
    f_qstatus = q1.multiselect("Alert status", list(QUEUE_STATUS.values()), default=["Pending"])
    f_prio = q2.multiselect("Priority", ["High", "Medium", "Low"], default=["High", "Medium", "Low"])
    only_sel = q3.toggle(f"Only {selected}" if selected else "Only selected", value=False)

    qv = queue[queue["STATUS_L"].isin(f_qstatus) & queue["PRIORITY_L"].isin(f_prio)
            & queue["APPLICATION_ID"].isin(app_ids)]
    if only_sel and selected:
        qv = qv[qv["APPLICATION_ID"] == selected]

    qtable = qv[["APPLICATION_ID", "PRIORITY_L", "ALERT", "DISCREPANCY_REASON", "STATUS_L",
                 "REVIEWER", "NOTE"]]
    qtable.columns = ["Application", "Priority", "Alert", "Detail (from Spanish documents)", "Status",
                      "Reviewed by", "Reviewer note"]
    st.dataframe(styled(qtable, "Priority", PRIORITY_COLOR), hide_index=True, use_container_width=True,
                 column_config=WIDE)

    if not qv.empty:
        st.markdown("#### Review an alert")
        labels = {r.TASK_ID: f"{r.APPLICATION_ID} · {r.PRIORITY_L} · {r.ALERT}" for r in qv.itertuples()}
        task_id = st.selectbox("Alert", list(labels), format_func=labels.get)
        alert = qv[qv["TASK_ID"] == task_id].iloc[0]
        st.markdown(f"**Detail:** {safe_md(alert['DISCREPANCY_REASON'])}")
        st.markdown(f"**Status:** {alert['STATUS_L']}"
                    + (f" · **Reviewed by:** {alert['REVIEWER']}" if alert["REVIEWER"] else "")
                    + (f"  \n**Note:** {safe_md(alert['NOTE'])}" if alert["NOTE"] else ""))
        with st.expander("Evidence (file, page and compared values)"):
            st.json(as_obj(alert["EVIDENCE"]) or {})

        if alert["IS_CLOSED"]:
            st.info("This application is closed: changing this alert does not change its decision.")
        if alert["STATUS"] == "PENDING":
            # One form per alert and cleared on submit, so a note can never be reused on another alert.
            with st.form(f"resolve_{task_id}", clear_on_submit=True):
                choice = st.radio("Decision", ["RESOLVED", "DISMISSED", "REJECTED"], horizontal=True,
                                  format_func={"RESOLVED": "Resolve", "DISMISSED": "Dismiss",
                                               "REJECTED": "Reject application"}.get)
                note = st.text_area("Note (required)", max_chars=500)
                if st.form_submit_button("Save decision"):
                    if not note.strip():
                        st.error("Write a note explaining the decision.")
                    else:
                        session.sql(f"""
                            UPDATE {DB}.AGENT_REVIEW_QUEUE
                               SET status = ?, resolved_by = CURRENT_USER(),
                                   resolved_at = CURRENT_TIMESTAMP(), resolution_notes = ?
                             WHERE task_id = ? AND status = 'PENDING'""",
                                    params=[choice, note.strip(), task_id]).collect()
                        clear_and_rerun()
        elif st.button("Reopen alert (back to Pending)"):
            session.sql(f"""
                UPDATE {DB}.AGENT_REVIEW_QUEUE
                   SET status = 'PENDING', resolved_by = NULL, resolved_at = NULL, resolution_notes = NULL
                 WHERE task_id = ?""", params=[task_id]).collect()
            clear_and_rerun()

    st.divider()
    b1, b2 = st.columns(2, gap="large")
    with b1:
        st.markdown("#### Recalculate decisions")
        st.caption("No AI. Syncs the review queue and re-runs the agent's decision rules. "
                   "Closed applications are not changed.")
        if st.button("Recalculate decisions", type="primary"):
            with st.spinner("Recalculating..."):
                session.sql(f"CALL {DB}.SP_SYNC_REVIEW_QUEUE(?)", params=[INSTITUTION]).collect()
                res = session.sql(f"CALL {DB}.SP_DECIDE_TRIAGE(?)", params=[INSTITUTION]).collect()
            out = as_obj(res[0][0]) or {}
            st.success(f"Decisions checked: {out.get('applications', 0)} · changed: {out.get('changed', 0)} · "
                       f"closed and frozen: {out.get('frozen_closed', 0)}")
            st.cache_data.clear()
    with b2:
        st.markdown("#### Update justification")
        st.caption("Only needed when a decision changed. Actions justified by AI make **1 AI call** "
                   "(AI_COMPLETE); the others use a template. "
                   "[Cost](https://docs.snowflake.com/en/user-guide/snowflake-cortex/aisql-cost)")
        stale = dec[~dec["JUSTIFICATION_UP_TO_DATE"].astype(bool)]["APPLICATION_ID"]
        if stale.empty:
            st.caption("All justifications are up to date.")
        else:
            j_app = st.selectbox("Application", list(stale), key="j_app")
            ok = st.checkbox("I confirm AI may be used for this application")
            if st.button("Update justification", disabled=not ok):
                with st.spinner("Writing justification..."):
                    res = session.sql(f"CALL {DB}.SP_JUSTIFY_DECISIONS(?, ?)",
                                      params=[INSTITUTION, j_app]).collect()
                out = as_obj(res[0][0]) or {}
                st.success(f"AI calls: {out.get('ai_calls', 0)} · reused: {out.get('reused', 0)} · "
                           f"templates: {out.get('templates', 0)} · valid: {out.get('valid', 0)}")
                st.cache_data.clear()

# ---------------------------------------------------------------------------
# 3. Agent history
# ---------------------------------------------------------------------------
with tab_log:
    st.subheader("What the agent did")
    only_sel_log = st.toggle(f"Only {selected}" if selected else "Only selected", value=True, key="log_sel")
    log = session.sql(f"""
        SELECT l.logged_at, l.application_id, l.action_executed, l.agent_decision,
               l.execution_outcome, l.evidence_summary
        FROM {DB}.AGENT_ACTION_LOG l
        JOIN {DB}.SCHOLARSHIP_APPLICATIONS a ON a.application_id = l.application_id
        WHERE a.institution_id = ? AND (NOT ? OR l.application_id = ?)
        ORDER BY l.logged_at DESC LIMIT 500""",
                      params=[INSTITUTION, bool(only_sel_log and selected), selected or ""]).to_pandas()

    def describe(r):
        ev = as_obj(r["EVIDENCE_SUMMARY"]) or {}
        if r["ACTION_EXECUTED"] == "DECIDE_TRIAGE":
            new = ACTIONS.get(r["AGENT_DECISION"], r["AGENT_DECISION"])
            if r["EXECUTION_OUTCOME"] == "NEW_DECISION":
                return f"First decision: {new}"
            prev = ACTIONS.get(ev.get("previous_action"), ev.get("previous_action"))
            if prev != new:
                return f"Decision updated: {prev} → {new}"
            return f"Same action ({new}); its rules or alerts changed"
        if r["ACTION_EXECUTED"] == "ENQUEUE_REVIEW":
            code = (r["AGENT_DECISION"] or "").removeprefix("ALERT_")
            return f"Sent to human review: {ALERTS.get(code, code)}"
        return f"{r['ACTION_EXECUTED']}: {r['AGENT_DECISION']}"

    reviews = queue[queue["RESOLVED_AT"].notna()]
    if only_sel_log and selected:
        reviews = reviews[reviews["APPLICATION_ID"] == selected]
    review_events = pd.DataFrame({
        "When": reviews["RESOLVED_AT"].astype(str).str[:16],
        "Application": reviews["APPLICATION_ID"],
        "Who": reviews["REVIEWER"],
        "What happened": reviews.apply(
            lambda r: f"Alert {r['STATUS_L'].lower()}: {r['ALERT']}"
                      + (f" — {r['RESOLUTION_NOTES']}" if r["STATUS"] != "AUTO_RESOLVED" and r["RESOLUTION_NOTES"] else ""),
            axis=1) if not reviews.empty else []})
    if log.empty and review_events.empty:
        st.caption("No agent actions for this selection.")
    else:
        log["When"] = log["LOGGED_AT"].astype(str).str[:16]
        log["What happened"] = log.apply(describe, axis=1) if not log.empty else []
        agent_events = pd.DataFrame({"When": log["When"], "Application": log["APPLICATION_ID"],
                                     "Who": "Agent", "What happened": log["What happened"]})
        timeline = (pd.concat([agent_events, review_events], ignore_index=True)
                    .sort_values("When", ascending=False).reset_index(drop=True))

        # Explain "same action" updates with what happened to the same application in the same minute.
        def with_cause(r):
            if not r["What happened"].startswith("Same action"):
                return r["What happened"]
            same = timeline[(timeline["When"] == r["When"]) & (timeline["Application"] == r["Application"])
                            & ~timeline["What happened"].str.startswith("Same action")
                            & ~timeline["What happened"].str.startswith("Decision updated")]
            causes = sorted(set(same["What happened"]))
            return r["What happened"] + (" — after: " + "; ".join(causes) if causes else "")

        timeline["What happened"] = timeline.apply(with_cause, axis=1)
        st.dataframe(styled(timeline, "Who", {"Agent": GREY}), hide_index=True, use_container_width=True,
                     column_config=WIDE)
        if not log.empty:
            with st.expander("Technical detail of an agent event"):
                i = st.selectbox("Event", log.index,
                                 format_func=lambda k: f"{log.loc[k, 'When']} · {log.loc[k, 'What happened']}")
                st.json(as_obj(log.loc[i, "EVIDENCE_SUMMARY"]) or {})

    st.subheader("Pipeline runs")
    st.caption("Each run goes through these steps in order; AI is only used where noted and only for new files.")
    runs = session.sql(f"""
        SELECT finished_at, step, status, rows_processed, detail
        FROM {DB}.PIPELINE_RUN_LOG ORDER BY finished_at DESC LIMIT 200""").to_pandas()
    if not runs.empty:
        runs["When"] = runs["FINISHED_AT"].astype(str).str[:19]
        runs["Step"] = runs["STEP"].map(STEPS).fillna(runs["STEP"])
        runs["Result"] = runs["STATUS"].map({"OK": "OK", "ERROR": "Error"}).fillna(runs["STATUS"])
        runs["Rows processed"] = runs["ROWS_PROCESSED"]
        st.dataframe(styled(runs[["When", "Step", "Result", "Rows processed"]], "Result",
                            {"OK": GREEN, "Error": RED}), hide_index=True, use_container_width=True)

# ---------------------------------------------------------------------------
# 4. Traceability: data point -> source document
# ---------------------------------------------------------------------------
with tab_trace:
    st.subheader(f"Where each data point comes from · {selected or ''}")
    if selected:
        ev = session.sql(f"SELECT evidence FROM {DB}.JUSTIFICATION_INPUTS WHERE application_id = ?",
                         params=[selected]).to_pandas()
        items = as_obj(ev["EVIDENCE"][0]) if not ev.empty else []
        st.markdown("#### Extracted from documents (AI)")
        st.caption("Quotes are verbatim from the Spanish documents.")
        if items:
            tr = pd.DataFrame([{"Data point": EVIDENCE.get(i.get("dato"), i.get("dato")),
                                "File": i.get("archivo"), "Page": i.get("pagina"),
                                "Quote": i.get("cita")} for i in items])
            st.dataframe(tr.sort_values(["File", "Page"]), hide_index=True, use_container_width=True)

        st.markdown("#### Official school record (student information system, built with dbt)")
        sis = session.sql(f"""SELECT student_id, student_code, academic_year, avg_final_grade,
                                     min_final_grade, failed_subjects, nf_by_subject
                              FROM {DB}.STG_SIS_PRIOR_YEAR WHERE application_id = ? ORDER BY student_id""",
                          params=[selected]).to_pandas()
        if sis.empty:
            st.caption("No student linked to the school record (for example, a new student).")
        else:
            sis["NF_BY_SUBJECT"] = sis["NF_BY_SUBJECT"].map(
                lambda v: ", ".join(f"{k}: {x}" for k, x in (as_obj(v) or {}).items()))
            sis.columns = ["Student", "School code", "Year", "Average", "Lowest grade", "Failed subjects",
                           "Final grade by subject"]
            st.dataframe(sis, hide_index=True, use_container_width=True)

        st.markdown("#### Documents received")
        docs = session.sql(f"""SELECT doc_type, file_path FROM {DB}.STG_DOCUMENT_TYPES
                               WHERE application_id = ? ORDER BY doc_type, file_path""",
                           params=[selected]).to_pandas()
        docs["DOC_TYPE"] = docs["DOC_TYPE"].map(lambda t: DOC_TYPES.get(t, t))
        docs.columns = ["Document type", "File"]
        st.dataframe(docs, hide_index=True, use_container_width=True)

# ---------------------------------------------------------------------------
# 5. Labeling & evaluation: human ground truth for AI_EXTRACT
# ---------------------------------------------------------------------------
LABEL_OPTIONS = ["Not labeled", "Correct", "Wrong"]

with tab_eval:
    st.subheader("Extraction accuracy (AI_EXTRACT vs human labels)")
    acc = session.sql(f"""SELECT level, name, labeled, correct, accuracy_pct
                          FROM {DB}.EXTRACTION_ACCURACY ORDER BY level, name""").to_pandas()
    progress = session.sql(f"""SELECT COUNT(*) AS total, COUNT(is_correct) AS labeled
                               FROM {DB}.EXTRACTION_GROUND_TRUTH""").to_pandas().iloc[0]
    m1, m2, m3 = st.columns(3)
    m1.metric("Fields labeled", f"{int(progress['LABELED'])} / {int(progress['TOTAL'])}")
    overall = acc[acc["LEVEL"] == "ALL"]
    m2.metric("Overall accuracy",
              "—" if overall.empty or pd.isna(overall["ACCURACY_PCT"].iloc[0]) else f"{overall['ACCURACY_PCT'].iloc[0]} %")
    m3.metric("Applications", "3 real cases")
    if not acc[acc["LEVEL"] != "ALL"].empty:
        a1, a2 = st.columns(2)
        for col, level, title in [(a1, "DOC_TYPE", "By document type"), (a2, "FIELD_GROUP", "By field group")]:
            t = acc[acc["LEVEL"] == level][["NAME", "LABELED", "CORRECT", "ACCURACY_PCT"]]
            if level == "DOC_TYPE":
                t["NAME"] = t["NAME"].map(lambda d: DOC_TYPES.get(d, d))
            t.columns = ["Group", "Labeled", "Correct", "Accuracy %"]
            col.markdown(f"**{title}**")
            col.dataframe(t, hide_index=True, use_container_width=True)
        errors = session.sql(f"""SELECT application_id, doc_type, file_name, field_name, ai_value, true_value, note
                                 FROM {DB}.EXTRACTION_ERRORS ORDER BY 1, 2, 4""").to_pandas()
        st.markdown("**Errors found**")
        if errors.empty:
            st.caption("No errors among the labeled fields.")
        else:
            errors["DOC_TYPE"] = errors["DOC_TYPE"].map(lambda d: DOC_TYPES.get(d, d))
            errors.columns = ["Application", "Document", "File", "Field", "AI value", "True value", "Note"]
            st.dataframe(errors, hide_index=True, use_container_width=True)
    st.caption("Small sample (3 real applications): this shows how the evaluation works, "
               "not a statistically significant accuracy.")

    st.divider()
    st.subheader(f"Label the extracted fields · {selected or ''}")
    st.caption("Open the source document, compare each value and mark it Correct or Wrong. "
               "If it is wrong, type the correct value. Values are shown exactly as the AI returned them.")
    if selected:
        labels = session.sql(f"""
            SELECT label_key, doc_type, file_path, field_name, ai_value, is_correct, true_value, note
            FROM {DB}.EXTRACTION_GROUND_TRUTH WHERE application_id = ?
            ORDER BY doc_type, file_path, field_name""", params=[selected]).to_pandas()
        if labels.empty:
            st.caption("No extracted fields for this application.")
        else:
            files = list(dict.fromkeys(labels["FILE_PATH"]))
            doc = st.selectbox("Document", files,
                               format_func=lambda f: f"{DOC_TYPES.get(labels.loc[labels['FILE_PATH'] == f, 'DOC_TYPE'].iloc[0], '')} · {f.split('/')[-1]}")
            sub = labels[labels["FILE_PATH"] == doc].reset_index(drop=True)
            grid = pd.DataFrame({
                "Field": sub["FIELD_NAME"],
                "AI value": sub["AI_VALUE"],
                "Label": sub["IS_CORRECT"].map(lambda v: "Not labeled" if v is None or pd.isna(v)
                                               else ("Correct" if v else "Wrong")),
                "True value (if wrong)": sub["TRUE_VALUE"].fillna(""),
                "Note": sub["NOTE"].fillna(""),
            })
            edited = st.data_editor(
                grid, hide_index=True, use_container_width=True, key=f"editor_{doc}",
                disabled=["Field", "AI value"],
                column_config={"Label": st.column_config.SelectboxColumn("Label", options=LABEL_OPTIONS, required=True),
                               "AI value": st.column_config.TextColumn("AI value", width="medium"),
                               "True value (if wrong)": st.column_config.TextColumn(width="medium")})
            c1, c2 = st.columns([1, 3])
            if c1.button("Mark all as correct", key=f"all_{doc}"):
                session.sql(f"""UPDATE {DB}.EXTRACTION_GROUND_TRUTH
                                   SET is_correct = TRUE, true_value = NULL, labeled_by = CURRENT_USER(),
                                       labeled_at = CURRENT_TIMESTAMP()
                                 WHERE file_path = ? AND is_correct IS NULL""", params=[doc]).collect()
                st.rerun()
            if c2.button("Save labels", type="primary", key=f"save_{doc}"):
                bad = edited[(edited["Label"] == "Wrong") & (edited["True value (if wrong)"].str.strip() == "")]
                if not bad.empty:
                    st.error("Type the true value for every field marked Wrong.")
                else:
                    saved = 0
                    for i, r in edited.iterrows():
                        before = grid.loc[i]
                        if r.equals(before):
                            continue
                        flag = None if r["Label"] == "Not labeled" else (r["Label"] == "Correct")
                        session.sql(f"""UPDATE {DB}.EXTRACTION_GROUND_TRUTH
                                           SET is_correct = ?, true_value = NULLIF(?, ''), note = NULLIF(?, ''),
                                               labeled_by = IFF(? IS NULL, NULL, CURRENT_USER()),
                                               labeled_at = IFF(? IS NULL, NULL, CURRENT_TIMESTAMP())
                                         WHERE label_key = ?""",
                                    params=[flag, r["True value (if wrong)"].strip() if r["Label"] == "Wrong" else "",
                                            r["Note"].strip(), flag, flag, sub.loc[i, "LABEL_KEY"]]).collect()
                        saved += 1
                    st.success(f"Saved {saved} label(s).")
                    st.rerun()
