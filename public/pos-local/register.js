// The shell is public. Catalogs, remembered customers and pending invoices are encrypted per cashier and device.
const $ = id => document.getElementById(id);
const say = message => { $('status').textContent = message; };
const digits = s => String(s).replace(/[۰-۹]/g,c=>String('۰۱۲۳۴۵۶۷۸۹'.indexOf(c))).replace(/[٠-٩]/g,c=>String('٠١٢٣٤٥٦٧٨٩'.indexOf(c)));
const money = n => new Intl.NumberFormat('fa-IR').format(n);
const normalized = s => digits(s).replace(/[\s()-]/g,'').replace(/^(?:0098|\+98|98|0)?(9\d{9})$/,'+98$1');
const db = await new Promise((resolve,reject)=>{
  const req=indexedDB.open('kimia-pos-local',1);
  req.onupgradeneeded=()=>req.result.createObjectStore('records');
  req.onsuccess=()=>resolve(req.result);
  req.onerror=()=>reject(req.error);
});
async function record(method,id,value) {
  return new Promise((resolve,reject)=>{
    const tx=db.transaction('records',method==='get'||method==='getAllKeys'?'readonly':'readwrite');
    const store=tx.objectStore('records');
    const req=(method==='put'||method==='add')?store[method](value,id):method==='getAllKeys'?store.getAllKeys():store[method](id);
    tx.oncomplete=()=>resolve(req.result);
    tx.onabort=()=>reject(tx.error);
    tx.onerror=()=>reject(tx.error);
  });
}
let scope, remote, key, catalog, selected, contacts=[], sending=false, generation=0, preparing=false;
const prefix=()=>scope+':sale:';
async function seal(value) {
  const iv=crypto.getRandomValues(new Uint8Array(12));
  return {iv,cipher:await crypto.subtle.encrypt({name:'AES-GCM',iv},key,new TextEncoder().encode(JSON.stringify(value)))};
}
async function open(value) {
  return JSON.parse(new TextDecoder().decode(await crypto.subtle.decrypt({name:'AES-GCM',iv:value.iv},key,value.cipher)));
}
async function api(url,body) {
  const response=await fetch(url,{cache:'no-store',signal:AbortSignal.timeout(12000),...(body?{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)}:{})});
  const data=await response.json();
  if(!response.ok) throw Object.assign(new Error(data.error||'انتقال انجام نشد.'),{status:response.status});
  return data;
}
async function boot() {
  if(!('serviceWorker' in navigator)) throw new Error('این مرورگر از صندوق آفلاین پشتیبانی نمی‌کند.');
  if (!await navigator.serviceWorker.getRegistration('/')) await navigator.serviceWorker.register('/sw.js');
  await navigator.serviceWorker.ready;
  // A registration can be ready while a navigation that overlapped installation
  // is still uncontrolled. Recover before unlocking, never after typing a sale.
  const worker=navigator.serviceWorker;
  if(!worker.controller) {
    await new Promise(resolve=>{
      const finish=()=>{clearTimeout(timer);worker.removeEventListener('controllerchange',finish);resolve();};
      const timer=setTimeout(finish,800);
      worker.addEventListener('controllerchange',finish);
      if(worker.controller)finish();
    });
  }
  const url=new URL(location.href);
  if(!worker.controller) {
    if(url.searchParams.has('posRetry')) throw new Error('صندوق آفلاین آماده نشد. اتصال را بررسی کنید و صفحه را دوباره باز کنید.');
    url.searchParams.set('posRetry','1');
    location.replace(url.href);
    return;
  }
  if(url.searchParams.has('posRetry')) {
    url.searchParams.delete('posRetry');
    history.replaceState(null,'',url.href);
  }
  try { remote=await api('/pos/transfer'); } catch { remote=null; }
  scope=remote?.scope || localStorage.getItem('kimia-pos-last');
  if(!scope) throw new Error('ابتدا آنلاین وارد صندوق شوید و دستگاه را به شعبه متصل کنید.');
  $('prompt').textContent=(await record('get',scope+':profile'))?'رمز محلی این صندوق':'یک رمز محلی حداقل ۸ کاراکتری برای این صندوق انتخاب کنید';
  $('unlock').hidden=false;
  say('فروش‌ها و درخواست‌های در انتظار انتقال روی همین مرورگر نگهداری می‌شوند.');
}
$('unlock').onsubmit=async e=>{
  e.preventDefault();
  if(preparing)return;
  preparing=true;
  try{
    const profile=await record('get',scope+':profile');
    const salt=profile?.salt||crypto.getRandomValues(new Uint8Array(16));
    const material=await crypto.subtle.importKey('raw',new TextEncoder().encode($('pin').value),'PBKDF2',false,['deriveKey']);
    key=await crypto.subtle.deriveKey({name:'PBKDF2',salt,iterations:310000,hash:'SHA-256'},material,{name:'AES-GCM',length:256},false,['encrypt','decrypt']);
    catalog=profile?await open(profile.data):{};
    if(remote){catalog.station=remote.station;catalog.products=remote.products;}
    if(!catalog.products)throw Error();
    await record(profile?'put':'add',scope+':profile',{salt,data:await seal(catalog)});
    contacts=catalog.contacts||[];
    localStorage.setItem('kimia-pos-last',scope);
    $('pin').value='';$('unlock').hidden=true;$('counter').hidden=false;
    $('station').textContent=catalog.station.branch+' · '+catalog.station.device;
    addRow();await refresh();await sync();
  } catch {key=null;say('باز کردن صندوق ممکن نشد. رمز و فضای ذخیره‌سازی دستگاه را بررسی کنید.');}
  finally{preparing=false;}
};
$('lock').onclick=()=>location.reload();
function addRow() {
  const row=document.createElement('div'),select=document.createElement('select');
  select.required=true;select.setAttribute('aria-label','کالا');select.add(new Option('انتخاب کالا',''));
  for(const p of catalog.products) select.add(new Option(p.name,p.id));
  row.append(select);
  function numberInput(title,cls,initial){
    const label=document.createElement('label'),input=document.createElement('input');
    label.textContent=title;input.required=true;input.inputMode='numeric';input.className=cls;input.value=initial;
    label.append(input);row.append(label);return input;
  }
  numberInput('تعداد','qty','1');const price=numberInput('مبلغ واحد (تومان)','price','');
  select.onchange=()=>{price.value=catalog.products.find(p=>p.id===select.value)?.sale_price??'';showTotal();};
  const remove=document.createElement('button');remove.type='button';remove.textContent='حذف قلم';
  remove.onclick=()=>{row.remove();if(!$('items').children.length)addRow();showTotal();};
  row.append(remove);$('items').append(row);
}
function items(){return [...$('items').children].map(row=>({product_id:row.querySelector('select').value,quantity:Number(digits(row.querySelector('.qty').value)),unit_price:Number(digits(row.querySelector('.price').value))}));}
const total=rows=>rows.reduce((sum,r)=>sum+r.quantity*r.unit_price,0);
function showTotal(){$('save').textContent='ثبت روی این دستگاه · '+money(total(items()))+' تومان';}
$('items').oninput=showTotal;$('add').onclick=addRow;
async function remember(person) {
  const profile=await record('get',scope+':profile');
  contacts=[person,...contacts.filter(p=>p.phone!==person.phone)].slice(0,100);
  catalog.contacts=contacts;await record('put',scope+':profile',{salt:profile.salt,data:await seal(catalog)});
}
function showMatches(matches){
  $('matches').replaceChildren();
  for(const person of matches){
    const b=document.createElement('button');b.type='button';b.textContent=person.name+' · '+person.phone;
    b.onclick=()=>{generation++;selected=person;$('name').value=person.name;$('phone').value=person.phone;$('matches').replaceChildren();$('aliases').hidden=!person.id;};
    $('matches').append(b);
  }
}
function clearSelection(){selected=null;$('aliases').hidden=true;}
$('name').oninput=clearSelection;$('phone').oninput=clearSelection;
$('query').oninput=async()=>{
  const turn=++generation,term=digits($('query').value.trim());clearSelection();
  if(term.length<2){showMatches([]);return;}
  const local=contacts.filter(p=>p.name.includes(term)||[p.phone,...(p.aliases||[])].some(n=>n.endsWith(term)||n===normalized(term))).slice(0,12);
  showMatches(local);await new Promise(r=>setTimeout(r,200));
  if(turn!==generation||!navigator.onLine)return;
  try{const data=await api('/pos/transfer?q='+encodeURIComponent(term));if(turn===generation&&data.scope===scope)showMatches(data.customers.length?data.customers:local);}catch{}
};
$('addAlias').onclick=async()=>{
  if(!selected)return;
  const person=selected, mobile=normalized($('alias').value);
  try{await api('/pos/transfer',{scope,action:'alias',customer:person.id,mobile});await remember({...person,aliases:[...new Set([...(person.aliases||[]),mobile])]});$('alias').value='';say('شماره دوم به پرونده اضافه شد.');}
  catch(e){say(e.message||'افزودن شماره دوم به اینترنت نیاز دارد.');}
};
async function entries(){
  const ids=(await record('getAllKeys')).filter(id=>id.startsWith(prefix()));
  const rows=[];
  for(const id of ids){const data=await record('get',id);if(data)rows.push(await open(data));}
  return rows.sort((a,b)=>a.at.localeCompare(b.at));
}
async function refresh(){
  const rows=await entries();
  $('count').textContent=money(rows.length)+' مورد در صف انتقال کیمیا';
  $('pending').replaceChildren();
  for(const r of rows){const li=document.createElement('li');li.textContent=(r.action==='inquiry'?'درخواست '+r.product:(r.name||'مهمان')+' · '+money(r.total)+' تومان')+' · '+new Date(r.at).toLocaleString('fa-IR');$('pending').append(li);}
}
$('miss').onsubmit=async e=>{
  e.preventDefault();
  const product=$('asked').value.trim(), button=e.target.querySelector('button');
  if(product.length<2||!key||button.disabled)return;
  const phone=normalized($('missPhone').value.trim()),sms=$('missConsent').checked;
  if((phone||sms)&&!/^\+989\d{9}$/.test(phone)){say('شماره همراه معتبر وارد کنید.');return;}
  button.disabled=true;
  const entry={scope,key:crypto.randomUUID(),action:'inquiry',phone,name:$('missName').value.trim(),sms,at:new Date().toISOString(),product,reason:$('reason').value};
  try{
    await record('put',prefix()+entry.key,await seal(entry));
    e.target.reset();say('درخواست بدون خرید ذخیره شد.');await refresh();await sync();
  }catch{say('صف انتقال درخواست‌ها را بررسی کنید.')}
  finally{button.disabled=false}
};
$('sale').onsubmit=async e=>{
  e.preventDefault();if($('save').disabled)return;
  const rows=items(),phone=normalized($('phone').value),name=$('name').value.trim();
  const guest=!name&&!phone&&$('pay').value!=='credit'&&!$('consent').checked;
  if((!guest&&(!name||!/^\+989\d{9}$/.test(phone)))||rows.length>50||rows.some(i=>!i.product_id||!Number.isSafeInteger(i.quantity)||i.quantity<1||!Number.isSafeInteger(i.unit_price)||i.unit_price<0)||!Number.isSafeInteger(total(rows))||total(rows)<=0){say('نام، شماره، تعداد و مبلغ کالا را بررسی کنید.');return;}
  const sale={scope,key:crypto.randomUUID(),at:new Date().toISOString(),name,phone,items:rows,total:total(rows),pay:$('pay').value,consent:$('consent').checked};
  $('save').disabled=true;
  try{
    await record('put',prefix()+sale.key,await seal(sale));
    const person=selected||{name,phone};
    e.target.reset();$('items').replaceChildren();addRow();clearSelection();generation++;showMatches([]);showTotal();
    say('فروش روی این دستگاه ذخیره شد.');
    if(!guest)await remember(person);await refresh();
  }catch{say('ذخیره‌سازی کامل نشد. قبل از تکرار فروش، صف انتقال را بررسی کنید.');}
  finally{$('save').disabled=false;}
  await sync();
};
async function sync(){
  if(!key||sending)return;
  if(!navigator.onLine){say('صندوق آفلاین است. فاکتورها و درخواست‌ها روی این دستگاه ذخیره می‌شوند.');return;}
  sending=true;
  const issues=[];
  try{
    for(const sale of await entries()){
      try{
      const ack=await api('/pos/transfer',sale);
      if(sale.action==='inquiry'){
        if(ack.key!==sale.key||!ack.inquiry)throw Error('تأیید درخواست دریافت نشد.');
        await record('delete',prefix()+sale.key);say('درخواست بدون خرید منتقل شد.');continue;
      }
      if(ack.key!==sale.key||!ack.invoice)throw Error('تأیید فاکتور از کیمیا دریافت نشد.');
      await record('delete',prefix()+sale.key);say('فاکتور '+ack.number+' به کیمیا منتقل شد.');
      }catch(e){if(![409,422].includes(e.status))throw e;issues.push((sale.name||sale.product||'مهمان')+' · '+e.message);}
    }
    if(issues.length)say(issues.join(' | '));
  }catch(e){say(navigator.onLine?'اطلاعات روی این دستگاه ماند. '+e.message:'اطلاعات روی این دستگاه ماند؛ پس از اتصال منتقل می‌شود.');}
  finally{sending=false;await refresh();}
}
$('sync').onclick=sync;window.addEventListener('online',sync);setInterval(()=>{if(navigator.onLine)sync();},60000);
boot().catch(e=>say(e.message));
