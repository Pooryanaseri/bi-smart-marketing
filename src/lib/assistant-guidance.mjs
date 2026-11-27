// Send only these fixed topics. Questions, history, names and tool results stay in Kimia.
const topics = ['ویترین', 'جذب مشتری', 'وفاداری', 'تبلیغ', 'کمپین', 'بسته بندی', 'معرفی محصول', 'بازاریابی'];
export function guidanceTopic(question) {
  return topics.find(topic => question.replace(/‌/g, ' ').includes(topic));
}

export async function requestGuidance(topic, env, deadline, send = fetch) {
  const remaining = deadline - Date.now();
  if (!topics.includes(topic) || remaining <= 0) return { reason: 'model_unavailable' };
  try {
    const base = (env.ASSISTANT_BASE_URL || 'https://api.deepseek.com').replace(/\/$/, '');
    const response = await send(base + '/chat/completions', {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: 'Bearer ' + env.ASSISTANT_API_KEY },
      signal: AbortSignal.timeout(Math.min(remaining, 8000)),
      body: JSON.stringify({ model: env.ASSISTANT_MODEL || 'deepseek-chat', max_tokens: 220,
        messages: [{ role: 'system', content: 'یک پیشنهاد آزمایشی کوتاه برای موضوع بازاریابی بنویس. فقط فارسی. هیچ ادعا درباره فروشگاه، آمار، رقم، تخفیف، نتیجه قطعی یا اطلاعات مشتری نیاور.' }, { role: 'user', content: topic }] }),
    });
    if (!response.ok) return { reason: response.status === 429 ? 'model_rate_limited' : 'model_unavailable' };
    const choice = (await response.json())?.choices?.[0];
    const value = choice?.message?.content;
    if (choice?.finish_reason !== 'stop' || typeof value !== 'string' || !value.trim() || value.length > 700 || /[\p{N}%٪]|تخفیف|تضمین|قطعاً/u.test(value)) return { reason: 'invalid_answer' };
    return { reply: 'پیشنهاد عمومی: ' + value.trim() };
  } catch {
    return { reason: 'model_unavailable' };
  }
}
