'use server';

import { issueActivation, type Invitation } from '@/lib/activation.mjs';
import { approveDayOnce } from '@/modules/dayplan/approval';
import { cookies } from 'next/headers';
import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import { guarded } from '@/lib/flash';
import { canPrepare, getSessionClaims, saleClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { decideCampaign, dispatchCampaign } from '@/modules/action-engine';
import { customerGroups, eraseCustomer, setChannelConsent } from '@/modules/customer-intelligence';
import { decideSuggestion } from '@/modules/suggestions';
import { creditWallet, parseAmount, reverseWalletTx } from '@/modules/wallet';
import { redeemPoints } from '@/modules/loyalty';
import { decideReferral, inviteReferral } from '@/modules/referral';
import { decideBundle, proposeBundle } from '@/modules/recommender/bundles';
import { decideCorrection, setActionKind, setHoldoutPct } from '@/modules/uplift';
import { addCompetitorSite, disableCrawler, getConnectors, recordPrice, setConnector, setConnectorConfig, siteForUrl, trackProduct } from '@/modules/competitors';
import { analyticsAsOf } from '@/lib/as-of';
import { productIdBySku as pricingProductBySku, setReplacementCost } from '@/modules/pricing';
import { parseProfileForm } from '@/lib/business-profile.mjs';
import { starterProfile } from '@/lib/industry-kits.mjs';
import { applyBusinessProfile, createShopIntegration, clearSmsUndeliverable, decideCalibration, setBalePreferred, setBirthdayEnabled, setClickUrl, setFeedbackSettings, setInflationAdjust, setCostSettings, setDeliverySettings, setMonthlyBudget, setOwnerNotify, setSaleReminder, setShopIntegration } from '@/modules/settings';
import { addOccasions, shiftEvent } from '@/modules/calendar';
import { deleteSpend, isChannel, jalaliMonthRange, saveSpend, setCustomerChannel } from '@/modules/acquisition';
import { setReplenishDays } from '@/modules/replenishment';
import { isReason, setReturnReason } from '@/modules/returns';
import { ASKED as INQUIRY_ASKED, CHANNELS as INQUIRY_CHANNELS, confirmConsent as confirmInquiryConsent, isIn, OUTCOMES as INQUIRY_OUTCOMES, productIdBySku, recordInquiry, setOfferSettings, updateInquiry } from '@/modules/inquiries';
import { decideInsight, setCashOnly, undoInsight } from '@/modules/insights';
import { inviteMember, setMemberName, setMemberStatus, setSupportData } from '@/modules/team';
import { operatorCreateStore, operatorExtendTrial, operatorSetSupport, operatorSaveCoupon, operatorSetDuration, operatorSetPlan, operatorSetGoalSettings, operatorSetIndustryLines, operatorSetLinesPerInvoice, operatorSetPlanTerms, operatorSetSizeBand, operatorWaiveFee, setAuthority, startFeePayment, startPayment } from '@/modules/billing';
import { jalaliToIso } from '@/lib/jalali.mjs';
import { quickProduct, quickSale, quickSaleError, recordTillAddons } from '@/modules/quick-sale';
import { newArrivalsCampaign, saveProduct, vipOfferCreate } from '@/modules/products';
import { prepareWinback } from '@/modules/money';
import { setFixedCosts } from '@/modules/target';
import { createSuccessCard, getActiveGoal, revokeSuccessCard, setProfitGoal } from '@/modules/goals';
import { setMessageTemplate } from '@/modules/messages';
import { getDayPlan } from '@/modules/dayplan';
import { setProductNames } from '@/modules/tourist';
import { setWholesaleSettings } from '@/modules/wholesale';
import { setStorefront } from '@/modules/storefront';
import { OUTCOMES as CALL_OUTCOMES, getCallList, recordCall, type Outcome as CallOutcome } from '@/modules/calls';
import { setCustomerTaxId, setProductTax, setTaxProfile } from '@/modules/tax';
import { gatewayFromEnv, MONTHS } from '@/lib/billing.mjs';
import { loginIdentifier } from '@/lib/local-auth.mjs';
import { FA_DIGITS, latinDigit } from '@/lib/digits.mjs';

/** Decisions taken on the home page («امروز») return there (allowlisted, never an arbitrary URL; /today is the old address). */
function backToToday(formData: FormData) {
  const back = formData.get('back');
  if (back === '/' || back === '/today') {
    revalidatePath('/');
    redirect('/');
  }
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** Human approval / rejection of a pending campaign (GR-07). The database re-checks the owner role. */
async function decideCampaignAction_(formData: FormData) {
  const claims = await getSessionClaims('/report');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند کمپین را تأیید یا رد کند.');
  const campaignId = String(formData.get('campaignId') ?? '');
  const decision = String(formData.get('decision') ?? '');
  const note = String(formData.get('note') ?? '').trim() || null;
  if (!UUID_RE.test(campaignId) || (decision !== 'approve' && decision !== 'reject')) throw new Error('درخواست نامعتبر');
  if (decision === 'reject' && !note) throw new Error('برای رد کمپین دلیل لازم است.');
  await withTenant(claims, (db) => decideCampaign(db, campaignId, decision === 'approve', note));
  revalidatePath('/');
  backToToday(formData);
}

/** Owner starts an approved campaign: queues messages for the treatment group. */
async function dispatchCampaignAction_(formData: FormData) {
  const claims = await getSessionClaims('/report');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند ارسال را آغاز کند.');
  const campaignId = String(formData.get('campaignId') ?? '');
  if (!UUID_RE.test(campaignId)) throw new Error('درخواست نامعتبر');
  const reason = await withTenant(claims, (db) => dispatchCampaign(db, campaignId));
  revalidatePath('/report');
  redirect(`/report?notice=${reason ?? 'queued'}#campaigns-h`);
}

/** Owner erases a customer's personal data (irreversible). The database re-checks owner + reason. */
async function eraseCustomerAction_(formData: FormData) {
  const claims = await getSessionClaims('/customers');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند داده مشتری را حذف کند.');
  const customerId = String(formData.get('customerId') ?? '');
  const reason = String(formData.get('reason') ?? '').trim();
  if (!UUID_RE.test(customerId)) throw new Error('درخواست نامعتبر');
  if (reason.length < 5) throw new Error('برای حذف داده مشتری دلیل لازم است (دست‌کم ۵ نویسه).');
  const status = await withTenant(claims, (db) => eraseCustomer(db, customerId, reason));
  revalidatePath('/customers');
  redirect(`/customers?notice=${status}`);
}

/** Withdraw (any member) or grant with evidence (owner) one channel's consent. SQL re-checks both rules. */
async function setChannelConsentAction_(formData: FormData) {
  const claims = await getSessionClaims('/customers');
  if (!claims) throw new Error('ابتدا وارد شوید.');
  const customerId = String(formData.get('customerId') ?? '');
  const channel = String(formData.get('channel') ?? '');
  const granted = String(formData.get('granted') ?? '') === 'true';
  const evidence = String(formData.get('evidence') ?? '').trim() || null;
  if (!UUID_RE.test(customerId) || (channel !== 'sms' && channel !== 'email')) throw new Error('درخواست نامعتبر');
  if (granted && claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند رضایت را ثبت کند.');
  if (granted && (evidence ?? '').length < 5) throw new Error('برای ثبت رضایت، مرجع مدرک لازم است (دست‌کم ۵ نویسه).');
  await withTenant(claims, (db) => setChannelConsent(db, customerId, channel, granted, evidence));
  revalidatePath(`/customers/${customerId}`);
  revalidatePath('/');
  redirect(`/customers/${customerId}`);
}

const KEY_RE = /^[0-9a-f-]{36}$/i;

/** Owner credits a customer's wallet. The form carries a one-time key, so a double submit credits once (GR-04). */
async function creditWalletAction_(formData: FormData) {
  const claims = await getSessionClaims('/customers');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند اعتبار خرید بدهد.');
  const customerId = String(formData.get('customerId') ?? '');
  const key = String(formData.get('key') ?? '');
  const amount = parseAmount(String(formData.get('amount') ?? ''));
  const reason = String(formData.get('reason') ?? '').trim();
  const days = Number(formData.get('expiresInDays') ?? 0);
  if (!UUID_RE.test(customerId) || !KEY_RE.test(key) || ![0, 30, 60, 90].includes(days)) throw new Error('درخواست نامعتبر');
  if (!(amount > 0)) throw new Error('مبلغ شارژ باید عدد مثبت باشد.');
  if (reason.length < 3) throw new Error('دلیل شارژ لازم است.');
  const expires = days ? new Date(Date.now() + days * 86_400_000) : null;
  await withTenant(claims, (db) => creditWallet(db, customerId, amount, reason, expires, `ui-credit:${key}`));
  revalidatePath(`/customers/${customerId}`);
  redirect(`/customers/${customerId}#wallet-h`);
}

/** Any member turns a customer's points into wallet credit at the customer's request (rules in SQL). */
async function redeemPointsAction_(formData: FormData) {
  const claims = await getSessionClaims('/customers');
  if (!claims) throw new Error('ابتدا وارد شوید.');
  const customerId = String(formData.get('customerId') ?? '');
  const key = String(formData.get('key') ?? '');
  const points = parseAmount(String(formData.get('points') ?? ''));
  if (!UUID_RE.test(customerId) || !KEY_RE.test(key) || !(points > 0)) throw new Error('درخواست نامعتبر');
  await withTenant(claims, (db) => redeemPoints(db, customerId, points, `ui-redeem:${key}`));
  revalidatePath(`/customers/${customerId}`);
  redirect(`/customers/${customerId}`);
}

/** Owner approves a referral invitation for an eligible customer (PDF §9). */
async function inviteReferralAction_(formData: FormData) {
  const claims = await getSessionClaims('/customers');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند دعوت معرفی را تأیید کند.');
  const customerId = String(formData.get('customerId') ?? '');
  if (!UUID_RE.test(customerId)) throw new Error('درخواست نامعتبر');
  await withTenant(claims, (db) => inviteReferral(db, customerId, null));
  revalidatePath(`/customers/${customerId}`);
  redirect(`/customers/${customerId}`);
}

/** Owner decides on a referral waiting for review. */
async function decideReferralAction_(formData: FormData) {
  const claims = await getSessionClaims('/customers');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند درباره معرفی تصمیم بگیرد.');
  const id = String(formData.get('referralId') ?? '');
  const customerId = String(formData.get('customerId') ?? '');
  const decision = String(formData.get('decision') ?? '');
  const note = String(formData.get('note') ?? '').trim() || null;
  if (!UUID_RE.test(id) || !UUID_RE.test(customerId) || (decision !== 'approve' && decision !== 'reject')) throw new Error('درخواست نامعتبر');
  if (decision === 'reject' && !note) throw new Error('برای رد دلیل لازم است.');
  await withTenant(claims, (db) => decideReferral(db, id, decision === 'approve', note));
  revalidatePath(`/customers/${customerId}`);
  backToToday(formData);
  redirect(`/customers/${customerId}`);
}

/** Owner reverses a credit (what is left of it) or refunds a debit. */
async function reverseWalletAction_(formData: FormData) {
  const claims = await getSessionClaims('/customers');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند تراکنش اعتبار خرید را برگرداند.');
  const customerId = String(formData.get('customerId') ?? '');
  const txId = String(formData.get('txId') ?? '');
  const key = String(formData.get('key') ?? '');
  const reason = String(formData.get('reason') ?? '').trim();
  if (!UUID_RE.test(customerId) || !UUID_RE.test(txId) || !KEY_RE.test(key)) throw new Error('درخواست نامعتبر');
  if (reason.length < 3) throw new Error('دلیل برگشت لازم است.');
  await withTenant(claims, (db) => reverseWalletTx(db, txId, reason, `ui-reverse:${key}`));
  revalidatePath(`/customers/${customerId}`);
  redirect(`/customers/${customerId}#wallet-h`);
}

/** Owner approves or rejects a pending smart suggestion (GR-07). The database re-checks owner + reason. */
async function decideSuggestionAction_(formData: FormData) {
  const claims = await getSessionClaims('/report');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند درباره پیشنهاد تصمیم بگیرد.');
  const id = String(formData.get('suggestionId') ?? '');
  const decision = String(formData.get('decision') ?? '');
  const note = String(formData.get('note') ?? '').trim() || null;
  if (!UUID_RE.test(id) || (decision !== 'approve' && decision !== 'reject')) throw new Error('درخواست نامعتبر');
  if (decision === 'reject' && !note) throw new Error('برای رد پیشنهاد دلیل لازم است.');
  const result = await withTenant(claims, (db) => decideSuggestion(db, id, decision === 'approve', note));
  if (!result.decided) {
    const reasons: Record<string,string> = {
      contact_unavailable: 'تأیید انجام نشد. تماس بازاریابی با این مشتری از این مسیر مجاز نیست.',
      product_unavailable: 'تأیید انجام نشد. کالا غیرفعال است یا موجودی کافی ندارد.',
      expired: 'مهلت تصمیم برای این پیشنهاد تمام شده است.',
      not_pending: 'این پیشنهاد دیگر در انتظار تصمیم نیست.',
    };
    throw new Error(reasons[result.reason ?? ''] ?? 'تصمیم ثبت نشد. وضعیت پیشنهاد را دوباره بررسی کنید.');
  }
  revalidatePath('/');
  backToToday(formData);
}

/** A member proposes a bundle from the candidates; the discount must be profitable at the uplift cap (GR-06, checked in SQL). */
async function proposeBundleAction_(formData: FormData) {
  const claims = await getSessionClaims('/report');
  if (!claims) throw new Error('ابتدا وارد شوید.');
  const a = String(formData.get('antecedent') ?? ''), b = String(formData.get('consequent') ?? ''), key = String(formData.get('key') ?? '');
  const pct = Number(formData.get('discountPct') ?? 0);
  if (!UUID_RE.test(a) || !UUID_RE.test(b) || !KEY_RE.test(key) || !Number.isFinite(pct) || pct < 0 || pct > 100) throw new Error('درخواست نامعتبر');
  await withTenant(claims, (db) => proposeBundle(db, analyticsAsOf(), a, b, pct, `ui-bundle:${key}`));
  revalidatePath('/basket');
  // from «پیشنهاد و محتوای هفته» (L3) the owner stays on that page
  if (formData.get('back') === '/content') redirect('/content?proposed=1#offer-h');
  redirect('/basket#offers-h');
}

/** The owner approves, rejects (with a reason) or retires (with a reason) a bundle (GR-07). */
async function decideBundleAction_(formData: FormData) {
  const claims = await getSessionClaims('/report');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه درباره بسته تصمیم می‌گیرد.');
  const id = String(formData.get('bundleId') ?? '');
  const decision = String(formData.get('decision') ?? '');
  const note = String(formData.get('note') ?? '').trim() || null;
  if (!UUID_RE.test(id) || !['approve', 'reject', 'retire'].includes(decision)) throw new Error('درخواست نامعتبر');
  if (decision !== 'approve' && !note) throw new Error('رد یا پایان بسته دلیل لازم دارد.');
  await withTenant(claims, (db) => decideBundle(db, id, decision as 'approve' | 'reject' | 'retire', note));
  revalidatePath('/basket');
  backToToday(formData);
  redirect('/basket#offers-h');
}

/** The owner applies or rejects a self-correction proposal (GR-07); a rejection needs a reason. */
async function decideCorrectionAction_(formData: FormData) {
  const claims = await getSessionClaims('/report');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه درباره اصلاح تصمیم می‌گیرد.');
  const id = String(formData.get('correctionId') ?? '');
  const approve = String(formData.get('decision') ?? '') === 'approve';
  const note = String(formData.get('note') ?? '').trim() || null;
  if (!UUID_RE.test(id)) throw new Error('درخواست نامعتبر');
  if (!approve && !note) throw new Error('رد پیشنهاد دلیل لازم دارد.');
  await withTenant(claims, (db) => decideCorrection(db, id, approve, note));
  revalidatePath('/uplift');
  backToToday(formData);
  redirect('/uplift#corr-h');
}

const PROFILE_ERR: Record<string, string> = {
  industry: 'نوع کسب‌وکار را انتخاب کنید.', cycle: 'فاصله خرید دوباره مشتری نامعتبر است.', channels: 'کانال فروش نامعتبر است.',
  customerType: 'نوع مشتری نامعتبر است.', avgTicket: 'میانگین مبلغ هر خرید باید عدد مثبت (تومان) باشد؛ اگر نمی‌دانید خالی بگذارید.',
};

/** Owner: what kind of store this is (migration 0093); «apply» also writes the industry's starting thresholds. */
async function businessProfileAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه نوع کسب‌وکار را تعیین می‌کند.');
  const r = parseProfileForm((k) => (formData.get(k) == null ? null : String(formData.get(k))), (k) => formData.getAll(k).map(String));
  if (r.error !== undefined) throw new Error(PROFILE_ERR[r.error]);
  await withTenant(claims, (db) => applyBusinessProfile(db, r.profile, formData.get('apply') === 'preset'));
  revalidatePath('/', 'layout');
  redirect('/settings#profile-h');
}

/** Owner: a message in the store's own words (0159); empty = back to the app's wording. The database checks honesty. */
async function messageTemplateAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه متن پیام‌ها را تغییر می‌دهد.');
  const [type, step] = String(formData.get('kind') ?? '').split(':');
  const body = formData.get('reset') ? '' : String(formData.get('body') ?? '');
  await withTenant(claims, (db) => setMessageTemplate(db, type, Number(step) || 0, body));
  revalidatePath('/settings');
  revalidatePath('/');
  redirect(`/settings?msg=${encodeURIComponent(`${type}:${step}`)}#msg-h`);
}

/** Owner: a threshold change measured from the store's own sales (migration 0094); a rejection needs a reason. */
async function decideCalibrationAction_(formData: FormData) {
  const claims = await getSessionClaims('settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه درباره تغییر مرزها تصمیم می‌گیرد.');
  const id = String(formData.get('calibrationId') ?? '');
  const approve = String(formData.get('decision') ?? '') === 'approve';
  const note = String(formData.get('note') ?? '').trim().slice(0, 500) || null;
  if (!UUID_RE.test(id)) throw new Error('درخواست نامعتبر');
  if (!approve && !note) throw new Error('رد پیشنهاد دلیل لازم دارد.');
  await withTenant(claims, (db) => decideCalibration(db, id, approve, note));
  revalidatePath('/settings');
  backToToday(formData);
  redirect('/settings#calib-h');
}

/** Owner: where a message's short link lands (0095); empty = messages carry no link. */
async function clickUrlAction_(formData: FormData) {
  const claims = await getSessionClaims('settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه پیوند پیام‌ها را تعیین می‌کند.');
  const raw = String(formData.get('clickUrl') ?? '').trim();
  let url: string | null = null;
  if (raw) {
    let u: URL;
    try { u = new URL(raw); } catch { throw new Error('نشانی پیوند معتبر نیست؛ کامل وارد کنید، مثلاً https://instagram.com/shop'); }
    if (u.protocol !== 'https:' || raw.length > 300 || /\s/.test(raw)) throw new Error('نشانی پیوند باید با https:// شروع شود و حداکثر ۳۰۰ نویسه باشد.');
    url = u.toString();
  }
  await withTenant(claims, (db) => setClickUrl(db, url));
  revalidatePath('/settings');
  redirect('/settings#link-h');
}

/** Owner: count customers' past spend in today's toman (migration 0097). */
async function inflationAdjustAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه این تنظیم را تغییر می‌دهد.');
  await withTenant(claims, (db) => setInflationAdjust(db, formData.get('on') === 'on'));
  revalidatePath('/settings');
  redirect('/settings#infl-h');
}

