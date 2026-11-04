-- =============================================================================
-- 20261005000106_one_incentive_currency
-- Three overlapping rewards (wallet credit from campaigns, loyalty points,
-- referral rewards in points or credit) each cost money and confused
-- customers. The owner asked for one.
-- - The one currency is purchase credit (the wallet, in toman), which every
--   gate already prices (GR-06) and the books already carry.
-- - Loyalty still counts points for tiers, but every night the points a
--   customer can redeem (min_redeem_points or more) become purchase credit at
--   the store's point value (public.convert_loyalty_points, worker only,
--   idempotent per day; through loyalty_redeem, so the ledger and the wallet
--   stay in balance). Points below the minimum wait for the next purchase.
-- - Referral rewards are always credit; a store that paid the referrer in
--   points now pays the same value in toman.
-- - Customer messages say «اعتبار خرید» instead of «کیف پول».
-- Down: the previous message texts and constraints; credit already converted
-- stays credit (it is the customer's money) and referral programs stay on
-- credit.
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

-- referral rewards: always credit (a points reward becomes its toman value at the store's point value)
UPDATE public.referral_programs r SET referrer_reward = r.referrer_reward * coalesce(lp.point_value_toman, 100), referrer_reward_type = 'wallet'
  FROM (SELECT s.id, l.point_value_toman FROM public.sellers s LEFT JOIN public.loyalty_programs l ON l.seller_id = s.id) lp
 WHERE lp.id = r.seller_id AND r.referrer_reward_type = 'points';
ALTER TABLE public.referral_programs DROP CONSTRAINT referral_programs_points_whole;
ALTER TABLE public.referral_programs DROP CONSTRAINT referral_programs_referrer_reward_type_check;
ALTER TABLE public.referral_programs ADD CONSTRAINT referral_programs_referrer_reward_type_check CHECK (referrer_reward_type = 'wallet'::text);

CREATE OR REPLACE FUNCTION public.convert_loyalty_points(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  pg       public.loyalty_programs%ROWTYPE;
  a        record;
  n        integer := 0;
  v_points bigint := 0;
BEGIN
  pg := app.loyalty_program(v_seller);
  IF NOT pg.enabled THEN RETURN jsonb_build_object('converted', 0, 'points', 0, 'credit', 0); END IF;
  FOR a IN SELECT la.id, la.customer_id, la.points_balance FROM public.loyalty_accounts la
             JOIN public.customers c ON c.seller_id = la.seller_id AND c.id = la.customer_id AND c.erased_at IS NULL
            WHERE la.seller_id = v_seller AND la.points_balance >= pg.min_redeem_points ORDER BY la.id LOOP
    PERFORM public.loyalty_redeem(a.customer_id, a.points_balance, format('auto:%s:%s', a.id, p_as_of));
    n := n + 1; v_points := v_points + a.points_balance;
  END LOOP;
  RETURN jsonb_build_object('converted', n, 'points', v_points, 'credit', v_points * pg.point_value_toman);
END
$function$;
ALTER FUNCTION public.convert_loyalty_points(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.convert_loyalty_points(date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.convert_loyalty_points(date) TO app_worker;

CREATE OR REPLACE FUNCTION app.wallet_credit_message(p_store text, p_amount numeric, p_days integer)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT format('سلام، %s برای خرید بعدی‌تان %s تومان اعتبار خرید در نظر گرفت که %s روز قابل استفاده است. خوشحال می‌شویم دوباره ببینیمتان.',
                p_store, app.fa_number(p_amount), app.fa_number(p_days))
$function$;

CREATE OR REPLACE FUNCTION app.suggestion_message_base(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN p_type IN ('winback', 'reactivation') AND coalesce(p_step, 0) = 0
      THEN format('سلام، مدتی است از شما در %s خبری نداریم. اگر سؤالی دارید یا کمکی از ما برمی‌آید، کافی است پاسخ دهید.', p_store)
    WHEN p_type IN ('winback', 'reactivation') AND p_step = 1
      THEN format('سلام، نظر شما برای %s مهم است. اگر از خرید قبلی‌تان نکته‌ای دارید، با پاسخ به همین پیام بگویید.', p_store)
    WHEN p_type = 'vip_care'
      THEN format('سلام، از اینکه همراه %s هستید سپاسگزاریم. اگر برای انتخاب یا سفارش بعدی کمکی خواستید، در خدمتیم.', p_store)
    WHEN p_type = 'welcome'
      THEN format('سلام، به جمع مشتریان %s خوش آمدید. اگر برای انتخاب بعدی راهنمایی خواستید، کافی است پاسخ دهید.', p_store)
    -- 0083: the journey's second step; no incentive, no deadline (GR-05)
    WHEN p_type = 'second_purchase'
      THEN format('سلام، امیدواریم از اولین خریدتان از %s راضی باشید. اگر برای خرید بعدی راهنمایی یا پیشنهادی خواستید، کافی است پاسخ دهید.', p_store)
    -- loyalty: p_product carries the tier name; benefits are real, no claim of scarcity
    WHEN p_type = 'loyalty_upgrade' AND p_product IS NOT NULL
      THEN format('سلام، با خریدهای اخیرتان در %s به رده %s باشگاه مشتریان رسیدید. مزایای این رده برای شما فعال است؛ از همراهی‌تان سپاسگزاریم.', p_store, p_product)
    -- referral: {referral_code} is filled per recipient when the message is sent (claim_outbox_batch)
    WHEN p_type = 'referral_invite'
      THEN format('سلام، خوشحالیم که از خرید در %s راضی بوده‌اید. اگر دوستی را معرفی کنید، او با کد {referral_code} در اولین خرید اعتبار خرید هدیه می‌گیرد و پس از خرید او شما هم اعتبار خرید می‌گیرید.', p_store)
    -- 0084: a reminder at the product's replenishment cycle; no number, no deadline, no "running out" (GR-05)
    WHEN p_type = 'replenishment' AND p_product IS NOT NULL
      THEN format('سلام، اگر وقت خرید دوباره %s از %s رسیده، کافی است پاسخ دهید تا برایتان آماده کنیم.', p_product, p_store)
    -- 0086: an unfinished checkout; no number, no deadline, no scarcity (GR-05)
    WHEN p_type = 'abandoned_cart'
      THEN format('سلام، سفارشی که در %s شروع کرده بودید هنوز نهایی نشده است. اگر در پرداخت یا انتخاب کمکی لازم دارید، کافی است پاسخ دهید.', p_store)
    -- 0087: someone asked about a product; only true facts (it is in stock now), no number, no deadline (GR-05)
    WHEN p_type = 'back_in_stock' AND p_product IS NOT NULL
      THEN format('سلام، %s که در %s سراغش را گرفته بودید اکنون موجود است. اگر خواستید، کافی است پاسخ دهید تا برایتان کنار بگذاریم.', p_product, p_store)
    WHEN p_type = 'inquiry_followup' AND p_product IS NOT NULL
      THEN format('سلام، ممنون که درباره %s از %s پرسیدید. اگر سؤال دیگری دارید یا خواستید برایتان کنار بگذاریم، کافی است پاسخ دهید.', p_product, p_store)
    -- 0102: a birthday greeting; no gift, no offer, no deadline (GR-05, GR-06)
    WHEN p_type = 'birthday'
      THEN format('سلام، تولدتان مبارک! همه ما در %s برایتان سالی پر از شادی و سلامتی آرزو می‌کنیم.', p_store)
    -- 0100: the post-purchase question; the link (opinion or opt-out) follows on its own line
    WHEN p_type = 'feedback'
      THEN format('سلام، از خرید شما از %s سپاسگزاریم. اگر فرصت دارید، با یک کلیک بگویید چقدر راضی بودید.', p_store)
    WHEN p_type = 'cross_sell' AND p_product IS NOT NULL
      THEN format('سلام، %s در %s موجود است و کنار خرید قبلی‌تان کاربرد دارد. اگر خواستید، برایتان کنار می‌گذاریم.', p_product, p_store)
  END
$function$;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.convert_loyalty_points(date);

CREATE OR REPLACE FUNCTION app.wallet_credit_message(p_store text, p_amount numeric, p_days integer)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT format('سلام، %s اعتبار %s تومانی در کیف پول شما شارژ کرد که %s روز برای خرید بعدی قابل استفاده است. خوشحال می‌شویم دوباره ببینیمتان.',
                p_store, app.fa_number(p_amount), app.fa_number(p_days))
$function$;

CREATE OR REPLACE FUNCTION app.suggestion_message_base(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN p_type IN ('winback', 'reactivation') AND coalesce(p_step, 0) = 0
      THEN format('سلام، مدتی است از شما در %s خبری نداریم. اگر سؤالی دارید یا کمکی از ما برمی‌آید، کافی است پاسخ دهید.', p_store)
    WHEN p_type IN ('winback', 'reactivation') AND p_step = 1
      THEN format('سلام، نظر شما برای %s مهم است. اگر از خرید قبلی‌تان نکته‌ای دارید، با پاسخ به همین پیام بگویید.', p_store)
    WHEN p_type = 'vip_care'
      THEN format('سلام، از اینکه همراه %s هستید سپاسگزاریم. اگر برای انتخاب یا سفارش بعدی کمکی خواستید، در خدمتیم.', p_store)
    WHEN p_type = 'welcome'
      THEN format('سلام، به جمع مشتریان %s خوش آمدید. اگر برای انتخاب بعدی راهنمایی خواستید، کافی است پاسخ دهید.', p_store)
    -- 0083: the journey's second step; no incentive, no deadline (GR-05)
    WHEN p_type = 'second_purchase'
      THEN format('سلام، امیدواریم از اولین خریدتان از %s راضی باشید. اگر برای خرید بعدی راهنمایی یا پیشنهادی خواستید، کافی است پاسخ دهید.', p_store)
    -- loyalty: p_product carries the tier name; benefits are real, no claim of scarcity
    WHEN p_type = 'loyalty_upgrade' AND p_product IS NOT NULL
      THEN format('سلام، با خریدهای اخیرتان در %s به رده %s باشگاه مشتریان رسیدید. مزایای این رده برای شما فعال است؛ از همراهی‌تان سپاسگزاریم.', p_store, p_product)
    -- referral: {referral_code} is filled per recipient when the message is sent (claim_outbox_batch)
    WHEN p_type = 'referral_invite'
      THEN format('سلام، خوشحالیم که از خرید در %s راضی بوده‌اید. اگر دوستی را معرفی کنید، او با کد {referral_code} در اولین خرید هدیه کیف پول می‌گیرد و پس از خرید او شما هم پاداش می‌گیرید.', p_store)
    -- 0084: a reminder at the product's replenishment cycle; no number, no deadline, no "running out" (GR-05)
    WHEN p_type = 'replenishment' AND p_product IS NOT NULL
      THEN format('سلام، اگر وقت خرید دوباره %s از %s رسیده، کافی است پاسخ دهید تا برایتان آماده کنیم.', p_product, p_store)
    -- 0086: an unfinished checkout; no number, no deadline, no scarcity (GR-05)
    WHEN p_type = 'abandoned_cart'
      THEN format('سلام، سفارشی که در %s شروع کرده بودید هنوز نهایی نشده است. اگر در پرداخت یا انتخاب کمکی لازم دارید، کافی است پاسخ دهید.', p_store)
    -- 0087: someone asked about a product; only true facts (it is in stock now), no number, no deadline (GR-05)
    WHEN p_type = 'back_in_stock' AND p_product IS NOT NULL
      THEN format('سلام، %s که در %s سراغش را گرفته بودید اکنون موجود است. اگر خواستید، کافی است پاسخ دهید تا برایتان کنار بگذاریم.', p_product, p_store)
    WHEN p_type = 'inquiry_followup' AND p_product IS NOT NULL
      THEN format('سلام، ممنون که درباره %s از %s پرسیدید. اگر سؤال دیگری دارید یا خواستید برایتان کنار بگذاریم، کافی است پاسخ دهید.', p_product, p_store)
    -- 0102: a birthday greeting; no gift, no offer, no deadline (GR-05, GR-06)
    WHEN p_type = 'birthday'
      THEN format('سلام، تولدتان مبارک! همه ما در %s برایتان سالی پر از شادی و سلامتی آرزو می‌کنیم.', p_store)
    -- 0100: the post-purchase question; the link (opinion or opt-out) follows on its own line
    WHEN p_type = 'feedback'
      THEN format('سلام، از خرید شما از %s سپاسگزاریم. اگر فرصت دارید، با یک کلیک بگویید چقدر راضی بودید.', p_store)
    WHEN p_type = 'cross_sell' AND p_product IS NOT NULL
      THEN format('سلام، %s در %s موجود است و کنار خرید قبلی‌تان کاربرد دارد. اگر خواستید، برایتان کنار می‌گذاریم.', p_product, p_store)
  END
$function$;

ALTER TABLE public.referral_programs DROP CONSTRAINT referral_programs_referrer_reward_type_check;
ALTER TABLE public.referral_programs ADD CONSTRAINT referral_programs_referrer_reward_type_check CHECK ((referrer_reward_type = ANY (ARRAY['wallet'::text, 'points'::text])));
ALTER TABLE public.referral_programs ADD CONSTRAINT referral_programs_points_whole CHECK (((referrer_reward_type <> 'points'::text) OR ((referrer_reward = trunc(referrer_reward)) AND (referrer_reward >= (1)::numeric))));
