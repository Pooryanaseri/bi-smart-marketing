import type { PoolClient } from 'pg';
import { portfolioSignal } from '@/lib/support-priority.mjs';
export type PortfolioAgent = {id:string;name:string;supervisor:string|null;supervisorName:string;last:string|null;todayDone:number;weekDone:number;weekMinutes:number;idle:boolean};
export type Followup = {id:string;agent_id:string;due_date:string;note:string;created_at:string;completed_at:string|null;result:string|null};
export type PortfolioStore = {id:string;name:string;current:boolean;goalVisible:boolean;tasksVisible:boolean;billingVisible:boolean;target:number|null;actual:number|null;pace:number|null;end:string|null;horizon:number|null;remainingDays:number|null;subscriptionState:string|null;subscriptionDays:number|null;recent:number|null;prior:number|null;pending:number|null;executed:number|null;lastSale:string|null;agents:PortfolioAgent[];openCases:number|null;followups:Followup[];due:number|null;followupCount:number|null;lastFollowup:string|null};
export async function readPortfolio(db:PoolClient,asOf:string):Promise<PortfolioStore[]|null> {
  const {rows:[check]}=await db.query("SELECT to_regprocedure('public.support_portfolio(date)') IS NOT NULL AS ready");
  if (!check.ready) return null;
  return (await db.query('SELECT public.support_portfolio($1::date) AS data',[asOf])).rows[0].data;
}
export function scoredStore(store:PortfolioStore,urgentTasks=0) {return {...store,signal:portfolioSignal(store,urgentTasks)};}
