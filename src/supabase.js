import {createClient} from '@supabase/supabase-js';
import {DB_URL,DB_KEY} from './config';
export const supabase=DB_URL&&DB_KEY?createClient(DB_URL,DB_KEY,{auth:{persistSession:true,autoRefreshToken:true,detectSessionInUrl:true}}):null;
export async function request(path,{method='GET',body,token}={}){
  const r=await fetch(path,{method,headers:{'Content-Type':'application/json',...(token?{Authorization:'Bearer '+token}:{})},...(body?{body:JSON.stringify(body)}:{})});
  const json=await r.json().catch(()=>({error:'Invalid server response'}));
  if(!r.ok)throw Error(json.error||'Request failed');
  return json;
}
