-- =============================================================================
-- 20261005000062_accounting_balance_check_fix
-- The commit-time balance check of 0060 read NEW.entry_id also when it fired on
-- acc_entries, which has no such column: every real commit of a journal entry
-- failed (tests roll back, so the deferred check never ran there; they now force
-- it with SET CONSTRAINTS ALL IMMEDIATE). The row is read through jsonb.
-- Reversible: Down restores the previous definition exactly.
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION app.acc_check_balanced()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
-- through jsonb: NEW.entry_id does not exist when this fires on acc_entries (0062)
DECLARE v_d numeric; v_c numeric; v_n integer; v_id uuid := (to_jsonb(NEW) ->> CASE TG_TABLE_NAME WHEN 'acc_entries' THEN 'id' ELSE 'entry_id' END)::uuid;
BEGIN
  SELECT coalesce(sum(debit), 0), coalesce(sum(credit), 0), count(*) INTO v_d, v_c, v_n FROM public.acc_lines WHERE entry_id = v_id;
  IF v_n < 2 OR v_d <> v_c OR v_d = 0 THEN
    RAISE EXCEPTION 'journal entry % does not balance (debit %, credit %, % lines)', v_id, v_d, v_c, v_n USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END $function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION app.acc_check_balanced()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE v_d numeric; v_c numeric; v_n integer; v_id uuid := CASE TG_TABLE_NAME WHEN 'acc_entries' THEN NEW.id ELSE NEW.entry_id END;
BEGIN
  SELECT coalesce(sum(debit), 0), coalesce(sum(credit), 0), count(*) INTO v_d, v_c, v_n FROM public.acc_lines WHERE entry_id = v_id;
  IF v_n < 2 OR v_d <> v_c OR v_d = 0 THEN
    RAISE EXCEPTION 'journal entry % does not balance (debit %, credit %, % lines)', v_id, v_d, v_c, v_n USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END $function$;
