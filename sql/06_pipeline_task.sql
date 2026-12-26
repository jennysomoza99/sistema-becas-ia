USE ROLE AI_AGENTS_JENNYSOMOZA9912497;
USE SCHEMA BOOTCAMP.STUDENT_JENNYSOMOZA;
USE WAREHOUSE COMPUTE_WH;

-- Paso 6: orquestación. Se ejecuta UNA vez.
-- Requiere: 01, 02a, 02b, 04, 05a, 05b, 07, 08, 09, 10, 11.
--
-- SP_RUN_PIPELINE ejecuta todo en orden y devuelve un resumen por paso:
--   1. SP_REFRESH_INVENTORY   (sin IA)
--   2. SP_PARSE_DOCUMENTS     (AI_PARSE_DOCUMENT solo para archivos nuevos/cambiados)
--   3. SP_ANALYZE_PHOTOS      (AI_COMPLETE solo para fotos nuevas/cambiadas)
--   4. SP_CLASSIFY_DOCUMENTS  (reglas; AI_CLASSIFY solo si no hay regla o hay conflicto)
--   5. SP_EXTRACT_DOCUMENTS   (AI_EXTRACT solo si el documento o su prompt es nuevo)
--   6. SP_INGEST_INTERVIEWS   (sin IA: CSV del formulario de entrevista -> RAW)
--   7. SP_LOAD_TABLES         (sin IA: RAW -> tablas limpias)
--   8. SP_SYNC_REVIEW_QUEUE   (sin IA: alertas del triaje -> AGENT_REVIEW_QUEUE)
--   9. SP_DECIDE_TRIAGE       (sin IA: reglas + cola + cobertura -> TRIAGE_DECISIONS)
--  10. SP_JUSTIFY_DECISIONS   (plantilla SQL en etapas intermedias; AI_COMPLETE solo en las
--                              acciones de ai_actions y solo si la decisión cambió)
-- Como todo es incremental, ejecutarlo sin archivos nuevos no gasta IA;
-- solo usa el warehouse unos segundos.

CREATE OR REPLACE PROCEDURE SP_RUN_PIPELINE(P_INSTITUTION_ID STRING)
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    v_summary VARIANT DEFAULT OBJECT_CONSTRUCT();
    v_step    VARIANT;
BEGIN
    CALL SP_REFRESH_INVENTORY();
    v_step := (SELECT $1 FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));
    v_summary := OBJECT_INSERT(v_summary, 'refresh_inventory', v_step);

    CALL SP_PARSE_DOCUMENTS();
    v_step := (SELECT $1 FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));
    v_summary := OBJECT_INSERT(v_summary, 'parse_documents', v_step);

    CALL SP_ANALYZE_PHOTOS();
    v_step := (SELECT $1 FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));
    v_summary := OBJECT_INSERT(v_summary, 'analyze_photos', v_step);

    CALL SP_CLASSIFY_DOCUMENTS(:P_INSTITUTION_ID);
    v_step := (SELECT $1 FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));
    v_summary := OBJECT_INSERT(v_summary, 'classify_documents', v_step);

    CALL SP_EXTRACT_DOCUMENTS(:P_INSTITUTION_ID);
    v_step := (SELECT $1 FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));
    v_summary := OBJECT_INSERT(v_summary, 'extract_documents', v_step);

    CALL SP_INGEST_INTERVIEWS();
    v_step := (SELECT $1 FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));
    v_summary := OBJECT_INSERT(v_summary, 'ingest_interviews', v_step);

    CALL SP_LOAD_TABLES(:P_INSTITUTION_ID);
    v_step := (SELECT $1 FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));
    v_summary := OBJECT_INSERT(v_summary, 'load_tables', v_step);

    CALL SP_SYNC_REVIEW_QUEUE(:P_INSTITUTION_ID);
    v_step := (SELECT $1 FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));
    v_summary := OBJECT_INSERT(v_summary, 'sync_review_queue', v_step);

    CALL SP_DECIDE_TRIAGE(:P_INSTITUTION_ID);
    v_step := (SELECT $1 FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));
    v_summary := OBJECT_INSERT(v_summary, 'decide_triage', v_step);

    CALL SP_JUSTIFY_DECISIONS(:P_INSTITUTION_ID, NULL);
    v_step := (SELECT $1 FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));
    v_summary := OBJECT_INSERT(v_summary, 'justify_decisions', v_step);

    RETURN v_summary;
END;
$$;

-- Tarea programada: revisa el stage cada hora y procesa solo lo nuevo.
-- Por qué horario y no stream: en un stage interno el directorio se actualiza con
-- ALTER STAGE ... REFRESH, que el propio pipeline ejecuta en el paso 1.
-- Las tareas se crean SUSPENDIDAS: no corre hasta ALTER TASK ... RESUME.
CREATE OR REPLACE TASK PIPELINE_HOURLY_TASK
    WAREHOUSE = COMPUTE_WH
    SCHEDULE = 'USING CRON 0 * * * * America/El_Salvador'
    COMMENT = 'Pipeline de becas: inventario, parseo, clasificación, extracción, carga, alertas y decisión'
AS
    CALL SP_RUN_PIPELINE('EXTERNADO_SJ');

-- Operación:
--   Ejecutar a mano una vez:  CALL SP_RUN_PIPELINE('EXTERNADO_SJ');
--   Activar la tarea:         ALTER TASK PIPELINE_HOURLY_TASK RESUME;
--   Pausarla:                 ALTER TASK PIPELINE_HOURLY_TASK SUSPEND;
--   Historial de la tarea:    SELECT * FROM TABLE(INFORMATION_SCHEMA.TASK_HISTORY(TASK_NAME => 'PIPELINE_HOURLY_TASK'));
--   Bitácora por paso:        SELECT * FROM PIPELINE_RUN_LOG ORDER BY finished_at DESC;
