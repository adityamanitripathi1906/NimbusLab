-- NimbusLab transactional VM engine. Run ONCE after the initial foundation and RLS SQL.
-- All privileged operations authenticate the caller using auth.uid().
BEGIN;

CREATE TABLE IF NOT EXISTS public.host_telemetry (
  id BIGSERIAL PRIMARY KEY,
  host_id INTEGER NOT NULL REFERENCES public.hosts(id),
  used_vcpu INTEGER NOT NULL,
  used_ram INTEGER NOT NULL,
  captured_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX IF NOT EXISTS idx_vm_host_running ON public.vms(host_id) WHERE status = 'running';
CREATE INDEX IF NOT EXISTS idx_vm_tenant ON public.vms(tenant_id);
CREATE INDEX IF NOT EXISTS idx_events_vm_time ON public.vm_events(vm_id,event_time,id);
CREATE INDEX IF NOT EXISTS idx_telemetry_time ON public.host_telemetry(captured_at DESC);
ALTER TABLE public.host_telemetry ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS telemetry_admin_read ON public.host_telemetry;
CREATE POLICY telemetry_admin_read ON public.host_telemetry FOR SELECT TO authenticated USING (public.is_admin());
GRANT SELECT ON public.host_telemetry TO authenticated;

CREATE OR REPLACE FUNCTION public.snapshot_hosts()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  INSERT INTO public.host_telemetry(host_id, used_vcpu, used_ram)
  SELECT h.id, COALESCE(SUM(v.vcpu),0)::int, COALESCE(SUM(v.ram),0)::int
  FROM public.hosts h LEFT JOIN public.vms v ON v.host_id=h.id AND v.status='running'
  GROUP BY h.id;
END $$;
REVOKE ALL ON FUNCTION public.snapshot_hosts() FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.set_placement_policy(p_policy text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_admin() THEN RAISE EXCEPTION 'Admin access required'; END IF;
  IF p_policy NOT IN ('best-fit','first-fit') OR p_policy IS NULL THEN RAISE EXCEPTION 'Invalid placement policy'; END IF;
  UPDATE public.settings SET placement_policy=p_policy WHERE id=1;
  RETURN jsonb_build_object('placement_policy',p_policy);
END $$;
REVOKE ALL ON FUNCTION public.set_placement_policy(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_placement_policy(text) TO authenticated;

CREATE OR REPLACE FUNCTION public.vm_action(
  p_action text,
  p_name text DEFAULT NULL,
  p_tenant uuid DEFAULT NULL,
  p_vcpu integer DEFAULT NULL,
  p_ram integer DEFAULT NULL,
  p_os_image_id integer DEFAULT NULL,
  p_vm_id uuid DEFAULT NULL,
  p_target_host_id integer DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  actor uuid := auth.uid();
  admin boolean;
  vm public.vms%ROWTYPE;
  chosen public.hosts%ROWTYPE;
  policy text;
  used_cpu integer;
  used_ram integer;
  any_cpu integer;
  any_ram integer;
  current_host integer;
  action_time timestamptz := clock_timestamp();
BEGIN
  IF actor IS NULL THEN RAISE EXCEPTION 'Login required'; END IF;
  SELECT EXISTS(SELECT 1 FROM public.profiles WHERE id=actor AND role='admin') INTO admin;
  IF NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=actor) THEN RAISE EXCEPTION 'Profile not found'; END IF;
  -- A transaction-wide lock serializes placement, migration and lifecycle operations.
  PERFORM pg_catalog.pg_advisory_xact_lock(99182710);
  SELECT placement_policy INTO policy FROM public.settings WHERE id=1;

  IF p_action='create' THEN
    IF p_name IS NULL OR pg_catalog.length(pg_catalog.btrim(p_name))=0 OR pg_catalog.length(p_name)>80
      THEN RAISE EXCEPTION 'VM name must contain 1–80 characters'; END IF;
    IF p_vcpu IS NULL OR p_vcpu NOT BETWEEN 1 AND 24 OR p_ram IS NULL OR p_ram NOT BETWEEN 1 AND 32
      THEN RAISE EXCEPTION 'VM must request 1–24 vCPU and 1–32 GB RAM'; END IF;
    IF p_tenant IS NULL THEN p_tenant:=actor; END IF;
    IF NOT admin AND p_tenant<>actor THEN RAISE EXCEPTION 'Cannot create VM for another tenant'; END IF;
    IF NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=p_tenant AND role='tenant')
      THEN RAISE EXCEPTION 'Selected tenant not found'; END IF;
    IF NOT EXISTS(SELECT 1 FROM public.os_images WHERE id=p_os_image_id)
      THEN RAISE EXCEPTION 'Choose a valid OS image'; END IF;

    SELECT h.* INTO chosen FROM public.hosts h
    LEFT JOIN public.vms v ON v.host_id=h.id AND v.status='running'
    WHERE h.status='online'
    GROUP BY h.id
    HAVING h.total_vcpu-COALESCE(SUM(v.vcpu),0)>=p_vcpu
       AND h.total_ram-COALESCE(SUM(v.ram),0)>=p_ram
    ORDER BY
      CASE WHEN policy='best-fit' THEN (h.total_ram-COALESCE(SUM(v.ram),0)-p_ram) ELSE 0 END,
      CASE WHEN policy='best-fit' THEN (h.total_vcpu-COALESCE(SUM(v.vcpu),0)-p_vcpu) ELSE 0 END,
      h.id
    LIMIT 1;

    IF chosen.id IS NULL THEN
      SELECT COALESCE(MAX(total_vcpu-COALESCE(usage.vcpu,0)),0),
             COALESCE(MAX(total_ram-COALESCE(usage.ram,0)),0)
      INTO any_cpu,any_ram FROM public.hosts h
      LEFT JOIN LATERAL (
        SELECT SUM(vcpu) vcpu,SUM(ram) ram FROM public.vms WHERE host_id=h.id AND status='running'
      ) usage ON true WHERE h.status='online';
      RAISE EXCEPTION 'No host can fit % vCPU and % GB RAM (maximum free on any online host: % vCPU, % GB RAM)',p_vcpu,p_ram,any_cpu,any_ram;
    END IF;

    INSERT INTO public.vms(name,tenant_id,host_id,os_image_id,vcpu,ram,status)
    VALUES(pg_catalog.btrim(p_name),p_tenant,chosen.id,p_os_image_id,p_vcpu,p_ram,'running')
    RETURNING * INTO vm;
    INSERT INTO public.vm_events(vm_id,event_type,event_time,details)
    VALUES(vm.id,'start',action_time,jsonb_build_object('host_id',chosen.id,'created',true,'by',actor));
    PERFORM public.snapshot_hosts();
    RETURN jsonb_build_object('ok',true,'vm_id',vm.id,'host_id',chosen.id,'status','running');
  END IF;

  IF p_vm_id IS NULL THEN RAISE EXCEPTION 'VM id required'; END IF;
  SELECT * INTO vm FROM public.vms WHERE id=p_vm_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'VM not found'; END IF;
  IF NOT admin AND vm.tenant_id<>actor THEN RAISE EXCEPTION 'Permission denied'; END IF;
  IF vm.status='terminated' THEN RAISE EXCEPTION 'Terminated VM cannot be modified'; END IF;

  IF p_action='stop' THEN
    IF vm.status<>'running' THEN RAISE EXCEPTION 'Only running VMs can be stopped'; END IF;
    UPDATE public.vms SET status='stopped' WHERE id=vm.id;
    INSERT INTO public.vm_events(vm_id,event_type,event_time,details)
    VALUES(vm.id,'stop',action_time,jsonb_build_object('host_id',vm.host_id,'by',actor));
  ELSIF p_action='start' THEN
    IF vm.status<>'stopped' THEN RAISE EXCEPTION 'Only stopped VMs can be started'; END IF;
    SELECT h.* INTO chosen FROM public.hosts h
    LEFT JOIN public.vms v ON v.host_id=h.id AND v.status='running'
    WHERE h.status='online' AND h.id=vm.host_id
    GROUP BY h.id
    HAVING h.total_vcpu-COALESCE(SUM(v.vcpu),0)>=vm.vcpu
       AND h.total_ram-COALESCE(SUM(v.ram),0)>=vm.ram;
    IF chosen.id IS NULL THEN
      SELECT h.* INTO chosen FROM public.hosts h
      LEFT JOIN public.vms v ON v.host_id=h.id AND v.status='running'
      WHERE h.status='online'
      GROUP BY h.id
      HAVING h.total_vcpu-COALESCE(SUM(v.vcpu),0)>=vm.vcpu
         AND h.total_ram-COALESCE(SUM(v.ram),0)>=vm.ram
      ORDER BY
        CASE WHEN policy='best-fit' THEN h.total_ram-COALESCE(SUM(v.ram),0)-vm.ram ELSE 0 END,
        h.id
      LIMIT 1;
    END IF;
    IF chosen.id IS NULL THEN RAISE EXCEPTION 'Cannot restart: no online host has enough free CPU and RAM'; END IF;
    IF chosen.id<>vm.host_id THEN
      UPDATE public.vms SET host_id=chosen.id WHERE id=vm.id;
      INSERT INTO public.vm_events(vm_id,event_type,event_time,details)
      VALUES(vm.id,'migrate',action_time,jsonb_build_object('from',vm.host_id,'to',chosen.id,'reason','automatic restart placement'));
    END IF;
    UPDATE public.vms SET status='running' WHERE id=vm.id;
    INSERT INTO public.vm_events(vm_id,event_type,event_time,details)
    VALUES(vm.id,'start',action_time,jsonb_build_object('host_id',chosen.id,'by',actor));
  ELSIF p_action='terminate' THEN
    IF vm.status='running' THEN
      INSERT INTO public.vm_events(vm_id,event_type,event_time,details)
      VALUES(vm.id,'stop',action_time,jsonb_build_object('host_id',vm.host_id,'by',actor,'reason','termination'));
    END IF;
    UPDATE public.vms SET status='terminated' WHERE id=vm.id;
    INSERT INTO public.vm_events(vm_id,event_type,event_time,details)
    VALUES(vm.id,'terminate',action_time,jsonb_build_object('host_id',vm.host_id,'by',actor));
  ELSIF p_action='migrate' THEN
    IF NOT admin THEN RAISE EXCEPTION 'Only admins can migrate VMs'; END IF;
    IF vm.status<>'running' THEN RAISE EXCEPTION 'Only running VMs can be live-migrated'; END IF;
    IF p_target_host_id IS NULL OR p_target_host_id=vm.host_id THEN
      RAISE EXCEPTION 'Choose a different target host'; END IF;
    SELECT h.* INTO chosen FROM public.hosts h
    LEFT JOIN public.vms v ON v.host_id=h.id AND v.status='running'
    WHERE h.id=p_target_host_id AND h.status='online'
    GROUP BY h.id
    HAVING h.total_vcpu-COALESCE(SUM(v.vcpu),0)>=vm.vcpu
       AND h.total_ram-COALESCE(SUM(v.ram),0)>=vm.ram;
    IF chosen.id IS NULL THEN RAISE EXCEPTION 'Target host is offline or lacks sufficient vCPU/RAM'; END IF;
    UPDATE public.vms SET host_id=chosen.id WHERE id=vm.id;
    INSERT INTO public.vm_events(vm_id,event_type,event_time,details)
    VALUES(vm.id,'migrate',action_time,jsonb_build_object('from',vm.host_id,'to',chosen.id,'by',actor));
  ELSE
    RAISE EXCEPTION 'Unknown action: %',p_action;
  END IF;
  PERFORM public.snapshot_hosts();
  RETURN jsonb_build_object('ok',true,'vm_id',vm.id,'action',p_action);
END $$;

REVOKE ALL ON FUNCTION public.vm_action(text,text,uuid,integer,integer,integer,uuid,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.vm_action(text,text,uuid,integer,integer,integer,uuid,integer) TO authenticated;

-- Billing is derived ONLY from start/stop events, not VM creation time.
-- A running VM's last open interval is charged through the current timestamp.
CREATE OR REPLACE FUNCTION public.tenant_bill(p_tenant_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  total numeric;
  cpu_total numeric;
  ram_total numeric;
  minutes_total numeric;
  running_count integer;
BEGIN
  IF auth.uid() IS NULL OR (auth.uid()<>p_tenant_id AND NOT public.is_admin()) THEN
    RAISE EXCEPTION 'Permission denied: tenant bill';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=p_tenant_id) THEN
    RAISE EXCEPTION 'Tenant not found';
  END IF;
  WITH ordered AS (
    SELECT e.vm_id,e.event_type,e.event_time,
      LEAD(e.event_time) OVER (PARTITION BY e.vm_id ORDER BY e.event_time,e.id) AS next_time,
      v.vcpu,v.ram
    FROM public.vm_events e
    JOIN public.vms v ON v.id=e.vm_id
    WHERE v.tenant_id=p_tenant_id AND e.event_type IN ('start','stop')
  ), intervals AS (
    SELECT vcpu,ram,GREATEST(0,EXTRACT(EPOCH FROM (COALESCE(next_time,clock_timestamp())-event_time))/3600.0) AS hours
    FROM ordered WHERE event_type='start'
  )
  SELECT COALESCE(SUM(hours*vcpu*3),0),COALESCE(SUM(hours*ram*0.50),0),
         COALESCE(SUM(hours*60),0)
  INTO cpu_total,ram_total,minutes_total FROM intervals;
  SELECT COUNT(*) INTO running_count FROM public.vms WHERE tenant_id=p_tenant_id AND status='running';
  total:=cpu_total+ram_total;
  RETURN jsonb_build_object('tenant_id',p_tenant_id,'cpu_cost',round(cpu_total,2),
    'ram_cost',round(ram_total,2),'total',round(total,2),'running_minutes',round(minutes_total,2),
    'running_vms',running_count,'currency','INR',
    'rates',jsonb_build_object('vcpu_hour',3,'ram_gb_hour',0.50));
END $$;
REVOKE ALL ON FUNCTION public.tenant_bill(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.tenant_bill(uuid) TO authenticated;
COMMIT;