/** Owner: what one unit of a product costs to buy today (migration 0098); empty clears it. */
async function replacementCostAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه قیمت خرید امروز را ثبت می‌کند.');
  const sku = String(formData.get('sku') ?? '').trim();
  const raw = String(formData.get('cost') ?? '').trim();
  const cost = raw ? parseAmount(raw) : null;
  if (!sku) throw new Error('کد کالا را وارد کنید.');
  if (cost !== null && !(Number.isFinite(cost) && cost >= 0)) throw new Error('قیمت خرید باید عدد نامنفی (تومان) باشد؛ برای پاک کردن خالی بگذارید.');
  await withTenant(claims, async (db) => {
    const id = await pricingProductBySku(db, sku);
    if (!id) throw new Error(`کالایی با کد «${sku}» پیدا نشد.`);
    await setReplacementCost(db, id, cost);
  });
  revalidatePath('/pricing');
  redirect('/pricing#lag-h');
}

/** Owner: a number marked as not receiving SMS gets messages again (migration 0099). */
async function clearSmsUndeliverableAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه این علامت را برمی‌دارد.');
  const id = String(formData.get('customerId') ?? '');
  if (!UUID_RE.test(id)) throw new Error('درخواست نامعتبر');
  await withTenant(claims, (db) => clearSmsUndeliverable(db, id));
  revalidatePath(`/customers/${id}`);
  redirect(`/customers/${id}#consent-h`);
}

/** Owner: the post-purchase question (migration 0100). */
async function feedbackSettingsAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه نظرسنجی را روشن یا خاموش می‌کند.');
  const days = parseAmount(String(formData.get('afterDays') ?? '').trim());
  if (!Number.isInteger(days) || days < 1 || days > 14) throw new Error('فاصله پرسش از خرید باید ۱ تا ۱۴ روز باشد.');
  const review = String(formData.get('reviewUrl') ?? '').trim();
  if (review && !/^https:\/\/\S{4,}$/.test(review)) throw new Error('پیوند صفحه نظر باید با https:// شروع شود.');
  await withTenant(claims, (db) => setFeedbackSettings(db, formData.get('enabled') === 'on', days, review || null));
  revalidatePath('/settings');
  redirect('/settings#fb-h');
}

/** Owner: campaign messages by Bale to customers linked there (migration 0101). */
async function balePreferredAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه این تنظیم را تغییر می‌دهد.');
  await withTenant(claims, (db) => setBalePreferred(db, formData.get('on') === 'on'));
  revalidatePath('/settings');
  redirect('/settings#bale-h');
}

/** Owner: the birthday greeting (migration 0102). */
async function birthdayAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه این تنظیم را تغییر می‌دهد.');
  const raw = String(formData.get('discount') ?? '').trim();
  const pct = raw ? parseAmount(raw) : null;
  if (pct !== null && !(Number.isFinite(pct) && pct > 0 && pct <= 50)) throw new Error('تخفیف تولد باید درصدی بیشتر از ۰ و حداکثر ۵۰ باشد؛ برای «فقط تبریک» خالی بگذارید.');
  await withTenant(claims, (db) => setBirthdayEnabled(db, formData.get('on') === 'on', pct));
  revalidatePath('/settings');
  redirect('/settings#bday-h');
}

/** Owner: a kind of action off (with a reason) or on again, from its measured profit (migration 0107). */
async function actionKindAction_(formData: FormData) {
  const claims = await getSessionClaims('settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه نوع اقدام را خاموش یا روشن می‌کند.');
  const kind = String(formData.get('kind') ?? '');
  const enabled = String(formData.get('op') ?? '') === 'on';
  const note = String(formData.get('note') ?? '').trim().slice(0, 500) || null;
  if (!/^[a-z][a-z_]{2,40}$/.test(kind)) throw new Error('درخواست نامعتبر');
  if (!enabled && !note) throw new Error('خاموش کردن دلیل لازم دارد.');
  await withTenant(claims, (db) => setActionKind(db, kind, enabled, note));
  revalidatePath('/uplift');
  backToToday(formData);
  redirect('/uplift#score-h');
}

