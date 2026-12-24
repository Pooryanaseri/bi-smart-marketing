-- +migrate Up
-- Keep historical records. No gateway, coupon or support activation RPCs for runtime roles.
REVOKE EXECUTE ON FUNCTION public.billing_pay_fee(uuid,text,text),
 public.billing_quote(text,integer,text),
 public.billing_set_authority(uuid,text),
 public.billing_start(text,integer,text,text,text),
 public.operator_billing_state(),
 public.operator_save_coupon(text,numeric,integer,timestamptz,integer[],boolean,text),
 public.operator_set_duration(integer,numeric,boolean),
 public.operator_set_industry_lines(text,numeric),
 public.operator_set_lines_per_invoice(numeric),
 public.operator_set_plan(text,text,bigint,boolean),
 public.operator_set_plan_terms(text,text,numeric,numeric),
 public.operator_set_size_band(text,integer,numeric),
 public.operator_waive_fee(uuid,text),
 public.support_activate_subscription(uuid),
 public.support_pending_subscriptions() FROM authenticated;
REVOKE EXECUTE ON FUNCTION public.success_fees_settle(date) FROM authenticated,app_worker;
REVOKE EXECUTE ON FUNCTION public.billing_confirm(text,text,boolean), public.billing_payment_by_authority(text) FROM app_public_actions;
-- +migrate Down
GRANT EXECUTE ON FUNCTION public.billing_pay_fee(uuid,text,text),
 public.billing_quote(text,integer,text),
 public.billing_set_authority(uuid,text),
 public.billing_start(text,integer,text,text,text),
 public.operator_billing_state(),
 public.operator_save_coupon(text,numeric,integer,timestamptz,integer[],boolean,text),
 public.operator_set_duration(integer,numeric,boolean),
 public.operator_set_industry_lines(text,numeric),
 public.operator_set_lines_per_invoice(numeric),
 public.operator_set_plan(text,text,bigint,boolean),
 public.operator_set_plan_terms(text,text,numeric,numeric),
 public.operator_set_size_band(text,integer,numeric),
 public.operator_waive_fee(uuid,text),
 public.support_activate_subscription(uuid),
 public.support_pending_subscriptions() TO authenticated;
GRANT EXECUTE ON FUNCTION public.success_fees_settle(date) TO authenticated,app_worker;
GRANT EXECUTE ON FUNCTION public.billing_confirm(text,text,boolean), public.billing_payment_by_authority(text) TO app_public_actions;
