import {createClient} from '@supabase/supabase-js';
const URL=process.env.SUPABASE_URL||process.env.VITE_SUPABASE_URL;
const KEY=process.env.SUPABASE_ANON_KEY||process.env.VITE_SUPABASE_ANON_KEY;
const fail=(res,status,error)=>res.status(status).json({error});
export default async function handler(req,res){
  res.setHeader('Cache-Control','no-store');
  if(!URL||!KEY)return fail(res,503,'Database environment variables not configured');
  const auth=req.headers.authorization||'';
  const token=auth.startsWith('Bearer ')?auth.slice(7):'';
  if(!token)return fail(res,401,'Login required');
  const db=createClient(URL,KEY,{global:{headers:{Authorization:'Bearer '+token}},auth:{persistSession:false,autoRefreshToken:false}});
  const {data:{user},error:authError}=await db.auth.getUser(token);
  if(authError||!user)return fail(res,401,'Invalid session');
  const {data:profile,error:profileError}=await db.from('profiles').select('id,role,full_name').eq('id',user.id).single();
  if(profileError||!profile)return fail(res,403,'Profile not found');
  const isAdmin=profile.role==='admin';
  const path=(Array.isArray(req.query.route)?req.query.route.join('/'):req.query.route)||new URL(req.url,'http://localhost').pathname.replace(/^\/api\/?/,'');
  const parts=path.split('/').filter(Boolean);
  try{
    let query;
    if(req.method==='GET'&&parts[0]==='me')return res.status(200).json({user:{id:user.id,email:user.email,...profile}});
    if(req.method==='GET'&&parts[0]==='hosts'){
      if(!isAdmin)return fail(res,403,'Admin access required');
      const {data:hosts,error}=await db.from('hosts').select('*').order('id');if(error)throw error;
      const {data:vms,error:ve}=await db.from('vms').select('host_id,vcpu,ram,status').eq('status','running');if(ve)throw ve;
      return res.status(200).json({hosts:hosts.map(h=>({...h,used_vcpu:vms.filter(v=>v.host_id===h.id).reduce((n,v)=>n+v.vcpu,0),used_ram:vms.filter(v=>v.host_id===h.id).reduce((n,v)=>n+v.ram,0)}))});
    }
    if(req.method==='GET'&&parts[0]==='images'){
      const {data,error}=await db.from('os_images').select('*').order('id');if(error)throw error;return res.status(200).json({images:data});
    }
    if(req.method==='GET'&&parts[0]==='vms'){
      const {data,error}=await db.from('vms').select('*,os_images(name),hosts(name),profiles(full_name)').order('created_at',{ascending:false});if(error)throw error;return res.status(200).json({vms:data});
    }
    if(req.method==='POST'&&parts[0]==='vms'){
      const body=req.body||{};const {data,error}=await db.rpc('vm_action',{p_action:'create',p_name:body.name,p_tenant:body.tenant_id||user.id,p_vcpu:Number(body.vcpu),p_ram:Number(body.ram),p_os_image_id:Number(body.os_image_id)});
      if(error)throw error;return res.status(201).json(data);
    }
    if(req.method==='PATCH'&&parts[0]==='vms'&&parts[1]){
      const body=req.body||{};const {data,error}=await db.rpc('vm_action',{p_action:body.action,p_vm_id:parts[1],p_target_host_id:body.target_host_id?Number(body.target_host_id):null});if(error)throw error;return res.status(200).json(data);
    }
    if(req.method==='GET'&&parts[0]==='events'){
      const {data,error}=await db.from('vm_events').select('id,vm_id,event_type,event_time,details').order('event_time',{ascending:false}).limit(150);if(error)throw error;return res.status(200).json({events:data});
    }
    if(req.method==='GET'&&parts[0]==='tenants'&&parts[1]&&parts[2]==='bill'){
      const {data,error}=await db.rpc('tenant_bill',{p_tenant_id:parts[1]});if(error)throw error;return res.status(200).json({bill:data});
    }
    if(req.method==='GET'&&parts[0]==='tenants'){
      if(!isAdmin)return fail(res,403,'Admin access required');const {data,error}=await db.from('profiles').select('id,full_name,role').order('full_name');if(error)throw error;return res.status(200).json({tenants:data});
    }
    if(req.method==='GET'&&parts[0]==='settings'){
      if(!isAdmin)return fail(res,403,'Admin access required');const {data,error}=await db.from('settings').select('*').eq('id',1).single();if(error)throw error;return res.status(200).json({settings:data});
    }
    if(req.method==='PATCH'&&parts[0]==='settings'){
      if(!isAdmin)return fail(res,403,'Admin access required');const {data,error}=await db.rpc('set_placement_policy',{p_policy:req.body?.placement_policy});if(error)throw error;return res.status(200).json(data);
    }
    if(req.method==='GET'&&parts[0]==='telemetry'){
      if(!isAdmin)return fail(res,403,'Admin access required');const {data,error}=await db.from('host_telemetry').select('*').order('captured_at',{ascending:false}).limit(200);if(error)throw error;return res.status(200).json({samples:data});
    }
    return fail(res,404,'Unknown endpoint');
  }catch(e){const message=e.message||'Operation failed';return fail(res,/permission|denied|unauthorized/i.test(message)?403:400,message);}
}