/** Owner: when messages go out (usual purchase hour) and when a customer is rested (fatigue). */
async function deliverySettingsAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه تنظیمات ارسال را تغییر می‌دهد.');
  const int = (name: string, min: number, max: number) => {
    const n = parseAmount(String(formData.get(name) ?? '').trim());
    if (!Number.isInteger(n) || n < min || n > max) throw new Error(`مقدار «${name}» باید عدد صحیح بین ${min} و ${max} باشد.`);
    return n;
  };
  const v = { sendTime: formData.get('sendTime') === 'on', fatigueMax: int('fatigueMax', 0, 20), cooldownDays: int('cooldownDays', 1, 365) };
  await withTenant(claims, (db) => setDeliverySettings(db, v));
  revalidatePath('/settings');
  redirect('/settings#delivery-h');
}

/** Owner: monthly marketing budget in toman; empty = no limit. */
async function budgetAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه بودجه را تعیین می‌کند.');
  const raw = String(formData.get('budget') ?? '').trim();
  const budget = raw ? parseAmount(raw) : null;
  if (budget !== null && !(Number.isInteger(budget) && budget >= 0)) throw new Error('بودجه باید عدد صحیح نامنفی (تومان) باشد؛ برای «بدون سقف» خالی بگذارید.');
  await withTenant(claims, (db) => setMonthlyBudget(db, budget));
  revalidatePath('/settings');
  redirect('/settings#budget-h');
}

/** Owner: what it costs to serve an order (migration 0078). Empty = not entered. Persian digits and ٫ accepted. */
async function costSettingsAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه هزینه‌ها را تعیین می‌کند.');
  // a wrong entry comes back as a fixed key (?cost_err=field), shown by the page as a fixed message
  const num = (name: 'ship' | 'fee' | 'cod' | 'ret' | 'hold', max: number | null) => {
    const raw = String(formData.get(name) ?? '').trim()
      .replace(FA_DIGITS, latinDigit)
      .replace(/[,،٬\s]/g, '').replace('٫', '.');
    if (!raw) return null;
    const v = Number(raw);
    if (!/^\d+(\.\d+)?$/.test(raw) || !Number.isFinite(v) || (max !== null && v > max)) redirect(`/settings?cost_err=${name}#cost-h`);
    return v;
  };
  const v = { ship_cost_per_order: num('ship', null), payment_fee_pct: num('fee', 20), cod_fee_per_order: num('cod', null), return_cost_per_order: num('ret', null),
    holding_cost_pct_month: num('hold', 20) };
  await withTenant(claims, (db) => setCostSettings(db, v));
  revalidatePath('/settings');
  redirect('/settings#cost-h');
}

/** Owner: a daily SMS when decisions wait (digits may be Persian; stored as +98... or 09...). */
async function ownerNotifyAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه این تنظیم را تغییر می‌دهد.');
  const enabled = formData.get('enabled') === 'on';
  const raw = String(formData.get('phone') ?? '').trim()
    .replace(FA_DIGITS, latinDigit).replace(/[\s-]/g, '');
  if (raw && !/^\+?[0-9]{10,15}$/.test(raw)) throw new Error('شماره همراه نامعتبر است.');
  const baleLinked = formData.get('baleLinked') === '1';
  if (enabled && !raw && !baleLinked) throw new Error('برای روشن کردن اعلان، شماره همراه یا اتصال بله لازم است.');
  await withTenant(claims, (db) => setOwnerNotify(db, enabled, raw || null, formData.get('brief') === 'on'));
  revalidatePath('/settings');
  redirect('/settings#notify-h');
}

/** Owner: the evening reminder on Bale for members who record sales there (0163). */
async function saleReminderAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه این تنظیم را تغییر می‌دهد.');
  await withTenant(claims, (db) => setSaleReminder(db, formData.get('enabled') === 'on'));
  revalidatePath('/settings');
  redirect('/settings#notify-h');
}

/** Owner: connect an online shop (orders arrive by webhook; off until turned on). */
async function createShopAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه اتصال فروشگاه اینترنتی را می‌سازد.');
  const kind = String(formData.get('kind') ?? '');
  if (kind !== 'woocommerce' && kind !== 'generic') throw new Error('نوع اتصال نامعتبر است.');
  const name = String(formData.get('name') ?? '').trim();
  if (name.length < 2 || name.length > 60) throw new Error('نام اتصال باید ۲ تا ۶۰ نویسه باشد.');
  await withTenant(claims, (db) => createShopIntegration(db, kind, name));
  revalidatePath('/settings');
  redirect('/settings#shop-h');
}

/** Owner: turn a shop connection on/off, or rotate its signing key (the old key stops working at once). */
async function shopIntegrationAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه اتصال فروشگاه اینترنتی را تغییر می‌دهد.');
  const id = String(formData.get('id') ?? '');
  if (!/^[0-9a-f-]{36}$/i.test(id)) throw new Error('اتصال نامعتبر است.');
  const op = String(formData.get('op') ?? '');
  if (!['enable', 'disable', 'rotate'].includes(op)) throw new Error('عملیات نامعتبر است.');
  await withTenant(claims, (db) => setShopIntegration(db, id, op === 'rotate' ? null : op === 'enable', op === 'rotate'));
  revalidatePath('/settings');
  redirect('/settings#shop-h');
}

/** Owner: add the Iranian occasions of a Jalali year to the calendar (only missing ones). */
async function addOccasionsAction_(formData: FormData) {
  const claims = await getSessionClaims('/calendar');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه تقویم را تغییر می‌دهد.');
  const jy = parseAmount(String(formData.get('year') ?? ''));
  if (!Number.isInteger(jy) || jy < 1400 || jy > 1420) throw new Error('سال شمسی نامعتبر است.');
  const added = await withTenant(claims, (db) => addOccasions(db, jy));
  revalidatePath('/calendar');
  redirect(`/calendar?added=${added}`);
}

/** Owner: move a calendar event one day earlier or later (lunar occasions are approximate). */
async function shiftEventAction_(formData: FormData) {
  const claims = await getSessionClaims('/calendar');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه تقویم را تغییر می‌دهد.');
  const id = String(formData.get('id') ?? '');
  if (!/^[0-9a-f-]{36}$/i.test(id)) throw new Error('رویداد نامعتبر است.');
  const days = Number(formData.get('days'));
  if (days !== 1 && days !== -1) throw new Error('جابه‌جایی فقط یک روز است.');
  await withTenant(claims, (db) => shiftEvent(db, id, days));
  revalidatePath('/calendar');
  redirect('/calendar');
}

/** Owner: global holdout share (0..20; 0 = off). Changing it starts a new measurement period. */
async function holdoutAction_(formData: FormData) {
  const claims = await getSessionClaims('/report');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه گروه مقایسه همیشگی را تنظیم می‌کند.');
  const raw = String(formData.get('pct') ?? '').trim();
  const pct = raw ? parseAmount(raw) : 0;
  if (!Number.isInteger(pct) || pct < 0 || pct > 20) throw new Error('درصد باید عدد صحیح بین ۰ و ۲۰ باشد.');
  await withTenant(claims, (db) => setHoldoutPct(db, pct));
  revalidatePath('/uplift');
  redirect('/uplift#hold-h');
}

/** A member tracks a competitor's offer of one of the seller's products (PDF §17). */
async function trackCompetitorAction_(formData: FormData) {
  const claims = await getSessionClaims('/competitors');
  if (!claims) throw new Error('ابتدا وارد شوید.');
  const productId = String(formData.get('productId') ?? '');
  const name = String(formData.get('competitorName') ?? '').trim();
  const url = String(formData.get('sourceUrl') ?? '').trim() || null;
  const rawPrice = String(formData.get('price') ?? '').trim();
  const price = rawPrice ? parseAmount(rawPrice) : 0;
  const key = String(formData.get('key') ?? '');
  if (!UUID_RE.test(productId) || !name || !KEY_RE.test(key)) throw new Error('درخواست نامعتبر');
  // an entered price that cannot be read is an error, not silently dropped
  if (rawPrice && !(price > 0)) throw new Error('قیمت باید عدد صحیح مثبت (تومان) باشد.');
  await withTenant(claims, async (db) => {
    // a link on a site the owner named is checked automatically (0104); any other link stays manual
    const source = siteForUrl(await getConnectors(db), url) ?? 'manual';
    const t = await trackProduct(db, productId, name, source, url, null);
    if (price > 0) {
      const mt = source === 'manual' ? t : await trackProduct(db, productId, name, 'manual', url, null);
      await recordPrice(db, mt.tracking_id, price, 'in_stock', null, 'manual', `ui-price:${key}`);
    }
  });
  revalidatePath('/competitors');
  redirect('/competitors');
}

/** A member records a competitor price seen by hand (manual source; never an automatic price change of ours). */
async function recordCompetitorPriceAction_(formData: FormData) {
  const claims = await getSessionClaims('/competitors');
  if (!claims) throw new Error('ابتدا وارد شوید.');
  const id = String(formData.get('trackingId') ?? '');
  const price = parseAmount(String(formData.get('price') ?? ''));
  const availability = String(formData.get('availability') ?? 'in_stock');
  const key = String(formData.get('key') ?? '');
  if (!UUID_RE.test(id) || !KEY_RE.test(key) || !['in_stock', 'out_of_stock', 'unknown'].includes(availability)) throw new Error('درخواست نامعتبر');
  if (!(price > 0)) throw new Error('قیمت باید عدد صحیح مثبت (تومان) باشد.');
  await withTenant(claims, (db) => recordPrice(db, id, price, availability, null, 'manual', `ui-price:${key}`));
  revalidatePath('/competitors');
  redirect('/competitors');
}

/** Owner turns a connector on (with a legal attestation) or off; any member can pull the kill switch for all. */
async function competitorConnectorAction_(formData: FormData) {
  const claims = await getSessionClaims('/competitors');
  if (!claims) throw new Error('ابتدا وارد شوید.');
  const op = String(formData.get('op') ?? '');
  if (op === 'kill') {
    await withTenant(claims, (db) => disableCrawler(db));
  } else {
    if (claims.seller_role !== 'owner') throw new Error('فقط مالک اتصال را روشن یا خاموش می‌کند.');
    const source = String(formData.get('source') ?? '').trim();
    if (!/^[a-z][a-z0-9_]{1,30}$/.test(source)) throw new Error('نام منبع نامعتبر است.');
    const attestation = String(formData.get('attestation') ?? '').trim() || null;
    await withTenant(claims, (db) => setConnector(db, source, op === 'enable', attestation, null));
  }
  revalidatePath('/competitors');
  redirect('/competitors#conn-h');
}

/** Owner: a competitor site whose product pages are checked automatically (migration 0104). */
async function competitorSiteAction_(formData: FormData) {
  const claims = await getSessionClaims('/competitors');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک سایت رقیب را اضافه می‌کند.');
  const name = String(formData.get('name') ?? '').trim();
  const address = String(formData.get('address') ?? '').trim();
  const attestation = String(formData.get('attestation') ?? '').trim();
  if (name.length < 2 || !address) throw new Error('نام رقیب و نشانی سایت را وارد کنید.');
  if (attestation.length < 20) throw new Error('بنویسید چرا خواندن صفحه‌های این سایت مجاز است (دست‌کم ۲۰ نویسه)، مثلاً «صفحه‌های عمومی کالا؛ قوانین سایت را خواندم؛ روزی یک بار».');
  await withTenant(claims, (db) => addCompetitorSite(db, name, address, attestation));
  revalidatePath('/competitors');
  redirect('/competitors#site-h');
}

