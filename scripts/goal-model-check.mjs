// Fixed synthetic weekly series. Evaluate the store's actual forecast selector
// on four future weeks excluded from both fitting and model selection.
import { forecastSeries, movingAverage } from '../src/lib/ml/forecast.mjs';
const sum = a => a.reduce((x,y) => x+y,0);
const names = ['steady','growth','seasonal','decline','sparse'];
for (const name of names) {
  const values = Array.from({length:108},(_,i) => {
    const noise = ((i*19+3)%13)-6;
    if(name==='sparse') return i%20===0 ? 80 : 0;
    const trend = name==='growth' ? i : name==='decline' ? -i*.65 : 0;
    return Math.round(120 + trend + noise + (name==='seasonal' ? 45*Math.cos(2*Math.PI*i/52) : 0));
  });
  const errors=[], baseline=[], actual=[], covered=[];
  let abstained=0;
  for(let end=80;end<=104;end+=4) {
    const train=values.slice(0,end), future=values.slice(end,end+4);
    const model=forecastSeries(train,4);
    if(!model.forecast.length){abstained+=future.length;continue;}
    const reference=movingAverage(train,4).yhat;
    future.forEach((v,i)=>{
      const p=model.forecast[i];
      actual.push(v);
      errors.push(Math.abs(v-p.yhat));
      baseline.push(Math.abs(v-reference[i]));
      covered.push(Number(v>=p.lo && v<=p.hi));
    });
  }
  const ratio=(a,b)=>b ? +(a/b).toFixed(3) : null;
  console.log(JSON.stringify({name,n:actual.length,abstained,wape:ratio(sum(errors),sum(actual)),
    baselineWape:ratio(sum(baseline),sum(actual)),coverage80:ratio(sum(covered),actual.length)}));
}
