import pg from 'pg';
import { issueActivation } from '../src/lib/activation.mjs';
import { randomBytes } from 'node:crypto';
import { databaseUrl } from './lib/db-guard.mjs';
import { loginIdentifier } from '../src/lib/local-auth.mjs';
import { hashPassword } from '../src/lib/password-auth.mjs';
const arg=k=>{const i=process.argv.indexOf(k);return i>=0?process.argv[i+1]:null};
const raw=arg('--login'), uid=arg('--user'), reset=process.argv.includes('--reset');
if (!process.stdout.isTTY&&!process.argv.includes('--private-terminal-output')) {
 console.error('Use a private interactive terminal; do not capture passwords in logs.');process.exit(2);
}
if (Boolean(raw)===Boolean(uid)||uid&&!/^[0-9a-f-]{36}$/i.test(uid)||raw&&!loginIdentifier(raw)) {console.error('Use --login EMAIL_OR_MOBILE or --user UUID; use --reset only after verifying identity.');process.exit(2);}
const invite=process.argv.includes('--invite-url');
let origin;
if(invite){
  try{
    const url=new URL(arg('--invite-url'));
    if(url.protocol!=='https:'||url.username||url.password||url.pathname!=='/'||url.search||url.hash)throw new Error();
    origin=url.origin;
  }catch{ console.error('Use --invite-url https://YOUR-KIMIA-HOST');process.exit(2); }
}
const db=new pg.Client({connectionString:databaseUrl()});
try{
 await db.connect();await db.query('BEGIN');
 const r=await db.query('SELECT id,disabled_at FROM public.local_users WHERE id=COALESCE($1::uuid,app.local_user_by($2)) FOR UPDATE',[uid,raw?loginIdentifier(raw).value:null]);
 if(!r.rowCount||r.rows[0].disabled_at)throw new Error('No active account; create it first.');
 const u=r.rows[0].id;
 if(!reset&&(await db.query('SELECT 1 FROM app.password_credentials WHERE user_id=$1',[u])).rowCount)throw new Error('Account has a password; explicit --reset is required.');
 const issue=invite?await issueActivation(''):null;
 const pw=issue?null:randomBytes(24).toString('base64url');
 const v=issue?issue.verifier:await hashPassword(pw);
 await db.query('INSERT INTO app.password_credentials(user_id,verifier,must_change) VALUES($1,$2,true) ON CONFLICT(user_id) DO UPDATE SET verifier=excluded.verifier,must_change=true,changed_at=now()',[u,v]);
 await db.query('UPDATE public.local_sessions SET revoked_at=now() WHERE user_id=$1 AND revoked_at IS NULL',[u]);
 await db.query("INSERT INTO app.password_admin_events(user_id,event) VALUES($1,'installer_initial_or_reset')",[u]);
 await db.query('COMMIT');
 if(issue)console.log('Private activation link (24h): '+origin+'/login?step=activate#'+issue.invitation.token);
 else console.log('Private initial password (deliver securely once): '+pw);
}catch(e){await db.query('ROLLBACK').catch(()=>{});console.error('Password provisioning failed:',e.message);process.exitCode=1;}finally{await db.end();}