/** Owner: the adapter and config of an API connector (validated in SQL; a changed endpoint turns the connector off). */
async function competitorConnectorConfigAction_(formData: FormData) {
  const claims = await getSessionClaims('/competitors');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک اتصال را تنظیم می‌کند.');
  const source = String(formData.get('source') ?? '').trim();
  const adapter = String(formData.get('adapter') ?? 'http_json');
  const rawRefresh = String(formData.get('refreshHours') ?? '').trim();
  const refresh = rawRefresh ? parseAmount(rawRefresh) : 24;   // Persian digits accepted; whole hours only
  if (!/^[a-z][a-z0-9_]{1,30}$/.test(source) || !['fixture', 'http_json'].includes(adapter) || !(refresh >= 1 && refresh <= 168)) throw new Error('درخواست نامعتبر');
  let config: Record<string, unknown>;
  try { config = adapter === 'fixture' ? {} : JSON.parse(String(formData.get('config') ?? '{}')); } catch { throw new Error('تنظیمات باید JSON معتبر باشد.'); }
  await withTenant(claims, (db) => setConnectorConfig(db, source, adapter as 'fixture' | 'http_json', config, refresh));
  revalidatePath('/competitors');
  redirect('/competitors#conn-h');
}

/** Owner: what a channel cost in a Jalali month (migration 0079). Errors come back as fixed keys (?err=). */
async function acquisitionSpendAction_(formData: FormData) {
  const claims = await getSessionClaims('/acquisition');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه هزینه جذب را ثبت می‌کند.');
  const back: (err: string) => never = (err) => redirect(`/acquisition?err=${err}#spend-h`);
  const channel = String(formData.get('channel') ?? '');
  if (!isChannel(channel)) back('channel');
  const [jy, jm] = String(formData.get('month') ?? '').split('-').map(Number);
  if (!Number.isInteger(jy) || !Number.isInteger(jm) || jm < 1 || jm > 12 || jy < 1390 || jy > 1500) back('month');
  const amount = parseAmount(String(formData.get('amount') ?? ''));
  if (!Number.isInteger(amount) || amount < 0) back('amount');
  const note = String(formData.get('note') ?? '').trim().slice(0, 200) || null;
  const { start, end } = jalaliMonthRange(jy, jm);
  await withTenant(claims, (db) => saveSpend(db, { channel, start, end, amount, note }));
  revalidatePath('/acquisition');
  redirect('/acquisition?ok=spend#spend-h');
}

async function deleteAcquisitionSpendAction_(formData: FormData) {
  const claims = await getSessionClaims('/acquisition');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه هزینه جذب را حذف می‌کند.');
  await withTenant(claims, (db) => deleteSpend(db, String(formData.get('id') ?? '')));
  revalidatePath('/acquisition');
  redirect('/acquisition#spend-h');
}

/** Owner: correct a customer's first-touch channel ('' = unknown). */
async function customerChannelAction_(formData: FormData) {
  const claims = await getSessionClaims('/customers');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه منبع جذب را اصلاح می‌کند.');
  const customerId = String(formData.get('customerId') ?? '');
  const raw = String(formData.get('channel') ?? '');
  const channel = raw === '' ? null : isChannel(raw) ? raw : null;
  await withTenant(claims, (db) => setCustomerChannel(db, customerId, channel));
  revalidatePath(`/customers/${customerId}`);
  redirect(`/customers/${customerId}`);
}

/** Owner: a product's replenishment cycle in days ('' = learn from sales, 0 = never remind); checked again in SQL. */
async function replenishDaysAction_(formData: FormData) {
  const claims = await getSessionClaims('/products');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه دوره خرید دوباره را تعیین می‌کند.');
  const back: (err: string) => never = (err) => redirect(`/replenishment?err=${err}#cyc-h`);
  const productId = String(formData.get('productId') ?? '');
  const raw = String(formData.get('days') ?? '').trim();
  const days = raw === '' ? null : parseAmount(raw);
  if (days !== null && (!Number.isInteger(days) || days < 0 || days > 365)) back('days');
  let found = true;
  try {
    await withTenant(claims, (db) => setReplenishDays(db, productId, days));
  } catch (e) {
    if ((e as { code?: string }).code !== 'P0002' && (e as { code?: string }).code !== '22P02') throw e;
    found = false;                                       // unknown or malformed product id
  }
  if (!found) back('product');
  revalidatePath('/replenishment');
  redirect('/replenishment?ok=days#cyc-h');
}

/** Any member: why a returned order came back ('' clears it); the store and the status are checked in SQL. */
async function returnReasonAction_(formData: FormData) {
  const claims = await getSessionClaims('/products');
  if (!claims) throw new Error('ابتدا وارد شوید.');
  const customerId = String(formData.get('customerId') ?? '');
  const invoiceId = String(formData.get('invoiceId') ?? '');
  const raw = String(formData.get('reason') ?? '');
  const reason = isReason(raw) ? raw : null;
  const note = String(formData.get('note') ?? '').trim().slice(0, 200) || null;
  await withTenant(claims, (db) => setReturnReason(db, invoiceId, reason, note));
  revalidatePath(`/customers/${customerId}`);
  redirect(`/customers/${customerId}#hist-h`);
}

/** Any member: the quick inquiry form (asked about a product, may not have bought). Checked again in SQL. */
async function inquiryAction_(formData: FormData) {
  const claims = await getSessionClaims('/inquiries');
  if (!claims) throw new Error('ابتدا وارد شوید.');
  const back: (err: string) => never = (err) => redirect(`/inquiries?err=${err}#new-h`);
  const f = (k: string) => String(formData.get(k) ?? '').trim();
  const channel = f('channel');
  if (!isIn(INQUIRY_CHANNELS, channel)) back('channel');
  const outcome = f('outcome') || 'thinking';
  if (!isIn(INQUIRY_OUTCOMES, outcome)) back('outcome');
  const asked = isIn(INQUIRY_ASKED, f('asked')) ? f('asked') : 'availability';
  const productField = f('product').slice(0, 120);
  if (!productField) back('product');
  const quoted = f('quoted_price');
  if (quoted && !(Number.isFinite(parseAmount(quoted)) && parseAmount(quoted) >= 0)) back('price');
  let result: Awaited<ReturnType<typeof recordInquiry>> | null = null;
  let err: string | null = null;
  try {
    result = await withTenant(claims, async (db) => {
      // "SKU — name" from the suggestions is a product of the store; anything else is kept as free text
      const sku = productField.includes(' — ') ? productField.split(' — ')[0] : productField;
      const productId = await productIdBySku(db, sku);
      return recordInquiry(db, {
        channel, product_id: productId, product_text: productId ? null : productField, asked, quoted_price: quoted || null, outcome,
        note: f('note').slice(0, 200) || null, phone: f('phone') || null, name: f('name').slice(0, 80) || null,
        handle: f('handle') || null, sms_permission: formData.get('sms_permission') === 'on',
      });
    });
  } catch (e) {
    if ((e as { code?: string }).code !== '22023') throw e;
    const m = String((e as Error).message);
    err = m.includes('mobile') ? 'phone' : m.includes('Instagram') ? 'handle' : m.includes('name') ? 'name' : 'input';
  }
  if (err) back(err);
  revalidatePath('/inquiries');
  redirect(`/inquiries?ok=${result!.consent === 'pending' ? 'pending' : 'saved'}#new-h`);
}

/** Owner: confirm or decline the SMS permission a member recorded with an inquiry. */
async function inquiryConsentAction_(formData: FormData) {
  const claims = await getSessionClaims('/inquiries');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه رضایت پیامک را ثبت می‌کند.');
  // only an explicit choice counts: a missing or unknown value changes nothing (it never declines by default)
  const decision = String(formData.get('decision') ?? '');
  if (decision !== 'confirm' && decision !== 'decline') throw new Error('درخواست نامعتبر');
  await withTenant(claims, (db) => confirmInquiryConsent(db, String(formData.get('id') ?? ''), decision === 'confirm'));
  revalidatePath('/inquiries');
  redirect('/inquiries#consent-h');
}

/** Any member: a new outcome, or the manual follow-up (a DM reply, a call) is done. */
async function inquiryUpdateAction_(formData: FormData) {
  const claims = await getSessionClaims('/inquiries');
  if (!claims) throw new Error('ابتدا وارد شوید.');
  const outcome = String(formData.get('outcome') ?? '');
  await withTenant(claims, (db) => updateInquiry(db, String(formData.get('id') ?? ''), isIn(INQUIRY_OUTCOMES, outcome) ? outcome : null,
    formData.get('followed_up') === '1'));
  revalidatePath('/inquiries');
  redirect(`/inquiries#${String(formData.get('anchor') ?? 'list-h').replace(/[^a-z-]/g, '')}`);
}

/** Owner: the discount offer to inquiries still not bought after N days; GR-06 and GR-07 still decide each one. */
async function inquiryOfferAction_(formData: FormData) {
  const claims = await getSessionClaims('/inquiries');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه پیشنهاد تخفیف را تنظیم می‌کند.');
  const back: (err: string) => never = (err) => redirect(`/inquiries?err=${err}#offer-h`);
  const enabled = formData.get('enabled') === 'on';
  const afterDays = parseAmount(String(formData.get('after_days') ?? ''));
  if (!Number.isInteger(afterDays) || afterDays < 1 || afterDays > 60) back('offer_days');
  const rawPct = String(formData.get('discount_pct') ?? '').trim();
  const discountPct = rawPct === '' ? null : parseAmount(rawPct);
  if (discountPct !== null && !(discountPct >= 1 && discountPct <= 50)) back('offer_pct');
  if (enabled && discountPct === null) back('offer_pct');
  await withTenant(claims, (db) => setOfferSettings(db, { enabled, afterDays, discountPct }));
  revalidatePath('/inquiries');
  redirect('/inquiries?ok=offer#offer-h');
}

// ---- what the forms call: a failure becomes a notice on the same page, never the error screen (src/lib/flash.ts)

/** The database's reasons for refusing an insight decision, in the owner's words. */
function insightError(e: unknown): never {
  const m = (e as { message?: string })?.message ?? '';
  const known: [RegExp, string][] = [
    [/price changed since the analysis/, 'قیمت این کالا بعد از تحلیل عوض شده است؛ امشب دوباره سنجیده می‌شود.'],
    [/price changed again since/, 'قیمت بعد از این اقدام دوباره عوض شده است؛ از صفحه کالا تغییرش دهید.'],
    [/reason is required/, 'دلیل را بنویسید.'],
    [/not open|only a done action/, 'این مورد دیگر باز نیست؛ صفحه را تازه کنید.'],
    [/nothing to (approve|undo)/, 'این مورد اقدامی برای اجرا یا برگرداندن ندارد.'],
  ];
  for (const [re, text] of known) if (re.test(m)) throw new Error(text);
  throw e;
}

/** The owner approves (the action runs) or rejects (with a reason) an insight of the nightly cycle (0112, GR-07). */
async function decideInsightAction_(formData: FormData) {
  const claims = await getSessionClaims('/report');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه درباره این اقدام تصمیم می‌گیرد.');
  const id = String(formData.get('insightId') ?? '');
  const decision = String(formData.get('decision') ?? '');
  const note = String(formData.get('note') ?? '').trim().slice(0, 500) || null;
  if (!UUID_RE.test(id) || (decision !== 'approve' && decision !== 'reject')) throw new Error('درخواست نامعتبر');
  if (decision === 'reject' && !note) throw new Error('برای رد دلیل لازم است.');
  await withTenant(claims, (db) => decideInsight(db, id, decision === 'approve', note)).catch(insightError);
  revalidatePath('/insights');
  backToToday(formData);
  // back to the page the finding was decided on (an internal path only)
  const back = String(formData.get('back') ?? '');
  const to = /^\/[a-z0-9/_-]*(\?[a-z0-9=&_-]*)?$/i.test(back) ? back : '/insights';
  revalidatePath(to.split('?')[0]);
  redirect(to);
}

/** The owner takes a done action back (with a reason): the previous price, reorder, kind of action or credit. */
async function undoInsightAction_(formData: FormData) {
  const claims = await getSessionClaims('/report');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه اقدام را برمی‌گرداند.');
  const id = String(formData.get('insightId') ?? '');
  const note = String(formData.get('note') ?? '').trim().slice(0, 500);
  if (!UUID_RE.test(id)) throw new Error('درخواست نامعتبر');
  if (!note) throw new Error('برای برگرداندن دلیل لازم است.');
  await withTenant(claims, (db) => undoInsight(db, id, note)).catch(insightError);
  revalidatePath('/insights');
  redirect('/insights#done-h');
}

