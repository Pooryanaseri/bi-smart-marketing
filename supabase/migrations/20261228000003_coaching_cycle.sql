-- +migrate Up
ALTER TABLE public.store_interviews DROP CONSTRAINT store_interviews_answers_check,
 ADD CONSTRAINT store_interviews_answers_check CHECK(jsonb_typeof(answers)='object' AND octet_length(answers::text)<=12288);
ALTER TABLE public.shop_work ADD COLUMN review_days integer NOT NULL DEFAULT 7 CHECK(review_days BETWEEN 1 AND 28),
 ADD COLUMN appointment date CHECK(appointment IS NULL OR (task='booking' AND result IS NOT DISTINCT FROM 'done' AND closed IS NOT NULL)), ADD COLUMN meeting_id uuid, ADD FOREIGN KEY(seller_id,meeting_id) REFERENCES public.store_interviews(seller_id,id);
GRANT UPDATE(appointment),INSERT(review_days,meeting_id) ON public.shop_work TO authenticated;
-- +migrate Down
ALTER TABLE public.shop_work DROP COLUMN appointment,DROP COLUMN meeting_id,DROP COLUMN review_days;
ALTER TABLE public.store_interviews DROP CONSTRAINT store_interviews_answers_check,
 ADD CONSTRAINT store_interviews_answers_check CHECK(jsonb_typeof(answers)='object' AND octet_length(answers::text)<=4096) NOT VALID;
