BEGIN;

-- Return the three existing privacy-filtered aggregates in one database request.
CREATE OR REPLACE FUNCTION public.public_accountability_dashboard()
RETURNS jsonb
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'stats', public.public_dashboard_stats(),
    'wards', public.public_ward_stats(),
    'departments', public.public_department_stats()
  );
$$;
REVOKE ALL ON FUNCTION public.public_accountability_dashboard() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.public_accountability_dashboard() TO service_role;

-- PostgREST computed relationship. Only the supplied id is used. Read
-- ownership and assignment from the stored complaint even on direct RPC calls.
CREATE OR REPLACE FUNCTION public.complaint_timeline(public.complaints)
RETURNS SETOF public.public_complaint_history
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT
    h.id,
    h.complaint_id,
    h.status,
    CASE h.status::text
      WHEN 'submitted' THEN 'Report Registered'
      WHEN 'under_review' THEN 'Under Municipal Review'
      WHEN 'in_progress' THEN 'Remediation In Progress'
      WHEN 'resolved' THEN 'Issue Resolved'
      WHEN 'rejected' THEN 'Report Rejected'
      WHEN 'not_confirmed_by_citizen' THEN 'Closed (Not Confirmed by Citizen)'
      ELSE 'Status Updated'
    END AS stage_title,
    h.created_at,
    h.public_description
  FROM public.complaint_status_history h
  WHERE h.complaint_id = ($1).id
    AND (SELECT auth.uid()) IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.complaints c
      WHERE c.id = h.complaint_id
        AND (
          c.citizen_id = (SELECT auth.uid())
          OR c.assigned_officer_id = (SELECT public.get_current_officer_id())
          OR (SELECT public.is_admin())
        )
    );
$$;
ALTER FUNCTION public.complaint_timeline(public.complaints) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.complaint_timeline(public.complaints) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.complaint_timeline(public.complaints) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_admin_officers_directory()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_result jsonb;
BEGIN
  IF NOT (SELECT public.is_admin()) THEN
    RAISE EXCEPTION 'Security Violation: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;

  SELECT jsonb_agg(row_to_json(roster))
  INTO v_result
  FROM (
    SELECT
      o.id,
      o.profile_id,
      o.department_id,
      d.name AS department_name,
      d.code AS department_code,
      o.official_name,
      o.designation,
      o.assigned_ward,
      o.is_active,
      o.created_at,
      u.email AS officer_email,
      p.phone_number AS officer_phone,
      COALESCE(workload.active_count, 0) AS active_complaints_count,
      COALESCE(workload.resolved_count, 0) AS resolved_complaints_count
    FROM public.officers o
    JOIN public.departments d ON d.id = o.department_id
    LEFT JOIN public.profiles p ON p.id = o.profile_id
    LEFT JOIN auth.users u ON u.id = o.profile_id
    LEFT JOIN (
      SELECT assigned_officer_id,
        count(*) FILTER (WHERE status IN ('submitted', 'under_review', 'in_progress')) AS active_count,
        count(*) FILTER (WHERE status = 'resolved') AS resolved_count
      FROM public.complaints
      WHERE assigned_officer_id IS NOT NULL
      GROUP BY assigned_officer_id
    ) workload ON workload.assigned_officer_id = o.id
    ORDER BY o.official_name, o.id
  ) roster;

  RETURN COALESCE(v_result, '[]'::jsonb);
END;
$$;

ALTER FUNCTION public.get_admin_officers_directory() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_admin_officers_directory() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_officers_directory() TO authenticated;