/** The owner sets or lifts "cash only" on a customer's page. */
async function cashOnlyAction_(formData: FormData) {
  const claims = await getSessionClaims('/customers');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه فروش نسیه را محدود می‌کند.');
  const id = String(formData.get('customerId') ?? '');
  if (!UUID_RE.test(id)) throw new Error('درخواست نامعتبر');
  await withTenant(claims, (db) => setCashOnly(db, id, String(formData.get('op') ?? '') === 'on'));
  revalidatePath(`/customers/${id}`);
  redirect(`/customers/${id}`);
}

const toLatinDigits = (v: unknown) => String(v ?? '').trim().replace(FA_DIGITS, latinDigit);
const money = (v: unknown) => { const s = toLatinDigits(v).replace(/[,،٬\s]/g, ''); return s === '' ? null : Number(s); };

/** A sale from the phone (0117): the customer by phone, then the ordinary accounting sale. Owner or staff. */
async function quickSaleAction_(formData: FormData) {
  let p: Record<string, unknown>;
  try { p = JSON.parse(String(formData.get('payload') ?? '{}')); } catch { throw new Error('درخواست نامعتبر'); }
  const claims = p?.pos === true ? await saleClaims() : await getSessionClaims('/sell');
  if (!claims) redirect(p?.pos === true ? '/pos' : '/');
  const items = (Array.isArray(p.items) ? p.items : []).slice(0, 50).map((i: Record<string, unknown>) => ({
    product_id: UUID_RE.test(String(i.product_id)) ? String(i.product_id) : null,
    quantity: Math.trunc(money(i.quantity) ?? 0), unit_price: money(i.unit_price),
  })).filter((i) => i.product_id && i.quantity > 0);
  if (items.length === 0) throw new Error('دست‌کم یک کالا با تعداد انتخاب کنید.');
  const sale = {
    idempotency_key: String(p.idempotency_key ?? '').slice(0, 80), phone: toLatinDigits(p.phone).slice(0, 20), name: String(p.name ?? '').trim().slice(0, 80),
    channel: String(p.channel ?? ''), pay: String(p.pay ?? 'cash'), consent_sms: p.consent_sms === true, discount_amount: money(p.discount_amount) ?? 0,
    birthday_token: UUID_RE.test(String(p.birthday_token)) ? p.birthday_token : null,
    items, note: String(p.note ?? '').slice(0, 200),
  };
  const pos = p.pos === true;
  const station = pos ? (await cookies()).get('kimia_pos')?.value : null;
  if (pos && (!station || !UUID_RE.test(station))) throw new Error('ابتدا دستگاه را به شعبه متصل کنید.');
  const r = await withTenant(claims, async db => pos
    ? (await db.query('SELECT public.pos_sale($1,$2) AS r',[station,JSON.stringify(sale)])).rows[0].r
    : quickSale(db,sale)).catch((e) => { throw quickSaleError(e); });
  // the till's add-on question (0132): which were shown; whether taken is read from the invoice. Never fails the sale.
  const shown = (Array.isArray(p.addons_shown) ? p.addons_shown : []).slice(0, 20)
    .filter((x: Record<string, unknown>) => UUID_RE.test(String(x?.antecedent)) && UUID_RE.test(String(x?.product)))
    .map((x: Record<string, unknown>) => ({ antecedent: String(x.antecedent), product: String(x.product) }));
  if (shown.length) {
    await withTenant(claims, (db) => recordTillAddons(db, r.invoice_id, shown)).catch((e) => console.error(`till add-ons not recorded: ${e?.message}`));
  }
  // The client shows the committed receipt immediately, then reloads the
  // dynamic register. No second server render is needed in this action.
  const url = pos ? `/pos?ok=${encodeURIComponent(r.order_number)}&inv=${r.invoice_id}`
    : `/sell?ok=${encodeURIComponent(r.order_number)}&inv=${r.invoice_id}&t=${Math.round(Number(r.total))}${r.new_customer ? '&new=1' : ''}${Number(r.vip_discount) > 0 ? `&vip=${Math.round(Number(r.vip_discount))}` : ''}${r.consent_needs_owner ? `&consent=${r.customer_id}` : ''}`;
  return { url, number: String(r.order_number) };
}

async function quickProductAction_(formData: FormData) {
  const claims = await getSessionClaims('/products');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه کالا و قیمت تعریف می‌کند.');
  const key = String(formData.get('key') ?? '');
  if (!UUID_RE.test(key)) throw new Error('درخواست نامعتبر');
  const sale = money(formData.get('sale_price')), cost = money(formData.get('cost_price')), stock = money(formData.get('stock'));
  if (sale === null || !Number.isFinite(sale) || cost === null || !Number.isFinite(cost)) throw new Error('قیمت فروش و قیمت خرید را با عدد وارد کنید.');
  const id = await withTenant(claims, (db) => quickProduct(db, String(formData.get('name') ?? ''), sale, cost,
    stock === null || !Number.isFinite(stock) ? null : Math.trunc(stock), key));
  revalidatePath('/sell');
  redirect(`/sell?product=${id}`);
}

/** Tax readiness (0118): the store's tax identity, a product's goods id, a buyer's tax id. Owner only (the database checks). */
const digitsOnly = (v: unknown) => toLatinDigits(v).replace(/[\s-]/g, '');
const back = (fd: FormData) => { const b = String(fd.get('back') ?? ''); return /^\/(tax|customers\/[0-9a-f-]{36})(\?[\w=&]*)?$/.test(b) ? b : '/tax'; };

async function taxProfileAction_(formData: FormData) {
  const claims = await getSessionClaims('/tax');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه اطلاعات مالیاتی را ثبت می‌کند.');
  const e = digitsOnly(formData.get('economic_code')), n = digitsOnly(formData.get('national_id')), m = toLatinDigits(formData.get('memory_id')).toUpperCase();
  const vat = money(formData.get('vat_rate'));
  if (e && !/^\d{11,14}$/.test(e)) throw new Error('کد اقتصادی باید ۱۱ تا ۱۴ رقم باشد.');
  if (n && !/^\d{10,11}$/.test(n)) throw new Error('شناسه یا کد ملی باید ۱۰ یا ۱۱ رقم باشد.');
  if (m && !/^[A-Z0-9]{6}$/.test(m)) throw new Error('شناسه یکتای حافظه مالیاتی ۶ نویسه است.');
  if (vat === null || !(vat >= 0 && vat <= 30)) throw new Error('نرخ مالیات بر ارزش افزوده باید بین ۰ و ۳۰ درصد باشد.');
  await withTenant(claims, (db) => setTaxProfile(db, { economic_code: e || null, national_id: n || null, memory_id: m || null, vat_rate: vat }));
  revalidatePath('/tax');
  redirect(back(formData));
}

async function productTaxAction_(formData: FormData) {
  const claims = await getSessionClaims('/tax');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه اطلاعات مالیاتی را ثبت می‌کند.');
  const id = String(formData.get('productId') ?? ''), sstid = digitsOnly(formData.get('sstid'));
  const vatRaw = String(formData.get('vat_rate') ?? '').trim(), vat = vatRaw === '' ? null : money(vatRaw);
  if (!UUID_RE.test(id)) throw new Error('درخواست نامعتبر');
  if (sstid && !/^\d{13}$/.test(sstid)) throw new Error('شناسه کالا/خدمت ۱۳ رقم است.');
  if (vat !== null && !(vat >= 0 && vat <= 30)) throw new Error('نرخ مالیات بر ارزش افزوده باید بین ۰ و ۳۰ درصد باشد.');
  await withTenant(claims, (db) => setProductTax(db, id, sstid || null, vat));
  revalidatePath('/tax');
  redirect(back(formData));
}

async function customerTaxAction_(formData: FormData) {
  const claims = await getSessionClaims('/tax');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه اطلاعات مالیاتی را ثبت می‌کند.');
  const id = String(formData.get('customerId') ?? ''), t = digitsOnly(formData.get('tax_id'));
  if (!UUID_RE.test(id)) throw new Error('درخواست نامعتبر');
  if (t && !/^\d{10,14}$/.test(t)) throw new Error('کد ملی (۱۰ رقم) یا کد اقتصادی (۱۱ تا ۱۴ رقم) را وارد کنید.');
  await withTenant(claims, (db) => setCustomerTaxId(db, id, t || null));
  revalidatePath(`/customers/${id}`);
  redirect(`/customers/${id}`);
}

/** The app's operator (0119): prices, durations and discount codes. The database checks platform_operators. */
async function operatorPlanAction_(formData: FormData) {
  const claims = await getSessionClaims('/admin');
  if (!claims) redirect('/');
  const monthly = money(formData.get('monthly_toman'));
  const name = String(formData.get('name') ?? '').trim();
  if (!name || name.length > 60) throw new Error('نام اشتراک را وارد کنید.');
  if (monthly !== null && !(Number.isInteger(monthly) && monthly > 0)) throw new Error('قیمت ماهانه را به تومان و با عدد وارد کنید.');
  const key = String(formData.get('key') ?? 'standard');
  if (!/^[a-z][a-z0-9_]{1,30}$/.test(key)) throw new Error('درخواست نامعتبر');
  const active = formData.get('active') === 'on';
  // 0178: a tier's support and success fee terms, in the same transaction (the database checks the floor)
  const terms = formData.has('support');
  const support = String(formData.get('support') ?? 'monitor');
  const rate = money(formData.get('success_rate_pct'));
  const cap = money(formData.get('success_cap_multiple'));
  if (terms && (!['monitor', 'standard', 'dedicated'].includes(support) || (rate !== null && !(rate > 0 && rate <= 30)) || (cap !== null && !(cap >= 0.5 && cap <= 5)))) {
    throw new Error('سهم موفقیت بین ۰ و ۳۰ درصد و سقف آن بین ۰٫۵ و ۵ برابر باشد.');
  }
  await withTenant(claims, async (db) => {
    if (terms && rate === null) await operatorSetPlanTerms(db, key, support, null, cap);
    await operatorSetPlan(db, key, name, monthly, active);
    if (terms && rate !== null) await operatorSetPlanTerms(db, key, support, rate, cap);
  });
  revalidatePath('/admin');
  redirect('/admin');
}

async function operatorDurationAction_(formData: FormData) {
  const claims = await getSessionClaims('/admin');
  if (!claims) redirect('/');
  const months = Number(formData.get('months'));
  const pct = money(formData.get('discount_pct')) ?? 0;
  if (!MONTHS.includes(months) || !(pct >= 0 && pct <= 90)) throw new Error('تخفیف مدت باید بین ۰ و ۹۰ درصد باشد.');
  await withTenant(claims, (db) => operatorSetDuration(db, months, pct, formData.get('active') === 'on'));
  revalidatePath('/admin');
  redirect('/admin');
}

async function operatorCouponAction_(formData: FormData) {
  const claims = await getSessionClaims('/admin');
  if (!claims) redirect('/');
  const code = toLatinDigits(formData.get('code')).toUpperCase();
  const percent = money(formData.get('percent'));
  const max = money(formData.get('max'));
  const until = toLatinDigits(formData.get('valid_until'));
  const months = MONTHS.filter((m) => formData.getAll('months').includes(String(m)));
  if (!/^[A-Z0-9]{4,20}$/.test(code)) throw new Error('کد تخفیف ۴ تا ۲۰ حرف انگلیسی یا رقم است.');
  if (percent === null || !(percent > 0 && percent <= 90)) throw new Error('درصد تخفیف باید بیشتر از ۰ و حداکثر ۹۰ باشد.');
  if (max !== null && !(Number.isInteger(max) && max > 0)) throw new Error('سقف استفاده یک عدد مثبت است.');
  let validUntil: string | null = null;
  if (until) {
    const m = until.match(/^(1[34]\d{2})[/.-](\d{1,2})[/.-](\d{1,2})$/);
    if (!m) throw new Error('تاریخ پایان را مثل ۱۴۰۵/۰۹/۳۰ وارد کنید.');
    validUntil = `${jalaliToIso(Number(m[1]), Number(m[2]), Number(m[3]))}T23:59:59+03:30`;
  }
  await withTenant(claims, (db) => operatorSaveCoupon(db, { code, percent, max, validUntil, months, active: formData.get('active') === 'on', note: String(formData.get('note') ?? '').slice(0, 200) }));
  revalidatePath('/admin');
  redirect('/admin');
}

