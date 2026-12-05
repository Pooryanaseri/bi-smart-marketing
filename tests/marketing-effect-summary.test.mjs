import test from 'node:test';
import assert from 'node:assert/strict';
import {describeMarketingEffect} from '../src/modules/uplift/index.ts';

test('profit evidence retains uncertain and negative findings and separates total from per-customer bounds', () => {
  const sample = {status:'measured',total_incremental_net:3000,net_lo:-5,net_hi:10,verdict:'uncertain'};
  const uncertain = describeMarketingEffect(sample);
  assert.match(uncertain,/جهت اثر بر سود روشن نیست/);
  assert.match(uncertain,/هر مشتری گروه بازاریابی از منفی ۵ تومان تا ۱۰ تومان/);
  assert.match(describeMarketingEffect({...sample,net_lo:2,verdict:'profitable'}),/افزایش سود/);
  assert.match(describeMarketingEffect({...sample,net_hi:-1,total_incremental_net:-200,verdict:'unprofitable'}),/سود را کاهش/);
  assert.match(describeMarketingEffect({...sample,net_lo:null}),/کامل نیست/);
});

test('missing marketing evidence explains which requirement is outstanding', () => {
  assert.match(describeMarketingEffect({status:'off'}),/فعال نیست/);
  assert.match(describeMarketingEffect({status:'too_early',days_observed:3,min_days:7}),/۳ روز.*۷ روز/);
  assert.match(describeMarketingEffect({status:'insufficient',marketed:500,holdout:8}),/۲۰۰ مشتری و ۱۰ خریدار.*۵۰۰.*۸/);
});
