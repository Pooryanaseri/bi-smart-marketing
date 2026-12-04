-- Revalidate customer outreach at owner approval. Down restores the previous decision function.

-- +migrate Up

CREATE OR REPLACE FUNCTION public.decide_suggestion(p_id uuid, p_approve boolean, p_note text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v       public.smart_suggestions%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner can decide on suggestions' USING ERRCODE = '42501';
  END IF;
  IF NOT p_approve AND length(btrim(coalesce(p_note, ''))) = 0 THEN
    RAISE EXCEPTION 'a reason is required to reject' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v FROM public.smart_suggestions WHERE seller_id = v_seller AND id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'suggestion not found' USING ERRCODE = 'P0002'; END IF;
  IF v.status <> 'pending_approval' THEN
    RETURN jsonb_build_object('decided', false, 'reason', 'not_pending', 'status', v.status);
  END IF;
  IF v.expires_at <= now() THEN
    UPDATE public.smart_suggestions SET status = 'expired' WHERE id = v.id;
    RETURN jsonb_build_object('decided', false, 'reason', 'expired');
  END IF;
  IF p_approve AND v.customer_id IS NOT NULL AND v.recommended_channel IN ('sms','email') THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.customers c WHERE c.seller_id=v_seller AND c.id=v.customer_id
        AND NOT c.archived_for_marketing
        AND CASE WHEN v.recommended_channel='sms' THEN c.consent_sms ELSE c.consent_email END
    ) THEN
      RETURN jsonb_build_object('decided', false, 'reason', 'contact_unavailable');
    END IF;
    IF v.product_id IS NOT NULL AND v.suggestion_type IN ('cross_sell','back_in_stock') AND NOT EXISTS (
      SELECT 1 FROM public.products p WHERE p.seller_id=v_seller AND p.id=v.product_id AND p.is_active
        AND (SELECT coalesce(sum(e.quantity),0) FROM public.inventory_events e
             WHERE e.seller_id=p.seller_id AND e.product_id=p.id) >= 1
    ) THEN
      RETURN jsonb_build_object('decided', false, 'reason', 'product_unavailable');
    END IF;
  END IF;
  UPDATE public.smart_suggestions
     SET status = CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END,
         approved_at = CASE WHEN p_approve THEN now() END, approved_by = app.current_user_id(),
         decision_note = nullif(btrim(coalesce(p_note, '')), '')
   WHERE id = v.id;
  RETURN jsonb_build_object('decided', true, 'status', CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END);
END
$$;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.decide_suggestion(p_id uuid, p_approve boolean, p_note text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v       public.smart_suggestions%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner can decide on suggestions' USING ERRCODE = '42501';
  END IF;
  IF NOT p_approve AND length(btrim(coalesce(p_note, ''))) = 0 THEN
    RAISE EXCEPTION 'a reason is required to reject' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v FROM public.smart_suggestions WHERE seller_id = v_seller AND id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'suggestion not found' USING ERRCODE = 'P0002'; END IF;
  IF v.status <> 'pending_approval' THEN
    RETURN jsonb_build_object('decided', false, 'reason', 'not_pending', 'status', v.status);
  END IF;
  IF v.expires_at <= now() THEN
    UPDATE public.smart_suggestions SET status = 'expired' WHERE id = v.id;
    RETURN jsonb_build_object('decided', false, 'reason', 'expired');
  END IF;
  UPDATE public.smart_suggestions
     SET status = CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END,
         approved_at = CASE WHEN p_approve THEN now() END, approved_by = app.current_user_id(),
         decision_note = nullif(btrim(coalesce(p_note, '')), '')
   WHERE id = v.id;
  RETURN jsonb_build_object('decided', true, 'status', CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END);
END
$$;