/** The printed invoice's header (0121): address, postal code, phone. Owner only (the database checks). */
async function invoiceHeaderAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه سربرگ فاکتور را تعیین می‌کند.');
  const postal = toLatinDigits(formData.get('postal_code')).replace(/[\s-]/g, '');
  const phone = toLatinDigits(formData.get('phone'));
  if (postal && !/^\d{10}$/.test(postal)) throw new Error('کد پستی ۱۰ رقم است.');
  if (phone && !/^[0-9+ -]{5,20}$/.test(phone)) throw new Error('شماره تلفن درست نیست.');
  await withTenant(claims, (db) => db.query('SELECT public.set_invoice_header($1, $2, $3)', [String(formData.get('address') ?? '').slice(0, 300), postal, phone]));
  const b = String(formData.get('back') ?? '');
  redirect(/^\/accounting\/invoices\/[0-9a-f-]{36}(\?size=(a4|a5|receipt))?$/.test(b) ? b : '/accounting');
}

/** The products page (0123): add or edit a product. Owner only (the database checks too). */
async function productSaveAction_(formData: FormData) {
  const claims = await getSessionClaims('/products');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه کالا و قیمت تعریف می‌کند.');
  const id = String(formData.get('productId') ?? '');
  if (id && !UUID_RE.test(id)) throw new Error('درخواست نامعتبر');
  const num = (k: string) => { const v = money(formData.get(k)); if (v !== null && !Number.isFinite(v)) throw new Error('عددها را درست وارد کنید.'); return v; };
  const int = (v: number | null) => (v === null ? null : Math.trunc(v));
  const p: Record<string, unknown> = {
    name: String(formData.get('name') ?? '').trim(), sku: toLatinDigits(formData.get('sku')).slice(0, 40),
    category: String(formData.get('category') ?? '').trim().slice(0, 80), sale_price: num('sale_price'), cost_price: num('cost_price'),
    reorder_point: int(num('reorder_point')), target_stock: int(num('target_stock')), is_active: id ? formData.get('is_active') === 'on' : true,
  };
  if (!id) p.stock = int(num('stock'));
  const saved = await withTenant(claims, (db) => saveProduct(db, id || null, p));
  revalidatePath('/products');
  const back = String(formData.get('back') ?? '');
  if (back === 'purchase') redirect(`/accounting?tab=purchase&product=${saved}`);
  redirect(`/products?saved=${saved}${formData.get('q') ? `&q=${encodeURIComponent(String(formData.get('q')))}` : ''}`);
}

/** New arrivals for VIP customers first (0124): prepared by owner or staff, sent only after the owner approves. */
async function newArrivalsAction_(formData: FormData) {
  const claims = await getSessionClaims('/products');
  if (!claims) redirect('/');
  const ids = formData.getAll('productIds').map(String).filter((x) => UUID_RE.test(x)).slice(0, 10);
  const message = String(formData.get('message') ?? '').trim();
  if (ids.length === 0) throw new Error('دست‌کم یک کالای تازه را انتخاب کنید.');
  const r = await withTenant(claims, (db) => newArrivalsCampaign(db, ids, message));
  if (r.accepted === false) redirect(`/products?arrivals=refused&why=${encodeURIComponent(r.reason ?? '')}`);
  revalidatePath('/');
  redirect(`/products?arrivals=pending${r.duplicate ? '&dup=1' : ''}`);
}

/** A discount for every VIP customer (0125): the owner sets it; the database refuses it unless it pays for itself. */
async function vipOfferAction_(formData: FormData) {
  const claims = await getSessionClaims('/report');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه تخفیف تعیین می‌کند.');
  const pct = Number(toLatinDigits(formData.get('pct')).replace('٫', '.'));
  const days = Math.trunc(Number(toLatinDigits(formData.get('days'))));
  if (!Number.isFinite(pct) || pct <= 0) throw new Error('درصد تخفیف را با عدد وارد کنید.');
  if (!Number.isFinite(days)) throw new Error('مدت پیشنهاد را با عدد وارد کنید.');
  const ids = formData.get('scope') === 'products' ? formData.getAll('productIds').map(String).filter((x) => UUID_RE.test(x)).slice(0, 50) : [];
  if (formData.get('scope') === 'products' && ids.length === 0) throw new Error('دست‌کم یک کالا انتخاب کنید، یا «همه کالاها» را بزنید.');
  const r = await withTenant(claims, (db) => vipOfferCreate(db, pct, ids, days, String(formData.get('message') ?? '').trim()));
  revalidatePath('/');
  redirect(`/products?vip=${r.accepted === false ? 'refused' : 'pending'}&c=${r.campaign_id}${r.duplicate ? '&dup=1' : ''}${r.accepted === false && r.reason ? `&why=${encodeURIComponent(r.reason)}` : ''}#vip-offer`);
}

/** «برگردانش» on «پول خوابیده»: a win-back campaign for the customers drifting away, waiting for the owner's approval. */
/** «پیام شخصی امروز» (0131): one tap after the message (or its answer); staff message too. */
async function callAction_(formData: FormData) {
  const claims = await getSessionClaims('/inquiries');
  if (!claims) redirect('/');
  const outcome = String(formData.get('outcome') ?? '') as CallOutcome;
  if (!CALL_OUTCOMES.includes(outcome)) throw new Error('نتیجه نامعتبر است.');
  await withTenant(claims, (db) => recordCall(db, String(formData.get('customer') ?? ''), outcome, analyticsAsOf()));
  revalidatePath('/');
  redirect('/#calls-h');
}

/** «هدف امروز» (0133): the owner's monthly fixed costs; empty goes back to the books' figure. */
async function fixedCostsAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه هزینه‌های ثابت را ثبت می‌کند.');
  const raw = String(formData.get('amount') ?? '').trim();
  const amount = raw === '' ? null : parseAmount(raw);
  if (amount !== null && !Number.isFinite(amount)) throw new Error('مبلغ را به تومان و با عدد وارد کنید.');
  await withTenant(claims, (db) => setFixedCosts(db, amount));
  revalidatePath('/');
  redirect('/#target-h');
}

/** 0197: share a reached goal (percentages only; the name if asked), or take the card down. */
async function successCardAction_(formData: FormData) {
  const claims = await getSessionClaims('report');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه کارنامه موفقیت را منتشر می‌کند.');
  const code = String(formData.get('code') ?? '');
  if (formData.get('revoke') === 'yes' && /^[0-9A-Za-z]{10}$/.test(code)) {
    await withTenant(claims, (db) => revokeSuccessCard(db, code));
  } else {
    const goal = String(formData.get('goal') ?? '');
    if (!/^[0-9a-f-]{36}$/i.test(goal)) throw new Error('دوره نامعتبر است.');
    await withTenant(claims, (db) => createSuccessCard(db, goal, formData.get('show_name') === 'yes'));
  }
  revalidatePath('/goal');
  redirect('/goal?tab=history#wins-h');
}

async function profitGoalAction_(formData: FormData) {
  const claims = await getSessionClaims('/goal');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه هدف سود را تعیین می‌کند.');
  const target = parseAmount(String(formData.get('target') ?? '').trim());
  if (!Number.isFinite(target) || target <= 0) throw new Error('هدف سود را به تومان و با عدد مثبت وارد کنید.');
  const horizon = Number(formData.get('horizon') ?? 3);
  if (![3, 6, 12].includes(horizon)) throw new Error('هدف سود برای ۳، ۶ یا ۱۲ ماه تعیین می‌شود.');
  const r = await withTenant(claims, (db) => setProfitGoal(db, analyticsAsOf(), horizon, target));
  revalidatePath('/');
  revalidatePath('/goal');
  const back = String(formData.get('back') ?? '') === 'goal' ? `/goal?h=${horizon}&` : '/?';
  redirect(`${back}goal=${r.too_high ? 'high' : 'set'}#goal-h`);
}

/**
 * «برنامه امروز» (0145): the owner approves today's no-money actions in one tap. The plan is rebuilt here from the
 * database (the form carries nothing but the day); each suggestion goes through decide_suggestion, the win-back
 * campaign through its own gates; whatever a gate refuses simply stays out. Recorded in day_plans.
 */