CREATE OR REPLACE FUNCTION public.get_admin_overview_stats()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_result jsonb;
BEGIN
  IF NOT (SELECT public.is_admin()) THEN
    RAISE EXCEPTION 'Security Violation: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;

  WITH totals AS (
    SELECT
      jsonb_build_object(
        'total', count(*),
        'submitted', count(*) FILTER (WHERE status = 'submitted'),
        'under_review', count(*) FILTER (WHERE status = 'under_review'),
        'in_progress', count(*) FILTER (WHERE status = 'in_progress'),
        'resolved', count(*) FILTER (WHERE status = 'resolved'),
        'rejected', count(*) FILTER (WHERE status = 'rejected'),
        'overdue', count(*) FILTER (
          WHERE sla_deadline < now() AND status IN ('submitted', 'under_review', 'in_progress')
        )
      ) AS counts,
      jsonb_build_object(
        'low', count(*) FILTER (WHERE priority = 'low'),
        'normal', count(*) FILTER (WHERE priority = 'normal'),
        'medium', count(*) FILTER (WHERE priority = 'medium'),
        'high', count(*) FILTER (WHERE priority = 'high'),
        'emergency', count(*) FILTER (WHERE priority = 'emergency')
      ) AS priority
    FROM public.complaints
  ),
  dept_counts AS (
    SELECT
      d.id AS department_id,
      d.name AS department_name,
      d.code AS department_code,
      d.is_active,
      count(c.id) AS complaint_count,
      count(c.id) FILTER (WHERE c.status IN ('submitted', 'under_review', 'in_progress')) AS active_complaint_count
    FROM public.departments d
    LEFT JOIN public.complaints c ON c.department_id = d.id
    GROUP BY d.id, d.name, d.code, d.is_active
    ORDER BY d.name ASC
  ),
  recent_comps AS (
    SELECT
      c.id,
      c.complaint_number,
      c.title,
      c.status,
      c.priority,
      c.ward,
      c.sla_deadline,
      c.created_at,
      d.name AS department_name
    FROM public.complaints c
    LEFT JOIN public.departments d ON d.id = c.department_id
    ORDER BY c.created_at DESC, c.id DESC
    LIMIT 6
  )
  SELECT jsonb_build_object(
    'counts', totals.counts,
    'priority', totals.priority,
    'by_department', (SELECT jsonb_agg(row_to_json(dc)) FROM dept_counts dc),
    'recent_complaints', (SELECT jsonb_agg(row_to_json(rc)) FROM recent_comps rc)
  ) INTO v_result FROM totals;

  RETURN v_result;
END;
$$;

ALTER FUNCTION public.get_admin_overview_stats() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_admin_overview_stats() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_overview_stats() TO authenticated;

-- Support the newest completed-photo lookup on repeatedly resolved complaints.
CREATE INDEX IF NOT EXISTS idx_completed_evidence_latest
  ON public.complaint_resolution_evidence (complaint_id, created_at DESC, id DESC)
  WHERE upload_status = 'completed';

