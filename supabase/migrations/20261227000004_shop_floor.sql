-- +migrate Up
ALTER TABLE public.growth_steps ADD COLUMN obstacle text CHECK(obstacle IS NULL OR (result='blocked' AND obstacle IN ('time','words','silent','forgot','help')));
GRANT INSERT(obstacle),UPDATE(obstacle) ON public.growth_steps TO authenticated;
CREATE TABLE public.store_term_costs(
 seller_id uuid NOT NULL REFERENCES public.sellers(id),starts timestamptz NOT NULL,ends timestamptz NOT NULL,
 fee bigint NOT NULL CHECK(fee BETWEEN 0 AND 1000000000000),CHECK(ends>starts),PRIMARY KEY(seller_id,ends));
ALTER TABLE public.store_term_costs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.store_term_costs FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT ON public.store_term_costs TO authenticated;
CREATE POLICY cost_owner ON public.store_term_costs FOR SELECT TO authenticated
 USING(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner');
CREATE TRIGGER cost_guard BEFORE INSERT OR UPDATE OR DELETE ON public.store_term_costs FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER cost_audit AFTER INSERT ON public.store_term_costs FOR EACH ROW EXECUTE FUNCTION app.audit_row('store_term_costs','seller_id','starts,ends,fee');
CREATE OR REPLACE FUNCTION public.operator_apply_term(p_seller uuid,p_months integer,p_expected timestamptz)
RETURNS timestamptz LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE previous_end timestamptz; new_end timestamptz;
BEGIN
 IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر اپ می‌تواند اشتراک را ثبت کند.' USING ERRCODE='42501'; END IF;
 IF p_months IS NULL OR p_months NOT IN (3,6,12) THEN RAISE EXCEPTION 'مدت اشتراک نامعتبر است.' USING ERRCODE='22023'; END IF;
 PERFORM 1 FROM public.sellers WHERE id=p_seller AND status='active' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'فروشگاه فعال پیدا نشد.' USING ERRCODE='22023'; END IF;
 SELECT greatest(trial_ends_at,paid_until) INTO previous_end FROM public.subscriptions WHERE seller_id=p_seller FOR UPDATE;
 IF previous_end IS DISTINCT FROM p_expected THEN
   RAISE EXCEPTION 'وضعیت اشتراک تغییر کرده است. صفحه را تازه کنید و تاریخ پایان را بررسی کنید.' USING ERRCODE='22023';
 END IF;
 new_end:=((greatest(now(),previous_end) AT TIME ZONE 'Asia/Tehran')+make_interval(months=>p_months)) AT TIME ZONE 'Asia/Tehran';
 INSERT INTO public.subscriptions(seller_id,plan_key,trial_ends_at,paid_until,term_months,term_periods)
 VALUES(p_seller,'standard',now(),new_end,p_months,ARRAY[tstzrange(greatest(now(),previous_end),new_end,'[)')])
 ON CONFLICT(seller_id) DO UPDATE SET paid_until=new_end,term_months=p_months,
   term_periods=public.subscriptions.term_periods || excluded.term_periods,plan_key='standard',updated_at=now();
 INSERT INTO public.operator_audit(user_id,action,detail) VALUES(app.current_user_id(),'store.term',
   jsonb_build_object('seller_id',p_seller,'months',p_months,'starts_at',greatest(now(),previous_end),'previous_end',previous_end,'ends_at',new_end));
 IF nullif(current_setting('app.term_fee',true),'') IS NOT NULL THEN
   INSERT INTO public.store_term_costs(seller_id,starts,ends,fee)
   VALUES(p_seller,greatest(now(),previous_end),new_end,current_setting('app.term_fee')::bigint);
 END IF;
 RETURN new_end;
END $$;

-- +migrate Down
CREATE OR REPLACE FUNCTION public.operator_apply_term(p_seller uuid,p_months integer,p_expected timestamptz)
RETURNS timestamptz LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE previous_end timestamptz; new_end timestamptz;
BEGIN
 IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر اپ می‌تواند اشتراک را ثبت کند.' USING ERRCODE='42501'; END IF;
 IF p_months IS NULL OR p_months NOT IN (3,6,12) THEN RAISE EXCEPTION 'مدت اشتراک نامعتبر است.' USING ERRCODE='22023'; END IF;
 PERFORM 1 FROM public.sellers WHERE id=p_seller AND status='active' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'فروشگاه فعال پیدا نشد.' USING ERRCODE='22023'; END IF;
 SELECT greatest(trial_ends_at,paid_until) INTO previous_end FROM public.subscriptions WHERE seller_id=p_seller FOR UPDATE;
 IF previous_end IS DISTINCT FROM p_expected THEN
   RAISE EXCEPTION 'وضعیت اشتراک تغییر کرده است. صفحه را تازه کنید و تاریخ پایان را بررسی کنید.' USING ERRCODE='22023';
 END IF;
 new_end:=((greatest(now(),previous_end) AT TIME ZONE 'Asia/Tehran')+make_interval(months=>p_months)) AT TIME ZONE 'Asia/Tehran';
 INSERT INTO public.subscriptions(seller_id,plan_key,trial_ends_at,paid_until,term_months,term_periods)
 VALUES(p_seller,'standard',now(),new_end,p_months,ARRAY[tstzrange(greatest(now(),previous_end),new_end,'[)')])
 ON CONFLICT(seller_id) DO UPDATE SET paid_until=new_end,term_months=p_months,
   term_periods=public.subscriptions.term_periods || excluded.term_periods,plan_key='standard',updated_at=now();
 INSERT INTO public.operator_audit(user_id,action,detail) VALUES(app.current_user_id(),'store.term',
   jsonb_build_object('seller_id',p_seller,'months',p_months,'starts_at',greatest(now(),previous_end),'previous_end',previous_end,'ends_at',new_end));
 RETURN new_end;
END $$;

DROP TABLE public.store_term_costs;
ALTER TABLE public.growth_steps DROP COLUMN obstacle;
