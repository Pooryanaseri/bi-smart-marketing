-- =============================================================================
-- 20261005000159_message_templates
-- Every message the app writes for a store (win-back, welcome, birthday,
-- reminders, the personal message…) was the app's wording. Now the owner can
-- write each one in the store's own words:
-- - message_templates: per store, kind of message and step, the owner's text
--   with placeholders {فروشگاه} {کالا} {رده} {نام} {referral_code}. RLS like
--   business_profiles; written only by set_message_template; audited.
-- - public.set_message_template(kind, step, text): owner only. Empty text =
--   back to the app's wording. 10-400 characters, only the known
--   placeholders, the referral message keeps {referral_code}, and the same
--   honesty check as every campaign (app.message_claims via
--   validate_campaign_message): no fake urgency, scarcity, social proof or a
--   deadline without a real event (GR-05). The reason is said in Persian.
-- - public.message_templates_list(): every kind, the app's wording (with the
--   placeholders) and the store's own text if any.
-- - app.suggestion_message: the store's own text first (placeholders filled),
--   else the wording by kind of store as before (renamed
--   app.suggestion_message_kind). Every sender and every cost estimate goes
--   through this one function, so all of them follow. A text that needs a
--   product is used only when there is one (else NULL, as before).
-- Down: the function back, the table dropped (the owner's texts are lost:
--   refused while any exists unless --allow-data-loss).
-- =============================================================================

-- +migrate Up

GRANT CREATE ON SCHEMA public TO app_definer;
GRANT CREATE ON SCHEMA app TO app_definer;

-- the kinds of message the owner can write, with the step and whether the text is about a product
CREATE OR REPLACE FUNCTION app.message_template_keys()
 RETURNS TABLE (msg_type text, step smallint, needs_product boolean)
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  VALUES ('winback', 0::smallint, false), ('winback', 1, false), ('reactivation', 0, false), ('reactivation', 1, false),
         ('welcome', 0, false), ('second_purchase', 0, false), ('vip_care', 0, false), ('birthday', 0, false), ('feedback', 0, false),
         ('replenishment', 0, true), ('back_in_stock', 0, true), ('inquiry_followup', 0, true), ('cross_sell', 0, true),
         ('abandoned_cart', 0, false), ('loyalty_upgrade', 0, true), ('referral_invite', 0, false), ('personal', 0, false)
$function$;

CREATE TABLE public.message_templates (
  seller_id  uuid NOT NULL REFERENCES public.sellers (id),
  msg_type   text NOT NULL,
  step       smallint NOT NULL DEFAULT 0,
  body       text NOT NULL CONSTRAINT message_templates_body_check CHECK (length(btrim(body)) BETWEEN 10 AND 400),
  updated_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, msg_type, step)
);
COMMENT ON TABLE public.message_templates IS 'the owner''s own wording per kind of message (0159); without a row, the app''s wording';
CREATE INDEX idx_message_templates_seller_updated ON public.message_templates (seller_id, updated_at);
ALTER TABLE public.message_templates ENABLE ROW LEVEL SECURITY;
CREATE POLICY message_templates_tenant_select ON public.message_templates FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY message_templates_definer_tenant ON public.message_templates FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.message_templates FROM anon, authenticated;
GRANT SELECT ON public.message_templates TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.message_templates TO app_definer;
CREATE TRIGGER message_templates_enforce_seller_id BEFORE INSERT OR UPDATE ON public.message_templates
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER message_templates_touch_updated_at BEFORE UPDATE ON public.message_templates
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
CREATE TRIGGER message_templates_audit AFTER INSERT OR DELETE OR UPDATE ON public.message_templates
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('message_templates', 'seller_id', 'msg_type,step,body');

-- the wording by kind of store keeps its name under the owner's text
ALTER FUNCTION app.suggestion_message(text, integer, text, text) RENAME TO suggestion_message_kind;