CREATE OR REPLACE FUNCTION public.close_unconfirmed_resolved_complaints(
  p_timeout_days INT DEFAULT 7,
  p_batch_limit INT DEFAULT 100,
  p_dry_run BOOLEAN DEFAULT FALSE
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_days INT;
  v_limit INT;
  v_cutoff TIMESTAMPTZ;
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_cand RECORD;
  v_comp RECORD;
  v_eligible_ids UUID[] := ARRAY[]::UUID[];
  v_closed_ids UUID[] := ARRAY[]::UUID[];
BEGIN
  v_days := COALESCE(p_timeout_days, 7);
  IF v_days < 1 OR v_days > 365 THEN
    RAISE EXCEPTION 'Invalid Parameter: p_timeout_days must be between 1 and 365.'
      USING ERRCODE = '22023';
  END IF;

  v_limit := COALESCE(p_batch_limit, 100);
  IF v_limit < 1 OR v_limit > 250 THEN
    RAISE EXCEPTION 'Invalid Parameter: p_batch_limit must be between 1 and 250.'
      USING ERRCODE = '22023';
  END IF;

  v_cutoff := v_now - pg_catalog.make_interval(days => v_days);

  FOR v_cand IN
    SELECT
      c.id AS complaint_id,
      c.updated_at,
      ev.id AS evidence_id,
      COALESCE(ev.created_at, c.updated_at) AS resolved_ts
    FROM public.complaints c
    LEFT JOIN LATERAL (
      SELECT e.id, e.created_at
      FROM public.complaint_resolution_evidence e
      WHERE e.complaint_id = c.id
        AND e.upload_status = 'completed'
        AND e.exif_stripped IS TRUE
      ORDER BY e.created_at DESC, e.id DESC
      LIMIT 1
    ) ev ON TRUE
    WHERE c.status = 'resolved'::public.complaint_status
      AND COALESCE(ev.created_at, c.updated_at) <= v_cutoff
      AND NOT EXISTS (
        SELECT 1 FROM public.complaint_resolution_verifications v
        WHERE v.complaint_id = c.id
          AND (ev.id IS NULL OR v.evidence_id = ev.id)
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.complaint_dispute_cases dc
        WHERE dc.complaint_id = c.id
          AND dc.dispute_state IN ('open_dispute', 'escalated_to_admin')
      )
    ORDER BY COALESCE(ev.created_at, c.updated_at) ASC, c.id ASC
    LIMIT v_limit
  LOOP
    v_eligible_ids := pg_catalog.array_append(v_eligible_ids, v_cand.complaint_id);

    IF COALESCE(p_dry_run, FALSE) THEN
      CONTINUE;
    END IF;

    SELECT id, status, updated_at INTO v_comp
    FROM public.complaints
    WHERE id = v_cand.complaint_id
    FOR UPDATE SKIP LOCKED;

    IF NOT FOUND OR v_comp.status <> 'resolved'::public.complaint_status
       OR v_comp.updated_at IS DISTINCT FROM v_cand.updated_at THEN
      CONTINUE;
    END IF;

    -- Citizen decisions take the same complaint lock. Recheck after acquiring
    -- it because verification can commit without changing complaints.updated_at.
    IF EXISTS (
      SELECT 1 FROM public.complaint_resolution_verifications v
      WHERE v.complaint_id = v_cand.complaint_id
        AND (v_cand.evidence_id IS NULL OR v.evidence_id = v_cand.evidence_id)
    ) OR EXISTS (
      SELECT 1 FROM public.complaint_dispute_cases dc
      WHERE dc.complaint_id = v_cand.complaint_id
        AND dc.dispute_state IN ('open_dispute', 'escalated_to_admin')
    ) THEN
      CONTINUE;
    END IF;

    UPDATE public.complaints
    SET status = 'not_confirmed_by_citizen'::public.complaint_status,
        updated_at = v_now
    WHERE id = v_cand.complaint_id;

    INSERT INTO public.complaint_status_history (
      complaint_id, status, previous_status, title, public_description, internal_note, actor_id, created_at
    ) VALUES (
      v_cand.complaint_id,
      'not_confirmed_by_citizen'::public.complaint_status,
      'resolved'::public.complaint_status,
      'Closed — Not Confirmed by Citizen',
      'Closed automatically because the reporting citizen did not confirm or dispute within the verification window.',
      NULL,
      NULL,
      v_now
    );

    INSERT INTO public.complaint_verification_history (
      complaint_id, evidence_id, event_type, actor_type, actor_id, result, details, created_at
    ) VALUES (
      v_cand.complaint_id,
      v_cand.evidence_id,
      'auto_closed_unconfirmed',
      'system',
      NULL,
      'not_confirmed_by_citizen',
      'No citizen response within ' || v_days::text || ' day(s).',
      v_now
    );

    UPDATE public.complaint_dispute_cases
    SET dispute_state = 'closed_unconfirmed',
        updated_at = v_now
    WHERE complaint_id = v_cand.complaint_id;

    v_closed_ids := pg_catalog.array_append(v_closed_ids, v_cand.complaint_id);
  END LOOP;

  RETURN pg_catalog.jsonb_build_object(
    'dry_run', COALESCE(p_dry_run, FALSE),
    'timeout_days', v_days,
    'eligible_count', pg_catalog.cardinality(v_eligible_ids),
    'closed_count', pg_catalog.cardinality(v_closed_ids),
    'complaint_ids', CASE WHEN COALESCE(p_dry_run, FALSE) THEN v_eligible_ids ELSE v_closed_ids END
  );
END;
$$;

ALTER FUNCTION public.close_unconfirmed_resolved_complaints(INT, INT, BOOLEAN) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.close_unconfirmed_resolved_complaints(INT, INT, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.close_unconfirmed_resolved_complaints(INT, INT, BOOLEAN) TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
