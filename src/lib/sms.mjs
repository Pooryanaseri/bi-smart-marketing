// SMS length and parts. A message with any character outside the GSM 03.38 basic set (every Persian message)
// is sent as UCS-2: 70 characters in one part, 67 per part when split. GSM-7: 160, or 153 per part.
// The opt-out footer added at send time (renderMessage) counts too.
import { renderMessage } from './opt-out-token.mjs';

const GSM7 = /^[@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !"#¤%&'()*+,\-./0-9:;<=>?¡A-ZÄÖÑÜ§¿a-zäöñüà^{}\\[~\]|€]*$/;

/** @returns {{ encoding: 'GSM-7' | 'UCS-2', chars: number, parts: number, perPart: number }} */
export function smsParts(text) {
  if (GSM7.test(text)) {
    const extended = (text.match(/[\^{}\\[~\]|€]/g) ?? []).length;   // 2 septets each
    const chars = text.length + extended;
    return { encoding: 'GSM-7', chars, parts: chars <= 160 ? 1 : Math.ceil(chars / 153), perPart: chars <= 160 ? 160 : 153 };
  }
  const chars = text.length;   // UTF-16 code units, as UCS-2 counts them
  return { encoding: 'UCS-2', chars, parts: chars <= 70 ? 1 : Math.ceil(chars / 67), perPart: chars <= 70 ? 70 : 67 };
}

/** The reply keyword of the store's advertising line, if the SMS panel needs one (0099); at most 20 characters. */
export function optOutKeyword(env = process.env) {
  const k = (env.SMS_OPT_OUT_KEYWORD ?? '').trim();
  return k && k.length <= 20 ? k : null;
}

/**
 * The text a customer receives: the message, the store's short link when it set one (0095), and the personal opt-out
 * link (the same length for every customer).
 */
export function sentText(message, baseUrl = process.env.APP_BASE_URL || 'https://example.ir', withLink = false) {
  return renderMessage(message, { baseUrl, logId: '00000000-0000-4000-8000-000000000000', secret: 'preview-only-not-a-secret-000000',
    linkCode: withLink ? 'xxxxxxxxxx' : null, optOutKeyword: optOutKeyword() });
}