CREATE OR REPLACE FUNCTION app.suggestion_message(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH o AS (SELECT t.body FROM public.message_templates t WHERE t.msg_type = p_type AND t.step = coalesce(p_step, 0) LIMIT 1)
  SELECT CASE
    WHEN (SELECT body FROM o) IS NOT NULL AND (p_product IS NOT NULL OR (SELECT body FROM o) !~ '\{(کالا|رده)\}')
      THEN replace(replace(replace((SELECT body FROM o), '{فروشگاه}', p_store), '{کالا}', coalesce(p_product, '')), '{رده}', coalesce(p_product, ''))
    ELSE app.suggestion_message_kind(p_type, p_step, p_store, p_product)
  END
$function$;
GRANT EXECUTE ON FUNCTION app.suggestion_message(text, integer, text, text) TO app_definer;
COMMENT ON FUNCTION app.suggestion_message(text, integer, text, text) IS 'the owner''s own wording (0159), else app.suggestion_message_kind';

CREATE OR REPLACE FUNCTION public.set_message_template(p_type text, p_step integer, p_body text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_body text := nullif(btrim(regexp_replace(coalesce(p_body, ''), '\s+', ' ', 'g')), '');
  v_why text; v_bad text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه متن پیام‌ها را تغییر می‌دهد.' USING ERRCODE = '42501'; END IF;
  IF NOT EXISTS (SELECT 1 FROM app.message_template_keys() k WHERE k.msg_type = p_type AND k.step = coalesce(p_step, 0)) THEN
    RAISE EXCEPTION 'این نوع پیام وجود ندارد.' USING ERRCODE = '22023';
  END IF;
  IF v_body IS NULL THEN                                        -- back to the app's wording
    DELETE FROM public.message_templates WHERE msg_type = p_type AND step = coalesce(p_step, 0);
    RETURN NULL;
  END IF;
  IF length(v_body) NOT BETWEEN 10 AND 400 THEN RAISE EXCEPTION 'متن پیام باید بین ۱۰ تا ۴۰۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  SELECT string_agg(DISTINCT m[1], '، ') INTO v_bad FROM regexp_matches(v_body, '(\{[^}]*\})', 'g') AS m
   WHERE m[1] NOT IN ('{فروشگاه}', '{کالا}', '{رده}', '{نام}', '{referral_code}');
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'این جای‌خالی‌ها شناخته نیستند: %. فقط {فروشگاه}، {کالا}، {رده} و {نام} را به کار ببرید.', v_bad USING ERRCODE = '22023'; END IF;
  IF p_type = 'referral_invite' AND position('{referral_code}' IN v_body) = 0 THEN
    RAISE EXCEPTION 'پیام معرفی باید {referral_code} را داشته باشد تا کد معرفی هر مشتری جایش بنشیند.' USING ERRCODE = '22023';
  END IF;
  v_why := public.validate_campaign_message(v_body, false);
  -- the owner writes free text: also the looser forms («فقط ۲ عدد از این کالا مانده»، «زود بیایید»)
  IF v_why IS NULL AND app.normalize_message(v_body) ~ '(فقط.{0,30}(مونده|مانده|باقی)|زود (بیایید|بیاید|باشید|بجنبید)|تا تموم نشده|تا تمام نشده)' THEN
    v_why := CASE WHEN app.normalize_message(v_body) ~ '(مونده|مانده|باقی|تموم|تمام)' THEN 'unverifiable_scarcity_claim' ELSE 'deadline_without_calendar_event' END;
  END IF;
  IF v_why IS NOT NULL THEN
    RAISE EXCEPTION '%', CASE v_why
      WHEN 'fake_social_proof_or_timer' THEN 'متن ادعایی دارد که نمی‌شود ثابتش کرد (مثل «همه دارند می‌خرند» یا شمارش معکوس). آن را بردارید.'
      WHEN 'unverifiable_scarcity_claim' THEN 'متن ادعای کمبود دارد (مثل «فقط چند عدد مانده»). پیام‌های خودکار نباید کمبود ساختگی بگویند.'
      WHEN 'deadline_without_calendar_event' THEN 'متن مهلت دارد (مثل «فقط تا امروز»). پیام‌های خودکار نباید مهلت ساختگی بگذارند.'
      ELSE 'متن پیام پذیرفته نشد.' END USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.message_templates (seller_id, msg_type, step, body, updated_by)
  VALUES (v_seller, p_type, coalesce(p_step, 0), v_body, app.current_user_id())
  ON CONFLICT (seller_id, msg_type, step) DO UPDATE SET body = EXCLUDED.body, updated_by = EXCLUDED.updated_by;
  RETURN v_body;
END
$function$;
ALTER FUNCTION public.set_message_template(text, integer, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.set_message_template(text, integer, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_message_template(text, integer, text) TO authenticated;

-- every kind: the app's wording (placeholders shown) and the store's own text
CREATE OR REPLACE FUNCTION public.message_templates_list()
 RETURNS TABLE (msg_type text, step smallint, needs_product boolean, app_text text, own_text text, updated_at timestamptz)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT k.msg_type, k.step, k.needs_product,
         app.suggestion_message_kind(k.msg_type, k.step, '{فروشگاه}', CASE WHEN k.msg_type = 'loyalty_upgrade' THEN '{رده}' ELSE '{کالا}' END),
         t.body, t.updated_at
    FROM app.message_template_keys() k
    LEFT JOIN public.message_templates t ON t.msg_type = k.msg_type AND t.step = k.step
$function$;
REVOKE ALL ON FUNCTION public.message_templates_list() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.message_templates_list() TO authenticated;
GRANT EXECUTE ON FUNCTION app.message_template_keys() TO authenticated, app_definer;
GRANT EXECUTE ON FUNCTION app.suggestion_message_kind(text, integer, text, text) TO authenticated, app_definer;

REVOKE CREATE ON SCHEMA app FROM app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

DO $down$ BEGIN
  IF EXISTS (SELECT 1 FROM public.message_templates) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'stores have their own message texts; --allow-data-loss drops them';
  END IF;
END $down$;
DROP FUNCTION IF EXISTS public.message_templates_list();
DROP FUNCTION IF EXISTS public.set_message_template(text, integer, text);
DROP FUNCTION IF EXISTS app.suggestion_message(text, integer, text, text);
ALTER FUNCTION app.suggestion_message_kind(text, integer, text, text) RENAME TO suggestion_message;
REVOKE EXECUTE ON FUNCTION app.suggestion_message(text, integer, text, text) FROM authenticated;
DROP TABLE IF EXISTS public.message_templates;
DROP FUNCTION IF EXISTS app.message_template_keys();