async function dayPlanAction_() {
  const claims = await getSessionClaims('/goal');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه برنامه روز را تأیید می‌کند.');
  const asOf = analyticsAsOf();
  await withTenant(claims, (db) => approveDayOnce(db, asOf, async () => {
    const goal = await getActiveGoal(db, asOf);
    const calls = (await getCallList(db, asOf)).length;
    const plan = await getDayPlan(db, asOf, goal, calls);
    const done: { kind: string; id?: string; title: string; expected: number }[] = [];
    for (const i of plan.items.filter((x) => x.bulk)) {
      if (i.kind === 'suggestion' && i.id) {
        const r = await decideSuggestion(db, i.id, true, 'برنامه امروز');
        if (r.decided) done.push({ kind: i.kind, id: i.id, title: i.title, expected: i.expected });
      } else if (i.kind === 'winback') {
        const store = (await db.query<{ name: string }>('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name ?? 'فروشگاه';
        const w = await prepareWinback(db, store);
        const st = (await db.query<{ status: string }>('SELECT status FROM public.campaigns WHERE id = $1', [w.campaignId])).rows[0]?.status;
        if (st === 'pending_approval') await decideCampaign(db, w.campaignId, true, 'برنامه امروز');
        done.push({ kind: i.kind, id: w.campaignId, title: i.title, expected: i.expected });
      }
    }
    // the by-hand steps are part of the plan too (calls, the till): recorded so the day can be read back
    for (const i of plan.items.filter((x) => !x.bulk)) done.push({ kind: i.kind, title: i.title, expected: i.expected });
    await db.query('SELECT public.record_day_plan($1::date, $2, $3, $4::jsonb)',
      [asOf, plan.needed, done.reduce((t, x) => t + x.expected, 0), JSON.stringify(done)]);
  }));
  revalidatePath('/');
  redirect('/?done=dayplan#plan-h');
}

/** Price-tag names in English and Arabic (0148): owner or staff. */
async function productNamesAction_(formData: FormData) {
  const claims = await getSessionClaims('/products');
  if (!claims) redirect('/');
  const id = String(formData.get('productId') ?? '');
  const en = String(formData.get('name_en') ?? '').trim(), ar = String(formData.get('name_ar') ?? '').trim();
  if (!UUID_RE.test(id) || en.length > 120 || ar.length > 120) throw new Error('درخواست نامعتبر');
  await withTenant(claims, (db) => setProductNames(db, id, en, ar));
  revalidatePath('/tourist');
  redirect('/tourist#names-h');
}

/** Wholesale tiers (0149), owner only: the floor margin and up to 5 rows of units + discount; empty rows are skipped. */
async function wholesaleSettingsAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه قیمت عمده را تعیین می‌کند.');
  const num = (v: unknown) => { const s = toLatinDigits(v).replace(/[,،٬\s]/g, '').replace('٫', '.'); return s === '' ? null : /^\d+(\.\d+)?$/.test(s) ? Number(s) : NaN; };
  const margin = num(formData.get('margin'));
  const tiers: { min_units: number; discount_pct: number }[] = [];
  for (let k = 0; k < 5; k++) {
    const u = num(formData.get(`u${k}`)), d = num(formData.get(`d${k}`));
    if (u === null && d === null) continue;
    if (u === null || d === null || Number.isNaN(u) || Number.isNaN(d)) redirect('/wholesale?err=tier#set-h');
    tiers.push({ min_units: u, discount_pct: d });
  }
  if (margin === null || Number.isNaN(margin) || tiers.length === 0) redirect('/wholesale?err=tier#set-h');
  try {
    await withTenant(claims, (db) => setWholesaleSettings(db, { min_margin_pct: margin, tiers }));
  } catch (e) {
    if ((e as { code?: string }).code === '22023') redirect('/wholesale?err=tier#set-h');
    throw e;
  }
  revalidatePath('/wholesale');
  redirect('/wholesale#list-h');
}

/** «ویترین آنلاین» (0153), owner only: on/off and the Bale username (optional). */
async function storefrontAction_(formData: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه ویترین را روشن یا خاموش می‌کند.');
  const bale = String(formData.get('bale') ?? '').trim().replace(/^@/, '');
  if (bale && !/^[A-Za-z][A-Za-z0-9_]{4,31}$/.test(bale)) redirect('/inquiries?err=bale#shop-h');
  await withTenant(claims, (db) => setStorefront(db, formData.get('enabled') === 'on', bale));
  revalidatePath('/inquiries');
  redirect('/inquiries?ok=storefront#shop-h');
}

async function winbackAction_() {
  const claims = await getSessionClaims('/report');
  if (!claims) redirect('/');
  const r = await withTenant(claims, async (db) => {
    const store = (await db.query<{ name: string }>('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name ?? 'فروشگاه';
    return prepareWinback(db, store);
  });
  revalidatePath('/');
  redirect(`/?done=${r.duplicate ? 'winback_waiting' : 'winback_ready'}#dec-h`);
}

/** The owner pays the subscription (0116): the amount comes from the database; the payer goes to the gateway. */
async function billingStartAction_(formData: FormData) {
  const claims = await getSessionClaims('/billing');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه اشتراک را پرداخت می‌کند.');
  const gw = gatewayFromEnv();
  const base = (process.env.APP_BASE_URL ?? '').replace(/\/$/, '');
  if (!gw || !base) throw new Error('پرداخت آنلاین هنوز راه‌اندازی نشده است. با ارائه‌دهنده سرویس تماس بگیرید.');
  const months = Number(formData.get('months'));
  const plan = String(formData.get('plan') ?? '');
  const key = String(formData.get('key') ?? '');
  const coupon = String(formData.get('coupon') ?? '').trim().toUpperCase() || null;
  if (!MONTHS.includes(months) || !/^[a-z][a-z0-9_]{1,30}$/.test(plan) || !UUID_RE.test(key) || (coupon && !/^[A-Z0-9]{4,20}$/.test(coupon))) throw new Error('درخواست نامعتبر');
  const p = await withTenant(claims, (db) => startPayment(db, plan, months, gw.name, key, coupon));
  if (p.status !== 'pending' || p.authority) redirect('/billing');            // the same click twice: already on its way
  const r = await gw.request(Number(p.amount_rial), `اشتراک ${months} ماهه`, `${base}/billing/callback`);
  await withTenant(claims, (db) => setAuthority(db, p.id, r.ok ? r.authority : null));
  if (!r.ok) { console.error(`billing request failed: ${r.error}`); throw new Error('درگاه پرداخت جواب نداد. چند دقیقه بعد دوباره امتحان کنید.'); }
  redirect(r.payUrl);
}

/** 0178: the owner pays a due success fee through the gateway; the amount comes from the fee row. */
async function feePayAction_(formData: FormData) {
  const claims = await getSessionClaims('/billing');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه پرداخت می‌کند.');
  const gw = gatewayFromEnv();
  const base = (process.env.APP_BASE_URL ?? '').replace(/\/$/, '');
  if (!gw || !base) throw new Error('پرداخت آنلاین هنوز راه‌اندازی نشده است. با ارائه‌دهنده سرویس تماس بگیرید.');
  const fee = String(formData.get('fee') ?? '');
  const key = String(formData.get('key') ?? '');
  if (!UUID_RE.test(fee) || !UUID_RE.test(key)) throw new Error('درخواست نامعتبر');
  const p = await withTenant(claims, (db) => startFeePayment(db, fee, gw.name, key));
  if (p.status !== 'pending' || p.authority) redirect('/billing');
  const r = await gw.request(Number(p.amount_rial), 'سهم موفقیت هدف سود', `${base}/billing/callback`);
  await withTenant(claims, (db) => setAuthority(db, p.id, r.ok ? r.authority : null));
  if (!r.ok) { console.error(`billing request failed: ${r.error}`); throw new Error('درگاه پرداخت جواب نداد. چند دقیقه بعد دوباره امتحان کنید.'); }
  redirect(r.payUrl);
}

/** 0180: a store size band — from how many invoices a month, and its price multiplier (the database checks the order). */
async function operatorSizeBandAction_(formData: FormData) {
  const claims = await getSessionClaims('/admin');
  if (!claims) redirect('/');
  const key = String(formData.get('key') ?? '');
  const min = money(formData.get('min_monthly_invoices'));
  const mult = money(formData.get('multiplier'));
  if (!/^[a-z][a-z0-9_]{1,30}$/.test(key) || min === null || !Number.isInteger(min) || min < 0 || mult === null || !(mult >= 1 && mult <= 10)) {
    throw new Error('حداقل فاکتور ماهانه عدد صحیح و ضریب بین ۱ و ۱۰ باشد.');
  }
  await withTenant(claims, (db) => operatorSetSizeBand(db, key, min, mult));
  revalidatePath('/admin');
  redirect('/admin?bands=saved');
}

/** 0181: how many item lines count as one invoice for the store size. */
async function operatorLinesAction_(formData: FormData) {
  const claims = await getSessionClaims('/admin');
  if (!claims) redirect('/');
  const n = money(formData.get('lines_per_invoice'));
  if (n === null || !(n >= 1 && n <= 50)) throw new Error('ردیف در هر فاکتور بین ۱ و ۵۰ باشد.');
  // 0182: one trade's figure, or the general one (for stores that have not chosen their trade)
  const industry = String(formData.get('industry') ?? '');
  if (industry && !/^[a-z][a-z_]{1,30}$/.test(industry)) throw new Error('درخواست نامعتبر');
  await withTenant(claims, (db) => (industry ? operatorSetIndustryLines(db, industry, n) : operatorSetLinesPerInvoice(db, n)));
  revalidatePath('/admin');
  redirect('/admin?bands=saved');
}

/** 0190: the months a missed committed goal gives (0 = off). */
/** 0198: the operator makes a store (the database checks everything; the same form twice makes one store). */
async function operatorCreateStoreAction_(formData: FormData) {
  const claims = await getSessionClaims('/admin');
  if (!claims) redirect('/');
  const t = (k: string) => String(formData.get(k) ?? '').trim();
  const industry = t('industry');
  if (!starterProfile(industry)) throw new Error('صنف فروشگاه را انتخاب کنید.');
  const billing = t('billing') === 'managed' ? 'managed' as const : 'trial' as const;
  const days = money(formData.get('trial_days'));
  const key = t('idempotency_key');
  const owner=t('owner_existing')?null:await issueActivation('مالک · '+(t('owner_phone')||t('owner_email')));
  const support=t('support_phone')&&!t('support_existing')?await issueActivation('پشتیبان · '+t('support_phone')):null;
  const r = await withTenant(claims, (db) => operatorCreateStore(db, {
    idempotency_key: key, name: t('name'), industry, city: t('city') || undefined, owner_phone: t('owner_phone') || undefined,
    owner_email: t('owner_email').toLowerCase() || undefined, billing, trial_days: billing === 'trial' && days !== null ? days : undefined,
    support_phone: t('support_phone') || undefined, owner_password_verifier:owner?.verifier, support_password_verifier:support?.verifier, password_only:'true',
  }));
  revalidatePath('/admin');
  const destination=`/admin?store=${r.created ? 'made' : 'same'}&q=${encodeURIComponent(t('name'))}#stores-h`;
  const invitations=[owner,support].flatMap(x=>x?[x.invitation]:[]);
  if(r.created&&invitations.length)return {invitations,destination};
  redirect(destination);
}

async function operatorStoreAction_(formData: FormData) {
  const claims = await getSessionClaims('/admin');
  if (!claims) redirect('/');
  const id = String(formData.get('seller') ?? '');
  if (!/^[0-9a-f-]{36}$/i.test(id)) throw new Error('فروشگاه نامعتبر است.');
  const what = String(formData.get('what') ?? '');
  const invitations:Invitation[]=[];
  if (what === 'support') {
    const phone = String(formData.get('support_phone') ?? '').trim();
    const invite=phone&&!formData.has('support_existing')?await issueActivation('پشتیبان · '+phone):null;
    if(invite)invitations.push(invite.invitation);
    await withTenant(claims, (db) => operatorSetSupport(db, id, phone || null,invite?.verifier));
  } else if (what === 'trial') {
    const days = money(formData.get('days'));
    if (days === null || !Number.isInteger(days)) throw new Error('تعداد روز را وارد کنید.');
    await withTenant(claims, (db) => operatorExtendTrial(db, id, days));
  } else throw new Error('کار نامعتبر است.');
  revalidatePath('/admin');
  const destination=`/admin?store=saved&q=${encodeURIComponent(String(formData.get('q') ?? ''))}#stores-h`;
  if(invitations.length)return {invitations,destination};
  redirect(destination);
}

/** 0194: the goal assurance thresholds (the database checks the ranges). */
async function operatorGoalSettingsAction_(formData: FormData) {
  const claims = await getSessionClaims('/admin');
  if (!claims) redirect('/');
  const p: Record<string, number> = {};
  for (const k of ['margin_pct', 'coverage', 'fail_pct', 'start_day', 'urgent_days', 'decision_days', 'gap_days', 'cash_over_pct', 'new_store_pct']) {
    const v = money(formData.get(k));
    if (v === null || !Number.isFinite(v)) throw new Error('همه عددها را وارد کنید.');
    p[k] = v;
  }
  await withTenant(claims, (db) => operatorSetGoalSettings(db, p));
  revalidatePath('/admin');
  redirect('/admin?goalset=saved');
}

async function operatorWaiveFeeAction_(formData: FormData) {
  const claims = await getSessionClaims('/admin');
  if (!claims) redirect('/');
  const fee = String(formData.get('fee') ?? '');
  const reason = String(formData.get('reason') ?? '').trim();
  if (!UUID_RE.test(fee) || reason.length < 3 || reason.length > 300) throw new Error('دلیل بخشیدن را بنویسید (۳ تا ۳۰۰ نویسه).');
  await withTenant(claims, (db) => operatorWaiveFee(db, fee, reason));
  revalidatePath('/admin');
  redirect('/admin?waived=1');
}

/** The owner adds or removes a login (local provider, 0115); the database re-checks the owner and audits it. */
async function inviteMemberAction_(formData: FormData) {
  const claims = await getSessionClaims('/team');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.');
  const id = loginIdentifier(formData.get('email'));
  const role = String(formData.get('role') ?? '');
  if (!id || id.value.length > 254) throw new Error('ایمیل یا شماره همراه درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).');
  if (role !== 'owner' && role !== 'staff' && role !== 'support') throw new Error('نقش باید «مالک»، «کارمند» یا «پشتیبان» باشد.');
  const invite=formData.has('existing')?null:await issueActivation(id.value);
  await withTenant(claims, (db) => inviteMember(db, id.value, role,invite?.verifier));
  revalidatePath('/team');
  if(invite)return {invitations:[invite.invitation],destination:'/team'};
  redirect('/team');
}

/** 0184: the owner lets a supporter enter data (customers, sales, …), from «همراه» up; the database checks it. */
async function supportDataAction_(formData: FormData) {
  const claims = await getSessionClaims('/team');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه اجازه پشتیبان را تعیین می‌کند.');
  const id = String(formData.get('userId') ?? '');
  if (!UUID_RE.test(id)) throw new Error('درخواست نامعتبر');
  await withTenant(claims, (db) => setSupportData(db, id, formData.get('on') === 'true'));
  revalidatePath('/team');
  redirect('/team');
}

async function memberStatusAction_(formData: FormData) {
  const claims = await getSessionClaims('/team');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.');
  const id = String(formData.get('userId') ?? '');
  const status = String(formData.get('status') ?? '');
  if (!UUID_RE.test(id) || (status !== 'active' && status !== 'revoked')) throw new Error('درخواست نامعتبر');
  await withTenant(claims, (db) => setMemberStatus(db, id, status));
  revalidatePath('/team');
  redirect('/team');
}

async function memberNameAction_(formData: FormData) {
  const claims = await getSessionClaims('/team');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه نام اعضا را تعیین می‌کند.');
  const id = String(formData.get('userId') ?? '');
  const name = String(formData.get('name') ?? '').trim();
  if (!UUID_RE.test(id) || name.length > 40) throw new Error('درخواست نامعتبر');
  await withTenant(claims, (db) => setMemberName(db, id, name));
  revalidatePath('/team');
  revalidatePath('/goal');
  redirect('/team');
}

export async function decideCampaignAction(formData: FormData) { return guarded(() => decideCampaignAction_(formData)); }
export async function dispatchCampaignAction(formData: FormData) { return guarded(() => dispatchCampaignAction_(formData)); }
export async function eraseCustomerAction(formData: FormData) { return guarded(() => eraseCustomerAction_(formData)); }
export async function setChannelConsentAction(formData: FormData) { return guarded(() => setChannelConsentAction_(formData)); }
export async function creditWalletAction(formData: FormData) { return guarded(() => creditWalletAction_(formData)); }
export async function redeemPointsAction(formData: FormData) { return guarded(() => redeemPointsAction_(formData)); }
export async function inviteReferralAction(formData: FormData) { return guarded(() => inviteReferralAction_(formData)); }
export async function decideReferralAction(formData: FormData) { return guarded(() => decideReferralAction_(formData)); }
export async function reverseWalletAction(formData: FormData) { return guarded(() => reverseWalletAction_(formData)); }
export async function decideInsightAction(formData: FormData) { return guarded(() => decideInsightAction_(formData)); }
export async function undoInsightAction(formData: FormData) { return guarded(() => undoInsightAction_(formData)); }
export async function cashOnlyAction(formData: FormData) { return guarded(() => cashOnlyAction_(formData)); }
export async function decideSuggestionAction(formData: FormData) { return guarded(() => decideSuggestionAction_(formData)); }
export async function proposeBundleAction(formData: FormData) { return guarded(() => proposeBundleAction_(formData)); }
export async function decideBundleAction(formData: FormData) { return guarded(() => decideBundleAction_(formData)); }
export async function decideCorrectionAction(formData: FormData) { return guarded(() => decideCorrectionAction_(formData)); }
export async function deliverySettingsAction(formData: FormData) { return guarded(() => deliverySettingsAction_(formData)); }
export async function budgetAction(formData: FormData) { return guarded(() => budgetAction_(formData)); }
export async function costSettingsAction(formData: FormData) { return guarded(() => costSettingsAction_(formData)); }
export async function businessProfileAction(formData: FormData) { return guarded(() => businessProfileAction_(formData)); }
export async function messageTemplateAction(formData: FormData) { return guarded(() => messageTemplateAction_(formData)); }
export async function decideCalibrationAction(formData: FormData) { return guarded(() => decideCalibrationAction_(formData)); }
export async function clickUrlAction(formData: FormData) { return guarded(() => clickUrlAction_(formData)); }
export async function inflationAdjustAction(formData: FormData) { return guarded(() => inflationAdjustAction_(formData)); }
export async function replacementCostAction(formData: FormData) { return guarded(() => replacementCostAction_(formData)); }
export async function actionKindAction(formData: FormData) { return guarded(() => actionKindAction_(formData)); }
export async function clearSmsUndeliverableAction(formData: FormData) { return guarded(() => clearSmsUndeliverableAction_(formData)); }
export async function feedbackSettingsAction(formData: FormData) { return guarded(() => feedbackSettingsAction_(formData)); }
export async function balePreferredAction(formData: FormData) { return guarded(() => balePreferredAction_(formData)); }
export async function birthdayAction(formData: FormData) { return guarded(() => birthdayAction_(formData)); }
export async function ownerNotifyAction(formData: FormData) { return guarded(() => ownerNotifyAction_(formData)); }
export async function saleReminderAction(formData: FormData) { return guarded(() => saleReminderAction_(formData)); }
export async function createShopAction(formData: FormData) { return guarded(() => createShopAction_(formData)); }
export async function shopIntegrationAction(formData: FormData) { return guarded(() => shopIntegrationAction_(formData)); }
export async function addOccasionsAction(formData: FormData) { return guarded(() => addOccasionsAction_(formData)); }
export async function shiftEventAction(formData: FormData) { return guarded(() => shiftEventAction_(formData)); }
export async function holdoutAction(formData: FormData) { return guarded(() => holdoutAction_(formData)); }
export async function trackCompetitorAction(formData: FormData) { return guarded(() => trackCompetitorAction_(formData)); }
export async function recordCompetitorPriceAction(formData: FormData) { return guarded(() => recordCompetitorPriceAction_(formData)); }
export async function competitorSiteAction(formData: FormData) { return guarded(() => competitorSiteAction_(formData)); }
export async function competitorConnectorAction(formData: FormData) { return guarded(() => competitorConnectorAction_(formData)); }
export async function competitorConnectorConfigAction(formData: FormData) { return guarded(() => competitorConnectorConfigAction_(formData)); }
export async function acquisitionSpendAction(formData: FormData) { return guarded(() => acquisitionSpendAction_(formData)); }
export async function deleteAcquisitionSpendAction(formData: FormData) { return guarded(() => deleteAcquisitionSpendAction_(formData)); }
export async function customerChannelAction(formData: FormData) { return guarded(() => customerChannelAction_(formData)); }
export async function replenishDaysAction(formData: FormData) { return guarded(() => replenishDaysAction_(formData)); }
export async function returnReasonAction(formData: FormData) { return guarded(() => returnReasonAction_(formData)); }
export async function inquiryAction(formData: FormData) { return guarded(() => inquiryAction_(formData)); }
export async function inquiryConsentAction(formData: FormData) { return guarded(() => inquiryConsentAction_(formData)); }
export async function inquiryUpdateAction(formData: FormData) { return guarded(() => inquiryUpdateAction_(formData)); }
export async function inquiryOfferAction(formData: FormData) { return guarded(() => inquiryOfferAction_(formData)); }
export async function inviteMemberAction(formData: FormData) { return guarded(() => inviteMemberAction_(formData)); }
export async function memberStatusAction(formData: FormData) { return guarded(() => memberStatusAction_(formData)); }
export async function supportDataAction(formData: FormData) { return guarded(() => supportDataAction_(formData)); }
export async function memberNameAction(formData: FormData) { return guarded(() => memberNameAction_(formData)); }
export async function billingStartAction(formData: FormData) { return guarded(() => billingStartAction_(formData)); }
export async function quickSaleAction(formData: FormData) { return guarded(() => quickSaleAction_(formData)); }
export async function quickProductAction(formData: FormData) { return guarded(() => quickProductAction_(formData)); }
export async function taxProfileAction(formData: FormData) { return guarded(() => taxProfileAction_(formData)); }
export async function productTaxAction(formData: FormData) { return guarded(() => productTaxAction_(formData)); }
export async function customerTaxAction(formData: FormData) { return guarded(() => customerTaxAction_(formData)); }
export async function operatorPlanAction(formData: FormData) { return guarded(() => operatorPlanAction_(formData)); }
export async function feePayAction(formData: FormData) { return guarded(() => feePayAction_(formData)); }
export async function operatorWaiveFeeAction(formData: FormData) { return guarded(() => operatorWaiveFeeAction_(formData)); }
export async function operatorSizeBandAction(formData: FormData) { return guarded(() => operatorSizeBandAction_(formData)); }
export async function operatorLinesAction(formData: FormData) { return guarded(() => operatorLinesAction_(formData)); }
export async function operatorDurationAction(formData: FormData) { return guarded(() => operatorDurationAction_(formData)); }
export async function operatorCouponAction(formData: FormData) { return guarded(() => operatorCouponAction_(formData)); }
export async function successCardAction(formData: FormData) { return guarded(() => successCardAction_(formData)); }
export async function operatorCreateStoreAction(formData: FormData) { return guarded(() => operatorCreateStoreAction_(formData)); }
export async function operatorStoreAction(formData: FormData) { return guarded(() => operatorStoreAction_(formData)); }
export async function operatorGoalSettingsAction(formData: FormData) { return guarded(() => operatorGoalSettingsAction_(formData)); }
export async function invoiceHeaderAction(formData: FormData) { return guarded(() => invoiceHeaderAction_(formData)); }
export async function productSaveAction(formData: FormData) { return guarded(() => productSaveAction_(formData)); }
export async function newArrivalsAction(formData: FormData) { return guarded(() => newArrivalsAction_(formData)); }
export async function vipOfferAction(formData: FormData) { return guarded(() => vipOfferAction_(formData)); }
export async function winbackAction() { return guarded(() => winbackAction_()); }
export async function callAction(formData: FormData) { return guarded(() => callAction_(formData)); }
export async function fixedCostsAction(formData: FormData) { return guarded(() => fixedCostsAction_(formData)); }
export async function profitGoalAction(formData: FormData) { return guarded(() => profitGoalAction_(formData)); }
export async function dayPlanAction() { return guarded(() => dayPlanAction_()); }
export async function productNamesAction(formData: FormData) { return guarded(() => productNamesAction_(formData)); }
export async function wholesaleSettingsAction(formData: FormData) { return guarded(() => wholesaleSettingsAction_(formData)); }
export async function storefrontAction(formData: FormData) { return guarded(() => storefrontAction_(formData)); }

/** The customer groups' boundaries (0167): the owner's call; the groups change at once. The database re-checks the role. */
async function customerGroupsAction_(formData: FormData) {
  const claims = await getSessionClaims('/customers');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه مرز گروه‌های مشتری را تعیین می‌کند.');
  const n = (k: string) => {
    const v = Number(toLatinDigits(formData.get(k)));
    if (!Number.isInteger(v)) throw new Error('عددها را کامل و بدون اعشار بنویسید.');
    return v;
  };
  const b = { atRisk: n('ar'), churned: n('ch'), fHigh: n('fh'), newMax: n('nm'), topPct: n('tp') };
  await withTenant(claims, (db) => customerGroups(db, b, true));
  revalidatePath('/customers');
  revalidatePath('/customers/groups');
  redirect('/customers/groups?saved=1');
}
export async function customerGroupsAction(formData: FormData) { return guarded(() => customerGroupsAction_(formData)); }

/** The owner's minutes a day for the profit goal's tools (0175); empty = not said. Owner only (the policies agree). */
async function ownerMinutesAction_(formData: FormData) {
  const claims = await getSessionClaims('settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه وقت روزانه را تعیین می‌کند.');
  const raw = toLatinDigits(formData.get('minutes')).replace(/\s/g, '');
  const m = raw === '' ? null : Number(raw);
  if (m !== null && !(Number.isInteger(m) && m >= 5 && m <= 240)) throw new Error('وقت روزانه را بین ۵ تا ۲۴۰ دقیقه بنویسید.');
  await withTenant(claims, (db) => db.query(`INSERT INTO public.analytics_settings (owner_minutes_per_day) VALUES ($1)
    ON CONFLICT (seller_id) DO UPDATE SET owner_minutes_per_day = EXCLUDED.owner_minutes_per_day`, [m]));
  revalidatePath('/goal');
  redirect('/goal?tab=how&minutes=saved#steps-h');   // a new address: a redirect to the same one left the page waiting
}
export async function ownerMinutesAction(formData: FormData) { return guarded(() => ownerMinutesAction_(formData)); }
