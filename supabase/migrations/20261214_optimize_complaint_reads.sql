-- Reportly Urban | Complete Supabase installation and upgrade
-- Open this file in the Supabase SQL Editor as the project owner and run it in full.
-- Existing installations skip completed schema stages. The final routine definitions
-- are safe to reapply. PostgreSQL must commit the new status before later stages use it.
BEGIN;
SELECT pg_catalog.pg_advisory_xact_lock(731842, 1);

DO $preflight$
BEGIN
  IF current_setting('server_version_num')::integer < 150000
     OR to_regclass('auth.users') IS NULL OR to_regclass('storage.objects') IS NULL
     OR to_regclass('storage.buckets') IS NULL THEN
    RAISE EXCEPTION 'This setup requires Supabase Auth, Storage and PostgreSQL 15 or later.';
  END IF;

  IF (to_regclass('public.complaints') IS NOT NULL
      OR to_regclass('public.profiles') IS NOT NULL
      OR to_regclass('public.departments') IS NOT NULL)
     AND (to_regclass('public.complaints') IS NULL
          OR to_regclass('public.profiles') IS NULL
          OR to_regclass('public.officers') IS NULL
          OR to_regclass('public.departments') IS NULL
          OR to_regclass('public.complaint_yearly_counters') IS NULL
          OR to_regclass('public.complaint_status_history') IS NULL
          OR to_regprocedure('public.get_current_officer_id()') IS NULL) THEN
    RAISE EXCEPTION 'Found conflicting or incomplete core tables. Check that this is the intended Reportly Urban project.';
  END IF;
END;
$preflight$;

-- Core schema, identities, ownership and permissions
DO $stage$
BEGIN
  IF to_regclass('public.complaints') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- Revoke default CREATE privileges on public schema from client roles
REVOKE CREATE ON SCHEMA public FROM PUBLIC, anon, authenticated;

-- ------------------------------------------------------------------------------
-- 1. Enums & Custom Types
-- ------------------------------------------------------------------------------
DO $$ BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
    WHERE t.typname = 'user_role' AND n.nspname = 'public'
  ) THEN
    CREATE TYPE public.user_role AS ENUM ('citizen', 'officer', 'admin');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
    WHERE t.typname = 'complaint_status' AND n.nspname = 'public'
  ) THEN
    CREATE TYPE public.complaint_status AS ENUM ('submitted', 'under_review', 'in_progress', 'resolved', 'rejected');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
    WHERE t.typname = 'complaint_priority' AND n.nspname = 'public'
  ) THEN
    CREATE TYPE public.complaint_priority AS ENUM ('low', 'normal', 'medium', 'high', 'emergency');
  END IF;
END $$;

-- ------------------------------------------------------------------------------
-- 2. Base Tables
-- ------------------------------------------------------------------------------

-- Departments (Municipal Divisions)
CREATE TABLE IF NOT EXISTS public.departments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL UNIQUE,
  code VARCHAR(50) NOT NULL UNIQUE,
  default_sla_hours INT NOT NULL DEFAULT 48,
  contact_email TEXT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

-- Profiles (Private citizen and staff identity)
-- ON DELETE CASCADE allows removing empty/spam auth accounts with no civic activity.
-- Accounts with complaints or audit history remain protected by downstream RESTRICT constraints.
CREATE TABLE IF NOT EXISTS public.profiles (
  id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  full_name TEXT NOT NULL,
  phone_number VARCHAR(20) NULL,
  ward VARCHAR(100) NOT NULL,
  role public.user_role NOT NULL DEFAULT 'citizen',
  civic_points INT NOT NULL DEFAULT 0,
  badge_level TEXT NOT NULL DEFAULT 'Civic Starter',
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

-- Officers (Municipal engineers and inspectors)
-- Contains profile_id which links internal auth UUID. Never exposed directly to public.
CREATE TABLE IF NOT EXISTS public.officers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id UUID UNIQUE NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  department_id UUID NOT NULL REFERENCES public.departments(id) ON DELETE RESTRICT,
  official_name TEXT NOT NULL,
  designation TEXT NOT NULL,
  assigned_ward VARCHAR(100) NULL,
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

-- Complaint Yearly Counters (Concurrency-safe sequence tracker)
CREATE TABLE IF NOT EXISTS public.complaint_yearly_counters (
  year INT PRIMARY KEY,
  last_value INT NOT NULL DEFAULT 0
);

-- Complaints (Core grievance table)
CREATE TABLE IF NOT EXISTS public.complaints (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_number VARCHAR(30) UNIQUE NOT NULL,
  citizen_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  title VARCHAR(255) NOT NULL,
  category VARCHAR(50) NOT NULL CHECK (category IN ('potholes', 'garbage', 'streetlights', 'water_leakage', 'drainage', 'public_infrastructure')),
  description TEXT NOT NULL,
  location TEXT NOT NULL,
  ward VARCHAR(100) NOT NULL,
  latitude DOUBLE PRECISION NULL,
  longitude DOUBLE PRECISION NULL,
  status public.complaint_status NOT NULL DEFAULT 'submitted',
  priority public.complaint_priority NOT NULL DEFAULT 'normal',
  department_id UUID NULL REFERENCES public.departments(id) ON DELETE SET NULL,
  assigned_officer_id UUID NULL REFERENCES public.officers(id) ON DELETE SET NULL,
  image_url TEXT NOT NULL,
  completion_image_url TEXT NULL,
  sla_deadline TIMESTAMPTZ NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

-- Complaint Status History (Immutable audit log)
-- ON DELETE RESTRICT ensures neither complaints nor actor profiles can be deleted if history exists
CREATE TABLE IF NOT EXISTS public.complaint_status_history (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  status public.complaint_status NOT NULL,
  title TEXT NOT NULL,
  notes TEXT NULL,
  actor_id UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

-- ------------------------------------------------------------------------------
-- 3. Indexes
-- ------------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_profiles_ward ON public.profiles(ward);
CREATE INDEX IF NOT EXISTS idx_profiles_role ON public.profiles(role);
CREATE INDEX IF NOT EXISTS idx_officers_department ON public.officers(department_id);
CREATE INDEX IF NOT EXISTS idx_officers_profile ON public.officers(profile_id);
CREATE INDEX IF NOT EXISTS idx_complaints_citizen ON public.complaints(citizen_id);
CREATE INDEX IF NOT EXISTS idx_complaints_status ON public.complaints(status);
CREATE INDEX IF NOT EXISTS idx_complaints_category ON public.complaints(category);
CREATE INDEX IF NOT EXISTS idx_complaints_ward ON public.complaints(ward);
CREATE INDEX IF NOT EXISTS idx_complaints_created ON public.complaints(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_complaint_history_complaint ON public.complaint_status_history(complaint_id);
CREATE INDEX IF NOT EXISTS idx_complaint_history_complaint_created ON public.complaint_status_history(complaint_id, created_at ASC);

-- ------------------------------------------------------------------------------
-- 4. Secure Helper Functions (Hardened search_path = '')
-- ------------------------------------------------------------------------------

-- Check if current authenticated caller is an admin
CREATE OR REPLACE FUNCTION public.is_admin()
RETURNS BOOLEAN
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = auth.uid() AND role = 'admin'::public.user_role
  );
$$;

ALTER FUNCTION public.is_admin() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.is_admin() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_admin() TO authenticated;

-- Get current active officer record ID for the caller
CREATE OR REPLACE FUNCTION public.get_current_officer_id()
RETURNS UUID
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT id FROM public.officers
  WHERE profile_id = auth.uid() AND is_active = TRUE
  LIMIT 1;
$$;

ALTER FUNCTION public.get_current_officer_id() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_current_officer_id() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_current_officer_id() TO authenticated;

-- Atomic concurrency-safe complaint number generator
CREATE OR REPLACE FUNCTION public.generate_complaint_number()
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_current_year INT;
  v_next_val INT;
BEGIN
  v_current_year := pg_catalog.date_part('year', pg_catalog.now())::INT;

  INSERT INTO public.complaint_yearly_counters (year, last_value)
  VALUES (v_current_year, 1)
  ON CONFLICT (year) DO UPDATE
  SET last_value = public.complaint_yearly_counters.last_value + 1
  RETURNING last_value INTO v_next_val;

  RETURN 'RU-' || v_current_year::TEXT || '-' || pg_catalog.lpad(v_next_val::TEXT, 4, '0');
END;
$$;

ALTER FUNCTION public.generate_complaint_number() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.generate_complaint_number() FROM PUBLIC, anon, authenticated;

-- ------------------------------------------------------------------------------
-- 5. Status Transition Procedure (Atomic State Machine)
-- ------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.transition_complaint_status(
  p_complaint_id UUID,
  p_new_status public.complaint_status,
  p_notes TEXT DEFAULT NULL,
  p_completion_image_url TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_caller_id UUID;
  v_officer_id UUID;
  v_is_admin BOOLEAN;
  v_current_status public.complaint_status;
  v_assigned_officer_id UUID;
  v_is_valid_transition BOOLEAN := FALSE;
  v_stage_title TEXT;
BEGIN
  -- Authenticate caller
  v_caller_id := auth.uid();
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required.' USING ERRCODE = '42501';
  END IF;

  v_is_admin := public.is_admin();
  v_officer_id := public.get_current_officer_id();

  -- Lock row and fetch current status
  SELECT status, assigned_officer_id
  INTO v_current_status, v_assigned_officer_id
  FROM public.complaints
  WHERE id = p_complaint_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Complaint with ID % not found.', p_complaint_id;
  END IF;

  -- Validate caller authority: only admin or assigned officer can change status
  IF NOT v_is_admin THEN
    IF v_officer_id IS NULL OR v_assigned_officer_id IS NULL OR v_officer_id <> v_assigned_officer_id THEN
      RAISE EXCEPTION 'Unauthorized: Caller is not the officer assigned to this complaint.' USING ERRCODE = '42501';
    END IF;
  END IF;

  -- Validate permitted transition
  IF (v_current_status = 'submitted'::public.complaint_status AND p_new_status IN ('under_review'::public.complaint_status, 'rejected'::public.complaint_status)) THEN
    v_is_valid_transition := TRUE;
  ELSIF (v_current_status = 'under_review'::public.complaint_status AND p_new_status IN ('in_progress'::public.complaint_status, 'rejected'::public.complaint_status)) THEN
    v_is_valid_transition := TRUE;
  ELSIF (v_current_status = 'in_progress'::public.complaint_status AND p_new_status IN ('resolved'::public.complaint_status, 'rejected'::public.complaint_status)) THEN
    v_is_valid_transition := TRUE;
  END IF;

  IF NOT v_is_valid_transition THEN
    RAISE EXCEPTION 'Illegal status transition from % to %.', v_current_status, p_new_status;
  END IF;

  -- Derive canonical history title from target status
  v_stage_title := CASE p_new_status
    WHEN 'under_review'::public.complaint_status THEN 'Under Municipal Review'
    WHEN 'in_progress'::public.complaint_status THEN 'Remediation In Progress'
    WHEN 'resolved'::public.complaint_status THEN 'Issue Resolved'
    WHEN 'rejected'::public.complaint_status THEN 'Report Rejected'
    ELSE 'Status Updated'
  END;

  -- 1. Update complaint status and optional completion image atomically
  UPDATE public.complaints
  SET status = p_new_status,
      completion_image_url = CASE
        WHEN p_new_status = 'resolved'::public.complaint_status AND p_completion_image_url IS NOT NULL THEN p_completion_image_url
        ELSE completion_image_url
      END,
      updated_at = pg_catalog.now()
  WHERE id = p_complaint_id;

  -- 2. Insert audit history event atomically
  INSERT INTO public.complaint_status_history (
    complaint_id,
    status,
    title,
    notes,
    actor_id,
    created_at
  ) VALUES (
    p_complaint_id,
    p_new_status,
    v_stage_title,
    p_notes,
    v_caller_id,
    pg_catalog.now()
  );
END;
$$;

ALTER FUNCTION public.transition_complaint_status(UUID, public.complaint_status, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.transition_complaint_status(UUID, public.complaint_status, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.transition_complaint_status(UUID, public.complaint_status, TEXT, TEXT) TO authenticated;

-- ------------------------------------------------------------------------------
-- 6. Database Triggers & Guard Functions
-- ------------------------------------------------------------------------------

-- Trigger Function: Automatic Profile Creation on Signup (Idempotent)
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.profiles (
    id,
    full_name,
    phone_number,
    ward,
    role,
    civic_points,
    badge_level
  ) VALUES (
    NEW.id,
    COALESCE(NEW.raw_user_meta_data->>'full_name', 'Citizen User'),
    NEW.raw_user_meta_data->>'phone_number',
    COALESCE(NEW.raw_user_meta_data->>'ward', 'Unassigned Ward'),
    'citizen'::public.user_role,
    0,
    'Civic Starter'
  )
  ON CONFLICT (id) DO NOTHING;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.handle_new_user() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- Trigger Function: Profile Privilege Modification Guard
CREATE OR REPLACE FUNCTION public.guard_profile_updates()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF (NEW.role IS DISTINCT FROM OLD.role) OR
     (NEW.civic_points IS DISTINCT FROM OLD.civic_points) OR
     (NEW.badge_level IS DISTINCT FROM OLD.badge_level) THEN
    IF auth.role() IS DISTINCT FROM 'service_role' AND session_user NOT IN ('postgres', 'supabase_admin') THEN
      RAISE EXCEPTION 'Modifications to role, points, or badges require authorized backend service credentials.' USING ERRCODE = '42501';
    END IF;
  END IF;

  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.guard_profile_updates() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_profile_updates() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_profile_updates ON public.profiles;
CREATE TRIGGER trg_guard_profile_updates
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.guard_profile_updates();

-- Trigger Function: Complaint Pre-Insert (Always generates complaint_number internally)
CREATE OR REPLACE FUNCTION public.handle_new_complaint_pre_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  NEW.complaint_number := public.generate_complaint_number();
  NEW.status := 'submitted'::public.complaint_status;
  NEW.created_at := pg_catalog.now();
  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.handle_new_complaint_pre_insert() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.handle_new_complaint_pre_insert() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_new_complaint_pre_insert ON public.complaints;
CREATE TRIGGER trg_new_complaint_pre_insert
  BEFORE INSERT ON public.complaints
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_complaint_pre_insert();

-- Trigger Function: Complaint Post-Insert (Initial Audit Event)
CREATE OR REPLACE FUNCTION public.handle_new_complaint_post_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.complaint_status_history (
    complaint_id,
    status,
    title,
    notes,
    actor_id,
    created_at
  ) VALUES (
    NEW.id,
    'submitted'::public.complaint_status,
    'Report Registered',
    'Grievance logged with photographic evidence by citizen.',
    NEW.citizen_id,
    NEW.created_at
  );
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.handle_new_complaint_post_insert() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.handle_new_complaint_post_insert() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_new_complaint_post_insert ON public.complaints;
CREATE TRIGGER trg_new_complaint_post_insert
  AFTER INSERT ON public.complaints
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_complaint_post_insert();

-- Trigger Function: Complaint Metadata Immutability Guard
CREATE OR REPLACE FUNCTION public.guard_direct_complaint_status_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  -- Prevent modification of immutable fields
  IF (NEW.citizen_id IS DISTINCT FROM OLD.citizen_id) OR
     (NEW.complaint_number IS DISTINCT FROM OLD.complaint_number) OR
     (NEW.created_at IS DISTINCT FROM OLD.created_at) THEN
    RAISE EXCEPTION 'Core complaint metadata (citizen_id, complaint_number, created_at) cannot be mutated.';
  END IF;

  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.guard_direct_complaint_status_update() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_direct_complaint_status_update() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_complaint_status_update ON public.complaints;
CREATE TRIGGER trg_guard_complaint_status_update
  BEFORE UPDATE ON public.complaints
  FOR EACH ROW EXECUTE FUNCTION public.guard_direct_complaint_status_update();

-- Trigger Function: Immutable History Blocker (No UPDATE or DELETE allowed for any user)
CREATE OR REPLACE FUNCTION public.guard_immutable_history()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Complaint audit history records are strictly immutable and cannot be updated or deleted by any user.' USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_history() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_history() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_immutable_history ON public.complaint_status_history;
CREATE TRIGGER trg_guard_immutable_history
  BEFORE UPDATE OR DELETE ON public.complaint_status_history
  FOR EACH ROW EXECUTE FUNCTION public.guard_immutable_history();

-- Trigger Function: Truncate History Blocker
CREATE OR REPLACE FUNCTION public.guard_immutable_history_truncate()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Complaint audit history records are strictly immutable and truncating is prohibited.' USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_history_truncate() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_history_truncate() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_immutable_history_truncate ON public.complaint_status_history;
CREATE TRIGGER trg_guard_immutable_history_truncate
  BEFORE TRUNCATE ON public.complaint_status_history
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_immutable_history_truncate();

-- ------------------------------------------------------------------------------
-- 7. Sanitized Security Views (Standard Definier Views + Security Barrier)
-- Owned by postgres; exposes safe projections without leaking base table rows.
-- Note: public_profiles is deferred as public community leaderboards belong to a later phase.
-- ------------------------------------------------------------------------------

-- Public Officers View (Sanitized public view; profile_id auth UUID is omitted)
CREATE OR REPLACE VIEW public.public_officers
WITH (security_barrier = TRUE) AS
  SELECT
    o.id,
    o.department_id,
    d.name AS department_name,
    o.official_name,
    o.designation,
    o.assigned_ward
  FROM public.officers o
  JOIN public.departments d ON o.department_id = d.id
  WHERE o.is_active = TRUE;

ALTER VIEW public.public_officers OWNER TO postgres;

-- Public Complaints View (Sanitized view; raw citizen titles and unverified ward text are protected)
-- Note: Direct publication of citizen titles and raw ward strings is deferred until formal moderation and municipal ward reference tables are introduced.
CREATE OR REPLACE VIEW public.public_complaints
WITH (security_barrier = TRUE) AS
  SELECT
    c.id,
    c.complaint_number,
    CASE
      WHEN c.status = 'submitted'::public.complaint_status THEN 'Grievance Under Review'
      WHEN c.status = 'rejected'::public.complaint_status THEN 'Report Rejected / Closed'
      WHEN c.category = 'potholes' THEN 'Civic Issue: Potholes & Damaged Roads'
      WHEN c.category = 'garbage' THEN 'Civic Issue: Garbage & Waste'
      WHEN c.category = 'streetlights' THEN 'Civic Issue: Broken Streetlights'
      WHEN c.category = 'water_leakage' THEN 'Civic Issue: Water Supply & Leakage'
      WHEN c.category = 'drainage' THEN 'Civic Issue: Drainage & Sewage'
      WHEN c.category = 'public_infrastructure' THEN 'Civic Issue: Public Infrastructure'
      ELSE 'Civic Issue: General Municipal Grievance'
    END AS title,
    CASE
      WHEN c.category IN ('potholes', 'garbage', 'streetlights', 'water_leakage', 'drainage', 'public_infrastructure') THEN c.category
      ELSE 'unclassified'
    END AS category,
    NULL::VARCHAR(100) AS ward,
    c.status,
    c.priority,
    d.name AS department_name,
    o.official_name AS officer_name,
    o.designation AS officer_designation,
    c.created_at,
    c.sla_deadline
  FROM public.complaints c
  LEFT JOIN public.departments d ON c.department_id = d.id
  LEFT JOIN public.officers o ON c.assigned_officer_id = o.id;

ALTER VIEW public.public_complaints OWNER TO postgres;

-- Public Complaint History View (Exposes canonical stage titles; notes and actor_id are omitted)
CREATE OR REPLACE VIEW public.public_complaint_history
WITH (security_barrier = TRUE) AS
  SELECT
    h.id,
    h.complaint_id,
    h.status,
    CASE h.status
      WHEN 'submitted'::public.complaint_status THEN 'Report Registered'
      WHEN 'under_review'::public.complaint_status THEN 'Under Municipal Review'
      WHEN 'in_progress'::public.complaint_status THEN 'Remediation In Progress'
      WHEN 'resolved'::public.complaint_status THEN 'Issue Resolved'
      WHEN 'rejected'::public.complaint_status THEN 'Report Rejected'
      ELSE 'Status Updated'
    END AS stage_title,
    h.created_at
  FROM public.complaint_status_history h;

ALTER VIEW public.public_complaint_history OWNER TO postgres;

-- ------------------------------------------------------------------------------
-- 8. Row Level Security & Policies
-- ------------------------------------------------------------------------------

-- Enable RLS across all base tables
ALTER TABLE public.departments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.officers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaint_yearly_counters ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaints ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaint_status_history ENABLE ROW LEVEL SECURITY;

-- 8.1 Departments Policies
DROP POLICY IF EXISTS "Public can view departments" ON public.departments;
CREATE POLICY "Public can view departments" ON public.departments
  FOR SELECT TO PUBLIC USING (TRUE);

DROP POLICY IF EXISTS "Admins can manage departments" ON public.departments;
CREATE POLICY "Admins can manage departments" ON public.departments
  FOR ALL TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());

-- 8.2 Profiles Policies
DROP POLICY IF EXISTS "Users can view their own profile" ON public.profiles;
CREATE POLICY "Users can view their own profile" ON public.profiles
  FOR SELECT TO authenticated USING (auth.uid() = id OR public.is_admin());

DROP POLICY IF EXISTS "Users can update their own profile details" ON public.profiles;
CREATE POLICY "Users can update their own profile details" ON public.profiles
  FOR UPDATE TO authenticated USING (auth.uid() = id OR public.is_admin()) WITH CHECK (auth.uid() = id OR public.is_admin());

-- 8.3 Officers Policies
-- Base table restricted to admins and the officer themselves; public & ordinary citizens read public_officers view
DROP POLICY IF EXISTS "Officers and admins can view officers table" ON public.officers;
CREATE POLICY "Officers and admins can view officers table" ON public.officers
  FOR SELECT TO authenticated USING (profile_id = auth.uid() OR public.is_admin());

DROP POLICY IF EXISTS "Admins can manage officers" ON public.officers;
CREATE POLICY "Admins can manage officers" ON public.officers
  FOR ALL TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());

-- 8.4 Complaints Policies (No DELETE policy exists for any role; deletion is prohibited)
DROP POLICY IF EXISTS "Complaints readable by owner, assigned officer, or admin" ON public.complaints;
CREATE POLICY "Complaints readable by owner, assigned officer, or admin" ON public.complaints
  FOR SELECT TO authenticated
  USING (
    citizen_id = auth.uid() OR
    assigned_officer_id = public.get_current_officer_id() OR
    public.is_admin()
  );

DROP POLICY IF EXISTS "Citizens can insert complaints" ON public.complaints;
CREATE POLICY "Citizens can insert complaints" ON public.complaints
  FOR INSERT TO authenticated
  WITH CHECK (
    citizen_id = auth.uid() AND
    EXISTS (
      SELECT 1 FROM public.profiles
      WHERE id = auth.uid() AND role = 'citizen'::public.user_role
    )
  );

DROP POLICY IF EXISTS "Admins can update complaints" ON public.complaints;
CREATE POLICY "Admins can update complaints" ON public.complaints
  FOR UPDATE TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

-- 8.5 Complaint Status History Policies (No UPDATE/DELETE policy exists)
DROP POLICY IF EXISTS "History readable by complaint owner, assigned officer, or admin" ON public.complaint_status_history;
CREATE POLICY "History readable by complaint owner, assigned officer, or admin" ON public.complaint_status_history
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.complaints c
      WHERE c.id = complaint_status_history.complaint_id
      AND (
        c.citizen_id = auth.uid() OR
        c.assigned_officer_id = public.get_current_officer_id() OR
        public.is_admin()
      )
    )
  );

-- ------------------------------------------------------------------------------
-- 9. Explicit Base Table Privileges & View Access
-- ------------------------------------------------------------------------------

-- Comprehensive baseline revocation across all base tables
REVOKE ALL ON TABLE public.departments FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.profiles FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.officers FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.complaints FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.complaint_status_history FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.complaint_yearly_counters FROM PUBLIC, anon, authenticated;

-- Table privileges for departments and officers (Governed by admin RLS policies)
GRANT SELECT ON TABLE public.departments TO anon, authenticated;
GRANT INSERT, UPDATE, DELETE ON TABLE public.departments TO authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.officers TO authenticated;

-- Minimal explicit table privileges for authenticated users on core complaints
GRANT SELECT ON TABLE public.complaints TO authenticated;
GRANT INSERT (
  citizen_id,
  title,
  category,
  description,
  location,
  ward,
  latitude,
  longitude,
  image_url
) ON TABLE public.complaints TO authenticated;

GRANT SELECT ON TABLE public.complaint_status_history TO authenticated;
GRANT SELECT ON TABLE public.profiles TO authenticated;

-- Column-level update grants: citizens can only update non-privileged profile columns
GRANT UPDATE (full_name, phone_number, ward) ON TABLE public.profiles TO authenticated;

-- Column-level update grants on complaints: status, complaint_number, citizen_id are explicitly excluded
GRANT UPDATE (title, description, location, ward, latitude, longitude, priority, department_id, assigned_officer_id, image_url, completion_image_url, sla_deadline) ON TABLE public.complaints TO authenticated;

-- Public sanitized views: accessible to both anonymous visitors and authenticated users
GRANT SELECT ON public.public_officers TO anon, authenticated;
GRANT SELECT ON public.public_complaints TO anon, authenticated;
GRANT SELECT ON public.public_complaint_history TO anon, authenticated;

-- ------------------------------------------------------------------------------
-- 10. Seed Data: Default Municipal Departments
-- ------------------------------------------------------------------------------
INSERT INTO public.departments (name, code, default_sla_hours, contact_email)
VALUES
  ('Roads & Infrastructure Department', 'roads_infrastructure', 48, 'roads@reportly.urban'),
  ('Solid Waste Management', 'solid_waste', 24, 'waste@reportly.urban'),
  ('Electrical & Lighting Board', 'electrical_lighting', 36, 'lighting@reportly.urban'),
  ('Water Supply & Sewerage Board', 'water_sewerage', 18, 'water@reportly.urban'),
  ('Stormwater & Drainage Division', 'stormwater_drainage', 24, 'drainage@reportly.urban'),
  ('Public Works Department (PWD)', 'pwd_infrastructure', 72, 'pwd@reportly.urban')
ON CONFLICT (code) DO NOTHING;
$install$;
END;
$stage$;

-- Retry-safe citizen submissions
DO $stage$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
             WHERE conrelid = to_regclass('public.complaints') AND conname = 'uq_complaints_idempotency_key') THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- ---------------------------------------------------------------------------
-- Step 1: Pre-Execution Guard via pg_catalog.pg_trigger
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_expected_state CHAR;
  v_unexpected_triggers TEXT;
BEGIN
  -- Verify expected trigger exists and check its exact enabled state
  SELECT tgenabled
    INTO v_expected_state
    FROM pg_catalog.pg_trigger
   WHERE tgrelid = 'public.complaints'::regclass
     AND tgname = 'trg_guard_complaint_status_update'
     AND NOT tgisinternal;

  IF v_expected_state IS NULL THEN
    RAISE EXCEPTION 'Migration aborted: Expected UPDATE trigger trg_guard_complaint_status_update not found on public.complaints';
  ELSIF v_expected_state <> 'O' THEN
    RAISE EXCEPTION 'Migration aborted: Expected trigger trg_guard_complaint_status_update is not in normal enabled state (tgenabled: %)', v_expected_state;
  END IF;

  -- Verify no unexpected enabled UPDATE triggers exist on public.complaints (bit 16 = UPDATE)
  SELECT string_agg(tgname, ', ')
    INTO v_unexpected_triggers
    FROM pg_catalog.pg_trigger
   WHERE tgrelid = 'public.complaints'::regclass
     AND tgname <> 'trg_guard_complaint_status_update'
     AND (tgtype::int & 16) <> 0
     AND tgenabled <> 'D'
     AND NOT tgisinternal;

  IF v_unexpected_triggers IS NOT NULL THEN
    RAISE EXCEPTION 'Migration aborted: Unexpected enabled UPDATE trigger(s) found on public.complaints: %', v_unexpected_triggers;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- Step 2: Add nullable idempotency_key column with DEFAULT gen_random_uuid()
-- ---------------------------------------------------------------------------
ALTER TABLE public.complaints
  ADD COLUMN IF NOT EXISTS idempotency_key UUID DEFAULT gen_random_uuid();

-- ---------------------------------------------------------------------------
-- Step 3: Create UNIQUE constraint
-- ---------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
      FROM information_schema.table_constraints
     WHERE table_schema = 'public'
       AND table_name = 'complaints'
       AND constraint_name = 'uq_complaints_idempotency_key'
  ) THEN
    ALTER TABLE public.complaints
      ADD CONSTRAINT uq_complaints_idempotency_key UNIQUE (idempotency_key);
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- Step 4: Grant INSERT on the new column to the authenticated role
-- ---------------------------------------------------------------------------
GRANT INSERT (idempotency_key) ON TABLE public.complaints TO authenticated;

-- ---------------------------------------------------------------------------
-- Step 5: Backfill existing rows with unique UUIDs
-- Disables trg_guard_complaint_status_update to protect updated_at timestamps.
-- ---------------------------------------------------------------------------
ALTER TABLE public.complaints DISABLE TRIGGER trg_guard_complaint_status_update;

UPDATE public.complaints
   SET idempotency_key = gen_random_uuid()
 WHERE idempotency_key IS NULL;

ALTER TABLE public.complaints ENABLE TRIGGER trg_guard_complaint_status_update;

-- ---------------------------------------------------------------------------
-- Step 6: Explicitly set DEFAULT gen_random_uuid() and enforce NOT NULL
-- ---------------------------------------------------------------------------
ALTER TABLE public.complaints
  ALTER COLUMN idempotency_key SET DEFAULT gen_random_uuid();

ALTER TABLE public.complaints
  ALTER COLUMN idempotency_key SET NOT NULL;

-- ---------------------------------------------------------------------------
-- Step 7: Exact 10-Column Privilege Assertion
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_table_insert_count INT;
  v_granted_cols TEXT[];
  v_expected_cols TEXT[] := ARRAY[
    'category',
    'citizen_id',
    'description',
    'idempotency_key',
    'image_url',
    'latitude',
    'location',
    'longitude',
    'title',
    'ward'
  ];
BEGIN
  -- Verify NO table-level INSERT grant exists for authenticated
  SELECT COUNT(*)
    INTO v_table_insert_count
    FROM information_schema.table_privileges
   WHERE table_schema = 'public'
     AND table_name = 'complaints'
     AND grantee = 'authenticated'
     AND privilege_type = 'INSERT';

  IF v_table_insert_count > 0 THEN
    RAISE EXCEPTION 'Security assertion failed: Table-level INSERT privilege detected for authenticated on public.complaints';
  END IF;

  -- Verify EXACT array of permitted INSERT columns
  SELECT ARRAY_AGG(column_name ORDER BY column_name)
    INTO v_granted_cols
    FROM information_schema.column_privileges
   WHERE table_schema = 'public'
     AND table_name = 'complaints'
     AND grantee = 'authenticated'
     AND privilege_type = 'INSERT';

  IF v_granted_cols IS DISTINCT FROM v_expected_cols THEN
    RAISE EXCEPTION 'Security assertion failed: Permitted INSERT columns mismatch. Expected %, found %', v_expected_cols, v_granted_cols;
  END IF;
END $$;
$install$;
END;
$stage$;

-- Private evidence storage
DO $stage$
BEGIN
  IF to_regprocedure('public.is_citizen()') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
CREATE OR REPLACE FUNCTION public.is_citizen()
RETURNS BOOLEAN
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = auth.uid() AND role = 'citizen'::public.user_role
  );
$$;

ALTER FUNCTION public.is_citizen() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.is_citizen() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_citizen() TO authenticated;

-- 2. Create complaint-images private bucket if not exists
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
    'complaint-images',
    'complaint-images',
    false,
    8388608, -- 8MB
    ARRAY['image/jpeg', 'image/png', 'image/webp']
)
ON CONFLICT (id) DO UPDATE SET
    public = false,
    file_size_limit = 8388608,
    allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp'];

-- 3. Storage RLS Policies on storage.objects

-- Citizen INSERT Policy:
-- Authenticated citizen can ONLY upload into their own folder: <auth.uid>/*
-- Requires authoritative 'citizen' database role via public.is_citizen()
DROP POLICY IF EXISTS "Citizens can upload complaint images to own folder" ON storage.objects;
CREATE POLICY "Citizens can upload complaint images to own folder"
ON storage.objects
FOR INSERT
TO authenticated
WITH CHECK (
    bucket_id = 'complaint-images'
    AND (storage.foldername(name))[1] = auth.uid()::text
    AND public.is_citizen()
);

-- Citizen SELECT Policy:
-- Authenticated citizens can view only images within their own folder: <auth.uid>/*
DROP POLICY IF EXISTS "Citizens can view own uploaded images" ON storage.objects;
CREATE POLICY "Citizens can view own uploaded images"
ON storage.objects
FOR SELECT
TO authenticated
USING (
    bucket_id = 'complaint-images'
    AND (storage.foldername(name))[1] = auth.uid()::text
);

-- Admin SELECT Policy:
-- Municipal Admins can view any complaint image across the platform
DROP POLICY IF EXISTS "Admins can view all complaint images" ON storage.objects;
CREATE POLICY "Admins can view all complaint images"
ON storage.objects
FOR SELECT
TO authenticated
USING (
    bucket_id = 'complaint-images'
    AND public.is_admin()
);

-- Officer SELECT Policy:
-- Officers can view images ONLY if the corresponding complaint is assigned to their active officer record
DROP POLICY IF EXISTS "Officers can view assigned complaint images" ON storage.objects;
CREATE POLICY "Officers can view assigned complaint images"
ON storage.objects
FOR SELECT
TO authenticated
USING (
    bucket_id = 'complaint-images'
    AND EXISTS (
        SELECT 1
        FROM public.complaints c
        WHERE c.image_url = storage.objects.name
          AND c.assigned_officer_id = public.get_current_officer_id()
    )
);

-- Note on Immutability:
-- No UPDATE or DELETE policies are defined on storage.objects.
-- This ensures civic evidence cannot be modified or purged by any user.
$install$;
END;
$stage$;

-- Officer and administrator authorization
DO $stage$
BEGIN
  IF to_regclass('public.admin_promotion_audit') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Exhaustive Precondition Checks
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing_cols TEXT;
  v_missing_roles TEXT;
BEGIN
  -- 1.1 Verify required tables exist
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'complaints'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.complaints does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'officers'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.officers does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'departments'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.departments does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'complaint_status_history'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.complaint_status_history does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'profiles'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.profiles does not exist.';
  END IF;

  -- 1.2 Verify required functions exist
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname = 'is_admin' AND n.nspname = 'public'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Helper function public.is_admin() does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname = 'get_current_officer_id' AND n.nspname = 'public'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Helper function public.get_current_officer_id() does not exist.';
  END IF;

  -- 1.3 Verify required table columns exist
  SELECT string_agg(col, ', ')
    INTO v_missing_cols
    FROM (
      SELECT 'officers.profile_id' AS col WHERE NOT EXISTS (
        SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'officers' AND column_name = 'profile_id'
      )
      UNION ALL
      SELECT 'officers.is_active' WHERE NOT EXISTS (
        SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'officers' AND column_name = 'is_active'
      )
      UNION ALL
      SELECT 'officers.department_id' WHERE NOT EXISTS (
        SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'officers' AND column_name = 'department_id'
      )
      UNION ALL
      SELECT 'complaints.department_id' WHERE NOT EXISTS (
        SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'department_id'
      )
      UNION ALL
      SELECT 'complaints.assigned_officer_id' WHERE NOT EXISTS (
        SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'assigned_officer_id'
      )
      UNION ALL
      SELECT 'complaints.citizen_id' WHERE NOT EXISTS (
        SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'citizen_id'
      )
      UNION ALL
      SELECT 'profiles.updated_at' WHERE NOT EXISTS (
        SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'profiles' AND column_name = 'updated_at'
      )
    ) req;

  IF v_missing_cols IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Missing required column(s): %', v_missing_cols;
  END IF;

  -- 1.4 Verify public.user_role enum exists and contains all required values
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
    WHERE t.typname = 'user_role' AND n.nspname = 'public'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Type public.user_role does not exist.';
  END IF;

  SELECT string_agg(val, ', ')
    INTO v_missing_roles
    FROM (
      SELECT 'citizen' AS val WHERE NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_enum e
        JOIN pg_catalog.pg_type t ON t.oid = e.enumtypid
        JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
        WHERE t.typname = 'user_role' AND n.nspname = 'public' AND e.enumlabel = 'citizen'
      )
      UNION ALL
      SELECT 'officer' WHERE NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_enum e
        JOIN pg_catalog.pg_type t ON t.oid = e.enumtypid
        JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
        WHERE t.typname = 'user_role' AND n.nspname = 'public' AND e.enumlabel = 'officer'
      )
      UNION ALL
      SELECT 'admin' WHERE NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_enum e
        JOIN pg_catalog.pg_type t ON t.oid = e.enumtypid
        JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
        WHERE t.typname = 'user_role' AND n.nspname = 'public' AND e.enumlabel = 'admin'
      )
    ) req_roles;

  IF v_missing_roles IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed: public.user_role enum missing required label(s): %', v_missing_roles;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Helper Function: Get Active Officer's Municipal Department ID
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_current_officer_department_id()
RETURNS UUID
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT department_id
  FROM public.officers
  WHERE profile_id = auth.uid()
    AND is_active = TRUE
  LIMIT 1;
$$;

ALTER FUNCTION public.get_current_officer_department_id() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_current_officer_department_id() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_current_officer_department_id() TO authenticated;

COMMENT ON FUNCTION public.get_current_officer_department_id() IS
  'Returns the department_id of the currently authenticated active officer. Used for departmental queue RLS.';

-- -----------------------------------------------------------------------------
-- 3. Departmental Indexes (Avoids Duplicating Existing Indexes)
-- -----------------------------------------------------------------------------
-- Existing indexes idx_complaints_citizen and idx_complaint_history_complaint
-- are preserved without creating redundant index definitions.
CREATE INDEX IF NOT EXISTS idx_complaints_department
  ON public.complaints(department_id);

CREATE INDEX IF NOT EXISTS idx_complaints_assigned_officer
  ON public.complaints(assigned_officer_id);

-- -----------------------------------------------------------------------------
-- 4. Update Complaints SELECT Policy (Department-level visibility)
-- -----------------------------------------------------------------------------
-- Drop prior complaint SELECT policies to prevent unintended OR-composition
DROP POLICY IF EXISTS "Complaints readable by owner, assigned officer, or admin" ON public.complaints;
DROP POLICY IF EXISTS "Complaints readable by owner, department officer, or admin" ON public.complaints;

-- Wraps stable functions in scalar subqueries (SELECT ...) to prevent per-row re-evaluation
CREATE POLICY "Complaints readable by owner, department officer, or admin" ON public.complaints
  FOR SELECT TO authenticated
  USING (
    citizen_id = (SELECT auth.uid()) OR
    (department_id IS NOT NULL AND department_id = (SELECT public.get_current_officer_department_id())) OR
    assigned_officer_id = (SELECT public.get_current_officer_id()) OR
    (SELECT public.is_admin())
  );

COMMENT ON POLICY "Complaints readable by owner, department officer, or admin" ON public.complaints IS
  'Citizens see own complaints; officers see their department queue or direct assignments; admins see all.';

-- -----------------------------------------------------------------------------
-- 5. Update Complaint Status History SELECT Policy (Department-level audit visibility)
-- -----------------------------------------------------------------------------
DROP POLICY IF EXISTS "History readable by complaint owner, assigned officer, or admin" ON public.complaint_status_history;
DROP POLICY IF EXISTS "History readable by complaint owner, department officer, or admin" ON public.complaint_status_history;

CREATE POLICY "History readable by complaint owner, department officer, or admin" ON public.complaint_status_history
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.complaints c
      WHERE c.id = complaint_status_history.complaint_id
      AND (
        c.citizen_id = (SELECT auth.uid()) OR
        (c.department_id IS NOT NULL AND c.department_id = (SELECT public.get_current_officer_department_id())) OR
        c.assigned_officer_id = (SELECT public.get_current_officer_id()) OR
        (SELECT public.is_admin())
      )
    )
  );

COMMENT ON POLICY "History readable by complaint owner, department officer, or admin" ON public.complaint_status_history IS
  'Allows history access to the complaint owner, departmental officers, and administrators.';

-- -----------------------------------------------------------------------------
-- 6. Append-Only Administrator Promotion Audit Table
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.admin_promotion_audit (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  target_user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  promoted_by_actor TEXT NOT NULL,
  promoted_by_role TEXT NOT NULL,
  action TEXT NOT NULL DEFAULT 'PROMOTE_TO_MUNICIPAL_ADMIN',
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

ALTER TABLE public.admin_promotion_audit ENABLE ROW LEVEL SECURITY;

-- Revoke all table-level write operations from all client roles
REVOKE ALL ON TABLE public.admin_promotion_audit FROM PUBLIC, anon, authenticated;

-- Grant SELECT to authenticated callers so PostgREST can evaluate RLS
-- (Non-admins receive 0 rows from RLS policy; write privileges remain strictly revoked)
GRANT SELECT ON TABLE public.admin_promotion_audit TO authenticated;

-- Allow administrators to view promotion history; non-admins see 0 rows
DROP POLICY IF EXISTS "Admins can view promotion audit" ON public.admin_promotion_audit;
CREATE POLICY "Admins can view promotion audit" ON public.admin_promotion_audit
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));

-- Enforce strict immutability: block UPDATE, DELETE, and TRUNCATE even for postgres
CREATE OR REPLACE FUNCTION public.guard_immutable_admin_audit()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Admin promotion audit records are strictly immutable and cannot be updated or deleted by any user.' USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_admin_audit() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_admin_audit() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_immutable_admin_audit ON public.admin_promotion_audit;
CREATE TRIGGER trg_guard_immutable_admin_audit
  BEFORE UPDATE OR DELETE ON public.admin_promotion_audit
  FOR EACH ROW EXECUTE FUNCTION public.guard_immutable_admin_audit();

CREATE OR REPLACE FUNCTION public.guard_immutable_admin_audit_truncate()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Admin promotion audit records are strictly immutable and truncating is prohibited.' USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_admin_audit_truncate() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_admin_audit_truncate() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_immutable_admin_audit_truncate ON public.admin_promotion_audit;
CREATE TRIGGER trg_guard_immutable_admin_audit_truncate
  BEFORE TRUNCATE ON public.admin_promotion_audit
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_immutable_admin_audit_truncate();

-- -----------------------------------------------------------------------------
-- 7. Hardened Administrator Provisioning Procedure
-- -----------------------------------------------------------------------------
-- Secure stored procedure callable ONLY by service_role, postgres, or database owner.
-- Never callable by anonymous visitors or ordinary authenticated users.
CREATE OR REPLACE PROCEDURE public.provision_admin_user(p_user_email TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_jwt_role TEXT;
  v_target_user_id UUID;
  v_target_profile_id UUID;
  v_actor_identity TEXT;
  v_actor_role TEXT;
  v_row_count INT;
BEGIN
  -- 7.1 Authoritative caller authorization: Inspect JWT claims or session_user
  BEGIN
    v_jwt_role := pg_catalog.current_setting('request.jwt.claims', true)::jsonb ->> 'role';
  EXCEPTION WHEN OTHERS THEN
    v_jwt_role := NULL;
  END;

  IF (v_jwt_role IS DISTINCT FROM 'service_role') AND (session_user NOT IN ('postgres', 'supabase_admin')) THEN
    RAISE EXCEPTION 'Security Violation: Only database operators or authorized backend service roles can provision administrators.'
      USING ERRCODE = '42501';
  END IF;

  -- 7.2 Determine trusted actor identity (never caller-supplied parameters)
  IF session_user IN ('postgres', 'supabase_admin') THEN
    v_actor_identity := session_user;
    v_actor_role := session_user;
  ELSE
    v_actor_identity := COALESCE(
      pg_catalog.current_setting('request.jwt.claims', true)::jsonb ->> 'sub',
      'service_role'
    );
    v_actor_role := 'service_role';
  END IF;

  -- 7.3 Locate user by email in auth.users
  SELECT id INTO v_target_user_id
  FROM auth.users
  WHERE email = LOWER(TRIM(p_user_email));

  IF v_target_user_id IS NULL THEN
    RAISE EXCEPTION 'Provisioning Failed: Target user with email % not found in auth.users.', p_user_email
      USING ERRCODE = 'P0002';
  END IF;

  -- 7.4 Verify target profile exists in public.profiles
  SELECT id INTO v_target_profile_id
  FROM public.profiles
  WHERE id = v_target_user_id;

  IF v_target_profile_id IS NULL THEN
    RAISE EXCEPTION 'Provisioning Failed: Corresponding public.profiles record for user UUID % not found.', v_target_user_id
      USING ERRCODE = 'P0002';
  END IF;

  -- 7.5 Update profile role to admin
  UPDATE public.profiles
  SET role = 'admin'::public.user_role,
      updated_at = pg_catalog.now()
  WHERE id = v_target_user_id;

  GET DIAGNOSTICS v_row_count = ROW_COUNT;
  IF v_row_count = 0 THEN
    RAISE EXCEPTION 'Provisioning Failed: Zero rows updated in public.profiles for user UUID %.', v_target_user_id
      USING ERRCODE = 'P0001';
  END IF;

  -- 7.6 Record audit entry atomically in the same transaction
  INSERT INTO public.admin_promotion_audit (
    target_user_id,
    promoted_by_actor,
    promoted_by_role,
    action,
    created_at
  ) VALUES (
    v_target_user_id,
    v_actor_identity,
    v_actor_role,
    'PROMOTE_TO_MUNICIPAL_ADMIN',
    pg_catalog.now()
  );

  RAISE NOTICE 'Success: User % (UUID: %) successfully promoted to municipal admin by % (%).',
    p_user_email, v_target_user_id, v_actor_identity, v_actor_role;
END;
$$;

ALTER PROCEDURE public.provision_admin_user(TEXT) OWNER TO postgres;
REVOKE ALL ON PROCEDURE public.provision_admin_user(TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON PROCEDURE public.provision_admin_user(TEXT) TO postgres, service_role;

-- -----------------------------------------------------------------------------
-- 8. Post-Migration Verification Assertions
-- -----------------------------------------------------------------------------
DO $$
BEGIN
  -- 8.1 Verify officer department helper function is present
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname = 'get_current_officer_department_id' AND n.nspname = 'public'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Function public.get_current_officer_department_id() was not created.';
  END IF;

  -- 8.2 Verify department-scoped complaints SELECT policy exists
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_policy
    WHERE polname = 'Complaints readable by owner, department officer, or admin'
      AND polrelid = 'public.complaints'::regclass
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Policy "Complaints readable by owner, department officer, or admin" missing.';
  END IF;

  -- 8.3 Verify department-scoped complaint history SELECT policy exists with exact name
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_policy
    WHERE polname = 'History readable by complaint owner, department officer, or admin'
      AND polrelid = 'public.complaint_status_history'::regclass
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Exact policy "History readable by complaint owner, department officer, or admin" missing.';
  END IF;

  -- 8.4 Verify departmental indexes exist
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_indexes
    WHERE schemaname = 'public' AND tablename = 'complaints' AND indexname = 'idx_complaints_department'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Index public.idx_complaints_department missing.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_indexes
    WHERE schemaname = 'public' AND tablename = 'complaints' AND indexname = 'idx_complaints_assigned_officer'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Index public.idx_complaints_assigned_officer missing.';
  END IF;

  -- 8.5 Verify provisioning procedure exists
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname = 'provision_admin_user' AND n.nspname = 'public'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Procedure public.provision_admin_user() was not created.';
  END IF;

  -- 8.6 Verify audit table exists
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'admin_promotion_audit'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Table public.admin_promotion_audit was not created.';
  END IF;
END $$;
$install$;
END;
$stage$;

-- Department and officer management
DO $stage$
BEGIN
  IF to_regclass('public.complaint_assignment_audit') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Precondition Checks
-- -----------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'complaints'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.complaints does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'departments'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.departments does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'officers'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.officers does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'profiles'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.profiles does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname = 'is_admin' AND n.nspname = 'public'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Helper function public.is_admin() does not exist.';
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Department Enhancements & Hard Delete Prevention
-- -----------------------------------------------------------------------------
ALTER TABLE public.departments
  ADD COLUMN IF NOT EXISTS description TEXT NULL,
  ADD COLUMN IF NOT EXISTS is_active BOOLEAN NOT NULL DEFAULT TRUE;

-- Revoke DELETE privilege on departments from all client roles
REVOKE DELETE ON TABLE public.departments FROM PUBLIC, anon, authenticated;

-- Guard trigger to block hard deletion even if executed by database operators
CREATE OR REPLACE FUNCTION public.guard_departments_no_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Municipal departments cannot be hard-deleted. Use deactivation (is_active = FALSE) instead to preserve civic history.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_departments_no_delete() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_departments_no_delete() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_departments_no_delete ON public.departments;
CREATE TRIGGER trg_guard_departments_no_delete
  BEFORE DELETE ON public.departments
  FOR EACH ROW EXECUTE FUNCTION public.guard_departments_no_delete();

-- Guard trigger preventing deactivation of departments that hold open complaints
CREATE OR REPLACE FUNCTION public.guard_department_deactivation()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_open_count INT;
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.is_active = FALSE AND OLD.is_active = TRUE THEN
    SELECT count(*) INTO v_open_count
    FROM public.complaints
    WHERE department_id = OLD.id
      AND status NOT IN ('resolved'::public.complaint_status, 'rejected'::public.complaint_status);

    IF v_open_count > 0 THEN
      RAISE EXCEPTION 'Cannot deactivate department "%" because it holds % open complaint(s). Reassign these complaints before deactivating.'
        , OLD.name, v_open_count
        USING ERRCODE = 'P0001';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.guard_department_deactivation() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_department_deactivation() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_department_deactivation ON public.departments;
CREATE TRIGGER trg_guard_department_deactivation
  BEFORE UPDATE OF is_active ON public.departments
  FOR EACH ROW EXECUTE FUNCTION public.guard_department_deactivation();

-- -----------------------------------------------------------------------------
-- 3. Profile Privilege Modification Guard Revision
-- -----------------------------------------------------------------------------
-- Allows verified municipal administrators (via link_officer_user) to promote
-- citizens to officers through the API, while admin promotions remain strictly
-- reserved for backend operators via provision_admin_user. Citizens remain 100% blocked.
CREATE OR REPLACE FUNCTION public.guard_profile_updates()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF (NEW.role IS DISTINCT FROM OLD.role) OR
     (NEW.civic_points IS DISTINCT FROM OLD.civic_points) OR
     (NEW.badge_level IS DISTINCT FROM OLD.badge_level) THEN

    -- Role transition to 'admin' is strictly reserved for database operators or backend service_role
    IF NEW.role = 'admin'::public.user_role AND OLD.role IS DISTINCT FROM 'admin'::public.user_role THEN
      IF auth.role() IS DISTINCT FROM 'service_role' AND session_user NOT IN ('postgres', 'supabase_admin') THEN
        RAISE EXCEPTION 'Promotion to admin role requires authorized service credentials.' USING ERRCODE = '42501';
      END IF;

    -- Role transitions to 'officer' or 'citizen' are permitted if caller is a verified municipal admin
    -- or has service_role or session_user in ('postgres', 'supabase_admin')
    ELSIF auth.role() IS DISTINCT FROM 'service_role'
       AND session_user NOT IN ('postgres', 'supabase_admin')
       AND NOT (SELECT public.is_admin()) THEN
      RAISE EXCEPTION 'Modifications to role, points, or badges require authorized administrative or service credentials.' USING ERRCODE = '42501';
    END IF;
  END IF;

  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.guard_profile_updates() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_profile_updates() FROM PUBLIC, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 4. Single Write Path for Assignments: Revoke Direct UPDATE on Complaints
-- -----------------------------------------------------------------------------
-- Explicitly revoke broad table UPDATE and specific column UPDATE on assignment,
-- priority, and SLA columns. Changes to department, officer, priority, and SLA
-- MUST go strictly through assign_complaint_admin.
REVOKE UPDATE ON TABLE public.complaints FROM PUBLIC, anon, authenticated;
REVOKE UPDATE (department_id, assigned_officer_id, priority, sla_deadline, image_url)
  ON TABLE public.complaints FROM PUBLIC, anon, authenticated;

GRANT UPDATE (title, description, location, ward, latitude, longitude, completion_image_url)
  ON TABLE public.complaints TO authenticated;

-- -----------------------------------------------------------------------------
-- 5. Revoke Direct Table Modifications on Officers
-- -----------------------------------------------------------------------------
-- Prohibits direct INSERT, UPDATE, DELETE on officers from client roles.
-- Officer linking and lifecycle changes MUST go through link_officer_user and update_officer_status RPCs.
REVOKE INSERT, UPDATE, DELETE ON TABLE public.officers FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.officers TO authenticated;

-- -----------------------------------------------------------------------------
-- 6. Database-Level Assignment Integrity Guard (Safe for INSERT)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_complaint_assignment_integrity()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_officer RECORD;
  v_dept_active BOOLEAN;
BEGIN
  -- 6.1 Department validity check
  IF NEW.department_id IS NOT NULL THEN
    SELECT is_active INTO v_dept_active
    FROM public.departments
    WHERE id = NEW.department_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Assignment Integrity Violation: Department % does not exist.', NEW.department_id
        USING ERRCODE = '23503';
    END IF;

    IF NOT v_dept_active THEN
      RAISE EXCEPTION 'Assignment Integrity Violation: Cannot assign complaint to inactive department %.', NEW.department_id
        USING ERRCODE = 'P0001';
    END IF;
  END IF;

  -- 6.2 Auto-clear officer assignment if department changed and officer is not reassigned
  -- Uses nested IF to strictly ensure OLD is NEVER accessed during INSERT statements
  IF TG_OP = 'UPDATE' THEN
    IF OLD.department_id IS DISTINCT FROM NEW.department_id THEN
      IF NEW.assigned_officer_id IS NOT NULL AND NEW.assigned_officer_id = OLD.assigned_officer_id THEN
        -- The officer belonged to the prior department; auto-clear unless a new officer was explicitly set
        NEW.assigned_officer_id := NULL;
      END IF;
    END IF;
  END IF;

  -- 6.3 Officer validity check
  IF NEW.assigned_officer_id IS NOT NULL THEN
    IF NEW.department_id IS NULL THEN
      RAISE EXCEPTION 'Assignment Integrity Violation: Cannot assign an officer when no department is assigned.'
        USING ERRCODE = 'P0001';
    END IF;

    SELECT id, department_id, is_active INTO v_officer
    FROM public.officers
    WHERE id = NEW.assigned_officer_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Assignment Integrity Violation: Officer % does not exist.', NEW.assigned_officer_id
        USING ERRCODE = '23503';
    END IF;

    IF NOT v_officer.is_active THEN
      RAISE EXCEPTION 'Assignment Integrity Violation: Officer % is inactive and cannot receive complaint assignments.', NEW.assigned_officer_id
        USING ERRCODE = 'P0001';
    END IF;

    IF v_officer.department_id IS DISTINCT FROM NEW.department_id THEN
      RAISE EXCEPTION 'Assignment Integrity Violation: Officer % belongs to department %, not assigned department %.',
        NEW.assigned_officer_id, v_officer.department_id, NEW.department_id
        USING ERRCODE = 'P0001';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.guard_complaint_assignment_integrity() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_complaint_assignment_integrity() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_complaint_assignment_integrity ON public.complaints;
CREATE TRIGGER trg_guard_complaint_assignment_integrity
  BEFORE INSERT OR UPDATE OF department_id, assigned_officer_id ON public.complaints
  FOR EACH ROW EXECUTE FUNCTION public.guard_complaint_assignment_integrity();

-- -----------------------------------------------------------------------------
-- 7. Append-Only Complaint Assignment Audit Table (RESTRICT Foreign Keys)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.complaint_assignment_audit (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  actor_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  prev_department_id UUID NULL REFERENCES public.departments(id) ON DELETE RESTRICT,
  new_department_id UUID NULL REFERENCES public.departments(id) ON DELETE RESTRICT,
  prev_officer_id UUID NULL REFERENCES public.officers(id) ON DELETE RESTRICT,
  new_officer_id UUID NULL REFERENCES public.officers(id) ON DELETE RESTRICT,
  prev_priority public.complaint_priority NOT NULL,
  new_priority public.complaint_priority NOT NULL,
  prev_sla_deadline TIMESTAMPTZ NULL,
  new_sla_deadline TIMESTAMPTZ NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

ALTER TABLE public.complaint_assignment_audit ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.complaint_assignment_audit FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.complaint_assignment_audit TO authenticated;

DROP POLICY IF EXISTS "Admins can view assignment audit" ON public.complaint_assignment_audit;
CREATE POLICY "Admins can view assignment audit" ON public.complaint_assignment_audit
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));

-- Strict immutability triggers (UPDATE, DELETE, TRUNCATE blocked)
CREATE OR REPLACE FUNCTION public.guard_immutable_assignment_audit()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Complaint assignment audit records are strictly immutable and cannot be modified or deleted.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_assignment_audit() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_assignment_audit() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_immutable_assignment_audit ON public.complaint_assignment_audit;
CREATE TRIGGER trg_guard_immutable_assignment_audit
  BEFORE UPDATE OR DELETE ON public.complaint_assignment_audit
  FOR EACH ROW EXECUTE FUNCTION public.guard_immutable_assignment_audit();

DROP TRIGGER IF EXISTS trg_guard_immutable_assignment_audit_truncate ON public.complaint_assignment_audit;
CREATE TRIGGER trg_guard_immutable_assignment_audit_truncate
  BEFORE TRUNCATE ON public.complaint_assignment_audit
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_immutable_assignment_audit();

CREATE INDEX IF NOT EXISTS idx_assignment_audit_complaint
  ON public.complaint_assignment_audit(complaint_id);

CREATE INDEX IF NOT EXISTS idx_assignment_audit_created
  ON public.complaint_assignment_audit(created_at DESC);

-- -----------------------------------------------------------------------------
-- 8. Officer Roster Guard & Append-Only Audit Table
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.officer_management_audit (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  officer_id UUID NOT NULL REFERENCES public.officers(id) ON DELETE RESTRICT,
  actor_id UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  action TEXT NOT NULL,
  prev_department_id UUID NULL REFERENCES public.departments(id) ON DELETE RESTRICT,
  new_department_id UUID NULL REFERENCES public.departments(id) ON DELETE RESTRICT,
  prev_is_active BOOLEAN NULL,
  new_is_active BOOLEAN NULL,
  notes TEXT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

ALTER TABLE public.officer_management_audit ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.officer_management_audit FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.officer_management_audit TO authenticated;

DROP POLICY IF EXISTS "Admins can view officer management audit" ON public.officer_management_audit;
CREATE POLICY "Admins can view officer management audit" ON public.officer_management_audit
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));

-- Strict immutability triggers for officer management audit
CREATE OR REPLACE FUNCTION public.guard_immutable_officer_audit()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Officer management audit records are strictly immutable and cannot be modified or deleted.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_officer_audit() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_officer_audit() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_immutable_officer_audit ON public.officer_management_audit;
CREATE TRIGGER trg_guard_immutable_officer_audit
  BEFORE UPDATE OR DELETE ON public.officer_management_audit
  FOR EACH ROW EXECUTE FUNCTION public.guard_immutable_officer_audit();

DROP TRIGGER IF EXISTS trg_guard_immutable_officer_audit_truncate ON public.officer_management_audit;
CREATE TRIGGER trg_guard_immutable_officer_audit_truncate
  BEFORE TRUNCATE ON public.officer_management_audit
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_immutable_officer_audit();

CREATE INDEX IF NOT EXISTS idx_officer_audit_officer
  ON public.officer_management_audit(officer_id);

CREATE INDEX IF NOT EXISTS idx_officer_audit_created
  ON public.officer_management_audit(created_at DESC);

-- Guard trigger on public.officers: blocks changing department_id or deactivating
-- while the officer holds open complaints, regardless of caller
CREATE OR REPLACE FUNCTION public.guard_officer_updates()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_open_complaints INT;
  v_dept_active BOOLEAN;
BEGIN
  -- Block department transfer or deactivation while holding open complaints
  IF (NEW.department_id IS DISTINCT FROM OLD.department_id) OR
     (NEW.is_active = FALSE AND OLD.is_active = TRUE) THEN

    SELECT count(*) INTO v_open_complaints
    FROM public.complaints
    WHERE assigned_officer_id = OLD.id
      AND status NOT IN ('resolved'::public.complaint_status, 'rejected'::public.complaint_status);

    IF v_open_complaints > 0 THEN
      RAISE EXCEPTION 'Officer Integrity Violation: Cannot transfer or deactivate officer "%" (ID: %) while they hold % open complaint(s). Reassign all complaints first.',
        OLD.official_name, OLD.id, v_open_complaints
        USING ERRCODE = 'P0001';
    END IF;
  END IF;

  -- Validate target department if changing department
  IF NEW.department_id IS DISTINCT FROM OLD.department_id THEN
    SELECT is_active INTO v_dept_active
    FROM public.departments
    WHERE id = NEW.department_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Officer Integrity Violation: Target department % does not exist.', NEW.department_id
        USING ERRCODE = '23503';
    END IF;

    IF NOT v_dept_active THEN
      RAISE EXCEPTION 'Officer Integrity Violation: Cannot transfer officer to inactive department %.', NEW.department_id
        USING ERRCODE = 'P0001';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.guard_officer_updates() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_officer_updates() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_officer_updates ON public.officers;
CREATE TRIGGER trg_guard_officer_updates
  BEFORE UPDATE ON public.officers
  FOR EACH ROW EXECUTE FUNCTION public.guard_officer_updates();

-- Audit trigger on public.officers: records department and status changes
CREATE OR REPLACE FUNCTION public.audit_officer_updates()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID;
  v_action TEXT;
BEGIN
  IF (NEW.department_id IS DISTINCT FROM OLD.department_id) OR (NEW.is_active IS DISTINCT FROM OLD.is_active) THEN
    v_actor_id := auth.uid();

    IF (NEW.department_id IS DISTINCT FROM OLD.department_id) AND (NEW.is_active IS DISTINCT FROM OLD.is_active) THEN
      v_action := 'DEPARTMENT_TRANSFER_AND_STATUS_CHANGE';
    ELSIF NEW.department_id IS DISTINCT FROM OLD.department_id THEN
      v_action := 'DEPARTMENT_TRANSFER';
    ELSE
      v_action := 'STATUS_CHANGE';
    END IF;

    INSERT INTO public.officer_management_audit (
      officer_id,
      actor_id,
      action,
      prev_department_id,
      new_department_id,
      prev_is_active,
      new_is_active,
      created_at
    ) VALUES (
      NEW.id,
      v_actor_id,
      v_action,
      OLD.department_id,
      NEW.department_id,
      OLD.is_active,
      NEW.is_active,
      pg_catalog.now()
    );
  END IF;
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.audit_officer_updates() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.audit_officer_updates() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_audit_officer_updates ON public.officers;
CREATE TRIGGER trg_audit_officer_updates
  AFTER UPDATE ON public.officers
  FOR EACH ROW EXECUTE FUNCTION public.audit_officer_updates();

-- -----------------------------------------------------------------------------
-- 9. Atomic Assignment, Priority & SLA Deadline Function
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.assign_complaint_admin(
  p_complaint_id UUID,
  p_department_id UUID,
  p_officer_id UUID,
  p_priority public.complaint_priority,
  p_sla_deadline TIMESTAMPTZ,
  p_expected_updated_at TIMESTAMPTZ
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_old RECORD;
  v_final_officer_id UUID := p_officer_id;
  v_final_priority public.complaint_priority;
  v_dept_active BOOLEAN;
  v_officer RECORD;
  v_actor_id UUID;
  v_new RECORD;
BEGIN
  -- 9.1 Check administrative privileges
  IF NOT (SELECT public.is_admin()) THEN
    RAISE EXCEPTION 'Security Violation: Only municipal administrators can assign complaints.'
      USING ERRCODE = '42501';
  END IF;

  v_actor_id := auth.uid();
  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Security Violation: Missing authenticated actor.' USING ERRCODE = '42501';
  END IF;

  -- 9.2 Validate required expected_updated_at (NOT NULL check)
  IF p_expected_updated_at IS NULL THEN
    RAISE EXCEPTION 'Concurrency Requirement: p_expected_updated_at is required and cannot be null.'
      USING ERRCODE = 'P0004';
  END IF;

  -- 9.3 Lock complaint row for update (pessimistic concurrency)
  SELECT id, department_id, assigned_officer_id, priority, sla_deadline, updated_at, status
  INTO v_old
  FROM public.complaints
  WHERE id = p_complaint_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Complaint % not found.', p_complaint_id USING ERRCODE = 'P0002';
  END IF;

  -- 9.4 Terminal state check: reject assignment changes on resolved or rejected complaints
  IF v_old.status IN ('resolved'::public.complaint_status, 'rejected'::public.complaint_status) THEN
    RAISE EXCEPTION 'Terminal State Violation: Cannot modify assignments or SLA on a % complaint.', v_old.status
      USING ERRCODE = 'P0001';
  END IF;

  -- 9.5 Concurrency check: Reject if modified since loaded (millisecond truncation)
  IF date_trunc('milliseconds', v_old.updated_at) != date_trunc('milliseconds', p_expected_updated_at) THEN
    RAISE EXCEPTION 'Concurrency Conflict: This complaint was modified by another operator (expected %, current %). Please refresh and try again.',
      p_expected_updated_at, v_old.updated_at
      USING ERRCODE = 'P0004';
  END IF;

  -- 9.6 Priority resolution with COALESCE fallback
  v_final_priority := COALESCE(p_priority, v_old.priority);

  -- 9.7 Department validation
  IF p_department_id IS NOT NULL THEN
    SELECT is_active INTO v_dept_active
    FROM public.departments
    WHERE id = p_department_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Department % does not exist.', p_department_id USING ERRCODE = '23503';
    END IF;

    IF NOT v_dept_active THEN
      RAISE EXCEPTION 'Cannot assign complaint to an inactive department.' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  -- 9.8 Handle department change clearing officer
  IF v_old.department_id IS DISTINCT FROM p_department_id THEN
    -- If officer was not explicitly provided for the new department, or was the old officer, clear it
    IF v_final_officer_id IS NOT NULL AND v_final_officer_id = v_old.assigned_officer_id THEN
      v_final_officer_id := NULL;
    END IF;
  END IF;

  -- 9.9 Officer validation and row lock (FOR SHARE) to prevent concurrent deactivation/transfer
  IF v_final_officer_id IS NOT NULL THEN
    IF p_department_id IS NULL THEN
      RAISE EXCEPTION 'Cannot assign an officer without assigning a municipal department.' USING ERRCODE = 'P0001';
    END IF;

    -- Concurrency Guard: Lock officer row with FOR SHARE
    SELECT id, department_id, is_active INTO v_officer
    FROM public.officers
    WHERE id = v_final_officer_id
    FOR SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Officer % does not exist.', v_final_officer_id USING ERRCODE = '23503';
    END IF;

    IF NOT v_officer.is_active THEN
      RAISE EXCEPTION 'Officer % is inactive and cannot receive assignments.', v_final_officer_id USING ERRCODE = 'P0001';
    END IF;

    IF v_officer.department_id IS DISTINCT FROM p_department_id THEN
      RAISE EXCEPTION 'Officer belongs to a different department than the assigned department.' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  -- 9.10 Update complaint record atomically (does NOT alter status)
  UPDATE public.complaints
  SET department_id = p_department_id,
      assigned_officer_id = v_final_officer_id,
      priority = v_final_priority,
      sla_deadline = p_sla_deadline,
      updated_at = pg_catalog.now()
  WHERE id = p_complaint_id
  RETURNING * INTO v_new;

  -- 9.11 Insert immutable assignment audit row
  INSERT INTO public.complaint_assignment_audit (
    complaint_id,
    actor_id,
    prev_department_id,
    new_department_id,
    prev_officer_id,
    new_officer_id,
    prev_priority,
    new_priority,
    prev_sla_deadline,
    new_sla_deadline,
    created_at
  ) VALUES (
    p_complaint_id,
    v_actor_id,
    v_old.department_id,
    p_department_id,
    v_old.assigned_officer_id,
    v_final_officer_id,
    v_old.priority,
    v_final_priority,
    v_old.sla_deadline,
    p_sla_deadline,
    pg_catalog.now()
  );

  RETURN jsonb_build_object(
    'success', true,
    'complaint_id', v_new.id,
    'department_id', v_new.department_id,
    'assigned_officer_id', v_new.assigned_officer_id,
    'priority', v_new.priority,
    'sla_deadline', v_new.sla_deadline,
    'updated_at', v_new.updated_at
  );
END;
$$;

ALTER FUNCTION public.assign_complaint_admin(UUID, UUID, UUID, public.complaint_priority, TIMESTAMPTZ, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.assign_complaint_admin(UUID, UUID, UUID, public.complaint_priority, TIMESTAMPTZ, TIMESTAMPTZ) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.assign_complaint_admin(UUID, UUID, UUID, public.complaint_priority, TIMESTAMPTZ, TIMESTAMPTZ) TO authenticated;

-- -----------------------------------------------------------------------------
-- 10. Officer Roster Management Functions
-- -----------------------------------------------------------------------------

-- 10.1 Admin Officers Directory Query Function (Safely resolves officer email without exposing auth.users directly)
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
      (
        SELECT count(*)
        FROM public.complaints c
        WHERE c.assigned_officer_id = o.id
          AND c.status NOT IN ('resolved'::public.complaint_status, 'rejected'::public.complaint_status)
      ) AS active_complaints_count,
      (
        SELECT count(*)
        FROM public.complaints c
        WHERE c.assigned_officer_id = o.id
          AND c.status = 'resolved'::public.complaint_status
      ) AS resolved_complaints_count
    FROM public.officers o
    JOIN public.departments d ON d.id = o.department_id
    LEFT JOIN public.profiles p ON p.id = o.profile_id
    LEFT JOIN auth.users u ON u.id = o.profile_id
    ORDER BY o.official_name ASC
  ) roster;

  RETURN COALESCE(v_result, '[]'::jsonb);
END;
$$;

ALTER FUNCTION public.get_admin_officers_directory() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_admin_officers_directory() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_officers_directory() TO authenticated;

-- 10.2 Link Registered User as Officer (Admin-only, citizen-only role promotion with lock & audit)
CREATE OR REPLACE FUNCTION public.link_officer_user(
  p_user_email TEXT,
  p_department_id UUID,
  p_official_name TEXT,
  p_designation TEXT,
  p_assigned_ward TEXT DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_target_user_id UUID;
  v_target_profile RECORD;
  v_existing_officer UUID;
  v_dept_active BOOLEAN;
  v_new_officer_id UUID;
BEGIN
  IF NOT (SELECT public.is_admin()) THEN
    RAISE EXCEPTION 'Security Violation: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;

  -- Verify department exists and is active
  SELECT is_active INTO v_dept_active
  FROM public.departments
  WHERE id = p_department_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Department does not exist.' USING ERRCODE = 'P0002';
  END IF;
  IF NOT v_dept_active THEN
    RAISE EXCEPTION 'Cannot link officer to an inactive department.' USING ERRCODE = 'P0001';
  END IF;

  -- Locate user by email in auth.users
  SELECT id INTO v_target_user_id
  FROM auth.users
  WHERE email = LOWER(TRIM(p_user_email));

  IF v_target_user_id IS NULL THEN
    RAISE EXCEPTION 'User with email "%" not found. The officer must create an account first.', p_user_email
      USING ERRCODE = 'P0002';
  END IF;

  -- Lock the target public.profiles row before checking its role
  SELECT id, role INTO v_target_profile
  FROM public.profiles
  WHERE id = v_target_user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Profile record for user UUID % not found.', v_target_user_id
      USING ERRCODE = 'P0002';
  END IF;

  -- Strictly require target profile to have role = 'citizen'.
  -- Reject admins, existing officers, or any unexpected role.
  IF v_target_profile.role IS DISTINCT FROM 'citizen'::public.user_role THEN
    RAISE EXCEPTION 'Role Violation: Only users with "citizen" role can be promoted to officer. User % has role "%".',
      p_user_email, v_target_profile.role
      USING ERRCODE = '42501';
  END IF;

  -- Check unique constraint on public.officers.profile_id
  SELECT id INTO v_existing_officer
  FROM public.officers
  WHERE profile_id = v_target_user_id;

  IF v_existing_officer IS NOT NULL THEN
    RAISE EXCEPTION 'User is already linked to an officer record (Officer ID: %).', v_existing_officer
      USING ERRCODE = '23505';
  END IF;

  -- Update role to officer in public.profiles (safely allowed by updated guard_profile_updates)
  UPDATE public.profiles
  SET role = 'officer'::public.user_role,
      updated_at = pg_catalog.now()
  WHERE id = v_target_user_id;

  -- Insert into public.officers
  INSERT INTO public.officers (
    profile_id,
    department_id,
    official_name,
    designation,
    assigned_ward,
    is_active,
    created_at
  ) VALUES (
    v_target_user_id,
    p_department_id,
    TRIM(p_official_name),
    TRIM(p_designation),
    NULLIF(TRIM(p_assigned_ward), ''),
    TRUE,
    pg_catalog.now()
  )
  RETURNING id INTO v_new_officer_id;

  -- Insert immutable officer management audit row (Strictly IDs only, no email PII in notes)
  INSERT INTO public.officer_management_audit (
    officer_id,
    actor_id,
    action,
    prev_department_id,
    new_department_id,
    prev_is_active,
    new_is_active,
    notes,
    created_at
  ) VALUES (
    v_new_officer_id,
    auth.uid(),
    'LINK_OFFICER',
    NULL,
    p_department_id,
    NULL,
    TRUE,
    'Linked profile UUID ' || v_target_user_id || ' to department UUID ' || p_department_id || '.',
    pg_catalog.now()
  );

  RETURN jsonb_build_object(
    'success', true,
    'officer_id', v_new_officer_id,
    'profile_id', v_target_user_id
  );
END;
$$;

ALTER FUNCTION public.link_officer_user(TEXT, UUID, TEXT, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.link_officer_user(TEXT, UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.link_officer_user(TEXT, UUID, TEXT, TEXT, TEXT) TO authenticated;

-- 10.3 Update Officer Status / Transfer Department (Checked via trigger trg_guard_officer_updates)
CREATE OR REPLACE FUNCTION public.update_officer_status(
  p_officer_id UUID,
  p_is_active BOOLEAN,
  p_new_department_id UUID DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_curr_officer RECORD;
BEGIN
  IF NOT (SELECT public.is_admin()) THEN
    RAISE EXCEPTION 'Security Violation: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_curr_officer
  FROM public.officers
  WHERE id = p_officer_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Officer does not exist.' USING ERRCODE = 'P0002';
  END IF;

  -- Apply update. Trigger trg_guard_officer_updates will enforce zero open complaints
  -- and trg_audit_officer_updates will record the audit log.
  IF p_new_department_id IS NOT NULL AND p_new_department_id IS DISTINCT FROM v_curr_officer.department_id THEN
    UPDATE public.officers
    SET department_id = p_new_department_id,
        is_active = p_is_active
    WHERE id = p_officer_id;
  ELSE
    UPDATE public.officers
    SET is_active = p_is_active
    WHERE id = p_officer_id;
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'officer_id', p_officer_id,
    'is_active', p_is_active
  );
END;
$$;

ALTER FUNCTION public.update_officer_status(UUID, BOOLEAN, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.update_officer_status(UUID, BOOLEAN, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_officer_status(UUID, BOOLEAN, UUID) TO authenticated;

-- -----------------------------------------------------------------------------
-- 11. Admin Overview Statistics Function
-- -----------------------------------------------------------------------------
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

  WITH status_counts AS (
    SELECT
      count(*) AS total,
      count(*) FILTER (WHERE status = 'submitted'::public.complaint_status) AS submitted,
      count(*) FILTER (WHERE status = 'under_review'::public.complaint_status) AS under_review,
      count(*) FILTER (WHERE status = 'in_progress'::public.complaint_status) AS in_progress,
      count(*) FILTER (WHERE status = 'resolved'::public.complaint_status) AS resolved,
      count(*) FILTER (WHERE status = 'rejected'::public.complaint_status) AS rejected,
      count(*) FILTER (WHERE sla_deadline IS NOT NULL AND sla_deadline < pg_catalog.now() AND status NOT IN ('resolved'::public.complaint_status, 'rejected'::public.complaint_status)) AS overdue
    FROM public.complaints
  ),
  priority_counts AS (
    SELECT
      count(*) FILTER (WHERE priority = 'low'::public.complaint_priority) AS low,
      count(*) FILTER (WHERE priority = 'normal'::public.complaint_priority) AS normal,
      count(*) FILTER (WHERE priority = 'medium'::public.complaint_priority) AS medium,
      count(*) FILTER (WHERE priority = 'high'::public.complaint_priority) AS high,
      count(*) FILTER (WHERE priority = 'emergency'::public.complaint_priority) AS emergency
    FROM public.complaints
  ),
  dept_counts AS (
    SELECT
      d.id AS department_id,
      d.name AS department_name,
      d.code AS department_code,
      d.is_active,
      count(c.id) AS complaint_count,
      count(c.id) FILTER (WHERE c.status NOT IN ('resolved'::public.complaint_status, 'rejected'::public.complaint_status)) AS active_complaint_count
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
    ORDER BY c.created_at DESC
    LIMIT 6
  )
  SELECT jsonb_build_object(
    'counts', (SELECT row_to_json(sc) FROM status_counts sc),
    'priority', (SELECT row_to_json(pc) FROM priority_counts pc),
    'by_department', (SELECT jsonb_agg(row_to_json(dc)) FROM dept_counts dc),
    'recent_complaints', (SELECT jsonb_agg(row_to_json(rc)) FROM recent_comps rc)
  ) INTO v_result;

  RETURN v_result;
END;
$$;

ALTER FUNCTION public.get_admin_overview_stats() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_admin_overview_stats() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_overview_stats() TO authenticated;

-- -----------------------------------------------------------------------------
-- 12. Post-Migration Verification Assertions
-- -----------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'departments' AND column_name = 'is_active'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Column departments.is_active missing.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'complaint_assignment_audit'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Table public.complaint_assignment_audit missing.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'officer_management_audit'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Table public.officer_management_audit missing.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname = 'assign_complaint_admin' AND n.nspname = 'public'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Function public.assign_complaint_admin missing.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname = 'get_admin_overview_stats' AND n.nspname = 'public'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Function public.get_admin_overview_stats missing.';
  END IF;
END $$;
$install$;
END;
$stage$;

-- Complaint transitions and evidence
DO $stage$
BEGIN
  IF to_regclass('public.complaint_resolution_evidence') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Precondition Checks
-- -----------------------------------------------------------------------------
DO $$
BEGIN
  -- 1.1 Verify required tables exist
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'complaints'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.complaints does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'complaint_status_history'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.complaint_status_history does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'departments'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.departments does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'officers'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.officers does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'profiles'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.profiles does not exist.';
  END IF;

  -- 1.2 Verify status enum values exist
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
    WHERE t.typname = 'complaint_status' AND e.enumlabel = 'submitted'
  ) OR NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
    WHERE t.typname = 'complaint_status' AND e.enumlabel = 'under_review'
  ) OR NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
    WHERE t.typname = 'complaint_status' AND e.enumlabel = 'in_progress'
  ) OR NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
    WHERE t.typname = 'complaint_status' AND e.enumlabel = 'resolved'
  ) OR NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
    WHERE t.typname = 'complaint_status' AND e.enumlabel = 'rejected'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Enum public.complaint_status is missing expected states.';
  END IF;

  -- 1.3 Verify helper functions exist
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname = 'is_admin' AND n.nspname = 'public'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Helper function public.is_admin() does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname = 'get_current_officer_id' AND n.nspname = 'public'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Helper function public.get_current_officer_id() does not exist.';
  END IF;

  -- 1.4 Precondition check for legacy 4-param overload using pronargs = 4
  IF EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname = 'transition_complaint_status' AND n.nspname = 'public'
      AND p.pronargs = 4
  ) THEN
    RAISE NOTICE 'Notice: Legacy 4-parameter transition_complaint_status identified for replacement.';
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Drop Legacy Function Overload
-- -----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.transition_complaint_status(
  UUID,
  public.complaint_status,
  TEXT,
  TEXT
);

-- -----------------------------------------------------------------------------
-- 3. Schema Enhancements & Column Lockdown
-- -----------------------------------------------------------------------------

-- 3.1 Add resolution_description to public.complaints
ALTER TABLE public.complaints
  ADD COLUMN IF NOT EXISTS resolution_description TEXT NULL;

-- 3.2 Revoke direct UPDATE on status, completion_image_url, and resolution_description
REVOKE UPDATE (status, completion_image_url, resolution_description)
  ON TABLE public.complaints FROM PUBLIC, anon, authenticated;

-- Ensure operational update permissions remain strictly on citizen editable fields
GRANT UPDATE (title, description, location, ward, latitude, longitude)
  ON TABLE public.complaints TO authenticated;

-- 3.3 Add audit columns to public.complaint_status_history
-- Non-destructive: leaves all legacy rows NULL; legacy notes column remains unexposed.
ALTER TABLE public.complaint_status_history
  ADD COLUMN IF NOT EXISTS previous_status public.complaint_status NULL,
  ADD COLUMN IF NOT EXISTS public_description TEXT NULL,
  ADD COLUMN IF NOT EXISTS internal_note TEXT NULL;

-- 3.4 Create public.complaint_resolution_evidence table
CREATE TABLE IF NOT EXISTS public.complaint_resolution_evidence (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  storage_path TEXT NOT NULL UNIQUE,
  file_size_bytes BIGINT NOT NULL,
  mime_type TEXT NOT NULL,
  uploaded_by UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

-- Index for rapid complaint evidence resolution
CREATE INDEX IF NOT EXISTS idx_resolution_evidence_complaint
  ON public.complaint_resolution_evidence(complaint_id);

CREATE INDEX IF NOT EXISTS idx_complaint_history_complaint_status
  ON public.complaint_status_history(complaint_id, status);

-- 3.5 Immutability Triggers on complaint_resolution_evidence (Update, Delete, Truncate)
CREATE OR REPLACE FUNCTION public.guard_resolution_evidence_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Civic resolution evidence is strictly immutable and cannot be updated or deleted.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_resolution_evidence_immutable() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_resolution_evidence_immutable() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_resolution_evidence_immutable ON public.complaint_resolution_evidence;
CREATE TRIGGER trg_guard_resolution_evidence_immutable
  BEFORE UPDATE OR DELETE ON public.complaint_resolution_evidence
  FOR EACH ROW EXECUTE FUNCTION public.guard_resolution_evidence_immutable();

-- Truncate guard for complaint_resolution_evidence
CREATE OR REPLACE FUNCTION public.guard_resolution_evidence_truncate()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Civic resolution evidence is strictly immutable and truncating is prohibited.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_resolution_evidence_truncate() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_resolution_evidence_truncate() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_resolution_evidence_truncate ON public.complaint_resolution_evidence;
CREATE TRIGGER trg_guard_resolution_evidence_truncate
  BEFORE TRUNCATE ON public.complaint_resolution_evidence
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_resolution_evidence_truncate();

-- 3.6 Enable RLS & Table Grants on complaint_resolution_evidence
ALTER TABLE public.complaint_resolution_evidence ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.complaint_resolution_evidence FROM PUBLIC, anon;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.complaint_resolution_evidence FROM authenticated;
GRANT SELECT ON TABLE public.complaint_resolution_evidence TO authenticated;

-- Resolution evidence SELECT policy:
DROP POLICY IF EXISTS "Resolution evidence readable by owner, assigned officer, or admin"
  ON public.complaint_resolution_evidence;

CREATE POLICY "Resolution evidence readable by owner, assigned officer, or admin"
  ON public.complaint_resolution_evidence
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.complaints c
      WHERE c.id = complaint_resolution_evidence.complaint_id
      AND (
        (c.citizen_id = (SELECT auth.uid()) AND c.status = 'resolved'::public.complaint_status) OR
        c.assigned_officer_id = (SELECT public.get_current_officer_id()) OR
        (SELECT public.is_admin())
      )
    )
  );

COMMENT ON TABLE public.complaint_resolution_evidence IS
  'Immutable civic resolution evidence metadata linking storage objects to verified complaints.';

-- -----------------------------------------------------------------------------
-- 4. Storage Security Policies on storage.objects
-- -----------------------------------------------------------------------------

-- 4.1 Staff Resolution Image Upload Policy (INSERT)
DROP POLICY IF EXISTS "Staff can upload resolution images for in-progress complaints" ON storage.objects;

CREATE POLICY "Staff can upload resolution images for in-progress complaints"
  ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'complaint-images'
    AND (storage.foldername(name))[1] = 'resolution'
    AND (storage.foldername(name))[2] ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    AND EXISTS (
      SELECT 1 FROM public.complaints c
      WHERE c.id = (
        CASE
          WHEN (storage.foldername(name))[2] ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          THEN ((storage.foldername(name))[2])::uuid
          ELSE NULL
        END
      )
        AND c.status = 'in_progress'::public.complaint_status
        AND (
          (SELECT public.is_admin()) OR
          c.assigned_officer_id = (SELECT public.get_current_officer_id())
        )
    )
  );

-- 4.2 Citizen Resolution Image Read Policy (SELECT)
DROP POLICY IF EXISTS "Citizens can view resolution evidence of own resolved complaints" ON storage.objects;

CREATE POLICY "Citizens can view resolution evidence of own resolved complaints"
  ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id = 'complaint-images'
    AND (storage.foldername(name))[1] = 'resolution'
    AND EXISTS (
      SELECT 1 FROM public.complaint_resolution_evidence e
      JOIN public.complaints c ON c.id = e.complaint_id
      WHERE e.storage_path = storage.objects.name
        AND c.citizen_id = (SELECT auth.uid())
        AND c.status = 'resolved'::public.complaint_status
    )
  );

-- 4.3 Staff Resolution Image Read Policy (SELECT)
DROP POLICY IF EXISTS "Staff can view resolution evidence of assigned complaints or all" ON storage.objects;

CREATE POLICY "Staff can view resolution evidence of assigned complaints or all"
  ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id = 'complaint-images'
    AND (storage.foldername(name))[1] = 'resolution'
    AND (
      (SELECT public.is_admin()) OR
      (
        (storage.foldername(name))[2] ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
        AND EXISTS (
          SELECT 1 FROM public.complaints c
          WHERE c.id = (
            CASE
              WHEN (storage.foldername(name))[2] ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
              THEN ((storage.foldername(name))[2])::uuid
              ELSE NULL
            END
          )
            AND c.assigned_officer_id = (SELECT public.get_current_officer_id())
        )
      )
    )
  );

-- -----------------------------------------------------------------------------
-- 5. Restrict Complaint Status History Policies & Table Privileges
-- -----------------------------------------------------------------------------
-- 5.1 Revoke all mutation privileges on complaint_status_history from client roles
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.complaint_status_history FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.complaint_status_history TO authenticated;

-- 5.2 Dynamically drop all existing read-granting (SELECT or ALL) policies on complaint_status_history
DO $$
DECLARE
  r RECORD;
BEGIN
  FOR r IN (
    SELECT policyname
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'complaint_status_history'
      AND cmd IN ('SELECT', 'ALL')
  ) LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.complaint_status_history;', r.policyname);
  END LOOP;
END $$;

-- 5.3 Establish single authoritative SELECT policy for assigned officer or administrator
CREATE POLICY "History readable by assigned officer or admin"
  ON public.complaint_status_history
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.complaints c
      WHERE c.id = complaint_status_history.complaint_id
      AND (
        c.assigned_officer_id = (SELECT public.get_current_officer_id()) OR
        (SELECT public.is_admin())
      )
    )
  );

COMMENT ON POLICY "History readable by assigned officer or admin" ON public.complaint_status_history IS
  'Protects operational notes: status history is viewable only by the assigned officer and administrators.';

-- -----------------------------------------------------------------------------
-- 6. Update Security-Barrier View public.public_complaint_history
-- -----------------------------------------------------------------------------
-- Adds an explicit ownership filter so citizens can see history ONLY for their own complaints.
-- Other citizens, unassigned officers, and anon get 0 rows.
-- Appends public_description at the end. internal_note, notes, and actor_id remain strictly excluded.
CREATE OR REPLACE VIEW public.public_complaint_history
WITH (security_barrier = TRUE) AS
  SELECT
    h.id,
    h.complaint_id,
    h.status,
    CASE h.status
      WHEN 'submitted'::public.complaint_status THEN 'Report Registered'
      WHEN 'under_review'::public.complaint_status THEN 'Under Municipal Review'
      WHEN 'in_progress'::public.complaint_status THEN 'Remediation In Progress'
      WHEN 'resolved'::public.complaint_status THEN 'Issue Resolved'
      WHEN 'rejected'::public.complaint_status THEN 'Report Rejected'
      ELSE 'Status Updated'
    END AS stage_title,
    h.created_at,
    h.public_description
  FROM public.complaint_status_history h
  WHERE EXISTS (
    SELECT 1 FROM public.complaints c
    WHERE c.id = h.complaint_id
      AND (
        c.citizen_id = (SELECT auth.uid()) OR
        c.assigned_officer_id = (SELECT public.get_current_officer_id()) OR
        (SELECT public.is_admin())
      )
  );

ALTER VIEW public.public_complaint_history OWNER TO postgres;
REVOKE ALL ON public.public_complaint_history FROM PUBLIC, anon;
GRANT SELECT ON public.public_complaint_history TO authenticated;

-- -----------------------------------------------------------------------------
-- 7. Atomic Status Transition Procedure
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.transition_complaint_status(
  p_complaint_id UUID,
  p_new_status public.complaint_status,
  p_expected_updated_at TIMESTAMPTZ,
  p_public_description TEXT DEFAULT NULL,
  p_internal_note TEXT DEFAULT NULL,
  p_resolution_image_path TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller_id UUID;
  v_is_admin BOOLEAN;
  v_officer_id UUID;
  v_complaint RECORD;
  v_stage_title TEXT;
  v_trimmed_public TEXT;
  v_trimmed_internal TEXT;
  v_storage_obj RECORD;
BEGIN
  -- 7.1 Caller Authentication
  v_caller_id := auth.uid();
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required: Anonymous callers cannot transition complaint status.'
      USING ERRCODE = '42501';
  END IF;

  v_is_admin := public.is_admin();
  v_officer_id := public.get_current_officer_id();

  -- 7.2 Acquire Row-Level Exclusive Lock on Complaint
  SELECT id, status, department_id, assigned_officer_id, updated_at
  INTO v_complaint
  FROM public.complaints
  WHERE id = p_complaint_id
  FOR UPDATE;

  -- 7.3 Authorization Check executed BEFORE Concurrency Verification
  -- Non-authorized callers receive a generic error revealing neither existence nor updated_at
  IF NOT FOUND OR (NOT v_is_admin AND (v_officer_id IS NULL OR v_complaint.assigned_officer_id IS NULL OR v_officer_id <> v_complaint.assigned_officer_id)) THEN
    RAISE EXCEPTION 'Complaint not found or you lack permission to transition its status.'
      USING ERRCODE = '42501';
  END IF;

  -- 7.4 Mandatory Concurrency Argument Check
  IF p_expected_updated_at IS NULL THEN
    RAISE EXCEPTION 'Concurrency Control Violation: p_expected_updated_at timestamp is required.'
      USING ERRCODE = 'P0001';
  END IF;

  -- 7.5 Optimistic Concurrency Verification (SQLSTATE 40001, without leaking found timestamp)
  IF date_trunc('milliseconds', v_complaint.updated_at) <> date_trunc('milliseconds', p_expected_updated_at) THEN
    RAISE EXCEPTION 'Concurrency Conflict: Complaint has been modified by another administrative session. Please refresh and review current state before retrying.'
      USING ERRCODE = '40001';
  END IF;

  -- 7.6 Terminal State Invariance Check
  IF v_complaint.status IN ('resolved'::public.complaint_status, 'rejected'::public.complaint_status) THEN
    RAISE EXCEPTION 'Terminal State Violation: Complaint % is in terminal state "%" and cannot undergo further status transitions.',
      p_complaint_id, v_complaint.status
      USING ERRCODE = 'P0001';
  END IF;

  -- 7.7 Administrative Rejection Governance
  -- Department officers CANNOT reject complaints. Rejection is strictly reserved for administrators.
  IF p_new_status = 'rejected'::public.complaint_status THEN
    IF NOT v_is_admin THEN
      RAISE EXCEPTION 'Unauthorized: Complaint rejection is strictly an administrative privilege. Department officers cannot reject citizen complaints.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  -- 7.8 State Machine Transition Matrix
  IF v_complaint.status = 'submitted'::public.complaint_status THEN
    IF p_new_status NOT IN ('under_review'::public.complaint_status, 'rejected'::public.complaint_status) THEN
      RAISE EXCEPTION 'Illegal status transition: "submitted" -> "%".', p_new_status
        USING ERRCODE = 'P0001';
    END IF;
    -- Triage from submitted to under_review requires administrative review
    IF p_new_status = 'under_review'::public.complaint_status AND NOT v_is_admin THEN
      RAISE EXCEPTION 'Unauthorized: Administrative review is required to transition submitted complaints to under_review.'
        USING ERRCODE = '42501';
    END IF;

  ELSIF v_complaint.status = 'under_review'::public.complaint_status THEN
    IF p_new_status NOT IN ('in_progress'::public.complaint_status, 'rejected'::public.complaint_status) THEN
      RAISE EXCEPTION 'Illegal status transition: "under_review" -> "%".', p_new_status
        USING ERRCODE = 'P0001';
    END IF;

  ELSIF v_complaint.status = 'in_progress'::public.complaint_status THEN
    IF p_new_status NOT IN ('resolved'::public.complaint_status, 'rejected'::public.complaint_status) THEN
      RAISE EXCEPTION 'Illegal status transition: "in_progress" -> "%".', p_new_status
        USING ERRCODE = 'P0001';
    END IF;

  ELSE
    RAISE EXCEPTION 'Illegal status transition from current status "%".', v_complaint.status
      USING ERRCODE = 'P0001';
  END IF;

  -- 7.9 Precondition: in_progress requires department AND assigned officer
  IF p_new_status = 'in_progress'::public.complaint_status THEN
    IF v_complaint.department_id IS NULL THEN
      RAISE EXCEPTION 'Precondition Failed: Cannot move complaint to in_progress without an assigned department.'
        USING ERRCODE = 'P0001';
    END IF;
    IF v_complaint.assigned_officer_id IS NULL THEN
      RAISE EXCEPTION 'Precondition Failed: Cannot move complaint to in_progress without an assigned officer.'
        USING ERRCODE = 'P0001';
    END IF;
  END IF;

  v_trimmed_public := NULLIF(TRIM(p_public_description), '');
  v_trimmed_internal := NULLIF(TRIM(p_internal_note), '');

  -- 7.10 Precondition: Rejection requires mandatory public reason
  IF p_new_status = 'rejected'::public.complaint_status THEN
    IF v_trimmed_public IS NULL OR length(v_trimmed_public) < 5 THEN
      RAISE EXCEPTION 'Rejection Reason Required: A clear public explanation (minimum 5 characters) must be provided to the citizen.'
        USING ERRCODE = 'P0001';
    END IF;
  END IF;

  -- 7.11 Precondition: Resolution requires mandatory public description AND verified resolution photograph
  IF p_new_status = 'resolved'::public.complaint_status THEN
    IF v_trimmed_public IS NULL OR length(v_trimmed_public) < 10 THEN
      RAISE EXCEPTION 'Resolution Statement Required: A clear public resolution statement (minimum 10 characters) must be provided to the citizen.'
        USING ERRCODE = 'P0001';
    END IF;

    IF p_resolution_image_path IS NULL OR TRIM(p_resolution_image_path) = '' THEN
      RAISE EXCEPTION 'Resolution Evidence Required: A verified completion photograph must be uploaded before marking a complaint resolved.'
        USING ERRCODE = 'P0001';
    END IF;

    -- Verify path format strictly begins with resolution/<complaint_id>/
    IF NOT (p_resolution_image_path LIKE ('resolution/' || p_complaint_id::text || '/%')) THEN
      RAISE EXCEPTION 'Invalid Evidence Path: Resolution image path must reside strictly under resolution/%/', p_complaint_id
        USING ERRCODE = 'P0001';
    END IF;

    -- Verify object exists in storage.objects, with COALESCE checks for metadata
    SELECT
      id,
      name,
      COALESCE(metadata->>'mimetype', '') AS mimetype,
      COALESCE((metadata->>'size')::bigint, -1) AS size
    INTO v_storage_obj
    FROM storage.objects
    WHERE bucket_id = 'complaint-images'
      AND name = p_resolution_image_path;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Resolution Evidence Not Found: Storage object "%" does not exist in bucket "complaint-images".'
        , p_resolution_image_path
        USING ERRCODE = '23503';
    END IF;

    IF v_storage_obj.mimetype = '' THEN
      RAISE EXCEPTION 'Invalid Evidence Metadata: Storage object "%" is missing a MIME type in its metadata.'
        , p_resolution_image_path
        USING ERRCODE = 'P0001';
    END IF;

    IF v_storage_obj.size < 0 THEN
      RAISE EXCEPTION 'Invalid Evidence Metadata: Storage object "%" is missing file size metadata.'
        , p_resolution_image_path
        USING ERRCODE = 'P0001';
    END IF;

    IF v_storage_obj.mimetype NOT IN ('image/jpeg', 'image/png', 'image/webp') THEN
      RAISE EXCEPTION 'Invalid Evidence MIME: Resolution evidence must be JPEG, PNG, or WebP. Found: %', v_storage_obj.mimetype
        USING ERRCODE = 'P0001';
    END IF;

    IF v_storage_obj.size > 8388608 THEN
      RAISE EXCEPTION 'Evidence Size Exceeded: Resolution evidence exceeds 8 MB limit (% bytes).', v_storage_obj.size
        USING ERRCODE = 'P0001';
    END IF;

    -- Insert verified evidence record into complaint_resolution_evidence
    INSERT INTO public.complaint_resolution_evidence (
      complaint_id,
      storage_path,
      file_size_bytes,
      mime_type,
      uploaded_by,
      created_at
    ) VALUES (
      p_complaint_id,
      p_resolution_image_path,
      v_storage_obj.size,
      v_storage_obj.mimetype,
      v_caller_id,
      pg_catalog.now()
    );
  END IF;

  -- 7.12 Derive Canonical Stage Title
  v_stage_title := CASE p_new_status
    WHEN 'under_review'::public.complaint_status THEN 'Under Municipal Review'
    WHEN 'in_progress'::public.complaint_status THEN 'Remediation In Progress'
    WHEN 'resolved'::public.complaint_status THEN 'Issue Resolved'
    WHEN 'rejected'::public.complaint_status THEN 'Report Rejected'
    ELSE 'Status Updated'
  END;

  -- 7.13 Update Complaint Record Atomically
  UPDATE public.complaints
  SET status = p_new_status,
      resolution_description = CASE
        WHEN p_new_status = 'resolved'::public.complaint_status THEN v_trimmed_public
        ELSE resolution_description
      END,
      completion_image_url = CASE
        WHEN p_new_status = 'resolved'::public.complaint_status THEN p_resolution_image_path
        ELSE completion_image_url
      END,
      updated_at = pg_catalog.now()
  WHERE id = p_complaint_id;

  -- 7.14 Append to Immutable Complaint Status History
  INSERT INTO public.complaint_status_history (
    complaint_id,
    status,
    previous_status,
    title,
    public_description,
    internal_note,
    actor_id,
    created_at
  ) VALUES (
    p_complaint_id,
    p_new_status,
    v_complaint.status,
    v_stage_title,
    v_trimmed_public,
    v_trimmed_internal,
    v_caller_id,
    pg_catalog.now()
  );
END;
$$;

-- Function Ownership and Grants
ALTER FUNCTION public.transition_complaint_status(
  UUID, public.complaint_status, TIMESTAMPTZ, TEXT, TEXT, TEXT
) OWNER TO postgres;

REVOKE ALL ON FUNCTION public.transition_complaint_status(
  UUID, public.complaint_status, TIMESTAMPTZ, TEXT, TEXT, TEXT
) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.transition_complaint_status(
  UUID, public.complaint_status, TIMESTAMPTZ, TEXT, TEXT, TEXT
) TO authenticated;

COMMENT ON FUNCTION public.transition_complaint_status(
  UUID, public.complaint_status, TIMESTAMPTZ, TEXT, TEXT, TEXT
) IS
  'Atomic civic complaint state machine. Enforces role checks, transition matrix, optimistic concurrency (40001), and evidence verification.';

-- -----------------------------------------------------------------------------
-- 8. Post-Migration Verification Queries
-- -----------------------------------------------------------------------------
DO $$
BEGIN
  -- 8.1 Verify resolution_description column on complaints
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'complaints'
      AND column_name = 'resolution_description'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Column resolution_description missing from public.complaints.';
  END IF;

  -- 8.2 Verify history audit columns
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'complaint_status_history'
      AND column_name = 'previous_status'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'complaint_status_history'
      AND column_name = 'public_description'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'complaint_status_history'
      AND column_name = 'internal_note'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Status history audit columns missing.';
  END IF;

  -- 8.3 Verify complaint_resolution_evidence table and index
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Table public.complaint_resolution_evidence missing.';
  END IF;

  -- 8.4 Verify view public_complaint_history has public_description
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'public_complaint_history'
      AND column_name = 'public_description'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: View public.public_complaint_history does not expose public_description.';
  END IF;

  -- 8.5 Verify legacy 4-param overload was dropped (checked by pronargs = 4)
  IF EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname = 'transition_complaint_status' AND n.nspname = 'public'
      AND p.pronargs = 4
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Legacy 4-param overload of transition_complaint_status still exists.';
  END IF;

  -- 8.6 Verify new 6-param transition function exists with exact parameter count
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname = 'transition_complaint_status' AND n.nspname = 'public'
      AND p.pronargs = 6
  ) THEN
    RAISE EXCEPTION 'Verification Failed: New 6-param transition_complaint_status function missing.';
  END IF;

  -- 8.7 Verify EXACTLY ONE read-granting policy exists on complaint_status_history,
  -- and that NO 'ALL' policy exists.
  IF (
    SELECT count(*)
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'complaint_status_history'
      AND cmd IN ('SELECT', 'ALL')
  ) <> 1 THEN
    RAISE EXCEPTION 'Verification Failed: Expected exactly 1 read-granting (SELECT or ALL) policy on complaint_status_history.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'complaint_status_history'
      AND cmd = 'SELECT'
      AND policyname = 'History readable by assigned officer or admin'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Policy "History readable by assigned officer or admin" is missing.';
  END IF;

  IF EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'complaint_status_history'
      AND cmd = 'ALL'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: No ALL policy is permitted on complaint_status_history.';
  END IF;

  -- 8.8 Verify authenticated and anon DO NOT have INSERT, UPDATE, DELETE, or TRUNCATE on complaint_status_history
  IF has_table_privilege('authenticated', 'public.complaint_status_history', 'INSERT') OR
     has_table_privilege('authenticated', 'public.complaint_status_history', 'UPDATE') OR
     has_table_privilege('authenticated', 'public.complaint_status_history', 'DELETE') OR
     has_table_privilege('authenticated', 'public.complaint_status_history', 'TRUNCATE') OR
     has_table_privilege('anon', 'public.complaint_status_history', 'INSERT') OR
     has_table_privilege('anon', 'public.complaint_status_history', 'UPDATE') OR
     has_table_privilege('anon', 'public.complaint_status_history', 'DELETE') OR
     has_table_privilege('anon', 'public.complaint_status_history', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Verification Failed: authenticated or anon holds unauthorized mutation privileges on complaint_status_history.';
  END IF;

  -- 8.9 Verify authenticated and anon have NO UPDATE privileges on complaints.status, completion_image_url, or resolution_description
  IF has_column_privilege('authenticated', 'public.complaints', 'status', 'UPDATE') OR
     has_column_privilege('authenticated', 'public.complaints', 'completion_image_url', 'UPDATE') OR
     has_column_privilege('authenticated', 'public.complaints', 'resolution_description', 'UPDATE') OR
     has_column_privilege('anon', 'public.complaints', 'status', 'UPDATE') OR
     has_column_privilege('anon', 'public.complaints', 'completion_image_url', 'UPDATE') OR
     has_column_privilege('anon', 'public.complaints', 'resolution_description', 'UPDATE') THEN
    RAISE EXCEPTION 'Verification Failed: authenticated or anon possesses unauthorized UPDATE privilege on complaints.status, completion_image_url, or resolution_description.';
  END IF;

  -- 8.10 Verify authenticated and anon DO NOT have INSERT, UPDATE, DELETE, or TRUNCATE on complaint_resolution_evidence
  IF has_table_privilege('authenticated', 'public.complaint_resolution_evidence', 'INSERT') OR
     has_table_privilege('authenticated', 'public.complaint_resolution_evidence', 'UPDATE') OR
     has_table_privilege('authenticated', 'public.complaint_resolution_evidence', 'DELETE') OR
     has_table_privilege('authenticated', 'public.complaint_resolution_evidence', 'TRUNCATE') OR
     has_table_privilege('anon', 'public.complaint_resolution_evidence', 'INSERT') OR
     has_table_privilege('anon', 'public.complaint_resolution_evidence', 'UPDATE') OR
     has_table_privilege('anon', 'public.complaint_resolution_evidence', 'DELETE') OR
     has_table_privilege('anon', 'public.complaint_resolution_evidence', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Verification Failed: authenticated or anon holds unauthorized mutation privileges on complaint_resolution_evidence.';
  END IF;
END $$;
$install$;
END;
$stage$;

-- Geospatial validation
DO $stage$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
             WHERE conrelid = to_regclass('public.complaints') AND conname = 'chk_complaints_coordinates_pair') THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 0. Safe Data Harmonization: Reset Invalid / Solitary Coordinates to NULL
-- -----------------------------------------------------------------------------
-- In accordance with Phase 4.3 immutable governance rules, audit history records
-- cannot be updated or deleted. Therefore, any test complaints with out-of-range
-- or solitary coordinates are safely preserved while resetting coordinates to NULL.
UPDATE public.complaints
SET latitude = NULL, longitude = NULL
WHERE (latitude IS NOT NULL AND (latitude < -90.0 OR latitude > 90.0))
   OR (longitude IS NOT NULL AND (longitude < -180.0 OR longitude > 180.0))
   OR (latitude IS NULL AND longitude IS NOT NULL)
   OR (latitude IS NOT NULL AND longitude IS NULL);

-- -----------------------------------------------------------------------------
-- 1. Precondition Checks: Validate Existing Data
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_invalid_count INT;
  v_solitary_count INT;
BEGIN
  -- 1.1 Verify public.complaints exists
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'complaints'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.complaints does not exist.';
  END IF;

  -- 1.2 Verify no out-of-range coordinates exist
  SELECT count(*) INTO v_invalid_count
  FROM public.complaints
  WHERE (latitude IS NOT NULL AND (latitude < -90.0 OR latitude > 90.0))
     OR (longitude IS NOT NULL AND (longitude < -180.0 OR longitude > 180.0));

  IF v_invalid_count > 0 THEN
    RAISE EXCEPTION 'Precondition Failed: % complaints have out-of-range coordinates. Safe manual review required.', v_invalid_count;
  END IF;

  -- 1.3 Verify no solitary coordinates exist
  SELECT count(*) INTO v_solitary_count
  FROM public.complaints
  WHERE (latitude IS NULL AND longitude IS NOT NULL)
     OR (latitude IS NOT NULL AND longitude IS NULL);

  IF v_solitary_count > 0 THEN
    RAISE EXCEPTION 'Precondition Failed: % complaints have solitary coordinates. Safe manual review required.', v_solitary_count;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Add Geospatial Check Constraints
-- -----------------------------------------------------------------------------

-- 2.1 Latitude range [-90, 90]
ALTER TABLE public.complaints
  DROP CONSTRAINT IF EXISTS chk_complaints_latitude;

ALTER TABLE public.complaints
  ADD CONSTRAINT chk_complaints_latitude
  CHECK (latitude IS NULL OR (latitude >= -90.0 AND latitude <= 90.0));

-- 2.2 Longitude range [-180, 180]
ALTER TABLE public.complaints
  DROP CONSTRAINT IF EXISTS chk_complaints_longitude;

ALTER TABLE public.complaints
  ADD CONSTRAINT chk_complaints_longitude
  CHECK (longitude IS NULL OR (longitude >= -180.0 AND longitude <= 180.0));

-- 2.3 Coordinate pair completeness (both NULL or both NOT NULL)
ALTER TABLE public.complaints
  DROP CONSTRAINT IF EXISTS chk_complaints_coordinates_pair;

ALTER TABLE public.complaints
  ADD CONSTRAINT chk_complaints_coordinates_pair
  CHECK (
    (latitude IS NULL AND longitude IS NULL) OR
    (latitude IS NOT NULL AND longitude IS NOT NULL)
  );

-- -----------------------------------------------------------------------------
-- 3. Post-Migration Verification Assertions
-- -----------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.complaints'::regclass
      AND conname = 'chk_complaints_latitude'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Constraint chk_complaints_latitude was not created.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.complaints'::regclass
      AND conname = 'chk_complaints_longitude'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Constraint chk_complaints_longitude was not created.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.complaints'::regclass
      AND conname = 'chk_complaints_coordinates_pair'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Constraint chk_complaints_coordinates_pair was not created.';
  END IF;
END $$;
$install$;
END;
$stage$;

-- AI usage tracking
DO $stage$
BEGIN
  IF to_regclass('public.ai_analysis_usage') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Precondition Checks: Profiles Table & Usage Status Enum
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_enum_labels TEXT[];
BEGIN
  -- 1.1 Verify public.profiles table exists
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'profiles'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Required table public.profiles does not exist.';
  END IF;

  -- 1.2 Verify or create public.ai_usage_status enum
  IF EXISTS (
    SELECT 1 FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
    WHERE n.nspname = 'public' AND t.typname = 'ai_usage_status'
  ) THEN
    SELECT pg_catalog.array_agg(e.enumlabel ORDER BY e.enumsortorder)
    INTO v_enum_labels
    FROM pg_catalog.pg_enum e
    JOIN pg_catalog.pg_type t ON e.enumtypid = t.oid
    JOIN pg_catalog.pg_namespace n ON t.typnamespace = n.oid
    WHERE n.nspname = 'public' AND t.typname = 'ai_usage_status';

    IF v_enum_labels IS DISTINCT FROM ARRAY['reserved', 'succeeded', 'refunded']::TEXT[] THEN
      RAISE EXCEPTION 'Precondition Failed: Existing enum public.ai_usage_status is incompatible. Found labels: %', v_enum_labels;
    END IF;
  ELSE
    CREATE TYPE public.ai_usage_status AS ENUM ('reserved', 'succeeded', 'refunded');
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Create or Validate public.ai_analysis_usage Table
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_pk_count INT;
  v_fk_count INT;
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'ai_analysis_usage'
  ) THEN
    -- Verify id column (UUID NOT NULL)
    IF NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'ai_analysis_usage'
        AND column_name = 'id' AND data_type = 'uuid' AND is_nullable = 'NO'
    ) THEN
      RAISE EXCEPTION 'Precondition Failed: public.ai_analysis_usage.id must be UUID NOT NULL.';
    END IF;

    -- Verify citizen_id column (UUID NOT NULL)
    IF NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'ai_analysis_usage'
        AND column_name = 'citizen_id' AND data_type = 'uuid' AND is_nullable = 'NO'
    ) THEN
      RAISE EXCEPTION 'Precondition Failed: public.ai_analysis_usage.citizen_id must be UUID NOT NULL.';
    END IF;

    -- Verify status column (public.ai_usage_status NOT NULL)
    IF NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'ai_analysis_usage'
        AND column_name = 'status' AND udt_name = 'ai_usage_status' AND is_nullable = 'NO'
    ) THEN
      RAISE EXCEPTION 'Precondition Failed: public.ai_analysis_usage.status must be public.ai_usage_status NOT NULL.';
    END IF;

    -- Verify created_at column (TIMESTAMPTZ NOT NULL)
    IF NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'ai_analysis_usage'
        AND column_name = 'created_at' AND data_type = 'timestamp with time zone' AND is_nullable = 'NO'
    ) THEN
      RAISE EXCEPTION 'Precondition Failed: public.ai_analysis_usage.created_at must be TIMESTAMPTZ NOT NULL.';
    END IF;

    -- Verify or add lease_expires_at column (TIMESTAMPTZ NOT NULL)
    IF NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'ai_analysis_usage'
        AND column_name = 'lease_expires_at'
    ) THEN
      ALTER TABLE public.ai_analysis_usage
        ADD COLUMN lease_expires_at TIMESTAMPTZ NOT NULL DEFAULT (pg_catalog.now() + INTERVAL '45 seconds');
    ELSIF NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'ai_analysis_usage'
        AND column_name = 'lease_expires_at' AND data_type = 'timestamp with time zone' AND is_nullable = 'NO'
    ) THEN
      RAISE EXCEPTION 'Precondition Failed: public.ai_analysis_usage.lease_expires_at must be TIMESTAMPTZ NOT NULL.';
    END IF;

    -- Verify finalized_at column (TIMESTAMPTZ NULL)
    IF NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'ai_analysis_usage'
        AND column_name = 'finalized_at' AND data_type = 'timestamp with time zone' AND is_nullable = 'YES'
    ) THEN
      RAISE EXCEPTION 'Precondition Failed: public.ai_analysis_usage.finalized_at must be TIMESTAMPTZ NULL.';
    END IF;

    -- Verify error_reason column (TEXT NULL)
    IF NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'ai_analysis_usage'
        AND column_name = 'error_reason' AND data_type = 'text' AND is_nullable = 'YES'
    ) THEN
      RAISE EXCEPTION 'Precondition Failed: public.ai_analysis_usage.error_reason must be TEXT NULL.';
    END IF;

    -- Verify Primary Key
    SELECT pg_catalog.count(*) INTO v_pk_count
    FROM pg_catalog.pg_constraint con
    JOIN pg_catalog.pg_class c ON con.conrelid = c.oid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relname = 'ai_analysis_usage'
      AND con.contype = 'p';

    IF v_pk_count = 0 THEN
      RAISE EXCEPTION 'Precondition Failed: public.ai_analysis_usage must have a PRIMARY KEY defined.';
    END IF;

    -- Verify Foreign Key to public.profiles(id)
    SELECT pg_catalog.count(*) INTO v_fk_count
    FROM pg_catalog.pg_constraint con
    JOIN pg_catalog.pg_class c ON con.conrelid = c.oid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_catalog.pg_class fc ON con.confrelid = fc.oid
    JOIN pg_catalog.pg_namespace fn ON fn.oid = fc.relnamespace
    WHERE n.nspname = 'public' AND c.relname = 'ai_analysis_usage'
      AND fn.nspname = 'public' AND fc.relname = 'profiles'
      AND con.contype = 'f';

    IF v_fk_count = 0 THEN
      RAISE EXCEPTION 'Precondition Failed: public.ai_analysis_usage.citizen_id must reference public.profiles(id).';
    END IF;
  ELSE
    -- Uses ON DELETE RESTRICT matching all other profile references in ReportlyUrban
    CREATE TABLE public.ai_analysis_usage (
      id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      citizen_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
      status public.ai_usage_status NOT NULL DEFAULT 'reserved',
      created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
      lease_expires_at TIMESTAMPTZ NOT NULL DEFAULT (pg_catalog.now() + INTERVAL '45 seconds'),
      finalized_at TIMESTAMPTZ NULL,
      error_reason TEXT NULL
    );
  END IF;
END $$;

COMMENT ON TABLE public.ai_analysis_usage IS
  'AI Vision quota tracking table. Records reservations, success, and refunds. Access restricted strictly to RPC procedures.';

COMMENT ON COLUMN public.ai_analysis_usage.lease_expires_at IS
  'Informational lease timestamp (now + 45s). Expired reservations continue counting toward quota to prevent abuse; late successful responses are permitted to finalize.';

-- -----------------------------------------------------------------------------
-- 3. Dedicated Indexes for Quota Accounting and Active Leases
-- -----------------------------------------------------------------------------
-- Partial index supporting active reservation lookups
CREATE INDEX IF NOT EXISTS idx_ai_usage_citizen_active_reserved
  ON public.ai_analysis_usage (citizen_id, lease_expires_at)
  WHERE status = 'reserved';

-- Partial index supporting rolling 24-hour user quota calculations
CREATE INDEX IF NOT EXISTS idx_ai_usage_citizen_rolling
  ON public.ai_analysis_usage (citizen_id, created_at DESC)
  WHERE status IN ('reserved', 'succeeded');

-- Partial index supporting UTC global daily quota calculations
CREATE INDEX IF NOT EXISTS idx_ai_usage_global_day
  ON public.ai_analysis_usage (created_at DESC)
  WHERE status IN ('reserved', 'succeeded');

-- -----------------------------------------------------------------------------
-- 4. Stored Procedure: Atomic Quota Reservation (Canonical 2-Parameter Signature)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.reserve_ai_analysis_quota(
  p_citizen_id UUID,
  p_global_daily_cap INT
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  c_user_limit CONSTANT INT := 10;
  c_lease_duration CONSTANT INTERVAL := INTERVAL '45 seconds';
  v_user_count INT;
  v_global_count INT;
  v_reservation_id UUID;
  v_today_utc_start TIMESTAMPTZ;
  v_today_utc_str TEXT;
BEGIN
  -- 1. Input Validation
  IF p_citizen_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Input: citizen_id must not be NULL'
      USING ERRCODE = 'P0400';
  END IF;

  IF p_global_daily_cap IS NULL OR p_global_daily_cap <= 0 THEN
    RAISE EXCEPTION 'Invalid Configuration: global_daily_cap must be a positive non-zero integer'
      USING ERRCODE = 'P0401';
  END IF;

  -- 2. Explicit Timezone-Safe UTC Day Boundary Calculation
  v_today_utc_start :=
    pg_catalog.date_trunc('day', pg_catalog.now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';

  -- 3. Form global lock key from UTC date without session timezone dependency
  v_today_utc_str :=
    pg_catalog.to_char(pg_catalog.now() AT TIME ZONE 'UTC', 'YYYY-MM-DD');

  -- 4. Consistent Concurrency Control: Advisory Locks in Strict Ordering
  -- Always acquire citizen lock first, then global daily lock, preventing cross-transaction deadlocks
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('ai_quota_' || p_citizen_id::text));
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('ai_quota_global_' || v_today_utc_str));

  -- 5. Check Per-User Rolling 24-Hour Limit (Hardcoded exactly 10 analyses)
  -- Note: Active and expired reservations count toward quota until explicitly refunded or 24h elapsed
  SELECT pg_catalog.count(*) INTO v_user_count
  FROM public.ai_analysis_usage
  WHERE citizen_id = p_citizen_id
    AND status IN ('reserved', 'succeeded')
    AND created_at > (pg_catalog.now() - INTERVAL '24 hours');

  IF v_user_count >= c_user_limit THEN
    RAISE EXCEPTION 'User daily AI analysis limit reached (10 analyses per 24 hours)'
      USING ERRCODE = 'P0429';
  END IF;

  -- 6. Check Global Daily Cap (Accounting strictly within current UTC calendar day)
  SELECT pg_catalog.count(*) INTO v_global_count
  FROM public.ai_analysis_usage
  WHERE status IN ('reserved', 'succeeded')
    AND created_at >= v_today_utc_start
    AND created_at < (v_today_utc_start + INTERVAL '1 day');

  IF v_global_count >= p_global_daily_cap THEN
    RAISE EXCEPTION 'Global daily AI quota reached (%)', p_global_daily_cap
      USING ERRCODE = 'P0430';
  END IF;

  -- 7. Atomically Insert Reservation with Explicit Lease Expiration
  -- Lease = current time + 15s Gemini timeout + 30s network buffer = 45 seconds
  INSERT INTO public.ai_analysis_usage (
    citizen_id,
    status,
    lease_expires_at
  )
  VALUES (
    p_citizen_id,
    'reserved',
    pg_catalog.now() + c_lease_duration
  )
  RETURNING id INTO v_reservation_id;

  RETURN v_reservation_id;
END;
$$;

-- -----------------------------------------------------------------------------
-- 5. Stored Procedure: Finalize Quota Reservation (Returns Explicit BOOLEAN)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.finalize_ai_analysis_quota(
  p_reservation_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_updated INT;
BEGIN
  IF p_reservation_id IS NULL THEN
    RETURN FALSE;
  END IF;

  -- Transition from 'reserved' to 'succeeded'
  -- Converted even if lease has expired, ensuring late successful responses are accounted for
  UPDATE public.ai_analysis_usage
  SET status = 'succeeded',
      finalized_at = pg_catalog.now()
  WHERE id = p_reservation_id
    AND status = 'reserved';

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN (v_updated > 0);
END;
$$;

-- -----------------------------------------------------------------------------
-- 6. Stored Procedure: Refund Quota Reservation (Returns Explicit BOOLEAN)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.refund_ai_analysis_quota(
  p_reservation_id UUID,
  p_error_reason TEXT DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_updated INT;
BEGIN
  IF p_reservation_id IS NULL THEN
    RETURN FALSE;
  END IF;

  -- Strictly only refund if current status is 'reserved'
  -- Never overwrites 'succeeded', preventing double refunds or refunds on successful analyses
  UPDATE public.ai_analysis_usage
  SET status = 'refunded',
      finalized_at = pg_catalog.now(),
      error_reason = pg_catalog.substr(COALESCE(p_error_reason, 'Analysis failed'), 1, 500)
  WHERE id = p_reservation_id
    AND status = 'reserved';

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN (v_updated > 0);
END;
$$;

-- -----------------------------------------------------------------------------
-- 7. Ownership, Row Level Security, and Privilege Hardening
-- -----------------------------------------------------------------------------
-- Ensure postgres owns the table and procedures
ALTER TABLE public.ai_analysis_usage OWNER TO postgres;
ALTER FUNCTION public.reserve_ai_analysis_quota(UUID, INT) OWNER TO postgres;
ALTER FUNCTION public.finalize_ai_analysis_quota(UUID) OWNER TO postgres;
ALTER FUNCTION public.refund_ai_analysis_quota(UUID, TEXT) OWNER TO postgres;

-- Enable Row Level Security on quota table
ALTER TABLE public.ai_analysis_usage ENABLE ROW LEVEL SECURITY;

-- Explicitly revoke all direct table access from all client roles AND service_role
-- Backend operations must interact exclusively via the RPC interface
REVOKE ALL ON TABLE public.ai_analysis_usage FROM PUBLIC, anon, authenticated, service_role;

-- Revoke procedure execution from public and client roles
REVOKE ALL ON FUNCTION public.reserve_ai_analysis_quota(UUID, INT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.finalize_ai_analysis_quota(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.refund_ai_analysis_quota(UUID, TEXT) FROM PUBLIC, anon, authenticated;

-- Grant EXECUTE exclusively to service_role (used only by trusted backend)
GRANT EXECUTE ON FUNCTION public.reserve_ai_analysis_quota(UUID, INT) TO service_role;
GRANT EXECUTE ON FUNCTION public.finalize_ai_analysis_quota(UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.refund_ai_analysis_quota(UUID, TEXT) TO service_role;

-- -----------------------------------------------------------------------------
-- 8. Comprehensive Post-Migration Verification Queries
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_proc_rec RECORD;
  v_role TEXT;
  v_priv TEXT;
BEGIN
  -- 8.1 Verify table exists and has RLS enabled
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relname = 'ai_analysis_usage'
      AND c.relrowsecurity = TRUE
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Table public.ai_analysis_usage does not exist or RLS is not enabled.';
  END IF;

  -- 8.2 Verify required columns including lease_expires_at
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'ai_analysis_usage' AND column_name = 'lease_expires_at'
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Column lease_expires_at missing from public.ai_analysis_usage.';
  END IF;

  -- 8.3 Verify exact function signatures via to_regprocedure
  IF to_regprocedure('public.reserve_ai_analysis_quota(uuid,integer)') IS NULL THEN
    RAISE EXCEPTION 'Verification Failed: Procedure reserve_ai_analysis_quota(uuid,integer) missing.';
  END IF;

  -- Verify no 3-parameter overload exists
  IF to_regprocedure('public.reserve_ai_analysis_quota(uuid,integer,integer)') IS NOT NULL THEN
    RAISE EXCEPTION 'Verification Failed: Unintended 3-parameter overload of reserve_ai_analysis_quota exists.';
  END IF;

  IF to_regprocedure('public.finalize_ai_analysis_quota(uuid)') IS NULL THEN
    RAISE EXCEPTION 'Verification Failed: Procedure finalize_ai_analysis_quota(uuid) missing.';
  END IF;

  IF to_regprocedure('public.refund_ai_analysis_quota(uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'Verification Failed: Procedure refund_ai_analysis_quota(uuid,text) missing.';
  END IF;

  -- 8.4 Verify SECURITY DEFINER and fixed search_path = '' on all procedures
  FOR v_proc_rec IN
    SELECT p.proname, p.prosecdef, p.proconfig
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN ('reserve_ai_analysis_quota', 'finalize_ai_analysis_quota', 'refund_ai_analysis_quota')
  LOOP
    IF NOT v_proc_rec.prosecdef THEN
      RAISE EXCEPTION 'Verification Failed: Procedure % is not SECURITY DEFINER.', v_proc_rec.proname;
    END IF;
    -- Robust regex matching both 'search_path=' and 'search_path=""'
    IF v_proc_rec.proconfig IS NULL OR NOT EXISTS (
      SELECT 1 FROM pg_catalog.unnest(v_proc_rec.proconfig) cfg
      WHERE cfg ~ '^search_path=(|"")$'
    ) THEN
      RAISE EXCEPTION 'Verification Failed: Procedure % does not have a fixed empty search_path set.', v_proc_rec.proname;
    END IF;
  END LOOP;

  -- 8.5 Verify privileges: Zero direct table access for anon, authenticated, and service_role across ALL 7 privileges
  FOR v_role IN SELECT unnest(ARRAY['anon', 'authenticated', 'service_role']) LOOP
    FOR v_priv IN SELECT unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER']) LOOP
      IF pg_catalog.has_table_privilege(v_role, 'public.ai_analysis_usage', v_priv) THEN
        RAISE EXCEPTION 'Verification Failed: % retained % on public.ai_analysis_usage.', v_role, v_priv;
      END IF;
    END LOOP;
  END LOOP;

  -- 8.6 Verify execution privileges: service_role has EXECUTE; anon and authenticated do NOT
  IF pg_catalog.has_function_privilege('anon', 'public.reserve_ai_analysis_quota(uuid,integer)', 'EXECUTE') OR
     pg_catalog.has_function_privilege('authenticated', 'public.reserve_ai_analysis_quota(uuid,integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Verification Failed: Client roles retained EXECUTE on reserve_ai_analysis_quota.';
  END IF;

  IF NOT pg_catalog.has_function_privilege('service_role', 'public.reserve_ai_analysis_quota(uuid,integer)', 'EXECUTE') OR
     NOT pg_catalog.has_function_privilege('service_role', 'public.finalize_ai_analysis_quota(uuid)', 'EXECUTE') OR
     NOT pg_catalog.has_function_privilege('service_role', 'public.refund_ai_analysis_quota(uuid,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Verification Failed: service_role missing EXECUTE on quota management procedures.';
  END IF;

  -- 8.7 Smoke-verify finalize and refund execution paths with non-existent UUID (must return FALSE without runtime SQL errors)
  IF public.finalize_ai_analysis_quota('00000000-0000-0000-0000-000000000000'::uuid) IS DISTINCT FROM FALSE THEN
    RAISE EXCEPTION 'Verification Failed: finalize_ai_analysis_quota did not return FALSE for missing reservation.';
  END IF;

  IF public.refund_ai_analysis_quota('00000000-0000-0000-0000-000000000000'::uuid, NULL) IS DISTINCT FROM FALSE THEN
    RAISE EXCEPTION 'Verification Failed: refund_ai_analysis_quota did not return FALSE for missing reservation.';
  END IF;
END $$;
$install$;
END;
$stage$;

-- Private audit notes
DO $stage$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_policies
             WHERE schemaname = 'public' AND tablename = 'complaint_status_history'
               AND policyname = 'History with internal notes readable by admin only') THEN
    RETURN;
  END IF;
  EXECUTE $install$
DROP POLICY IF EXISTS "History readable by assigned officer or admin" ON public.complaint_status_history;
CREATE POLICY "History with internal notes readable by admin only"
  ON public.complaint_status_history
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));
$install$;
END;
$stage$;

-- Public accountability
DO $stage$
BEGIN
  IF to_regprocedure('public.public_dashboard_stats()') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Precondition Checks & Pre-Migration Checksum Capture
-- -----------------------------------------------------------------------------
CREATE TEMP TABLE _phase6_precheck_state (
  row_count BIGINT NOT NULL,
  updated_at_checksum TEXT NOT NULL
) ON COMMIT DROP;

DO $$
DECLARE
  v_row_count BIGINT;
  v_checksum TEXT;
  v_status_labels TEXT[];
  v_cat_check_vals TEXT[];
  v_trigger_state CHAR;
BEGIN
  -- 1.1 Verify required base tables exist
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'complaints'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'departments'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'complaint_status_history'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: One or more required base tables (complaints, departments, complaint_status_history) do not exist.';
  END IF;

  -- 1.2 Verify required columns on public.complaints and public.departments
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'complaints'
      AND column_name = 'sla_deadline' AND data_type = 'timestamp with time zone'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'category'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'ward'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'department_id'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Required columns (sla_deadline, category, ward, department_id) missing on public.complaints.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'departments' AND column_name = 'code'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'departments' AND column_name = 'name'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'departments' AND column_name = 'is_active'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Required columns (code, name, is_active) missing on public.departments.';
  END IF;

  -- 1.2b Verify public.complaints.category CHECK list equals the six authorized categories
  SELECT (
    SELECT pg_catalog.array_agg(m[1] ORDER BY m[1])
    FROM pg_catalog.regexp_matches(pg_catalog.pg_get_constraintdef(con.oid), '''([^'']+)''', 'g') AS m
  )
  INTO v_cat_check_vals
  FROM pg_catalog.pg_constraint con
  JOIN pg_catalog.pg_attribute a
    ON a.attrelid = con.conrelid AND a.attnum = ANY(con.conkey)
  WHERE con.conrelid = 'public.complaints'::regclass
    AND con.contype = 'c'
    AND a.attname = 'category'
  LIMIT 1;

  IF v_cat_check_vals IS DISTINCT FROM ARRAY[
    'drainage', 'garbage', 'potholes', 'public_infrastructure', 'streetlights', 'water_leakage'
  ]::TEXT[] THEN
    RAISE EXCEPTION 'Precondition Failed: public.complaints.category CHECK constraint values mismatch. Found: %', v_cat_check_vals;
  END IF;

  -- 1.3 Verify complaint_status enum labels match exactly
  SELECT pg_catalog.array_agg(e.enumlabel ORDER BY e.enumsortorder)
  INTO v_status_labels
  FROM pg_catalog.pg_enum e
  JOIN pg_catalog.pg_type t ON e.enumtypid = t.oid
  JOIN pg_catalog.pg_namespace n ON t.typnamespace = n.oid
  WHERE n.nspname = 'public' AND t.typname = 'complaint_status';

  IF v_status_labels IS DISTINCT FROM ARRAY['submitted', 'under_review', 'in_progress', 'resolved', 'rejected']::TEXT[] THEN
    RAISE EXCEPTION 'Precondition Failed: public.complaint_status enum mismatch. Found: %', v_status_labels;
  END IF;

  -- 1.4 Verify public_reference does not already exist with incompatible definition
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'public_reference'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Column public.complaints.public_reference already exists. Inspect live schema before re-running.';
  END IF;

  -- 1.5 Verify existing immutability trigger is intact
  SELECT tgenabled INTO v_trigger_state
  FROM pg_catalog.pg_trigger
  WHERE tgrelid = 'public.complaints'::regclass
    AND tgname = 'trg_guard_complaint_status_update'
    AND NOT tgisinternal;

  IF v_trigger_state IS DISTINCT FROM 'O' THEN
    RAISE EXCEPTION 'Precondition Failed: Expected trigger trg_guard_complaint_status_update not active on public.complaints.';
  END IF;

  -- 1.6 Guard table size <= 50,000 rows for single-statement table rewrite
  SELECT pg_catalog.count(*) INTO v_row_count FROM public.complaints;
  IF v_row_count > 50000 THEN
    RAISE EXCEPTION 'Precondition Aborted: public.complaints has % rows (> 50,000 limit). Use the batched nullable backfill + CREATE UNIQUE INDEX CONCURRENTLY path instead.', v_row_count;
  END IF;

  -- 1.7 Capture exact row count and updated_at checksum before DDL rewrite
  SELECT COALESCE(
    pg_catalog.md5(pg_catalog.string_agg(id::text || ':' || pg_catalog.to_char(updated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US'), '|' ORDER BY id)),
    'EMPTY_TABLE'
  )
  INTO v_checksum
  FROM public.complaints;

  INSERT INTO _phase6_precheck_state (row_count, updated_at_checksum)
  VALUES (v_row_count, v_checksum);
END $$;

-- -----------------------------------------------------------------------------
-- 2. Add public_reference Column (Single Volatile-Default Rewrite) & Unique Constraint
-- -----------------------------------------------------------------------------
-- Volatile DEFAULT pg_catalog.gen_random_uuid() rewrites existing rows in-place with
-- independent 122-bit CSPRNG UUIDv4 tokens WITHOUT firing any BEFORE/AFTER UPDATE triggers.
ALTER TABLE public.complaints
  ADD COLUMN public_reference UUID NOT NULL DEFAULT pg_catalog.gen_random_uuid();

ALTER TABLE public.complaints
  ADD CONSTRAINT uq_complaints_public_reference UNIQUE (public_reference);

COMMENT ON COLUMN public.complaints.public_reference IS
  'Immutable, unguessable UUIDv4 public tracking reference (122-bit CSPRNG). Used solely by Phase 6 public endpoints; separate from internal primary key id and sequential complaint_number.';

-- -----------------------------------------------------------------------------
-- 3. Dedicated Immutability Guard Trigger for public_reference
-- -----------------------------------------------------------------------------
-- Does NOT alter guard_direct_complaint_status_update() or any existing trigger.
CREATE OR REPLACE FUNCTION public.guard_public_reference_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Security Violation: public_reference is immutable and cannot be modified.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_public_reference_immutable() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_public_reference_immutable() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_public_reference_immutable ON public.complaints;
CREATE TRIGGER trg_guard_public_reference_immutable
  BEFORE UPDATE ON public.complaints
  FOR EACH ROW
  WHEN (OLD.public_reference IS DISTINCT FROM NEW.public_reference)
  EXECUTE FUNCTION public.guard_public_reference_immutable();

-- -----------------------------------------------------------------------------
-- 4. Supporting Partial Indexes (Query-Justified Only)
-- -----------------------------------------------------------------------------
-- 4.1 Accelerates public_map_points(p_ward, p_category) excluding rejected & NULL-coord rows
CREATE INDEX IF NOT EXISTS idx_complaints_public_active_coords
  ON public.complaints (category, ward, created_at DESC)
  WHERE status <> 'rejected'::public.complaint_status
    AND latitude IS NOT NULL
    AND longitude IS NOT NULL;

-- 4.2 Accelerates deterministic pagination ordering in public_complaint_list()
CREATE INDEX IF NOT EXISTS idx_complaints_public_list
  ON public.complaints (created_at DESC, public_reference ASC)
  WHERE status <> 'rejected'::public.complaint_status;

-- 4.3 Accelerates MAX(created_at) lookup for 'resolved' transitions in resolution-time metrics
CREATE INDEX IF NOT EXISTS idx_history_resolved_lookup
  ON public.complaint_status_history (complaint_id, created_at DESC)
  WHERE status = 'resolved'::public.complaint_status;

-- -----------------------------------------------------------------------------
-- 5. Read-Only Public Accountability & Analytics Functions (STABLE, SECURITY DEFINER)
-- -----------------------------------------------------------------------------
-- Pending definition used consistently across all Phase 6 public metrics:
--   'pending' = unresolved, non-rejected active grievances, strictly:
--               status IN ('submitted', 'under_review', 'in_progress').
--
-- Suppression / Privacy Note:
--   Suppression thresholds (< 5 complaints folded into 'Other', and suppressed if 'Other' < 5)
--   provide modest k-anonymity protection, NOT formal anonymity or differential privacy
--   (small bucket counts may still be inferred via subtraction against citywide totals).

-- 5.1 Citywide Public Dashboard Summary
CREATE OR REPLACE FUNCTION public.public_dashboard_stats()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_total BIGINT;
  v_resolved BIGINT;
  v_pending BIGINT;
  v_rejected_raw BIGINT;
  v_rejected_suppressed BOOLEAN;
  v_rejected_out BIGINT;
  v_overdue BIGINT;
  v_no_deadline BIGINT;
  v_res_rate NUMERIC;
  v_avg_hours NUMERIC;
BEGIN
  SELECT
    pg_catalog.count(*) FILTER (WHERE b.status <> 'rejected'::public.complaint_status),
    pg_catalog.count(*) FILTER (WHERE b.status = 'resolved'::public.complaint_status),
    pg_catalog.count(*) FILTER (WHERE b.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)),
    pg_catalog.count(*) FILTER (WHERE b.status = 'rejected'::public.complaint_status),
    pg_catalog.count(*) FILTER (
      WHERE b.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)
        AND b.sla_deadline IS NOT NULL
        AND b.sla_deadline < pg_catalog.now()
    ),
    pg_catalog.count(*) FILTER (
      WHERE b.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)
        AND b.sla_deadline IS NULL
    )
  INTO v_total, v_resolved, v_pending, v_rejected_raw, v_overdue, v_no_deadline
  FROM public.complaints b;

  -- Apply rule-based suppression (< 5) to citywide rejected count
  IF v_rejected_raw < 5 THEN
    v_rejected_suppressed := TRUE;
    v_rejected_out := NULL;
  ELSE
    v_rejected_suppressed := FALSE;
    v_rejected_out := v_rejected_raw;
  END IF;

  -- Resolution rate excludes rejected complaints
  v_res_rate := pg_catalog.round((100.0 * v_resolved) / NULLIF(v_total, 0), 1);

  -- Average resolution hours strictly from created_at to MAX(resolved history created_at)
  SELECT pg_catalog.round(
    pg_catalog.avg(EXTRACT(EPOCH FROM (rt.resolved_at - rt.submitted_at)) / 3600.0)::numeric,
    2
  )
  INTO v_avg_hours
  FROM (
    SELECT
      c.id,
      c.created_at AS submitted_at,
      MAX(h.created_at) AS resolved_at
    FROM public.complaints c
    JOIN public.complaint_status_history h
      ON h.complaint_id = c.id
     AND h.status = 'resolved'::public.complaint_status
    WHERE c.status = 'resolved'::public.complaint_status
    GROUP BY c.id, c.created_at
    HAVING MAX(h.created_at) >= c.created_at
  ) rt;

  RETURN pg_catalog.jsonb_build_object(
    'total', v_total,
    'resolved', v_resolved,
    'pending', v_pending,
    'rejected', v_rejected_out,
    'rejected_suppressed', v_rejected_suppressed,
    'overdue', v_overdue,
    'no_deadline_count', v_no_deadline,
    'resolution_rate', v_res_rate,
    'avg_resolution_hours', v_avg_hours
  );
END;
$$;

-- 5.2 Ward-Wise Analytics with Threshold (< 5) Folding & Suppression
CREATE OR REPLACE FUNCTION public.public_ward_stats()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_rows JSONB;
BEGIN
  WITH per_complaint AS (
    SELECT
      COALESCE(NULLIF(pg_catalog.btrim(c.ward), ''), 'Unspecified') AS ward_name,
      c.status,
      c.sla_deadline,
      c.created_at,
      (
        SELECT MAX(h.created_at)
        FROM public.complaint_status_history h
        WHERE h.complaint_id = c.id
          AND h.status = 'resolved'::public.complaint_status
      ) AS resolved_at
    FROM public.complaints c
    WHERE c.status <> 'rejected'::public.complaint_status
  ),
  raw_wards AS (
    SELECT
      pc.ward_name,
      pg_catalog.count(*) AS total,
      pg_catalog.count(*) FILTER (WHERE pc.status = 'resolved'::public.complaint_status) AS resolved,
      pg_catalog.count(*) FILTER (WHERE pc.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)) AS unresolved,
      pg_catalog.count(*) FILTER (
        WHERE pc.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)
          AND pc.sla_deadline IS NOT NULL
          AND pc.sla_deadline < pg_catalog.now()
      ) AS overdue,
      pg_catalog.count(*) FILTER (
        WHERE pc.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)
          AND pc.sla_deadline IS NULL
      ) AS no_deadline_count,
      pg_catalog.avg(
        CASE
          WHEN pc.status = 'resolved'::public.complaint_status
           AND pc.resolved_at IS NOT NULL
           AND pc.resolved_at >= pc.created_at
          THEN EXTRACT(EPOCH FROM (pc.resolved_at - pc.created_at)) / 3600.0
          ELSE NULL
        END
      ) AS avg_hours_raw
    FROM per_complaint pc
    GROUP BY pc.ward_name
  ),
  major_wards AS (
    SELECT
      rw.ward_name AS ward,
      rw.total,
      rw.resolved,
      rw.unresolved,
      rw.overdue,
      rw.no_deadline_count,
      pg_catalog.round((100.0 * rw.resolved) / NULLIF(rw.total, 0), 1) AS resolution_rate,
      pg_catalog.round(rw.avg_hours_raw::numeric, 2) AS avg_resolution_hours,
      FALSE AS is_other,
      FALSE AS is_suppressed,
      1 AS sort_group
    FROM raw_wards rw
    WHERE rw.total >= 5
  ),
  other_bucket AS (
    SELECT
      'Other'::TEXT AS ward,
      CASE WHEN pg_catalog.count(*) < 5 THEN NULL ELSE pg_catalog.count(*) END AS total,
      CASE WHEN pg_catalog.count(*) < 5 THEN NULL ELSE pg_catalog.count(*) FILTER (WHERE pc.status = 'resolved'::public.complaint_status) END AS resolved,
      CASE WHEN pg_catalog.count(*) < 5 THEN NULL ELSE pg_catalog.count(*) FILTER (WHERE pc.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)) END AS unresolved,
      CASE WHEN pg_catalog.count(*) < 5 THEN NULL ELSE pg_catalog.count(*) FILTER (
        WHERE pc.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)
          AND pc.sla_deadline IS NOT NULL
          AND pc.sla_deadline < pg_catalog.now()
      ) END AS overdue,
      CASE WHEN pg_catalog.count(*) < 5 THEN NULL ELSE pg_catalog.count(*) FILTER (
        WHERE pc.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)
          AND pc.sla_deadline IS NULL
      ) END AS no_deadline_count,
      CASE WHEN pg_catalog.count(*) < 5 THEN NULL ELSE pg_catalog.round(
        (100.0 * pg_catalog.count(*) FILTER (WHERE pc.status = 'resolved'::public.complaint_status)) / NULLIF(pg_catalog.count(*), 0),
        1
      ) END AS resolution_rate,
      CASE WHEN pg_catalog.count(*) < 5 THEN NULL ELSE pg_catalog.round(
        pg_catalog.avg(
          CASE
            WHEN pc.status = 'resolved'::public.complaint_status
             AND pc.resolved_at IS NOT NULL
             AND pc.resolved_at >= pc.created_at
            THEN EXTRACT(EPOCH FROM (pc.resolved_at - pc.created_at)) / 3600.0
            ELSE NULL
          END
        )::numeric,
        2
      ) END AS avg_resolution_hours,
      TRUE AS is_other,
      (pg_catalog.count(*) < 5) AS is_suppressed,
      2 AS sort_group
    FROM per_complaint pc
    JOIN raw_wards rw ON rw.ward_name = pc.ward_name
    WHERE rw.total < 5
    HAVING pg_catalog.count(*) > 0
  ),
  combined AS (
    SELECT * FROM major_wards
    UNION ALL
    SELECT * FROM other_bucket
  )
  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'ward', cb.ward,
        'total', cb.total,
        'resolved', cb.resolved,
        'unresolved', cb.unresolved,
        'overdue', cb.overdue,
        'no_deadline_count', cb.no_deadline_count,
        'resolution_rate', cb.resolution_rate,
        'avg_resolution_hours', cb.avg_resolution_hours,
        'is_other', cb.is_other,
        'is_suppressed', cb.is_suppressed
      )
      ORDER BY cb.sort_group ASC, cb.total DESC NULLS LAST, cb.ward ASC
    ),
    '[]'::jsonb
  )
  INTO v_rows
  FROM combined cb;

  RETURN v_rows;
END;
$$;

-- 5.3 Department-Wise Analytics with Threshold (< 5) Folding & Suppression
CREATE OR REPLACE FUNCTION public.public_department_stats()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_rows JSONB;
BEGIN
  WITH per_dept_complaint AS (
    SELECT
      d.id AS dept_id,
      d.name AS department_name,
      d.code AS department_code,
      c.id AS complaint_id,
      c.status,
      c.sla_deadline,
      c.created_at,
      (
        SELECT MAX(h.created_at)
        FROM public.complaint_status_history h
        WHERE h.complaint_id = c.id
          AND h.status = 'resolved'::public.complaint_status
      ) AS resolved_at
    FROM public.departments d
    LEFT JOIN public.complaints c
      ON c.department_id = d.id
     AND c.status <> 'rejected'::public.complaint_status
    WHERE d.is_active = TRUE
  ),
  raw_depts AS (
    SELECT
      pdc.dept_id,
      pdc.department_name,
      pdc.department_code,
      pg_catalog.count(pdc.complaint_id) AS assigned_total,
      pg_catalog.count(pdc.complaint_id) FILTER (WHERE pdc.status = 'resolved'::public.complaint_status) AS resolved,
      pg_catalog.count(pdc.complaint_id) FILTER (WHERE pdc.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)) AS pending,
      pg_catalog.count(pdc.complaint_id) FILTER (
        WHERE pdc.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)
          AND pdc.sla_deadline IS NOT NULL
          AND pdc.sla_deadline < pg_catalog.now()
      ) AS overdue,
      pg_catalog.count(pdc.complaint_id) FILTER (
        WHERE pdc.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)
          AND pdc.sla_deadline IS NULL
      ) AS no_deadline_count,
      pg_catalog.avg(
        CASE
          WHEN pdc.status = 'resolved'::public.complaint_status
           AND pdc.resolved_at IS NOT NULL
           AND pdc.resolved_at >= pdc.created_at
          THEN EXTRACT(EPOCH FROM (pdc.resolved_at - pdc.created_at)) / 3600.0
          ELSE NULL
        END
      ) AS avg_hours_raw
    FROM per_dept_complaint pdc
    GROUP BY pdc.dept_id, pdc.department_name, pdc.department_code
  ),
  major_depts AS (
    SELECT
      rd.department_code,
      rd.department_name,
      rd.assigned_total,
      rd.resolved,
      rd.pending,
      rd.overdue,
      rd.no_deadline_count,
      pg_catalog.round((100.0 * rd.resolved) / NULLIF(rd.assigned_total, 0), 1) AS resolution_rate,
      pg_catalog.round(rd.avg_hours_raw::numeric, 2) AS avg_resolution_hours,
      FALSE AS is_other,
      FALSE AS is_suppressed,
      1 AS sort_group
    FROM raw_depts rd
    WHERE rd.assigned_total >= 5
  ),
  other_bucket AS (
    SELECT
      'other'::VARCHAR(50) AS department_code,
      'Other'::TEXT AS department_name,
      CASE WHEN pg_catalog.count(pdc.complaint_id) < 5 THEN NULL ELSE pg_catalog.count(pdc.complaint_id) END AS assigned_total,
      CASE WHEN pg_catalog.count(pdc.complaint_id) < 5 THEN NULL ELSE pg_catalog.count(pdc.complaint_id) FILTER (WHERE pdc.status = 'resolved'::public.complaint_status) END AS resolved,
      CASE WHEN pg_catalog.count(pdc.complaint_id) < 5 THEN NULL ELSE pg_catalog.count(pdc.complaint_id) FILTER (WHERE pdc.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)) END AS pending,
      CASE WHEN pg_catalog.count(pdc.complaint_id) < 5 THEN NULL ELSE pg_catalog.count(pdc.complaint_id) FILTER (
        WHERE pdc.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)
          AND pdc.sla_deadline IS NOT NULL
          AND pdc.sla_deadline < pg_catalog.now()
      ) END AS overdue,
      CASE WHEN pg_catalog.count(pdc.complaint_id) < 5 THEN NULL ELSE pg_catalog.count(pdc.complaint_id) FILTER (
        WHERE pdc.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)
          AND pdc.sla_deadline IS NULL
      ) END AS no_deadline_count,
      CASE WHEN pg_catalog.count(pdc.complaint_id) < 5 THEN NULL ELSE pg_catalog.round(
        (100.0 * pg_catalog.count(pdc.complaint_id) FILTER (WHERE pdc.status = 'resolved'::public.complaint_status)) / NULLIF(pg_catalog.count(pdc.complaint_id), 0),
        1
      ) END AS resolution_rate,
      CASE WHEN pg_catalog.count(pdc.complaint_id) < 5 THEN NULL ELSE pg_catalog.round(
        pg_catalog.avg(
          CASE
            WHEN pdc.status = 'resolved'::public.complaint_status
             AND pdc.resolved_at IS NOT NULL
             AND pdc.resolved_at >= pdc.created_at
            THEN EXTRACT(EPOCH FROM (pdc.resolved_at - pdc.created_at)) / 3600.0
            ELSE NULL
          END
        )::numeric,
        2
      ) END AS avg_resolution_hours,
      TRUE AS is_other,
      (pg_catalog.count(pdc.complaint_id) < 5) AS is_suppressed,
      2 AS sort_group
    FROM per_dept_complaint pdc
    JOIN raw_depts rd ON rd.dept_id = pdc.dept_id
    WHERE rd.assigned_total < 5
    HAVING pg_catalog.count(pdc.complaint_id) > 0
  ),
  combined AS (
    SELECT * FROM major_depts
    UNION ALL
    SELECT * FROM other_bucket
  )
  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'department_code', cb.department_code,
        'department_name', cb.department_name,
        'assigned_total', cb.assigned_total,
        'resolved', cb.resolved,
        'pending', cb.pending,
        'overdue', cb.overdue,
        'no_deadline_count', cb.no_deadline_count,
        'resolution_rate', cb.resolution_rate,
        'avg_resolution_hours', cb.avg_resolution_hours,
        'is_other', cb.is_other,
        'is_suppressed', cb.is_suppressed
      )
      ORDER BY cb.sort_group ASC, cb.assigned_total DESC NULLS LAST, cb.department_name ASC
    ),
    '[]'::jsonb
  )
  INTO v_rows
  FROM combined cb;

  RETURN v_rows;
END;
$$;

-- 5.4 Public Map Points (Rounded Coordinates Only; Excludes NULL Coords & Rejected)
-- Modest k-anonymity protection: when p_ward is specified and fewer than 5 matching
-- non-rejected complaints exist, aggregate counts (total_count, unmapped_count) are
-- suppressed (NULL) with count_suppressed = TRUE (subtraction against citywide totals remains possible).
CREATE OR REPLACE FUNCTION public.public_map_points(
  p_ward TEXT DEFAULT NULL,
  p_category TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_ward TEXT := NULLIF(pg_catalog.btrim(p_ward), '');
  v_category TEXT := NULLIF(pg_catalog.lower(pg_catalog.btrim(p_category)), '');
  v_points JSONB;
  v_mapped_total BIGINT;
  v_unmapped_raw BIGINT;
  v_matched_total BIGINT;
  v_truncated BOOLEAN;
  v_count_suppressed BOOLEAN;
  v_total_out BIGINT;
  v_unmapped_out BIGINT;
BEGIN
  IF v_ward IS NOT NULL AND pg_catalog.char_length(v_ward) > 100 THEN
    RAISE EXCEPTION 'Invalid Parameter: p_ward exceeds maximum length of 100 characters.'
      USING ERRCODE = 'P0400';
  END IF;

  IF v_category IS NOT NULL AND v_category NOT IN (
    'potholes', 'garbage', 'streetlights', 'water_leakage', 'drainage', 'public_infrastructure'
  ) THEN
    RAISE EXCEPTION 'Invalid Parameter: Unsupported civic category "%".', v_category
      USING ERRCODE = 'P0400';
  END IF;

  SELECT
    pg_catalog.count(*) FILTER (WHERE c.latitude IS NOT NULL AND c.longitude IS NOT NULL),
    pg_catalog.count(*) FILTER (WHERE c.latitude IS NULL OR c.longitude IS NULL)
  INTO v_mapped_total, v_unmapped_raw
  FROM public.complaints c
  WHERE c.status <> 'rejected'::public.complaint_status
    AND (v_ward IS NULL OR COALESCE(NULLIF(pg_catalog.btrim(c.ward), ''), 'Unspecified') = v_ward)
    AND (v_category IS NULL OR c.category = v_category);

  v_matched_total := v_mapped_total + v_unmapped_raw;
  v_truncated := (v_mapped_total > 1000);

  IF v_ward IS NOT NULL AND v_matched_total < 5 THEN
    v_count_suppressed := TRUE;
    v_total_out := NULL;
    v_unmapped_out := NULL;
  ELSE
    v_count_suppressed := FALSE;
    v_total_out := v_matched_total;
    v_unmapped_out := v_unmapped_raw;
  END IF;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'public_reference', pts.public_reference,
        'title', pts.title,
        'category', pts.category,
        'ward', pts.ward,
        'status', pts.status,
        'submitted_date', pts.submitted_date,
        'latitude', pts.latitude,
        'longitude', pts.longitude
      )
    ),
    '[]'::jsonb
  )
  INTO v_points
  FROM (
    SELECT
      c.public_reference,
      CASE c.category
        WHEN 'potholes' THEN 'Pothole & Road Damage Report'
        WHEN 'garbage' THEN 'Garbage & Waste Report'
        WHEN 'streetlights' THEN 'Broken Streetlight Report'
        WHEN 'water_leakage' THEN 'Water Supply & Leakage Report'
        WHEN 'drainage' THEN 'Drainage & Sewage Report'
        WHEN 'public_infrastructure' THEN 'Public Infrastructure Report'
        ELSE 'Municipal Civic Report'
      END AS title,
      c.category,
      COALESCE(NULLIF(pg_catalog.btrim(c.ward), ''), 'Unspecified') AS ward,
      c.status,
      (c.created_at AT TIME ZONE 'UTC')::date AS submitted_date,
      pg_catalog.round(c.latitude::numeric, 3)::double precision AS latitude,
      pg_catalog.round(c.longitude::numeric, 3)::double precision AS longitude
    FROM public.complaints c
    WHERE c.status <> 'rejected'::public.complaint_status
      AND c.latitude IS NOT NULL
      AND c.longitude IS NOT NULL
      AND (v_ward IS NULL OR COALESCE(NULLIF(pg_catalog.btrim(c.ward), ''), 'Unspecified') = v_ward)
      AND (v_category IS NULL OR c.category = v_category)
    ORDER BY c.created_at DESC, c.public_reference ASC
    LIMIT 1000
  ) pts;

  RETURN pg_catalog.jsonb_build_object(
    'points', v_points,
    'truncated', v_truncated,
    'total_count', v_total_out,
    'unmapped_count', v_unmapped_out,
    'count_suppressed', v_count_suppressed
  );
END;
$$;

-- 5.5 Paginated Public Explorer List (Hard Max Page Size = 50)
-- Modest k-anonymity protection: when p_ward is specified and fewer than 5 matching
-- non-rejected complaints exist, total_count is suppressed (NULL) with count_suppressed = TRUE.
CREATE OR REPLACE FUNCTION public.public_complaint_list(
  p_ward TEXT DEFAULT NULL,
  p_category TEXT DEFAULT NULL,
  p_status public.complaint_status DEFAULT NULL,
  p_page INT DEFAULT 1,
  p_page_size INT DEFAULT 20
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_ward TEXT := NULLIF(pg_catalog.btrim(p_ward), '');
  v_category TEXT := NULLIF(pg_catalog.lower(pg_catalog.btrim(p_category)), '');
  v_offset INT;
  v_total_raw BIGINT;
  v_count_suppressed BOOLEAN;
  v_total_out BIGINT;
  v_items JSONB;
BEGIN
  IF p_page IS NULL OR p_page < 1 THEN
    RAISE EXCEPTION 'Invalid Parameter: p_page must be an integer >= 1.'
      USING ERRCODE = 'P0400';
  END IF;

  IF p_page_size IS NULL OR p_page_size < 1 OR p_page_size > 50 THEN
    RAISE EXCEPTION 'Invalid Parameter: p_page_size must be between 1 and 50.'
      USING ERRCODE = 'P0400';
  END IF;

  IF v_ward IS NOT NULL AND pg_catalog.char_length(v_ward) > 100 THEN
    RAISE EXCEPTION 'Invalid Parameter: p_ward exceeds maximum length of 100 characters.'
      USING ERRCODE = 'P0400';
  END IF;

  IF v_category IS NOT NULL AND v_category NOT IN (
    'potholes', 'garbage', 'streetlights', 'water_leakage', 'drainage', 'public_infrastructure'
  ) THEN
    RAISE EXCEPTION 'Invalid Parameter: Unsupported civic category "%".', v_category
      USING ERRCODE = 'P0400';
  END IF;

  IF p_status = 'rejected'::public.complaint_status THEN
    RAISE EXCEPTION 'Invalid Parameter: Rejected complaints are excluded from public explorer.'
      USING ERRCODE = 'P0400';
  END IF;

  v_offset := (p_page - 1) * p_page_size;

  SELECT pg_catalog.count(*)
  INTO v_total_raw
  FROM public.complaints c
  WHERE c.status <> 'rejected'::public.complaint_status
    AND (v_ward IS NULL OR COALESCE(NULLIF(pg_catalog.btrim(c.ward), ''), 'Unspecified') = v_ward)
    AND (v_category IS NULL OR c.category = v_category)
    AND (p_status IS NULL OR c.status = p_status);

  IF v_ward IS NOT NULL AND v_total_raw < 5 THEN
    v_count_suppressed := TRUE;
    v_total_out := NULL;
  ELSE
    v_count_suppressed := FALSE;
    v_total_out := v_total_raw;
  END IF;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'public_reference', rows.public_reference,
        'title', rows.title,
        'category', rows.category,
        'ward', rows.ward,
        'status', rows.status,
        'submitted_date', rows.submitted_date,
        'latitude', rows.latitude,
        'longitude', rows.longitude
      )
    ),
    '[]'::jsonb
  )
  INTO v_items
  FROM (
    SELECT
      c.public_reference,
      CASE c.category
        WHEN 'potholes' THEN 'Pothole & Road Damage Report'
        WHEN 'garbage' THEN 'Garbage & Waste Report'
        WHEN 'streetlights' THEN 'Broken Streetlight Report'
        WHEN 'water_leakage' THEN 'Water Supply & Leakage Report'
        WHEN 'drainage' THEN 'Drainage & Sewage Report'
        WHEN 'public_infrastructure' THEN 'Public Infrastructure Report'
        ELSE 'Municipal Civic Report'
      END AS title,
      c.category,
      COALESCE(NULLIF(pg_catalog.btrim(c.ward), ''), 'Unspecified') AS ward,
      c.status,
      (c.created_at AT TIME ZONE 'UTC')::date AS submitted_date,
      CASE WHEN c.latitude IS NOT NULL THEN pg_catalog.round(c.latitude::numeric, 3)::double precision ELSE NULL END AS latitude,
      CASE WHEN c.longitude IS NOT NULL THEN pg_catalog.round(c.longitude::numeric, 3)::double precision ELSE NULL END AS longitude
    FROM public.complaints c
    WHERE c.status <> 'rejected'::public.complaint_status
      AND (v_ward IS NULL OR COALESCE(NULLIF(pg_catalog.btrim(c.ward), ''), 'Unspecified') = v_ward)
      AND (v_category IS NULL OR c.category = v_category)
      AND (p_status IS NULL OR c.status = p_status)
    ORDER BY c.created_at DESC, c.public_reference ASC
    LIMIT p_page_size
    OFFSET v_offset
  ) rows;

  RETURN pg_catalog.jsonb_build_object(
    'items', v_items,
    'total_count', v_total_out,
    'count_suppressed', v_count_suppressed,
    'page', p_page,
    'page_size', p_page_size
  );
END;
$$;

-- 5.6 Exact-Match Public Complaint Detail (Strict Field Allow-List)
-- Note: Backend (FastAPI) must validate UUID syntax before calling this RPC
-- and return HTTP 404 for malformed UUID inputs or NULL returns.
CREATE OR REPLACE FUNCTION public.public_complaint_detail(
  p_reference UUID
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_result JSONB;
BEGIN
  IF p_reference IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: p_reference must be a valid non-null UUID.'
      USING ERRCODE = 'P0400';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'public_reference', c.public_reference,
    'title', CASE c.category
      WHEN 'potholes' THEN 'Pothole & Road Damage Report'
      WHEN 'garbage' THEN 'Garbage & Waste Report'
      WHEN 'streetlights' THEN 'Broken Streetlight Report'
      WHEN 'water_leakage' THEN 'Water Supply & Leakage Report'
      WHEN 'drainage' THEN 'Drainage & Sewage Report'
      WHEN 'public_infrastructure' THEN 'Public Infrastructure Report'
      ELSE 'Municipal Civic Report'
    END,
    'category', c.category,
    'ward', COALESCE(NULLIF(pg_catalog.btrim(c.ward), ''), 'Unspecified'),
    'status', c.status,
    'submitted_date', (c.created_at AT TIME ZONE 'UTC')::date,
    'latitude', CASE WHEN c.latitude IS NOT NULL THEN pg_catalog.round(c.latitude::numeric, 3)::double precision ELSE NULL END,
    'longitude', CASE WHEN c.longitude IS NOT NULL THEN pg_catalog.round(c.longitude::numeric, 3)::double precision ELSE NULL END
  )
  INTO v_result
  FROM public.complaints c
  WHERE c.public_reference = p_reference
    AND c.status <> 'rejected'::public.complaint_status;

  RETURN v_result;
END;
$$;

-- -----------------------------------------------------------------------------
-- 6. Function Ownership & Privilege Hardening (service_role EXECUTE Only)
-- -----------------------------------------------------------------------------
ALTER FUNCTION public.public_dashboard_stats() OWNER TO postgres;
ALTER FUNCTION public.public_ward_stats() OWNER TO postgres;
ALTER FUNCTION public.public_department_stats() OWNER TO postgres;
ALTER FUNCTION public.public_map_points(TEXT, TEXT) OWNER TO postgres;
ALTER FUNCTION public.public_complaint_list(TEXT, TEXT, public.complaint_status, INT, INT) OWNER TO postgres;
ALTER FUNCTION public.public_complaint_detail(UUID) OWNER TO postgres;

REVOKE ALL ON FUNCTION public.public_dashboard_stats() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.public_ward_stats() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.public_department_stats() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.public_map_points(TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.public_complaint_list(TEXT, TEXT, public.complaint_status, INT, INT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.public_complaint_detail(UUID) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.public_dashboard_stats() TO service_role;
GRANT EXECUTE ON FUNCTION public.public_ward_stats() TO service_role;
GRANT EXECUTE ON FUNCTION public.public_department_stats() TO service_role;
GRANT EXECUTE ON FUNCTION public.public_map_points(TEXT, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.public_complaint_list(TEXT, TEXT, public.complaint_status, INT, INT) TO service_role;
GRANT EXECUTE ON FUNCTION public.public_complaint_detail(UUID) TO service_role;

-- -----------------------------------------------------------------------------
-- 7. Legacy View public.public_complaints — Anon Access Revocation
-- -----------------------------------------------------------------------------
-- Pre-Check (Verified from repository code inspection):
--   Searched frontend/src and backend/app for references to 'public_complaints'.
--   Result: ZERO files in frontend/src or backend/app query public.public_complaints.
--   (Phase 3/4 citizen pages query authenticated complaints + public_complaint_history;
--    ExploreIssuesPage currently uses local mock data until Phase 6.4 connects FastAPI.)
--   Therefore, revoking anon SELECT prevents unauthenticated exposure of officer_name,
--   sla_deadline, and rejected reports via the legacy view without breaking existing app code.
REVOKE SELECT ON public.public_complaints FROM PUBLIC, anon;

-- -----------------------------------------------------------------------------
-- 8. Post-Migration Verification Assertions
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_pre RECORD;
  v_post_count BIGINT;
  v_distinct_count BIGINT;
  v_null_count BIGINT;
  v_post_checksum TEXT;
  v_granted_insert_cols TEXT[];
  v_expected_insert_cols TEXT[] := ARRAY[
    'category', 'citizen_id', 'description', 'idempotency_key', 'image_url',
    'latitude', 'location', 'longitude', 'title', 'ward'
  ];
  v_trig_state CHAR;
  v_fn RECORD;
  v_list_res JSONB;
  v_det_res JSONB;
  v_sample_ref UUID;
  v_expected_keys TEXT[] := ARRAY[
    'category', 'latitude', 'longitude', 'public_reference',
    'status', 'submitted_date', 'title', 'ward'
  ];
  v_actual_keys TEXT[];
BEGIN
  -- 8.1 Verify public_reference populated uniquely with zero NULLs
  SELECT * INTO v_pre FROM _phase6_precheck_state;

  SELECT
    pg_catalog.count(*),
    pg_catalog.count(DISTINCT public_reference),
    pg_catalog.count(*) FILTER (WHERE public_reference IS NULL),
    COALESCE(
      pg_catalog.md5(pg_catalog.string_agg(id::text || ':' || pg_catalog.to_char(updated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US'), '|' ORDER BY id)),
      'EMPTY_TABLE'
    )
  INTO v_post_count, v_distinct_count, v_null_count, v_post_checksum
  FROM public.complaints;

  IF v_post_count <> v_pre.row_count THEN
    RAISE EXCEPTION 'Verification Failed: Row count mismatch (pre %, post %).', v_pre.row_count, v_post_count;
  END IF;
  IF v_null_count > 0 THEN
    RAISE EXCEPTION 'Verification Failed: % rows have NULL public_reference.', v_null_count;
  END IF;
  IF v_post_count <> v_distinct_count THEN
    RAISE EXCEPTION 'Verification Failed: Duplicate public_reference detected (total %, distinct %).', v_post_count, v_distinct_count;
  END IF;

  -- 8.2 Verify existing updated_at values were 100% untouched by DDL rewrite
  IF v_post_checksum IS DISTINCT FROM v_pre.updated_at_checksum THEN
    RAISE EXCEPTION 'Verification Failed: Existing updated_at checksum changed during migration!';
  END IF;

  -- 8.3 Confirm public_reference has zero INSERT/UPDATE grants for anon/authenticated
  -- and Phase 3.3.1 exact 10-column INSERT grant for authenticated is unchanged
  IF pg_catalog.has_column_privilege('authenticated', 'public.complaints', 'public_reference', 'INSERT') OR
     pg_catalog.has_column_privilege('authenticated', 'public.complaints', 'public_reference', 'UPDATE') OR
     pg_catalog.has_column_privilege('anon', 'public.complaints', 'public_reference', 'INSERT') OR
     pg_catalog.has_column_privilege('anon', 'public.complaints', 'public_reference', 'UPDATE') THEN
    RAISE EXCEPTION 'Verification Failed: Client roles hold INSERT or UPDATE privileges on public_reference.';
  END IF;

  SELECT pg_catalog.array_agg(column_name ORDER BY column_name)
  INTO v_granted_insert_cols
  FROM information_schema.column_privileges
  WHERE table_schema = 'public' AND table_name = 'complaints'
    AND grantee = 'authenticated' AND privilege_type = 'INSERT';

  IF v_granted_insert_cols IS DISTINCT FROM v_expected_insert_cols THEN
    RAISE EXCEPTION 'Verification Failed: Authenticated INSERT columns drifted. Expected %, got %', v_expected_insert_cols, v_granted_insert_cols;
  END IF;

  -- 8.4 Verify immutability trigger exists and is enabled
  SELECT tgenabled INTO v_trig_state
  FROM pg_catalog.pg_trigger
  WHERE tgrelid = 'public.complaints'::regclass
    AND tgname = 'trg_guard_public_reference_immutable'
    AND NOT tgisinternal;

  IF v_trig_state IS DISTINCT FROM 'O' THEN
    RAISE EXCEPTION 'Verification Failed: Trigger trg_guard_public_reference_immutable is missing or disabled.';
  END IF;

  -- 8.5 Verify legacy public.public_complaints no longer readable by anon
  IF pg_catalog.has_table_privilege('anon', 'public.public_complaints', 'SELECT') THEN
    RAISE EXCEPTION 'Verification Failed: anon still has SELECT privilege on legacy public.public_complaints.';
  END IF;

  -- 8.6 Verify exact function signatures, STABLE, SECURITY DEFINER, owner=postgres, search_path=''
  IF to_regprocedure('public.public_dashboard_stats()') IS NULL OR
     to_regprocedure('public.public_ward_stats()') IS NULL OR
     to_regprocedure('public.public_department_stats()') IS NULL OR
     to_regprocedure('public.public_map_points(text,text)') IS NULL OR
     to_regprocedure('public.public_complaint_list(text,text,public.complaint_status,integer,integer)') IS NULL OR
     to_regprocedure('public.public_complaint_detail(uuid)') IS NULL THEN
    RAISE EXCEPTION 'Verification Failed: One or more Phase 6 public RPC signatures are missing.';
  END IF;

  FOR v_fn IN
    SELECT
      p.oid,
      p.proname,
      p.prosecdef,
      p.provolatile,
      r.rolname AS owner_name,
      p.proconfig
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    JOIN pg_catalog.pg_roles r ON r.oid = p.proowner
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'public_dashboard_stats', 'public_ward_stats', 'public_department_stats',
        'public_map_points', 'public_complaint_list', 'public_complaint_detail'
      )
  LOOP
    IF NOT v_fn.prosecdef THEN
      RAISE EXCEPTION 'Verification Failed: % is not SECURITY DEFINER.', v_fn.proname;
    END IF;
    IF v_fn.provolatile <> 's' THEN
      RAISE EXCEPTION 'Verification Failed: % is not STABLE (provolatile=%).', v_fn.proname, v_fn.provolatile;
    END IF;
    IF v_fn.owner_name <> 'postgres' THEN
      RAISE EXCEPTION 'Verification Failed: % owner is %, expected postgres.', v_fn.proname, v_fn.owner_name;
    END IF;
    IF v_fn.proconfig IS NULL OR NOT EXISTS (
      SELECT 1 FROM pg_catalog.unnest(v_fn.proconfig) cfg WHERE cfg ~ '^search_path=(|"")$'
    ) THEN
      RAISE EXCEPTION 'Verification Failed: % missing fixed empty search_path.', v_fn.proname;
    END IF;
    IF pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE') OR
       pg_catalog.has_function_privilege('authenticated', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Verification Failed: Client role has EXECUTE on %.', v_fn.proname;
    END IF;
    IF NOT pg_catalog.has_function_privilege('service_role', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Verification Failed: service_role missing EXECUTE on %.', v_fn.proname;
    END IF;
  END LOOP;

  -- 8.7 Verify required supporting indexes exist
  IF to_regclass('public.uq_complaints_public_reference') IS NULL THEN
    RAISE EXCEPTION 'Verification Failed: Backing unique index uq_complaints_public_reference missing.';
  END IF;
  IF to_regclass('public.idx_complaints_public_active_coords') IS NULL OR
     to_regclass('public.idx_complaints_public_list') IS NULL OR
     to_regclass('public.idx_history_resolved_lookup') IS NULL THEN
    RAISE EXCEPTION 'Verification Failed: One or more Phase 6 supporting indexes are missing.';
  END IF;

  -- 8.8 Smoke-test all 6 public functions & assert strict field allow-list keys
  PERFORM public.public_dashboard_stats();
  PERFORM public.public_ward_stats();
  PERFORM public.public_department_stats();
  PERFORM public.public_map_points(NULL, NULL);
  v_list_res := public.public_complaint_list(NULL, NULL, NULL, 1, 20);

  IF public.public_complaint_detail('00000000-0000-0000-0000-000000000000'::uuid) IS NOT NULL THEN
    RAISE EXCEPTION 'Verification Failed: public_complaint_detail should return NULL for missing UUID.';
  END IF;

  IF pg_catalog.jsonb_array_length(v_list_res -> 'items') > 0 THEN
    SELECT pg_catalog.array_agg(k ORDER BY k)
    INTO v_actual_keys
    FROM pg_catalog.jsonb_object_keys((v_list_res -> 'items') -> 0) AS k;

    IF v_actual_keys IS DISTINCT FROM v_expected_keys THEN
      RAISE EXCEPTION 'Verification Failed: List item JSON keys mismatch. Expected %, got %', v_expected_keys, v_actual_keys;
    END IF;

    v_sample_ref := (((v_list_res -> 'items') -> 0) ->> 'public_reference')::uuid;
    v_det_res := public.public_complaint_detail(v_sample_ref);
    IF v_det_res IS NULL THEN
      RAISE EXCEPTION 'Verification Failed: public_complaint_detail returned NULL for active reference %.', v_sample_ref;
    END IF;

    SELECT pg_catalog.array_agg(k ORDER BY k)
    INTO v_actual_keys
    FROM pg_catalog.jsonb_object_keys(v_det_res) AS k;

    IF v_actual_keys IS DISTINCT FROM v_expected_keys THEN
      RAISE EXCEPTION 'Verification Failed: Detail JSON keys mismatch. Expected %, got %', v_expected_keys, v_actual_keys;
    END IF;
  END IF;
END $$;
$install$;
END;
$stage$;

-- Service deadlines and escalation
DO $stage$
BEGIN
  IF to_regclass('public.sweep_runs') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Exhaustive Precondition Checks
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_cat_check TEXT;
  v_missing_cols TEXT;
  v_missing_roles TEXT;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'complaints') THEN
    RAISE EXCEPTION 'Precondition Failed: public.complaints does not exist.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'departments') THEN
    RAISE EXCEPTION 'Precondition Failed: public.departments does not exist.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'officers') THEN
    RAISE EXCEPTION 'Precondition Failed: public.officers does not exist.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'profiles') THEN
    RAISE EXCEPTION 'Precondition Failed: public.profiles does not exist.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'complaint_status_history') THEN
    RAISE EXCEPTION 'Precondition Failed: public.complaint_status_history does not exist.';
  END IF;

  -- Verify public.user_role enum exists with expected labels: citizen, officer, admin
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
    WHERE n.nspname = 'public' AND t.typname = 'user_role' AND t.typtype = 'e'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Enum type public.user_role does not exist.';
  END IF;

  SELECT pg_catalog.string_agg(lbl, ', ')
  INTO v_missing_roles
  FROM pg_catalog.unnest(ARRAY['citizen', 'officer', 'admin']) AS lbl
  WHERE NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_enum e
    JOIN pg_catalog.pg_type t ON t.oid = e.enumtypid
    JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
    WHERE n.nspname = 'public' AND t.typname = 'user_role' AND e.enumlabel = lbl
  );

  IF v_missing_roles IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Enum public.user_role is missing required label(s): %.', v_missing_roles;
  END IF;

  -- Verify required columns on profiles, officers, and complaints
  SELECT pg_catalog.string_agg(req.tbl || '.' || req.col, ', ')
  INTO v_missing_cols
  FROM (VALUES
    ('profiles', 'role'),
    ('profiles', 'created_at'),
    ('officers', 'profile_id'),
    ('officers', 'is_active'),
    ('officers', 'department_id'),
    ('complaints', 'complaint_number'),
    ('complaints', 'assigned_officer_id'),
    ('complaints', 'department_id'),
    ('complaints', 'category'),
    ('complaints', 'sla_deadline'),
    ('complaints', 'created_at'),
    ('complaints', 'updated_at')
  ) AS req(tbl, col)
  WHERE NOT EXISTS (
    SELECT 1
    FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = req.tbl
      AND c.column_name = req.col
  );

  IF v_missing_cols IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Missing required column(s): %.', v_missing_cols;
  END IF;

  IF to_regprocedure('public.is_admin()') IS NULL OR
     to_regprocedure('public.get_current_officer_id()') IS NULL OR
     to_regprocedure('public.get_current_officer_department_id()') IS NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Required Phase 2/4.1 auth helper functions are missing.';
  END IF;

  -- Confirm complaints.category uses the exact six expected municipal categories
  SELECT pg_catalog.pg_get_constraintdef(c.oid) INTO v_cat_check
  FROM pg_catalog.pg_constraint c
  WHERE c.conrelid = 'public.complaints'::regclass
    AND c.contype = 'c'
    AND pg_catalog.pg_get_constraintdef(c.oid) ILIKE '%category%'
    AND pg_catalog.pg_get_constraintdef(c.oid) ILIKE '%public_infrastructure%'
  LIMIT 1;

  IF v_cat_check IS NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Expected category CHECK constraint not found on public.complaints.';
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Category SLA Rules (Exact 6 Categories, Admin-Managed via RPC)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.category_sla_rules (
  category VARCHAR(50) PRIMARY KEY CHECK (
    category IN ('potholes', 'garbage', 'streetlights', 'water_leakage', 'drainage', 'public_infrastructure')
  ),
  sla_hours INT NOT NULL CHECK (sla_hours > 0 AND sla_hours <= 8760),
  reminder_before_hours INT NOT NULL CHECK (reminder_before_hours >= 0 AND reminder_before_hours < sla_hours),
  level2_after_hours INT NOT NULL CHECK (level2_after_hours >= 0),
  level3_after_hours INT NOT NULL CHECK (level3_after_hours > level2_after_hours),
  updated_by UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

ALTER TABLE public.category_sla_rules ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.category_sla_rules FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.category_sla_rules TO authenticated;

DROP POLICY IF EXISTS "Staff and admins can read category SLA rules" ON public.category_sla_rules;
CREATE POLICY "Staff and admins can read category SLA rules"
  ON public.category_sla_rules
  FOR SELECT TO authenticated
  USING (
    (SELECT public.is_admin()) OR
    (SELECT public.get_current_officer_id()) IS NOT NULL
  );

-- Guard to disallow inserting additional categories or deleting seeded categories
CREATE OR REPLACE FUNCTION public.guard_category_sla_rules_lock()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'Category SLA rules cannot be deleted.' USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'UPDATE' THEN
    IF NEW.category IS DISTINCT FROM OLD.category THEN
      RAISE EXCEPTION 'Category key in category_sla_rules cannot be altered.' USING ERRCODE = '42501';
    END IF;
    NEW.updated_at := pg_catalog.now();
  END IF;
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.guard_category_sla_rules_lock() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_category_sla_rules_lock() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_category_sla_rules_lock ON public.category_sla_rules;
CREATE TRIGGER trg_guard_category_sla_rules_lock
  BEFORE UPDATE OR DELETE ON public.category_sla_rules
  FOR EACH ROW EXECUTE FUNCTION public.guard_category_sla_rules_lock();

-- Seed exact 6 categories aligned with departments.default_sla_hours / frontend SLA config
INSERT INTO public.category_sla_rules (category, sla_hours, reminder_before_hours, level2_after_hours, level3_after_hours)
VALUES
  ('potholes', 48, 12, 24, 72),
  ('garbage', 24, 6, 12, 36),
  ('streetlights', 36, 8, 18, 48),
  ('water_leakage', 18, 4, 12, 36),
  ('drainage', 24, 6, 12, 36),
  ('public_infrastructure', 72, 12, 24, 72)
ON CONFLICT (category) DO NOTHING;

-- -----------------------------------------------------------------------------
-- 3. Explicit Department Heads Mapping (Admin-Managed, 1 Active Head per Dept)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.department_heads (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  department_id UUID NOT NULL REFERENCES public.departments(id) ON DELETE RESTRICT,
  profile_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  active BOOLEAN NOT NULL DEFAULT TRUE,
  assigned_by UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  deactivated_at TIMESTAMPTZ NULL
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_department_heads_active_dept
  ON public.department_heads (department_id)
  WHERE active = TRUE;

CREATE INDEX IF NOT EXISTS idx_department_heads_active_profile
  ON public.department_heads (profile_id)
  WHERE active = TRUE;

ALTER TABLE public.department_heads ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.department_heads FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.department_heads TO authenticated;

DROP POLICY IF EXISTS "Department heads readable by admins, self, or department officers" ON public.department_heads;
CREATE POLICY "Department heads readable by admins, self, or department officers"
  ON public.department_heads
  FOR SELECT TO authenticated
  USING (
    (SELECT public.is_admin()) OR
    profile_id = (SELECT auth.uid()) OR
    department_id = (SELECT public.get_current_officer_department_id())
  );

-- Helper: returns active department head profile_id & officer_id ONLY if department & staff role remain active
CREATE OR REPLACE FUNCTION public.get_active_department_head(p_department_id UUID)
RETURNS TABLE (
  head_profile_id UUID,
  head_officer_id UUID
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT
    dh.profile_id AS head_profile_id,
    o.id AS head_officer_id
  FROM public.department_heads dh
  JOIN public.departments d ON d.id = dh.department_id AND d.is_active = TRUE
  JOIN public.profiles p ON p.id = dh.profile_id
  LEFT JOIN public.officers o ON o.profile_id = dh.profile_id AND o.department_id = dh.department_id
  WHERE dh.department_id = p_department_id
    AND dh.active = TRUE
    AND (
      p.role = 'admin'::public.user_role OR
      (p.role = 'officer'::public.user_role AND o.id IS NOT NULL AND o.is_active = TRUE)
    )
  LIMIT 1;
$$;

ALTER FUNCTION public.get_active_department_head(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_active_department_head(UUID) FROM PUBLIC, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 4. Complaint SLA Tracking State (Decoupled from complaints.updated_at)
-- -----------------------------------------------------------------------------
-- Keeps background sweep mutations out of public.complaints so admin/officer
-- optimistic concurrency checks on complaints.updated_at never break falsely.
CREATE TABLE IF NOT EXISTS public.complaint_sla_state (
  complaint_id UUID PRIMARY KEY REFERENCES public.complaints(id) ON DELETE RESTRICT,
  current_level INT NOT NULL DEFAULT 0 CHECK (current_level BETWEEN 0 AND 3),
  overdue_marked_at TIMESTAMPTZ NULL,
  last_escalated_at TIMESTAMPTZ NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

ALTER TABLE public.complaint_sla_state ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.complaint_sla_state FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.complaint_sla_state TO authenticated;

DROP POLICY IF EXISTS "SLA state readable by admins, assigned officer, or active dept head" ON public.complaint_sla_state;
CREATE POLICY "SLA state readable by admins, assigned officer, or active dept head"
  ON public.complaint_sla_state
  FOR SELECT TO authenticated
  USING (
    (SELECT public.is_admin()) OR
    EXISTS (
      SELECT 1 FROM public.complaints c
      WHERE c.id = complaint_sla_state.complaint_id
        AND (
          c.assigned_officer_id = (SELECT public.get_current_officer_id()) OR
          EXISTS (
            SELECT 1 FROM public.department_heads dh
            WHERE dh.department_id = c.department_id
              AND dh.profile_id = (SELECT auth.uid())
              AND dh.active = TRUE
          )
        )
    )
  );

-- -----------------------------------------------------------------------------
-- 5. Immutable Complaint Escalation History Table
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.complaint_escalations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  from_level INT NOT NULL CHECK (from_level BETWEEN 0 AND 2),
  to_level INT NOT NULL CHECK (to_level BETWEEN 1 AND 3 AND to_level = from_level + 1),
  status TEXT NOT NULL DEFAULT 'completed' CHECK (status IN ('completed', 'blocked')),
  reason TEXT NOT NULL CHECK (length(btrim(reason)) >= 3),
  triggered_by TEXT NOT NULL CHECK (triggered_by IN ('system', 'admin')),
  triggered_by_profile_id UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  recipient_profile_id UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  recipient_officer_id UUID NULL REFERENCES public.officers(id) ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT chk_escalation_recipient_required_when_completed CHECK (
    (status = 'completed' AND recipient_profile_id IS NOT NULL) OR
    (status = 'blocked' AND recipient_profile_id IS NULL)
  ),
  CONSTRAINT chk_escalation_actor_integrity CHECK (
    (triggered_by = 'admin' AND triggered_by_profile_id IS NOT NULL) OR
    (triggered_by = 'system' AND triggered_by_profile_id IS NULL)
  )
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_complaint_escalations_completed_level
  ON public.complaint_escalations (complaint_id, to_level)
  WHERE status = 'completed';

CREATE UNIQUE INDEX IF NOT EXISTS uq_complaint_escalations_blocked_reason
  ON public.complaint_escalations (complaint_id, to_level, reason)
  WHERE status = 'blocked';

CREATE INDEX IF NOT EXISTS idx_complaint_escalations_complaint_created
  ON public.complaint_escalations (complaint_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_complaint_escalations_status_created
  ON public.complaint_escalations (status, created_at DESC);

ALTER TABLE public.complaint_escalations ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.complaint_escalations FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.complaint_escalations TO authenticated;

-- Reassigned previous officers and inactive department heads lose read access immediately
DROP POLICY IF EXISTS "Escalations readable by admins, current officer, or active dept head" ON public.complaint_escalations;
CREATE POLICY "Escalations readable by admins, current officer, or active dept head"
  ON public.complaint_escalations
  FOR SELECT TO authenticated
  USING (
    (SELECT public.is_admin()) OR
    EXISTS (
      SELECT 1 FROM public.complaints c
      WHERE c.id = complaint_escalations.complaint_id
        AND (
          c.assigned_officer_id = (SELECT public.get_current_officer_id()) OR
          EXISTS (
            SELECT 1 FROM public.department_heads dh
            WHERE dh.department_id = c.department_id
              AND dh.profile_id = (SELECT auth.uid())
              AND dh.active = TRUE
          )
        )
    )
  );

-- Immutability guards (no UPDATE, DELETE, TRUNCATE) matching Phase 4.3 pattern
CREATE OR REPLACE FUNCTION public.guard_immutable_complaint_escalations()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Complaint escalation records are strictly immutable and cannot be updated, deleted, or truncated.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_complaint_escalations() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_complaint_escalations() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_immutable_complaint_escalations ON public.complaint_escalations;
CREATE TRIGGER trg_guard_immutable_complaint_escalations
  BEFORE UPDATE OR DELETE ON public.complaint_escalations
  FOR EACH ROW EXECUTE FUNCTION public.guard_immutable_complaint_escalations();

DROP TRIGGER IF EXISTS trg_guard_immutable_complaint_escalations_truncate ON public.complaint_escalations;
CREATE TRIGGER trg_guard_immutable_complaint_escalations_truncate
  BEFORE TRUNCATE ON public.complaint_escalations
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_immutable_complaint_escalations();

-- -----------------------------------------------------------------------------
-- 6. Immutable Complaint Reminders Table (Dedupe per complaint, kind, recipient)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.complaint_reminders (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  kind TEXT NOT NULL CHECK (kind IN ('pre_deadline', 'overdue')),
  recipient_officer_id UUID NOT NULL REFERENCES public.officers(id) ON DELETE RESTRICT,
  recipient_profile_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT uq_complaint_reminders_dedupe UNIQUE (complaint_id, kind, recipient_officer_id)
);

CREATE INDEX IF NOT EXISTS idx_complaint_reminders_officer_created
  ON public.complaint_reminders (recipient_officer_id, created_at DESC);

ALTER TABLE public.complaint_reminders ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.complaint_reminders FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.complaint_reminders TO authenticated;

DROP POLICY IF EXISTS "Reminders readable by admins or currently assigned officer" ON public.complaint_reminders;
CREATE POLICY "Reminders readable by admins or currently assigned officer"
  ON public.complaint_reminders
  FOR SELECT TO authenticated
  USING (
    (SELECT public.is_admin()) OR
    EXISTS (
      SELECT 1 FROM public.complaints c
      WHERE c.id = complaint_reminders.complaint_id
        AND c.assigned_officer_id = (SELECT public.get_current_officer_id())
    )
  );

CREATE OR REPLACE FUNCTION public.guard_immutable_complaint_reminders()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Complaint reminder audit records are strictly immutable and cannot be updated, deleted, or truncated.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_complaint_reminders() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_complaint_reminders() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_immutable_complaint_reminders ON public.complaint_reminders;
CREATE TRIGGER trg_guard_immutable_complaint_reminders
  BEFORE UPDATE OR DELETE ON public.complaint_reminders
  FOR EACH ROW EXECUTE FUNCTION public.guard_immutable_complaint_reminders();

DROP TRIGGER IF EXISTS trg_guard_immutable_complaint_reminders_truncate ON public.complaint_reminders;
CREATE TRIGGER trg_guard_immutable_complaint_reminders_truncate
  BEFORE TRUNCATE ON public.complaint_reminders
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_immutable_complaint_reminders();

-- -----------------------------------------------------------------------------
-- 7. In-App Notifications Table (Transactional + Idempotent + Reassignment-Safe)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.notifications (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  recipient_profile_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  complaint_id UUID NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  kind TEXT NOT NULL CHECK (kind IN ('reminder', 'escalation', 'escalation_blocked', 'assignment')),
  title TEXT NOT NULL,
  message TEXT NOT NULL,
  event_key TEXT NOT NULL,
  is_read BOOLEAN NOT NULL DEFAULT FALSE,
  read_at TIMESTAMPTZ NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT uq_notifications_recipient_event UNIQUE (recipient_profile_id, event_key)
);

CREATE INDEX IF NOT EXISTS idx_notifications_recipient_unread_created
  ON public.notifications (recipient_profile_id, is_read, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_notifications_complaint
  ON public.notifications (complaint_id)
  WHERE complaint_id IS NOT NULL;

ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.notifications FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.notifications TO authenticated;

-- Post-reassignment safety: non-admin previous officers cannot read notifications for complaints
-- they are no longer assigned to (and not currently active head of).
DROP POLICY IF EXISTS "Notifications readable by authorized current recipient" ON public.notifications;
CREATE POLICY "Notifications readable by authorized current recipient"
  ON public.notifications
  FOR SELECT TO authenticated
  USING (
    recipient_profile_id = (SELECT auth.uid())
    AND (
      (SELECT public.is_admin()) OR
      complaint_id IS NULL OR
      EXISTS (
        SELECT 1 FROM public.complaints c
        WHERE c.id = notifications.complaint_id
          AND (
            c.assigned_officer_id = (SELECT public.get_current_officer_id()) OR
            EXISTS (
              SELECT 1 FROM public.department_heads dh
              WHERE dh.department_id = c.department_id
                AND dh.profile_id = (SELECT auth.uid())
                AND dh.active = TRUE
            )
          )
      )
    )
  );

-- -----------------------------------------------------------------------------
-- 8. SLA Sweep Run Ledger (Operational Telemetry, Admin Read-Only)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.sweep_runs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  started_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  finished_at TIMESTAMPTZ NULL,
  status TEXT NOT NULL CHECK (status IN ('running', 'completed', 'skipped_locked', 'failed')),
  triggered_by TEXT NOT NULL,
  scanned_count INT NOT NULL DEFAULT 0,
  reminders_sent_count INT NOT NULL DEFAULT 0,
  escalations_completed_count INT NOT NULL DEFAULT 0,
  escalations_blocked_count INT NOT NULL DEFAULT 0,
  error_count INT NOT NULL DEFAULT 0,
  error_details JSONB NULL
);

CREATE INDEX IF NOT EXISTS idx_sweep_runs_started
  ON public.sweep_runs (started_at DESC);

ALTER TABLE public.sweep_runs ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.sweep_runs FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.sweep_runs TO authenticated;

DROP POLICY IF EXISTS "Admins can view SLA sweep runs" ON public.sweep_runs;
CREATE POLICY "Admins can view SLA sweep runs"
  ON public.sweep_runs
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));

-- -----------------------------------------------------------------------------
-- 9. Triggers for Server-Computed Submission SLA Deadline & Reassignment Alerts
-- -----------------------------------------------------------------------------
-- 9.1 Compute sla_deadline server-side on complaint submission (runs alphabetically
-- AFTER trg_new_complaint_pre_insert so NEW.created_at is already authoritative).
CREATE OR REPLACE FUNCTION public.assign_default_sla_on_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sla_hours INT;
BEGIN
  SELECT sla_hours INTO v_sla_hours
  FROM public.category_sla_rules
  WHERE category = NEW.category;

  IF v_sla_hours IS NULL THEN
    RAISE EXCEPTION 'Missing category SLA rule for category "%".', NEW.category USING ERRCODE = 'P0001';
  END IF;

  -- Strictly server-computed; overwrites any client-supplied value on INSERT
  NEW.sla_deadline := COALESCE(NEW.created_at, pg_catalog.now()) + pg_catalog.make_interval(hours => v_sla_hours);
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.assign_default_sla_on_insert() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.assign_default_sla_on_insert() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_z_phase7_assign_default_sla ON public.complaints;
CREATE TRIGGER trg_z_phase7_assign_default_sla
  BEFORE INSERT ON public.complaints
  FOR EACH ROW EXECUTE FUNCTION public.assign_default_sla_on_insert();

-- 9.2 Create initial complaint_sla_state row & reassignment notification atomically
CREATE OR REPLACE FUNCTION public.handle_phase7_complaint_assignment_events()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_new_officer_profile UUID;
  v_head_profile UUID;
  v_event_suffix TEXT;
BEGIN
  IF TG_OP = 'INSERT' THEN
    INSERT INTO public.complaint_sla_state (complaint_id)
    VALUES (NEW.id)
    ON CONFLICT (complaint_id) DO NOTHING;
    RETURN NEW;
  END IF;

  -- Reassignment handling on UPDATE
  IF NEW.status IN ('resolved'::public.complaint_status, 'rejected'::public.complaint_status) THEN
    RETURN NEW;
  END IF;

  v_event_suffix := pg_catalog.gen_random_uuid()::text;

  IF NEW.assigned_officer_id IS NOT NULL
     AND OLD.assigned_officer_id IS DISTINCT FROM NEW.assigned_officer_id THEN
    SELECT o.profile_id INTO v_new_officer_profile
    FROM public.officers o
    WHERE o.id = NEW.assigned_officer_id
      AND o.is_active = TRUE;

    IF v_new_officer_profile IS NOT NULL THEN
      INSERT INTO public.notifications (
        recipient_profile_id,
        complaint_id,
        kind,
        title,
        message,
        event_key
      ) VALUES (
        v_new_officer_profile,
        NEW.id,
        'assignment',
        'Complaint Assigned to You',
        'Complaint ' || NEW.complaint_number || ' has been assigned to you for action.',
        'assignment:officer:' || NEW.id::text || ':' || v_event_suffix
      )
      ON CONFLICT (recipient_profile_id, event_key) DO NOTHING;
    END IF;
  ELSIF NEW.department_id IS NOT NULL
     AND OLD.department_id IS DISTINCT FROM NEW.department_id
     AND NEW.assigned_officer_id IS NULL THEN
    SELECT head_profile_id INTO v_head_profile
    FROM public.get_active_department_head(NEW.department_id);

    IF v_head_profile IS NOT NULL THEN
      INSERT INTO public.notifications (
        recipient_profile_id,
        complaint_id,
        kind,
        title,
        message,
        event_key
      ) VALUES (
        v_head_profile,
        NEW.id,
        'assignment',
        'Complaint Routed to Department',
        'Complaint ' || NEW.complaint_number || ' has been routed to your department and awaits officer assignment.',
        'assignment:dept:' || NEW.id::text || ':' || v_event_suffix
      )
      ON CONFLICT (recipient_profile_id, event_key) DO NOTHING;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.handle_phase7_complaint_assignment_events() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.handle_phase7_complaint_assignment_events() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_z_phase7_complaint_state_init ON public.complaints;
CREATE TRIGGER trg_z_phase7_complaint_state_init
  AFTER INSERT ON public.complaints
  FOR EACH ROW EXECUTE FUNCTION public.handle_phase7_complaint_assignment_events();

DROP TRIGGER IF EXISTS trg_z_phase7_complaint_reassignment_notify ON public.complaints;
CREATE TRIGGER trg_z_phase7_complaint_reassignment_notify
  AFTER UPDATE OF assigned_officer_id, department_id ON public.complaints
  FOR EACH ROW EXECUTE FUNCTION public.handle_phase7_complaint_assignment_events();

-- -----------------------------------------------------------------------------
-- 10. Hardened SECURITY DEFINER RPCs
-- -----------------------------------------------------------------------------

-- 10.1 Admin RPC: Edit Category SLA Rule
CREATE OR REPLACE FUNCTION public.update_category_sla_rule(
  p_category VARCHAR(50),
  p_sla_hours INT,
  p_reminder_before_hours INT,
  p_level2_after_hours INT,
  p_level3_after_hours INT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID;
  v_row RECORD;
BEGIN
  IF NOT (SELECT public.is_admin()) THEN
    RAISE EXCEPTION 'Security Violation: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;
  v_actor_id := auth.uid();

  IF p_category IS NULL OR p_category NOT IN ('potholes', 'garbage', 'streetlights', 'water_leakage', 'drainage', 'public_infrastructure') THEN
    RAISE EXCEPTION 'Invalid category "%".', p_category USING ERRCODE = 'P0001';
  END IF;
  IF p_sla_hours IS NULL OR p_sla_hours <= 0 OR p_sla_hours > 8760 THEN
    RAISE EXCEPTION 'sla_hours must be between 1 and 8760.' USING ERRCODE = 'P0001';
  END IF;
  IF p_reminder_before_hours IS NULL OR p_reminder_before_hours < 0 OR p_reminder_before_hours >= p_sla_hours THEN
    RAISE EXCEPTION 'reminder_before_hours must be >= 0 and strictly less than sla_hours.' USING ERRCODE = 'P0001';
  END IF;
  IF p_level2_after_hours IS NULL OR p_level2_after_hours < 0 THEN
    RAISE EXCEPTION 'level2_after_hours must be >= 0.' USING ERRCODE = 'P0001';
  END IF;
  IF p_level3_after_hours IS NULL OR p_level3_after_hours <= p_level2_after_hours THEN
    RAISE EXCEPTION 'level3_after_hours must be strictly greater than level2_after_hours.' USING ERRCODE = 'P0001';
  END IF;

  UPDATE public.category_sla_rules
  SET sla_hours = p_sla_hours,
      reminder_before_hours = p_reminder_before_hours,
      level2_after_hours = p_level2_after_hours,
      level3_after_hours = p_level3_after_hours,
      updated_by = v_actor_id,
      updated_at = pg_catalog.now()
  WHERE category = p_category
  RETURNING * INTO v_row;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Category SLA rule "%" not found.', p_category USING ERRCODE = 'P0002';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'category', v_row.category,
    'sla_hours', v_row.sla_hours,
    'reminder_before_hours', v_row.reminder_before_hours,
    'level2_after_hours', v_row.level2_after_hours,
    'level3_after_hours', v_row.level3_after_hours,
    'updated_at', v_row.updated_at
  );
END;
$$;

ALTER FUNCTION public.update_category_sla_rule(VARCHAR, INT, INT, INT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.update_category_sla_rule(VARCHAR, INT, INT, INT, INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_category_sla_rule(VARCHAR, INT, INT, INT, INT) TO authenticated;

-- 10.2 Admin RPC: Assign / Clear Explicit Department Head
CREATE OR REPLACE FUNCTION public.set_department_head(
  p_department_id UUID,
  p_profile_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID;
  v_dept_active BOOLEAN;
  v_role public.user_role;
  v_officer_active BOOLEAN;
  v_new_id UUID;
BEGIN
  IF NOT (SELECT public.is_admin()) THEN
    RAISE EXCEPTION 'Security Violation: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;
  v_actor_id := auth.uid();

  IF p_department_id IS NULL THEN
    RAISE EXCEPTION 'department_id is required.' USING ERRCODE = 'P0001';
  END IF;

  SELECT is_active INTO v_dept_active
  FROM public.departments
  WHERE id = p_department_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Department % not found.', p_department_id USING ERRCODE = '23503';
  END IF;
  IF NOT v_dept_active THEN
    RAISE EXCEPTION 'Cannot configure a department head for an inactive department.' USING ERRCODE = 'P0001';
  END IF;

  -- Deactivate any existing active head for this department
  UPDATE public.department_heads
  SET active = FALSE,
      deactivated_at = pg_catalog.now()
  WHERE department_id = p_department_id
    AND active = TRUE;

  IF p_profile_id IS NULL THEN
    RETURN pg_catalog.jsonb_build_object(
      'department_id', p_department_id,
      'active_head_profile_id', NULL,
      'cleared', true
    );
  END IF;

  SELECT role INTO v_role
  FROM public.profiles
  WHERE id = p_profile_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Profile % not found.', p_profile_id USING ERRCODE = '23503';
  END IF;

  IF v_role = 'citizen'::public.user_role THEN
    RAISE EXCEPTION 'A citizen profile cannot be assigned as a department head.' USING ERRCODE = 'P0001';
  END IF;

  IF v_role = 'officer'::public.user_role THEN
    SELECT is_active INTO v_officer_active
    FROM public.officers
    WHERE profile_id = p_profile_id
      AND department_id = p_department_id;

    IF NOT FOUND OR NOT COALESCE(v_officer_active, FALSE) THEN
      RAISE EXCEPTION 'Officer must be active and belong to this department to serve as its head.' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  INSERT INTO public.department_heads (department_id, profile_id, active, assigned_by)
  VALUES (p_department_id, p_profile_id, TRUE, v_actor_id)
  RETURNING id INTO v_new_id;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_new_id,
    'department_id', p_department_id,
    'active_head_profile_id', p_profile_id,
    'active', true
  );
END;
$$;

ALTER FUNCTION public.set_department_head(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.set_department_head(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_department_head(UUID, UUID) TO authenticated;

-- 10.3 Admin RPC: Manual Escalation (+1 Level Only, Transactional with Notification)
CREATE OR REPLACE FUNCTION public.escalate_complaint_manual(
  p_complaint_id UUID,
  p_reason TEXT,
  p_expected_updated_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID;
  v_comp RECORD;
  v_curr_level INT;
  v_next_level INT;
  v_trimmed_reason TEXT;
  v_recipient_profile UUID;
  v_recipient_officer UUID;
  v_head RECORD;
  v_admin RECORD;
  v_escalation_id UUID;
  v_now TIMESTAMPTZ := pg_catalog.now();
BEGIN
  IF NOT (SELECT public.is_admin()) THEN
    RAISE EXCEPTION 'Security Violation: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;
  v_actor_id := auth.uid();

  v_trimmed_reason := NULLIF(pg_catalog.btrim(p_reason), '');
  IF v_trimmed_reason IS NULL OR pg_catalog.length(v_trimmed_reason) < 5 THEN
    RAISE EXCEPTION 'A manual escalation reason of at least 5 characters is required.' USING ERRCODE = 'P0001';
  END IF;

  SELECT id, complaint_number, status, department_id, assigned_officer_id, updated_at
  INTO v_comp
  FROM public.complaints
  WHERE id = p_complaint_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Complaint % not found.', p_complaint_id USING ERRCODE = 'P0002';
  END IF;

  IF p_expected_updated_at IS NOT NULL
     AND pg_catalog.date_trunc('milliseconds', v_comp.updated_at) <> pg_catalog.date_trunc('milliseconds', p_expected_updated_at) THEN
    RAISE EXCEPTION 'Concurrency Conflict: Complaint was updated elsewhere. Refresh and retry.' USING ERRCODE = '40001';
  END IF;

  IF v_comp.status IN ('resolved'::public.complaint_status, 'rejected'::public.complaint_status) THEN
    RAISE EXCEPTION 'Terminal State Violation: Cannot escalate a % complaint.', v_comp.status USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO public.complaint_sla_state (complaint_id)
  VALUES (p_complaint_id)
  ON CONFLICT (complaint_id) DO NOTHING;

  SELECT current_level INTO v_curr_level
  FROM public.complaint_sla_state
  WHERE complaint_id = p_complaint_id
  FOR UPDATE;

  IF v_curr_level >= 3 THEN
    RAISE EXCEPTION 'Complaint is already at maximum escalation Level 3.' USING ERRCODE = 'P0001';
  END IF;

  v_next_level := v_curr_level + 1;

  IF v_next_level = 1 THEN
    IF v_comp.assigned_officer_id IS NULL THEN
      RAISE EXCEPTION 'Cannot escalate to Level 1: complaint has no assigned officer.' USING ERRCODE = 'P0001';
    END IF;
    SELECT o.profile_id, o.id INTO v_recipient_profile, v_recipient_officer
    FROM public.officers o
    WHERE o.id = v_comp.assigned_officer_id AND o.is_active = TRUE;

    IF v_recipient_profile IS NULL THEN
      RAISE EXCEPTION 'Cannot escalate to Level 1: assigned officer profile is missing or inactive.' USING ERRCODE = 'P0001';
    END IF;

  ELSIF v_next_level = 2 THEN
    IF v_comp.department_id IS NULL THEN
      RAISE EXCEPTION 'Cannot escalate to Level 2: complaint has no assigned department.' USING ERRCODE = 'P0001';
    END IF;
    SELECT head_profile_id, head_officer_id INTO v_head
    FROM public.get_active_department_head(v_comp.department_id);

    IF v_head.head_profile_id IS NULL THEN
      RAISE EXCEPTION 'Cannot escalate to Level 2 (no_department_head): assign an active department head first.' USING ERRCODE = 'P0001';
    END IF;
    v_recipient_profile := v_head.head_profile_id;
    v_recipient_officer := v_head.head_officer_id;

  ELSIF v_next_level = 3 THEN
    SELECT p.id INTO v_recipient_profile
    FROM public.profiles p
    WHERE p.role = 'admin'::public.user_role
    ORDER BY (p.id = v_actor_id) DESC, p.created_at ASC
    LIMIT 1;
    v_recipient_officer := NULL;
  END IF;

  INSERT INTO public.complaint_escalations (
    complaint_id,
    from_level,
    to_level,
    status,
    reason,
    triggered_by,
    triggered_by_profile_id,
    recipient_profile_id,
    recipient_officer_id,
    created_at
  ) VALUES (
    p_complaint_id,
    v_curr_level,
    v_next_level,
    'completed',
    v_trimmed_reason,
    'admin',
    v_actor_id,
    v_recipient_profile,
    v_recipient_officer,
    v_now
  )
  RETURNING id INTO v_escalation_id;

  UPDATE public.complaint_sla_state
  SET current_level = v_next_level,
      last_escalated_at = v_now,
      updated_at = v_now
  WHERE complaint_id = p_complaint_id;

  IF v_next_level IN (1, 2) THEN
    INSERT INTO public.notifications (
      recipient_profile_id,
      complaint_id,
      kind,
      title,
      message,
      event_key
    ) VALUES (
      v_recipient_profile,
      p_complaint_id,
      'escalation',
      'Complaint Escalated to Level ' || v_next_level,
      'Complaint ' || v_comp.complaint_number || ' was escalated to Level ' || v_next_level || ' (' || v_trimmed_reason || ').',
      'escalation:' || v_escalation_id::text
    );
  ELSE
    FOR v_admin IN
      SELECT id FROM public.profiles WHERE role = 'admin'::public.user_role
    LOOP
      INSERT INTO public.notifications (
        recipient_profile_id,
        complaint_id,
        kind,
        title,
        message,
        event_key
      ) VALUES (
        v_admin.id,
        p_complaint_id,
        'escalation',
        'Complaint Escalated to Level 3 (Admin)',
        'Complaint ' || v_comp.complaint_number || ' was escalated to Level 3 (' || v_trimmed_reason || ').',
        'escalation:' || v_escalation_id::text
      )
      ON CONFLICT (recipient_profile_id, event_key) DO NOTHING;
    END LOOP;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'escalation_id', v_escalation_id,
    'complaint_id', p_complaint_id,
    'from_level', v_curr_level,
    'to_level', v_next_level,
    'status', 'completed'
  );
END;
$$;

ALTER FUNCTION public.escalate_complaint_manual(UUID, TEXT, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.escalate_complaint_manual(UUID, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.escalate_complaint_manual(UUID, TEXT, TIMESTAMPTZ) TO authenticated;

-- 10.4 Mark Own Authorized Notification Read
CREATE OR REPLACE FUNCTION public.mark_notification_read(p_notification_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_caller_id UUID;
  v_updated INT;
BEGIN
  v_caller_id := auth.uid();
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required.' USING ERRCODE = '42501';
  END IF;

  UPDATE public.notifications n
  SET is_read = TRUE,
      read_at = COALESCE(read_at, pg_catalog.now())
  WHERE n.id = p_notification_id
    AND n.recipient_profile_id = v_caller_id
    AND (
      (SELECT public.is_admin()) OR
      n.complaint_id IS NULL OR
      EXISTS (
        SELECT 1 FROM public.complaints c
        WHERE c.id = n.complaint_id
          AND (
            c.assigned_officer_id = (SELECT public.get_current_officer_id()) OR
            EXISTS (
              SELECT 1 FROM public.department_heads dh
              WHERE dh.department_id = c.department_id
                AND dh.profile_id = v_caller_id
                AND dh.active = TRUE
            )
          )
      )
    );

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated > 0;
END;
$$;

ALTER FUNCTION public.mark_notification_read(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.mark_notification_read(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mark_notification_read(UUID) TO authenticated;

-- 10.5 Citizen Private Neutral Follow-Up Indicator (Zero officer/level/escalation leaks)
CREATE OR REPLACE FUNCTION public.get_citizen_complaint_followup_status(p_complaint_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_caller_id UUID;
  v_comp RECORD;
  v_followed_up BOOLEAN := FALSE;
BEGIN
  v_caller_id := auth.uid();
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required.' USING ERRCODE = '42501';
  END IF;

  SELECT c.id, c.citizen_id, c.assigned_officer_id, c.status, c.sla_deadline
  INTO v_comp
  FROM public.complaints c
  WHERE c.id = p_complaint_id;

  IF NOT FOUND OR (
    v_comp.citizen_id <> v_caller_id AND
    v_comp.assigned_officer_id IS DISTINCT FROM (SELECT public.get_current_officer_id()) AND
    NOT (SELECT public.is_admin())
  ) THEN
    RAISE EXCEPTION 'Complaint not found or access denied.' USING ERRCODE = '42501';
  END IF;

  IF v_comp.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status) THEN
    SELECT (
      COALESCE(s.current_level, 0) > 0 OR
      s.overdue_marked_at IS NOT NULL OR
      (c.sla_deadline IS NOT NULL AND c.sla_deadline < pg_catalog.now())
    )
    INTO v_followed_up
    FROM public.complaints c
    LEFT JOIN public.complaint_sla_state s ON s.complaint_id = c.id
    WHERE c.id = p_complaint_id;
  END IF;

  RETURN pg_catalog.jsonb_build_object('is_followed_up', COALESCE(v_followed_up, FALSE));
END;
$$;

ALTER FUNCTION public.get_citizen_complaint_followup_status(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_citizen_complaint_followup_status(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_citizen_complaint_followup_status(UUID) TO authenticated;

-- 10.6 Idempotent, Concurrent-Safe, Transactional SLA Sweep RPC (service_role ONLY)
-- WARNING: The first sweep will notify for every already-overdue complaint.
-- Do NOT schedule this sweep until legacy deadline data has been handled.
CREATE OR REPLACE FUNCTION public.run_sla_sweep(
  p_batch_limit INT DEFAULT 100,
  p_triggered_by TEXT DEFAULT 'scheduler'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_limit INT := LEAST(GREATEST(COALESCE(p_batch_limit, 100), 1), 250);
  v_trigger_label TEXT := COALESCE(NULLIF(pg_catalog.btrim(p_triggered_by), ''), 'scheduler');
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_run_id UUID;
  v_scanned INT := 0;
  v_reminders_sent INT := 0;
  v_escalated INT := 0;
  v_blocked INT := 0;
  v_err_count INT := 0;
  v_errors JSONB := '[]'::jsonb;
  v_cand RECORD;
  v_comp RECORD;
  v_rule RECORD;
  v_curr_level INT;
  v_overdue_marked TIMESTAMPTZ;
  v_off_profile UUID;
  v_head_profile_id UUID;
  v_head_officer_id UUID;
  v_admin RECORD;
  v_primary_admin UUID;
  v_rem_id UUID;
  v_esc_id UUID;
  v_block_reason TEXT;
  v_next_level INT;
  v_due BOOLEAN;
  v_level1_escalated_this_run BOOLEAN;
BEGIN
  -- Acquire non-blocking transaction advisory lock so overlapping sweeps never double-process
  IF NOT pg_catalog.pg_try_advisory_xact_lock(720261127) THEN
    INSERT INTO public.sweep_runs (started_at, finished_at, status, triggered_by)
    VALUES (v_now, pg_catalog.now(), 'skipped_locked', v_trigger_label)
    RETURNING id INTO v_run_id;

    RETURN pg_catalog.jsonb_build_object(
      'run_id', v_run_id,
      'status', 'skipped_locked',
      'scanned_count', 0,
      'reminders_sent_count', 0,
      'escalations_completed_count', 0,
      'escalations_blocked_count', 0,
      'error_count', 0
    );
  END IF;

  INSERT INTO public.sweep_runs (started_at, status, triggered_by)
  VALUES (v_now, 'running', v_trigger_label)
  RETURNING id INTO v_run_id;

  FOR v_cand IN
    SELECT c.id
    FROM public.complaints c
    JOIN public.category_sla_rules r ON r.category = c.category
    LEFT JOIN public.complaint_sla_state s ON s.complaint_id = c.id
    WHERE c.status IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)
      AND c.sla_deadline IS NOT NULL
      AND (
        -- Needs pre-deadline reminder for current active officer
        (
          c.assigned_officer_id IS NOT NULL
          AND v_now >= (c.sla_deadline - pg_catalog.make_interval(hours => r.reminder_before_hours))
          AND v_now < c.sla_deadline
          AND NOT EXISTS (
            SELECT 1 FROM public.complaint_reminders rm
            WHERE rm.complaint_id = c.id
              AND rm.kind = 'pre_deadline'
              AND rm.recipient_officer_id = c.assigned_officer_id
          )
        )
        OR
        -- Needs overdue marking / overdue reminder
        (
          v_now >= c.sla_deadline
          AND (
            s.overdue_marked_at IS NULL
            OR (
              c.assigned_officer_id IS NOT NULL
              AND NOT EXISTS (
                SELECT 1 FROM public.complaint_reminders rm
                WHERE rm.complaint_id = c.id
                  AND rm.kind = 'overdue'
                  AND rm.recipient_officer_id = c.assigned_officer_id
              )
            )
          )
        )
        OR
        -- Level 0 -> 1 escalation eligible (or retriable if officer was assigned since last block)
        (
          COALESCE(s.current_level, 0) = 0
          AND v_now >= c.sla_deadline
          AND (
            (c.assigned_officer_id IS NOT NULL)
            OR NOT EXISTS (
              SELECT 1 FROM public.complaint_escalations ce
              WHERE ce.complaint_id = c.id AND ce.to_level = 1 AND ce.status = 'blocked' AND ce.reason = 'no_assigned_officer'
            )
          )
        )
        OR
        -- Level 1 -> 2 escalation eligible (or retriable if active department head now exists)
        (
          COALESCE(s.current_level, 0) = 1
          AND v_now >= (c.sla_deadline + pg_catalog.make_interval(hours => r.level2_after_hours))
          AND (
            (c.department_id IS NOT NULL AND EXISTS (SELECT 1 FROM public.get_active_department_head(c.department_id)))
            OR NOT EXISTS (
              SELECT 1 FROM public.complaint_escalations ce
              WHERE ce.complaint_id = c.id
                AND ce.to_level = 2
                AND ce.status = 'blocked'
                AND ce.reason = CASE WHEN c.department_id IS NULL THEN 'no_department' ELSE 'no_department_head' END
            )
          )
        )
        OR
        -- Level 2 -> 3 escalation eligible
        (
          COALESCE(s.current_level, 0) = 2
          AND v_now >= (c.sla_deadline + pg_catalog.make_interval(hours => r.level3_after_hours))
        )
      )
    ORDER BY c.sla_deadline ASC, c.id ASC
    LIMIT v_limit
  LOOP
    BEGIN
      -- Lock complaint row without waiting (prevents racing with admin transitions/assignments)
      SELECT id, complaint_number, category, status, department_id, assigned_officer_id, sla_deadline
      INTO v_comp
      FROM public.complaints
      WHERE id = v_cand.id
      FOR UPDATE SKIP LOCKED;

      IF NOT FOUND THEN
        CONTINUE;
      END IF;

      -- Re-verify eligibility under lock
      IF v_comp.status NOT IN ('submitted'::public.complaint_status, 'under_review'::public.complaint_status, 'in_progress'::public.complaint_status)
         OR v_comp.sla_deadline IS NULL THEN
        CONTINUE;
      END IF;

      v_scanned := v_scanned + 1;

      SELECT sla_hours, reminder_before_hours, level2_after_hours, level3_after_hours
      INTO v_rule
      FROM public.category_sla_rules
      WHERE category = v_comp.category;

      INSERT INTO public.complaint_sla_state (complaint_id)
      VALUES (v_comp.id)
      ON CONFLICT (complaint_id) DO NOTHING;

      SELECT current_level, overdue_marked_at
      INTO v_curr_level, v_overdue_marked
      FROM public.complaint_sla_state
      WHERE complaint_id = v_comp.id
      FOR UPDATE;

      -- A. Mark overdue state timestamp cleanly in complaint_sla_state
      IF v_now >= v_comp.sla_deadline AND v_overdue_marked IS NULL THEN
        UPDATE public.complaint_sla_state
        SET overdue_marked_at = v_now,
            updated_at = v_now
        WHERE complaint_id = v_comp.id;
      END IF;

      -- B. Resolve assigned officer profile if assigned
      v_off_profile := NULL;
      IF v_comp.assigned_officer_id IS NOT NULL THEN
        SELECT o.profile_id INTO v_off_profile
        FROM public.officers o
        WHERE o.id = v_comp.assigned_officer_id
          AND o.is_active = TRUE;
      END IF;

      -- C. Pre-deadline reminder (deduped per complaint, kind, recipient_officer_id)
      IF v_off_profile IS NOT NULL
         AND v_now >= (v_comp.sla_deadline - pg_catalog.make_interval(hours => v_rule.reminder_before_hours))
         AND v_now < v_comp.sla_deadline THEN
        v_rem_id := NULL;
        INSERT INTO public.complaint_reminders (complaint_id, kind, recipient_officer_id, recipient_profile_id)
        VALUES (v_comp.id, 'pre_deadline', v_comp.assigned_officer_id, v_off_profile)
        ON CONFLICT ON CONSTRAINT uq_complaint_reminders_dedupe DO NOTHING
        RETURNING id INTO v_rem_id;

        IF v_rem_id IS NOT NULL THEN
          INSERT INTO public.notifications (recipient_profile_id, complaint_id, kind, title, message, event_key)
          VALUES (
            v_off_profile,
            v_comp.id,
            'reminder',
            'Upcoming SLA Deadline Reminder',
            'Complaint ' || v_comp.complaint_number || ' is approaching its SLA deadline.',
            'reminder:' || v_rem_id::text
          );
          v_reminders_sent := v_reminders_sent + 1;
        END IF;
      END IF;

      -- D. Escalation: advance AT MOST ONE level per sweep step (never skip levels)
      v_level1_escalated_this_run := FALSE;
      v_due := FALSE;
      v_next_level := v_curr_level + 1;
      IF v_curr_level = 0 AND v_now >= v_comp.sla_deadline THEN
        v_due := TRUE;
      ELSIF v_curr_level = 1 AND v_now >= (v_comp.sla_deadline + pg_catalog.make_interval(hours => v_rule.level2_after_hours)) THEN
        v_due := TRUE;
      ELSIF v_curr_level = 2 AND v_now >= (v_comp.sla_deadline + pg_catalog.make_interval(hours => v_rule.level3_after_hours)) THEN
        v_due := TRUE;
      END IF;

      IF v_due THEN
        IF v_next_level = 1 THEN
          IF v_off_profile IS NULL THEN
            v_esc_id := NULL;
            INSERT INTO public.complaint_escalations (
              complaint_id, from_level, to_level, status, reason, triggered_by
            ) VALUES (
              v_comp.id, 0, 1, 'blocked', 'no_assigned_officer', 'system'
            )
            ON CONFLICT (complaint_id, to_level, reason) WHERE status = 'blocked' DO NOTHING
            RETURNING id INTO v_esc_id;

            IF v_esc_id IS NOT NULL THEN
              v_blocked := v_blocked + 1;
              FOR v_admin IN SELECT id FROM public.profiles WHERE role = 'admin'::public.user_role LOOP
                INSERT INTO public.notifications (recipient_profile_id, complaint_id, kind, title, message, event_key)
                VALUES (
                  v_admin.id,
                  v_comp.id,
                  'escalation_blocked',
                  'Level 1 Escalation Blocked',
                  'Complaint ' || v_comp.complaint_number || ' is overdue but has no active assigned officer.',
                  'escalation_blocked:' || v_esc_id::text
                )
                ON CONFLICT (recipient_profile_id, event_key) DO NOTHING;
              END LOOP;
            END IF;
          ELSE
            v_esc_id := NULL;
            INSERT INTO public.complaint_escalations (
              complaint_id, from_level, to_level, status, reason, triggered_by,
              recipient_profile_id, recipient_officer_id
            ) VALUES (
              v_comp.id, 0, 1, 'completed', 'sla_overdue_level1', 'system',
              v_off_profile, v_comp.assigned_officer_id
            )
            ON CONFLICT (complaint_id, to_level) WHERE status = 'completed' DO NOTHING
            RETURNING id INTO v_esc_id;

            IF v_esc_id IS NOT NULL THEN
              UPDATE public.complaint_sla_state
              SET current_level = 1, last_escalated_at = v_now, updated_at = v_now
              WHERE complaint_id = v_comp.id;

              INSERT INTO public.notifications (recipient_profile_id, complaint_id, kind, title, message, event_key)
              VALUES (
                v_off_profile,
                v_comp.id,
                'escalation',
                'Level 1 SLA Escalation',
                'Complaint ' || v_comp.complaint_number || ' has been escalated to Level 1 due to overdue SLA.',
                'escalation:' || v_esc_id::text
              );
              v_escalated := v_escalated + 1;
              v_level1_escalated_this_run := TRUE;
            END IF;
          END IF;

        ELSIF v_next_level = 2 THEN
          v_head_profile_id := NULL;
          v_head_officer_id := NULL;
          IF v_comp.department_id IS NOT NULL THEN
            SELECT head_profile_id, head_officer_id
            INTO v_head_profile_id, v_head_officer_id
            FROM public.get_active_department_head(v_comp.department_id);
          END IF;

          IF v_comp.department_id IS NULL OR v_head_profile_id IS NULL THEN
            v_block_reason := CASE WHEN v_comp.department_id IS NULL THEN 'no_department' ELSE 'no_department_head' END;
            v_esc_id := NULL;
            INSERT INTO public.complaint_escalations (
              complaint_id, from_level, to_level, status, reason, triggered_by
            ) VALUES (
              v_comp.id, 1, 2, 'blocked', v_block_reason, 'system'
            )
            ON CONFLICT (complaint_id, to_level, reason) WHERE status = 'blocked' DO NOTHING
            RETURNING id INTO v_esc_id;

            IF v_esc_id IS NOT NULL THEN
              v_blocked := v_blocked + 1;
              FOR v_admin IN SELECT id FROM public.profiles WHERE role = 'admin'::public.user_role LOOP
                INSERT INTO public.notifications (recipient_profile_id, complaint_id, kind, title, message, event_key)
                VALUES (
                  v_admin.id,
                  v_comp.id,
                  'escalation_blocked',
                  'Level 2 Escalation Blocked (' || v_block_reason || ')',
                  'Complaint ' || v_comp.complaint_number || ' reached the Level 2 threshold but no active department head is configured.',
                  'escalation_blocked:' || v_esc_id::text
                )
                ON CONFLICT (recipient_profile_id, event_key) DO NOTHING;
              END LOOP;
            END IF;
          ELSE
            v_esc_id := NULL;
            INSERT INTO public.complaint_escalations (
              complaint_id, from_level, to_level, status, reason, triggered_by,
              recipient_profile_id, recipient_officer_id
            ) VALUES (
              v_comp.id, 1, 2, 'completed', 'sla_threshold_level2', 'system',
              v_head_profile_id, v_head_officer_id
            )
            ON CONFLICT (complaint_id, to_level) WHERE status = 'completed' DO NOTHING
            RETURNING id INTO v_esc_id;

            IF v_esc_id IS NOT NULL THEN
              UPDATE public.complaint_sla_state
              SET current_level = 2, last_escalated_at = v_now, updated_at = v_now
              WHERE complaint_id = v_comp.id;

              INSERT INTO public.notifications (recipient_profile_id, complaint_id, kind, title, message, event_key)
              VALUES (
                v_head_profile_id,
                v_comp.id,
                'escalation',
                'Level 2 Department Head Escalation',
                'Complaint ' || v_comp.complaint_number || ' has escalated to Level 2 (Department Head).',
                'escalation:' || v_esc_id::text
              );
              v_escalated := v_escalated + 1;
            END IF;
          END IF;

        ELSIF v_next_level = 3 THEN
          SELECT p.id INTO v_primary_admin
          FROM public.profiles p
          WHERE p.role = 'admin'::public.user_role
          ORDER BY p.created_at ASC, p.id ASC
          LIMIT 1;

          IF v_primary_admin IS NULL THEN
            RAISE EXCEPTION 'No active administrator profile found for Level 3 escalation.' USING ERRCODE = 'P0001';
          END IF;

          v_esc_id := NULL;
          INSERT INTO public.complaint_escalations (
            complaint_id, from_level, to_level, status, reason, triggered_by,
            recipient_profile_id, recipient_officer_id
          ) VALUES (
            v_comp.id, 2, 3, 'completed', 'sla_threshold_level3', 'system',
            v_primary_admin, NULL
          )
          ON CONFLICT (complaint_id, to_level) WHERE status = 'completed' DO NOTHING
          RETURNING id INTO v_esc_id;

          IF v_esc_id IS NOT NULL THEN
            UPDATE public.complaint_sla_state
            SET current_level = 3, last_escalated_at = v_now, updated_at = v_now
            WHERE complaint_id = v_comp.id;

            FOR v_admin IN SELECT id FROM public.profiles WHERE role = 'admin'::public.user_role LOOP
              INSERT INTO public.notifications (recipient_profile_id, complaint_id, kind, title, message, event_key)
              VALUES (
                v_admin.id,
                v_comp.id,
                'escalation',
                'Level 3 Administrator Escalation',
                'Complaint ' || v_comp.complaint_number || ' has escalated to Level 3 (Administrator).',
                'escalation:' || v_esc_id::text
              )
              ON CONFLICT (recipient_profile_id, event_key) DO NOTHING;
            END LOOP;
            v_escalated := v_escalated + 1;
          END IF;
        END IF;
      END IF;

      -- E. Overdue reminder (deduped per complaint, kind, recipient_officer_id)
      -- Suppressed in the same run if Level 1 escalation already notified this officer.
      IF v_off_profile IS NOT NULL
         AND v_now >= v_comp.sla_deadline
         AND NOT v_level1_escalated_this_run THEN
        v_rem_id := NULL;
        INSERT INTO public.complaint_reminders (complaint_id, kind, recipient_officer_id, recipient_profile_id)
        VALUES (v_comp.id, 'overdue', v_comp.assigned_officer_id, v_off_profile)
        ON CONFLICT ON CONSTRAINT uq_complaint_reminders_dedupe DO NOTHING
        RETURNING id INTO v_rem_id;

        IF v_rem_id IS NOT NULL THEN
          INSERT INTO public.notifications (recipient_profile_id, complaint_id, kind, title, message, event_key)
          VALUES (
            v_off_profile,
            v_comp.id,
            'reminder',
            'Complaint Past SLA Deadline',
            'Complaint ' || v_comp.complaint_number || ' has passed its SLA deadline and requires immediate attention.',
            'reminder:' || v_rem_id::text
          );
          v_reminders_sent := v_reminders_sent + 1;
        END IF;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      -- Rolls back only this complaint's subtransaction cleanly
      v_err_count := v_err_count + 1;
      v_errors := v_errors || pg_catalog.jsonb_build_object(
        'complaint_id', v_cand.id,
        'sqlstate', SQLSTATE
      );
    END;
  END LOOP;

  UPDATE public.sweep_runs
  SET finished_at = pg_catalog.now(),
      status = 'completed',
      scanned_count = v_scanned,
      reminders_sent_count = v_reminders_sent,
      escalations_completed_count = v_escalated,
      escalations_blocked_count = v_blocked,
      error_count = v_err_count,
      error_details = CASE WHEN v_err_count > 0 THEN v_errors ELSE NULL END
  WHERE id = v_run_id;

  RETURN pg_catalog.jsonb_build_object(
    'run_id', v_run_id,
    'status', 'completed',
    'scanned_count', v_scanned,
    'reminders_sent_count', v_reminders_sent,
    'escalations_completed_count', v_escalated,
    'escalations_blocked_count', v_blocked,
    'error_count', v_err_count
  );
END;
$$;

ALTER FUNCTION public.run_sla_sweep(INT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.run_sla_sweep(INT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.run_sla_sweep(INT, TEXT) TO service_role;

-- -----------------------------------------------------------------------------
-- 11. Post-Migration Verification Assertions
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_tbl TEXT;
  v_rls BOOLEAN;
  v_fn RECORD;
  v_list_res JSONB;
  v_actual_keys TEXT[];
  v_expected_keys TEXT[] := ARRAY[
    'category', 'latitude', 'longitude', 'public_reference',
    'status', 'submitted_date', 'title', 'ward'
  ];
BEGIN
  -- 11.1 Verify all 7 new tables exist, have RLS enabled, and revoke anon & authenticated mutations
  FOR v_tbl IN
    SELECT pg_catalog.unnest(ARRAY[
      'category_sla_rules',
      'department_heads',
      'complaint_sla_state',
      'complaint_escalations',
      'complaint_reminders',
      'notifications',
      'sweep_runs'
    ])
  LOOP
    SELECT c.relrowsecurity INTO v_rls
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relname = v_tbl;

    IF v_rls IS DISTINCT FROM TRUE THEN
      RAISE EXCEPTION 'Verification Failed: RLS not enabled on public.%.', v_tbl;
    END IF;

    IF pg_catalog.has_table_privilege('anon', 'public.' || v_tbl, 'SELECT') OR
       pg_catalog.has_table_privilege('anon', 'public.' || v_tbl, 'INSERT') OR
       pg_catalog.has_table_privilege('anon', 'public.' || v_tbl, 'UPDATE') OR
       pg_catalog.has_table_privilege('anon', 'public.' || v_tbl, 'DELETE') THEN
      RAISE EXCEPTION 'Verification Failed: anon holds privileges on public.%.', v_tbl;
    END IF;

    IF pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'INSERT') OR
       pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'UPDATE') OR
       pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'DELETE') OR
       pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'TRUNCATE') THEN
      RAISE EXCEPTION 'Verification Failed: authenticated holds direct mutation privileges on public.%.', v_tbl;
    END IF;
  END LOOP;

  -- 11.2 Verify exact 6 category SLA rules seeded
  IF (SELECT pg_catalog.count(*) FROM public.category_sla_rules) <> 6 THEN
    RAISE EXCEPTION 'Verification Failed: Expected exactly 6 seeded category_sla_rules rows.';
  END IF;

  -- 11.3 Verify all new RPC signatures exist via to_regprocedure & check privilege isolation
  IF to_regprocedure('public.update_category_sla_rule(character varying,integer,integer,integer,integer)') IS NULL OR
     to_regprocedure('public.set_department_head(uuid,uuid)') IS NULL OR
     to_regprocedure('public.escalate_complaint_manual(uuid,text,timestamp with time zone)') IS NULL OR
     to_regprocedure('public.mark_notification_read(uuid)') IS NULL OR
     to_regprocedure('public.get_citizen_complaint_followup_status(uuid)') IS NULL OR
     to_regprocedure('public.run_sla_sweep(integer,text)') IS NULL THEN
    RAISE EXCEPTION 'Verification Failed: One or more Phase 7 RPC signatures are missing.';
  END IF;

  FOR v_fn IN
    SELECT p.oid, p.proname, p.prosecdef, r.rolname AS owner_name, p.proconfig
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    JOIN pg_catalog.pg_roles r ON r.oid = p.proowner
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'update_category_sla_rule',
        'set_department_head',
        'escalate_complaint_manual',
        'mark_notification_read',
        'get_citizen_complaint_followup_status',
        'run_sla_sweep',
        'get_active_department_head'
      )
  LOOP
    IF NOT v_fn.prosecdef THEN
      RAISE EXCEPTION 'Verification Failed: % is not SECURITY DEFINER.', v_fn.proname;
    END IF;
    IF v_fn.owner_name <> 'postgres' THEN
      RAISE EXCEPTION 'Verification Failed: % owner is %, expected postgres.', v_fn.proname, v_fn.owner_name;
    END IF;
    IF v_fn.proconfig IS NULL OR NOT EXISTS (
      SELECT 1 FROM pg_catalog.unnest(v_fn.proconfig) cfg WHERE cfg ~ '^search_path=(|"")$'
    ) THEN
      RAISE EXCEPTION 'Verification Failed: % missing fixed empty search_path.', v_fn.proname;
    END IF;
    IF pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Verification Failed: anon has EXECUTE on %.', v_fn.proname;
    END IF;
  END LOOP;

  -- Specifically confirm run_sla_sweep and get_active_department_head cannot be called by authenticated
  IF pg_catalog.has_function_privilege('authenticated', 'public.run_sla_sweep(integer,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Verification Failed: authenticated role must NOT have EXECUTE on run_sla_sweep.';
  END IF;
  IF NOT pg_catalog.has_function_privilege('service_role', 'public.run_sla_sweep(integer,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Verification Failed: service_role missing EXECUTE on run_sla_sweep.';
  END IF;
  IF pg_catalog.has_function_privilege('authenticated', 'public.get_active_department_head(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Verification Failed: authenticated role must NOT have EXECUTE on get_active_department_head.';
  END IF;

  -- Confirm authenticated HAS EXECUTE on user/admin RPCs
  IF NOT pg_catalog.has_function_privilege('authenticated', 'public.update_category_sla_rule(character varying,integer,integer,integer,integer)', 'EXECUTE') OR
     NOT pg_catalog.has_function_privilege('authenticated', 'public.set_department_head(uuid,uuid)', 'EXECUTE') OR
     NOT pg_catalog.has_function_privilege('authenticated', 'public.escalate_complaint_manual(uuid,text,timestamp with time zone)', 'EXECUTE') OR
     NOT pg_catalog.has_function_privilege('authenticated', 'public.mark_notification_read(uuid)', 'EXECUTE') OR
     NOT pg_catalog.has_function_privilege('authenticated', 'public.get_citizen_complaint_followup_status(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Verification Failed: authenticated role missing EXECUTE on an expected Phase 7 RPC.';
  END IF;

  -- 11.4 Confirm Phase 6.2 public function allow-list remains completely unaltered
  v_list_res := public.public_complaint_list(NULL, NULL, NULL, 1, 20);
  IF pg_catalog.jsonb_array_length(v_list_res -> 'items') > 0 THEN
    SELECT pg_catalog.array_agg(k ORDER BY k)
    INTO v_actual_keys
    FROM pg_catalog.jsonb_object_keys((v_list_res -> 'items') -> 0) AS k;

    IF v_actual_keys IS DISTINCT FROM v_expected_keys THEN
      RAISE EXCEPTION 'Verification Failed: Phase 6 public field allow-list drifted!';
    END IF;
  END IF;
END $$;
$install$;
END;
$stage$;

-- Completion photos
DO $stage$
BEGIN
  IF to_regprocedure('public.guard_resolution_evidence_insert_state()') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Precondition Checks
-- -----------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'complaints'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.complaints does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.complaint_resolution_evidence does not exist.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname = 'transition_complaint_status'
      AND n.nspname = 'public'
      AND p.pronargs = 6
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: 6-parameter public.transition_complaint_status is missing.';
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Extend public.complaint_resolution_evidence for Upload & Verification State
-- -----------------------------------------------------------------------------
ALTER TABLE public.complaint_resolution_evidence
  ADD COLUMN IF NOT EXISTS upload_status TEXT NOT NULL DEFAULT 'completed',
  ADD COLUMN IF NOT EXISTS exif_stripped BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS image_width INT NULL,
  ADD COLUMN IF NOT EXISTS image_height INT NULL,
  ADD COLUMN IF NOT EXISTS sha256_hash TEXT NULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_resolution_evidence_upload_status'
      AND conrelid = 'public.complaint_resolution_evidence'::regclass
  ) THEN
    ALTER TABLE public.complaint_resolution_evidence
      ADD CONSTRAINT chk_resolution_evidence_upload_status
      CHECK (upload_status IN ('pending', 'completed'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_resolution_evidence_dimensions'
      AND conrelid = 'public.complaint_resolution_evidence'::regclass
  ) THEN
    ALTER TABLE public.complaint_resolution_evidence
      ADD CONSTRAINT chk_resolution_evidence_dimensions
      CHECK (
        (image_width IS NULL OR image_width > 0) AND
        (image_height IS NULL OR image_height > 0)
      );
  END IF;
END $$;

COMMENT ON COLUMN public.complaint_resolution_evidence.upload_status IS
  'Tracks whether completion photo upload and verification finished (pending | completed).';
COMMENT ON COLUMN public.complaint_resolution_evidence.exif_stripped IS
  'TRUE only when the trusted backend stripped EXIF/GPS metadata and re-verified decoding before storage.';
COMMENT ON COLUMN public.complaint_resolution_evidence.sha256_hash IS
  'SHA-256 digest of the metadata-stripped image stored in complaint-images.';

-- -----------------------------------------------------------------------------
-- 3. Guard Trigger: Prevent Attaching Evidence to Resolved/Rejected Complaints
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_resolution_evidence_insert_state()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_status public.complaint_status;
BEGIN
  IF NEW.storage_path IS NULL OR NOT (NEW.storage_path LIKE ('resolution/' || NEW.complaint_id::text || '/%')) THEN
    RAISE EXCEPTION 'Invalid Evidence Path: Resolution evidence path must belong strictly to complaint %.', NEW.complaint_id
      USING ERRCODE = 'P0001';
  END IF;

  SELECT status INTO v_status
  FROM public.complaints
  WHERE id = NEW.complaint_id
  FOR SHARE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Complaint not found for resolution evidence registration.'
      USING ERRCODE = '23503';
  END IF;

  IF v_status <> 'in_progress'::public.complaint_status THEN
    RAISE EXCEPTION 'Evidence Insert Rejected: Resolution evidence can only be registered while complaint is in_progress (current: %).', v_status
      USING ERRCODE = 'P0001';
  END IF;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.guard_resolution_evidence_insert_state() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_resolution_evidence_insert_state() FROM PUBLIC, anon, authenticated;

COMMENT ON FUNCTION public.guard_resolution_evidence_insert_state() IS
  'Prevents attaching or replacing completion evidence rows after a complaint leaves in_progress or across complaints.';

DROP TRIGGER IF EXISTS trg_guard_resolution_evidence_insert_state ON public.complaint_resolution_evidence;
CREATE TRIGGER trg_guard_resolution_evidence_insert_state
  BEFORE INSERT ON public.complaint_resolution_evidence
  FOR EACH ROW EXECUTE FUNCTION public.guard_resolution_evidence_insert_state();

-- -----------------------------------------------------------------------------
-- 4. Tighten storage.objects Policies (Explicitly Restrict UPDATE & DELETE on resolution/*)
-- -----------------------------------------------------------------------------
DROP POLICY IF EXISTS "Block updates to resolution evidence objects" ON storage.objects;
CREATE POLICY "Block updates to resolution evidence objects"
  ON storage.objects
  AS RESTRICTIVE
  FOR UPDATE
  TO anon, authenticated
  USING (NOT (bucket_id = 'complaint-images' AND (storage.foldername(name))[1] = 'resolution'))
  WITH CHECK (NOT (bucket_id = 'complaint-images' AND (storage.foldername(name))[1] = 'resolution'));

DROP POLICY IF EXISTS "Block deletes of resolution evidence objects" ON storage.objects;
CREATE POLICY "Block deletes of resolution evidence objects"
  ON storage.objects
  AS RESTRICTIVE
  FOR DELETE
  TO anon, authenticated
  USING (NOT (bucket_id = 'complaint-images' AND (storage.foldername(name))[1] = 'resolution'));

-- -----------------------------------------------------------------------------
-- 5. Trusted Backend RPC: public.register_resolution_evidence
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.register_resolution_evidence(
  p_complaint_id UUID,
  p_storage_path TEXT,
  p_uploaded_by UUID,
  p_file_size_bytes BIGINT,
  p_mime_type TEXT,
  p_exif_stripped BOOLEAN DEFAULT TRUE,
  p_image_width INT DEFAULT NULL,
  p_image_height INT DEFAULT NULL,
  p_sha256_hash TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_complaint RECORD;
  v_role public.user_role;
  v_officer_id UUID;
  v_storage_obj RECORD;
  v_existing RECORD;
  v_evidence_id UUID;
BEGIN
  IF p_complaint_id IS NULL OR p_uploaded_by IS NULL THEN
    RAISE EXCEPTION 'Invalid Evidence Arguments: complaint_id and uploaded_by are required.'
      USING ERRCODE = 'P0001';
  END IF;

  IF p_storage_path IS NULL OR TRIM(p_storage_path) = '' THEN
    RAISE EXCEPTION 'Invalid Evidence Path: storage_path is required.'
      USING ERRCODE = 'P0001';
  END IF;

  IF NOT (p_storage_path LIKE ('resolution/' || p_complaint_id::text || '/%')) THEN
    RAISE EXCEPTION 'Invalid Evidence Path: Resolution image path must reside under resolution/%/.', p_complaint_id
      USING ERRCODE = 'P0001';
  END IF;

  IF p_exif_stripped IS NOT TRUE THEN
    RAISE EXCEPTION 'Unverified Evidence: Completion photos must pass server-side EXIF/GPS stripping before registration.'
      USING ERRCODE = 'P0001';
  END IF;

  IF p_mime_type NOT IN ('image/jpeg', 'image/png', 'image/webp') THEN
    RAISE EXCEPTION 'Invalid Evidence MIME: Only JPEG, PNG, and WebP completion photos are allowed.'
      USING ERRCODE = 'P0001';
  END IF;

  IF p_file_size_bytes IS NULL OR p_file_size_bytes <= 0 OR p_file_size_bytes > 8388608 THEN
    RAISE EXCEPTION 'Invalid Evidence Size: File size must be between 1 byte and 8 MB.'
      USING ERRCODE = 'P0001';
  END IF;

  -- Lock target complaint row and verify role + current assignment
  SELECT id, status, assigned_officer_id
  INTO v_complaint
  FROM public.complaints
  WHERE id = p_complaint_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Complaint not found or access denied.'
      USING ERRCODE = '42501';
  END IF;

  SELECT role INTO v_role
  FROM public.profiles
  WHERE id = p_uploaded_by;

  IF v_role IS NULL OR v_role NOT IN ('admin'::public.user_role, 'officer'::public.user_role) THEN
    RAISE EXCEPTION 'Complaint not found or access denied.'
      USING ERRCODE = '42501';
  END IF;

  IF v_role = 'officer'::public.user_role THEN
    SELECT id INTO v_officer_id
    FROM public.officers
    WHERE profile_id = p_uploaded_by
      AND is_active = TRUE
    LIMIT 1;

    IF v_officer_id IS NULL OR v_complaint.assigned_officer_id IS NULL OR v_officer_id <> v_complaint.assigned_officer_id THEN
      RAISE EXCEPTION 'Complaint not found or access denied.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  IF v_complaint.status <> 'in_progress'::public.complaint_status THEN
    RAISE EXCEPTION 'Invalid Complaint State: Completion photos can only be attached while complaint is in_progress.'
      USING ERRCODE = 'P0001';
  END IF;

  -- Verify stored object actually exists in private complaint-images bucket
  SELECT
    id,
    name,
    COALESCE(metadata->>'mimetype', '') AS mimetype,
    COALESCE((metadata->>'size')::bigint, -1) AS size
  INTO v_storage_obj
  FROM storage.objects
  WHERE bucket_id = 'complaint-images'
    AND name = p_storage_path;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Resolution Evidence Not Found: Storage object "%" does not exist in bucket "complaint-images".',
      p_storage_path
      USING ERRCODE = '23503';
  END IF;

  IF v_storage_obj.mimetype <> p_mime_type THEN
    RAISE EXCEPTION 'Evidence MIME Mismatch: Stored object MIME does not match verified image type.'
      USING ERRCODE = 'P0001';
  END IF;

  IF v_storage_obj.size <> p_file_size_bytes OR v_storage_obj.size <= 0 OR v_storage_obj.size > 8388608 THEN
    RAISE EXCEPTION 'Evidence Size Mismatch: Stored object size does not match verified upload.'
      USING ERRCODE = 'P0001';
  END IF;

  -- Idempotent retry support when storage upload succeeded earlier and registration is retried
  SELECT id, complaint_id, uploaded_by, upload_status, exif_stripped
  INTO v_existing
  FROM public.complaint_resolution_evidence
  WHERE storage_path = p_storage_path;

  IF FOUND THEN
    IF v_existing.complaint_id <> p_complaint_id OR v_existing.uploaded_by <> p_uploaded_by THEN
      RAISE EXCEPTION 'Evidence Conflict: Storage path is already registered to another record.'
        USING ERRCODE = '42501';
    END IF;

    IF v_existing.upload_status = 'completed' AND v_existing.exif_stripped IS TRUE THEN
      RETURN v_existing.id;
    END IF;

    RAISE EXCEPTION 'Evidence Conflict: Existing record is incomplete and cannot be marked resolved.'
      USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO public.complaint_resolution_evidence (
    complaint_id,
    storage_path,
    file_size_bytes,
    mime_type,
    uploaded_by,
    upload_status,
    exif_stripped,
    image_width,
    image_height,
    sha256_hash,
    created_at
  ) VALUES (
    p_complaint_id,
    p_storage_path,
    p_file_size_bytes,
    p_mime_type,
    p_uploaded_by,
    'completed',
    TRUE,
    p_image_width,
    p_image_height,
    p_sha256_hash,
    pg_catalog.now()
  )
  RETURNING id INTO v_evidence_id;

  RETURN v_evidence_id;
END;
$$;

ALTER FUNCTION public.register_resolution_evidence(
  UUID, TEXT, UUID, BIGINT, TEXT, BOOLEAN, INT, INT, TEXT
) OWNER TO postgres;

REVOKE ALL ON FUNCTION public.register_resolution_evidence(
  UUID, TEXT, UUID, BIGINT, TEXT, BOOLEAN, INT, INT, TEXT
) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.register_resolution_evidence(
  UUID, TEXT, UUID, BIGINT, TEXT, BOOLEAN, INT, INT, TEXT
) TO service_role;

COMMENT ON FUNCTION public.register_resolution_evidence(
  UUID, TEXT, UUID, BIGINT, TEXT, BOOLEAN, INT, INT, TEXT
) IS
  'Trusted backend-only RPC to register validated, EXIF-stripped completion photo metadata for in_progress complaints.';

-- -----------------------------------------------------------------------------
-- 6. Harden public.transition_complaint_status (Phase 8.1 Enforcement)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.transition_complaint_status(
  p_complaint_id UUID,
  p_new_status public.complaint_status,
  p_expected_updated_at TIMESTAMPTZ,
  p_public_description TEXT DEFAULT NULL,
  p_internal_note TEXT DEFAULT NULL,
  p_resolution_image_path TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller_id UUID;
  v_is_admin BOOLEAN;
  v_officer_id UUID;
  v_complaint RECORD;
  v_stage_title TEXT;
  v_trimmed_public TEXT;
  v_trimmed_internal TEXT;
  v_storage_obj RECORD;
  v_evidence RECORD;
BEGIN
  -- 6.1 Caller Authentication (derived from verified JWT auth.uid())
  v_caller_id := auth.uid();
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required: Anonymous callers cannot transition complaint status.'
      USING ERRCODE = '42501';
  END IF;

  -- Recheck authoritative caller role & active officer record at resolution time
  v_is_admin := public.is_admin();
  v_officer_id := public.get_current_officer_id();

  -- 6.2 Acquire Row-Level Exclusive Lock on Complaint before checking assignment/status
  SELECT id, status, department_id, assigned_officer_id, updated_at
  INTO v_complaint
  FROM public.complaints
  WHERE id = p_complaint_id
  FOR UPDATE;

  -- 6.3 Authorization Check (rechecks CURRENT assignment; non-authorized get generic 42501)
  IF NOT FOUND OR (NOT v_is_admin AND (v_officer_id IS NULL OR v_complaint.assigned_officer_id IS NULL OR v_officer_id <> v_complaint.assigned_officer_id)) THEN
    RAISE EXCEPTION 'Complaint not found or you lack permission to transition its status.'
      USING ERRCODE = '42501';
  END IF;

  -- 6.4 Mandatory Concurrency Argument Check
  IF p_expected_updated_at IS NULL THEN
    RAISE EXCEPTION 'Concurrency Control Violation: p_expected_updated_at timestamp is required.'
      USING ERRCODE = 'P0001';
  END IF;

  -- 6.5 Optimistic Concurrency Verification (SQLSTATE 40001, without leaking found timestamp)
  IF date_trunc('milliseconds', v_complaint.updated_at) <> date_trunc('milliseconds', p_expected_updated_at) THEN
    RAISE EXCEPTION 'Concurrency Conflict: Complaint has been modified by another administrative session. Please refresh and review current state before retrying.'
      USING ERRCODE = '40001';
  END IF;

  -- 6.6 Terminal State Invariance Check (existing resolved/rejected complaints cannot transition)
  IF v_complaint.status IN ('resolved'::public.complaint_status, 'rejected'::public.complaint_status) THEN
    RAISE EXCEPTION 'Terminal State Violation: Complaint % is in terminal state "%" and cannot undergo further status transitions.',
      p_complaint_id, v_complaint.status
      USING ERRCODE = 'P0001';
  END IF;

  -- 6.7 Administrative Rejection Governance
  IF p_new_status = 'rejected'::public.complaint_status THEN
    IF NOT v_is_admin THEN
      RAISE EXCEPTION 'Unauthorized: Complaint rejection is strictly an administrative privilege. Department officers cannot reject citizen complaints.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  -- 6.8 State Machine Transition Matrix
  IF v_complaint.status = 'submitted'::public.complaint_status THEN
    IF p_new_status NOT IN ('under_review'::public.complaint_status, 'rejected'::public.complaint_status) THEN
      RAISE EXCEPTION 'Illegal status transition: "submitted" -> "%".', p_new_status
        USING ERRCODE = 'P0001';
    END IF;
    IF p_new_status = 'under_review'::public.complaint_status AND NOT v_is_admin THEN
      RAISE EXCEPTION 'Unauthorized: Administrative review is required to transition submitted complaints to under_review.'
        USING ERRCODE = '42501';
    END IF;

  ELSIF v_complaint.status = 'under_review'::public.complaint_status THEN
    IF p_new_status NOT IN ('in_progress'::public.complaint_status, 'rejected'::public.complaint_status) THEN
      RAISE EXCEPTION 'Illegal status transition: "under_review" -> "%".', p_new_status
        USING ERRCODE = 'P0001';
    END IF;

  ELSIF v_complaint.status = 'in_progress'::public.complaint_status THEN
    IF p_new_status NOT IN ('resolved'::public.complaint_status, 'rejected'::public.complaint_status) THEN
      RAISE EXCEPTION 'Illegal status transition: "in_progress" -> "%".', p_new_status
        USING ERRCODE = 'P0001';
    END IF;

  ELSE
    RAISE EXCEPTION 'Illegal status transition from current status "%".', v_complaint.status
      USING ERRCODE = 'P0001';
  END IF;

  -- 6.9 Precondition: in_progress requires department AND assigned officer
  IF p_new_status = 'in_progress'::public.complaint_status THEN
    IF v_complaint.department_id IS NULL THEN
      RAISE EXCEPTION 'Precondition Failed: Cannot move complaint to in_progress without an assigned department.'
        USING ERRCODE = 'P0001';
    END IF;
    IF v_complaint.assigned_officer_id IS NULL THEN
      RAISE EXCEPTION 'Precondition Failed: Cannot move complaint to in_progress without an assigned officer.'
        USING ERRCODE = 'P0001';
    END IF;
  END IF;

  v_trimmed_public := NULLIF(TRIM(p_public_description), '');
  v_trimmed_internal := NULLIF(TRIM(p_internal_note), '');

  -- 6.10 Precondition: Rejection requires mandatory public reason
  IF p_new_status = 'rejected'::public.complaint_status THEN
    IF v_trimmed_public IS NULL OR length(v_trimmed_public) < 5 THEN
      RAISE EXCEPTION 'Rejection Reason Required: A clear public explanation (minimum 5 characters) must be provided to the citizen.'
        USING ERRCODE = 'P0001';
    END IF;
  END IF;

  -- 6.11 Precondition: Resolution requires statement + completed, verified evidence record + live storage object
  IF p_new_status = 'resolved'::public.complaint_status THEN
    IF v_trimmed_public IS NULL OR length(v_trimmed_public) < 10 THEN
      RAISE EXCEPTION 'Resolution Statement Required: A clear public resolution statement (minimum 10 characters) must be provided to the citizen.'
        USING ERRCODE = 'P0001';
    END IF;

    IF p_resolution_image_path IS NULL OR TRIM(p_resolution_image_path) = '' THEN
      RAISE EXCEPTION 'Resolution Evidence Required: A verified completion photograph must be uploaded before marking a complaint resolved.'
        USING ERRCODE = 'P0001';
    END IF;

    IF NOT (p_resolution_image_path LIKE ('resolution/' || p_complaint_id::text || '/%')) THEN
      RAISE EXCEPTION 'Invalid Evidence Path: Resolution image path must reside strictly under resolution/%/.', p_complaint_id
        USING ERRCODE = 'P0001';
    END IF;

    -- Verify a registered completion photo record exists belonging to THIS exact complaint
    SELECT
      id,
      complaint_id,
      storage_path,
      file_size_bytes,
      mime_type,
      upload_status,
      exif_stripped
    INTO v_evidence
    FROM public.complaint_resolution_evidence
    WHERE complaint_id = p_complaint_id
      AND storage_path = p_resolution_image_path
    FOR SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Resolution Evidence Required: No completed completion photograph record is registered for this complaint.'
        USING ERRCODE = 'P0001';
    END IF;

    IF v_evidence.upload_status IS DISTINCT FROM 'completed' THEN
      RAISE EXCEPTION 'Resolution Upload Incomplete: Completion photograph upload is still pending and cannot resolve this complaint.'
        USING ERRCODE = 'P0001';
    END IF;

    IF v_evidence.exif_stripped IS NOT TRUE THEN
      RAISE EXCEPTION 'Unverified Resolution Evidence: Completion photograph has not completed server-side validation and metadata removal.'
        USING ERRCODE = 'P0001';
    END IF;

    -- Re-verify stored object exists in storage.objects and matches registered metadata
    SELECT
      id,
      name,
      COALESCE(metadata->>'mimetype', '') AS mimetype,
      COALESCE((metadata->>'size')::bigint, -1) AS size
    INTO v_storage_obj
    FROM storage.objects
    WHERE bucket_id = 'complaint-images'
      AND name = p_resolution_image_path;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Resolution Evidence Not Found: Storage object "%" does not exist in bucket "complaint-images".',
        p_resolution_image_path
        USING ERRCODE = '23503';
    END IF;

    IF v_storage_obj.mimetype NOT IN ('image/jpeg', 'image/png', 'image/webp')
       OR v_storage_obj.mimetype <> v_evidence.mime_type THEN
      RAISE EXCEPTION 'Invalid Evidence MIME: Resolution evidence MIME mismatch or unsupported format.'
        USING ERRCODE = 'P0001';
    END IF;

    IF v_storage_obj.size <= 0
       OR v_storage_obj.size > 8388608
       OR v_storage_obj.size <> v_evidence.file_size_bytes THEN
      RAISE EXCEPTION 'Evidence Size Mismatch: Stored completion photograph size is missing, over 8 MB, or inconsistent.'
        USING ERRCODE = 'P0001';
    END IF;
  END IF;

  -- 6.12 Derive Canonical Stage Title
  v_stage_title := CASE p_new_status
    WHEN 'under_review'::public.complaint_status THEN 'Under Municipal Review'
    WHEN 'in_progress'::public.complaint_status THEN 'Remediation In Progress'
    WHEN 'resolved'::public.complaint_status THEN 'Issue Resolved'
    WHEN 'rejected'::public.complaint_status THEN 'Report Rejected'
    ELSE 'Status Updated'
  END;

  -- 6.13 Update Complaint Record Atomically
  UPDATE public.complaints
  SET status = p_new_status,
      resolution_description = CASE
        WHEN p_new_status = 'resolved'::public.complaint_status THEN v_trimmed_public
        ELSE resolution_description
      END,
      completion_image_url = CASE
        WHEN p_new_status = 'resolved'::public.complaint_status THEN p_resolution_image_path
        ELSE completion_image_url
      END,
      updated_at = pg_catalog.now()
  WHERE id = p_complaint_id;

  -- 6.14 Append to Immutable Complaint Status History
  INSERT INTO public.complaint_status_history (
    complaint_id,
    status,
    previous_status,
    title,
    public_description,
    internal_note,
    actor_id,
    created_at
  ) VALUES (
    p_complaint_id,
    p_new_status,
    v_complaint.status,
    v_stage_title,
    v_trimmed_public,
    v_trimmed_internal,
    v_caller_id,
    pg_catalog.now()
  );
END;
$$;

ALTER FUNCTION public.transition_complaint_status(
  UUID, public.complaint_status, TIMESTAMPTZ, TEXT, TEXT, TEXT
) OWNER TO postgres;

REVOKE ALL ON FUNCTION public.transition_complaint_status(
  UUID, public.complaint_status, TIMESTAMPTZ, TEXT, TEXT, TEXT
) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.transition_complaint_status(
  UUID, public.complaint_status, TIMESTAMPTZ, TEXT, TEXT, TEXT
) TO authenticated;

COMMENT ON FUNCTION public.transition_complaint_status(
  UUID, public.complaint_status, TIMESTAMPTZ, TEXT, TEXT, TEXT
) IS
  'Atomic civic complaint state machine. Enforces role checks, current assignment, optimistic concurrency (40001), and Phase 8.1 verified completion evidence.';
$install$;
END;
$stage$;

-- Resolution image checks
DO $stage$
BEGIN
  IF to_regclass('public.complaint_resolution_ai_checks') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Precondition Checks (Verify Every Referenced Table, Column, Enum, Function)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing TEXT;
BEGIN
  SELECT pg_catalog.string_agg(item, ', ')
  INTO v_missing
  FROM (
    SELECT 'table public.complaints' AS item WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaints'
    )
    UNION ALL
    SELECT 'column public.complaints.id' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'id'
    )
    UNION ALL
    SELECT 'table public.complaint_resolution_evidence' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence'
    )
    UNION ALL
    SELECT 'column public.complaint_resolution_evidence.id' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence' AND column_name = 'id'
    )
    UNION ALL
    SELECT 'column public.complaint_resolution_evidence.complaint_id' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence' AND column_name = 'complaint_id'
    )
    UNION ALL
    SELECT 'column public.complaint_resolution_evidence.upload_status' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence' AND column_name = 'upload_status'
    )
    UNION ALL
    SELECT 'column public.complaint_resolution_evidence.exif_stripped' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence' AND column_name = 'exif_stripped'
    )
    UNION ALL
    SELECT 'table public.profiles' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'profiles'
    )
    UNION ALL
    SELECT 'column public.profiles.id' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'profiles' AND column_name = 'id'
    )
    UNION ALL
    SELECT 'column public.profiles.role' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'profiles' AND column_name = 'role'
    )
    UNION ALL
    SELECT 'enum value public.user_role(admin)' WHERE NOT EXISTS (
      SELECT 1
      FROM pg_catalog.pg_type t
      JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
      JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
      WHERE n.nspname = 'public' AND t.typname = 'user_role' AND e.enumlabel = 'admin'
    )
    UNION ALL
    SELECT 'function public.is_admin()' WHERE NOT EXISTS (
      SELECT 1
      FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'is_admin' AND p.pronargs = 0
    )
  ) req;

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Missing required prerequisite(s): %', v_missing;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Advisory AI Check Results Table
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.complaint_resolution_ai_checks (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  evidence_id UUID NOT NULL REFERENCES public.complaint_resolution_evidence(id) ON DELETE RESTRICT,
  status TEXT NOT NULL CHECK (status IN ('pending', 'completed', 'failed')),
  verdict TEXT NULL CHECK (verdict IS NULL OR verdict IN ('appears_fixed', 'appears_not_fixed', 'unclear')),
  confidence DOUBLE PRECISION NULL CHECK (
    confidence IS NULL OR (
      confidence >= 0.0
      AND confidence <= 1.0
      AND confidence <> 'NaN'::double precision
      AND confidence <> 'Infinity'::double precision
      AND confidence <> '-Infinity'::double precision
    )
  ),
  summary TEXT NULL CHECK (summary IS NULL OR pg_catalog.char_length(summary) <= 300),
  failure_category TEXT NULL CHECK (
    failure_category IS NULL
    OR pg_catalog.char_length(pg_catalog.btrim(failure_category)) BETWEEN 1 AND 64
  ),
  model_name TEXT NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(model_name)) BETWEEN 1 AND 100),
  prompt_version TEXT NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(prompt_version)) BETWEEN 1 AND 64),
  trigger_source TEXT NOT NULL CHECK (trigger_source IN ('automatic', 'manual')),
  requested_by UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  completed_at TIMESTAMPTZ NULL,
  CONSTRAINT chk_ai_check_state_consistency CHECK (
    (
      status = 'completed'
      AND verdict IS NOT NULL
      AND confidence IS NOT NULL
      AND confidence >= 0.0
      AND confidence <= 1.0
      AND confidence <> 'NaN'::double precision
      AND confidence <> 'Infinity'::double precision
      AND confidence <> '-Infinity'::double precision
      AND completed_at IS NOT NULL
      AND failure_category IS NULL
    ) OR (
      status = 'pending'
      AND verdict IS NULL
      AND confidence IS NULL
      AND summary IS NULL
      AND failure_category IS NULL
      AND completed_at IS NULL
    ) OR (
      status = 'failed'
      AND verdict IS NULL
      AND confidence IS NULL
      AND failure_category IS NOT NULL
      AND pg_catalog.char_length(pg_catalog.btrim(failure_category)) BETWEEN 1 AND 64
      AND completed_at IS NOT NULL
    )
  ),
  CONSTRAINT chk_ai_check_completed_after_created CHECK (
    completed_at IS NULL OR completed_at >= created_at
  ),
  CONSTRAINT chk_ai_check_trigger_requested_by CHECK (
    (trigger_source = 'automatic' AND requested_by IS NULL)
    OR (trigger_source = 'manual' AND requested_by IS NOT NULL)
  )
);

COMMENT ON TABLE public.complaint_resolution_ai_checks IS
  'Advisory-only Gemini Vision before-and-after photo comparison attempts. Never controls complaint status, SLA, or rewards; readable strictly by admins.';
COMMENT ON COLUMN public.complaint_resolution_ai_checks.verdict IS
  'Advisory visual suggestion only (appears_fixed | appears_not_fixed | unclear; NULL unless completed). Never proof that physical work is complete.';
COMMENT ON COLUMN public.complaint_resolution_ai_checks.confidence IS
  'Model-estimated visual comparison confidence (0..1; NULL unless completed), never proof that physical work is complete.';
COMMENT ON COLUMN public.complaint_resolution_ai_checks.trigger_source IS
  'Indicates whether this advisory check was triggered automatically after resolution or manually by an admin.';

-- -----------------------------------------------------------------------------
-- 3. Indexes & Concurrency / Duplicate Guarantees
-- -----------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_ai_res_check_complaint
  ON public.complaint_resolution_ai_checks (complaint_id);

CREATE INDEX IF NOT EXISTS idx_ai_res_check_evidence
  ON public.complaint_resolution_ai_checks (evidence_id);

CREATE INDEX IF NOT EXISTS idx_ai_res_check_latest
  ON public.complaint_resolution_ai_checks (complaint_id, created_at DESC);

CREATE UNIQUE INDEX IF NOT EXISTS uidx_ai_res_check_auto_evidence_prompt
  ON public.complaint_resolution_ai_checks (evidence_id, prompt_version)
  WHERE trigger_source = 'automatic';

CREATE UNIQUE INDEX IF NOT EXISTS uidx_ai_res_check_one_pending
  ON public.complaint_resolution_ai_checks (evidence_id)
  WHERE status = 'pending';

COMMENT ON INDEX public.idx_ai_res_check_complaint IS
  'Supports lookup of advisory AI resolution checks by complaint.';
COMMENT ON INDEX public.idx_ai_res_check_evidence IS
  'Supports lookup of advisory AI resolution checks by completion evidence record.';
COMMENT ON INDEX public.idx_ai_res_check_latest IS
  'Supports fetching latest AI resolution check and attempt history per complaint.';
COMMENT ON INDEX public.uidx_ai_res_check_auto_evidence_prompt IS
  'Guarantees at most one automatic AI comparison per (evidence_id, prompt_version).';
COMMENT ON INDEX public.uidx_ai_res_check_one_pending IS
  'Prevents concurrent duplicate pending AI comparisons for the same completion evidence.';

-- -----------------------------------------------------------------------------
-- 4. Triggers: Verified Evidence Precondition & Append-Only Result Immutability
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_ai_resolution_check_evidence()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_ev RECORD;
  v_role public.user_role;
BEGIN
  IF NEW.trigger_source IS NULL OR NEW.trigger_source NOT IN ('automatic', 'manual') THEN
    RAISE EXCEPTION 'AI Check Rejected: Invalid trigger_source.'
      USING ERRCODE = '22023';
  END IF;

  IF NEW.trigger_source = 'automatic' AND NEW.requested_by IS NOT NULL THEN
    RAISE EXCEPTION 'AI Check Rejected: Automatic AI checks must have NULL requested_by.'
      USING ERRCODE = '22023';
  END IF;

  IF NEW.trigger_source = 'manual' THEN
    IF NEW.requested_by IS NULL THEN
      RAISE EXCEPTION 'AI Check Rejected: Manual re-runs require verified admin requested_by identity.'
        USING ERRCODE = '42501';
    END IF;
    SELECT role INTO v_role FROM public.profiles WHERE id = NEW.requested_by;
    IF v_role IS DISTINCT FROM 'admin'::public.user_role THEN
      RAISE EXCEPTION 'AI Check Rejected: Manual re-runs are restricted to administrators.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  SELECT id, complaint_id, upload_status, exif_stripped
  INTO v_ev
  FROM public.complaint_resolution_evidence
  WHERE id = NEW.evidence_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'AI Check Rejected: Referenced completion evidence record does not exist.'
      USING ERRCODE = '23503';
  END IF;

  IF v_ev.complaint_id <> NEW.complaint_id THEN
    RAISE EXCEPTION 'AI Check Rejected: Completion evidence does not belong to the target complaint.'
      USING ERRCODE = 'P0001';
  END IF;

  IF v_ev.upload_status IS DISTINCT FROM 'completed' OR v_ev.exif_stripped IS NOT TRUE THEN
    RAISE EXCEPTION 'AI Check Rejected: Completion evidence must be completed and EXIF-stripped before AI comparison.'
      USING ERRCODE = 'P0001';
  END IF;

  -- Force initial pending state and clear any result fields on INSERT
  NEW.status := 'pending';
  NEW.verdict := NULL;
  NEW.confidence := NULL;
  NEW.summary := NULL;
  NEW.failure_category := NULL;
  NEW.completed_at := NULL;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.guard_ai_resolution_check_evidence() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_ai_resolution_check_evidence() FROM PUBLIC, anon, authenticated, service_role;

COMMENT ON FUNCTION public.guard_ai_resolution_check_evidence() IS
  'Enforces verified evidence preconditions, admin provenance on manual checks, and forced initial pending state before insert.';

DROP TRIGGER IF EXISTS trg_guard_ai_resolution_check_evidence ON public.complaint_resolution_ai_checks;
CREATE TRIGGER trg_guard_ai_resolution_check_evidence
  BEFORE INSERT ON public.complaint_resolution_ai_checks
  FOR EACH ROW EXECUTE FUNCTION public.guard_ai_resolution_check_evidence();

COMMENT ON TRIGGER trg_guard_ai_resolution_check_evidence ON public.complaint_resolution_ai_checks IS
  'Validates completion evidence ownership, upload_status, exif_stripped, and initial pending state before insert.';

CREATE OR REPLACE FUNCTION public.guard_ai_resolution_check_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'AI resolution check history cannot be deleted.'
      USING ERRCODE = '42501';
  END IF;

  -- Only a pending attempt may transition once to completed or failed; terminal rows and return-to-pending are blocked.
  IF OLD.status <> 'pending' OR NEW.status NOT IN ('completed', 'failed') THEN
    RAISE EXCEPTION 'Completed or failed AI resolution check rows are immutable and cannot be overwritten.'
      USING ERRCODE = '42501';
  END IF;

  IF NEW.completed_at IS NULL OR NEW.completed_at < OLD.created_at THEN
    RAISE EXCEPTION 'AI resolution check transition requires completed_at >= created_at.'
      USING ERRCODE = '22023';
  END IF;

  IF NEW.id <> OLD.id
     OR NEW.complaint_id <> OLD.complaint_id
     OR NEW.evidence_id <> OLD.evidence_id
     OR NEW.model_name <> OLD.model_name
     OR NEW.prompt_version <> OLD.prompt_version
     OR NEW.trigger_source <> OLD.trigger_source
     OR NEW.requested_by IS DISTINCT FROM OLD.requested_by
     OR NEW.created_at <> OLD.created_at THEN
    RAISE EXCEPTION 'AI resolution check metadata and provenance fields are immutable.'
      USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.guard_ai_resolution_check_immutable() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_ai_resolution_check_immutable() FROM PUBLIC, anon, authenticated, service_role;

COMMENT ON FUNCTION public.guard_ai_resolution_check_immutable() IS
  'Prevents deleting any AI check row and prevents modifying historical completed/failed rows or provenance fields.';

DROP TRIGGER IF EXISTS trg_guard_ai_resolution_check_immutable ON public.complaint_resolution_ai_checks;
CREATE TRIGGER trg_guard_ai_resolution_check_immutable
  BEFORE UPDATE OR DELETE ON public.complaint_resolution_ai_checks
  FOR EACH ROW EXECUTE FUNCTION public.guard_ai_resolution_check_immutable();

COMMENT ON TRIGGER trg_guard_ai_resolution_check_immutable ON public.complaint_resolution_ai_checks IS
  'Ensures AI comparison history is append-only once an attempt finishes.';

CREATE OR REPLACE FUNCTION public.guard_ai_resolution_check_truncate()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Truncating AI resolution check history is prohibited.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_ai_resolution_check_truncate() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_ai_resolution_check_truncate() FROM PUBLIC, anon, authenticated, service_role;

COMMENT ON FUNCTION public.guard_ai_resolution_check_truncate() IS
  'Blocks TRUNCATE on public.complaint_resolution_ai_checks.';

DROP TRIGGER IF EXISTS trg_guard_ai_resolution_check_truncate ON public.complaint_resolution_ai_checks;
CREATE TRIGGER trg_guard_ai_resolution_check_truncate
  BEFORE TRUNCATE ON public.complaint_resolution_ai_checks
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_ai_resolution_check_truncate();

COMMENT ON TRIGGER trg_guard_ai_resolution_check_truncate ON public.complaint_resolution_ai_checks IS
  'Statement-level guard preventing TRUNCATE on AI resolution check history.';

-- -----------------------------------------------------------------------------
-- 5. Row Level Security & Privileges (Admin SELECT only; Zero direct writes)
-- -----------------------------------------------------------------------------
ALTER TABLE public.complaint_resolution_ai_checks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaint_resolution_ai_checks FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.complaint_resolution_ai_checks FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.complaint_resolution_ai_checks TO authenticated;

DROP POLICY IF EXISTS "Admins can read AI resolution checks" ON public.complaint_resolution_ai_checks;
CREATE POLICY "Admins can read AI resolution checks"
  ON public.complaint_resolution_ai_checks
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_admin()));

COMMENT ON POLICY "Admins can read AI resolution checks" ON public.complaint_resolution_ai_checks IS
  'Restricts advisory AI resolution check visibility strictly to administrators; citizens, officers, and anon receive 0 rows.';

-- -----------------------------------------------------------------------------
-- 6. Server-Only Claim & Finalize RPCs (service_role only, SET search_path = '')
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.claim_ai_resolution_check(
  p_complaint_id UUID,
  p_evidence_id UUID,
  p_model_name TEXT,
  p_prompt_version TEXT,
  p_trigger_source TEXT,
  p_requested_by UUID DEFAULT NULL,
  p_stale_pending_minutes INT DEFAULT 5
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_stale_mins INT;
  v_model_clean TEXT;
  v_prompt_clean TEXT;
  v_role public.user_role;
  v_stale_ids UUID[];
  v_check_id UUID;
BEGIN
  IF p_complaint_id IS NULL OR p_evidence_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: complaint_id and evidence_id are required.'
      USING ERRCODE = '22023';
  END IF;

  IF p_trigger_source IS NULL OR p_trigger_source NOT IN ('automatic', 'manual') THEN
    RAISE EXCEPTION 'Invalid Parameter: trigger_source must be automatic or manual.'
      USING ERRCODE = '22023';
  END IF;

  v_model_clean := pg_catalog.btrim(COALESCE(p_model_name, ''));
  IF pg_catalog.char_length(v_model_clean) < 1 OR pg_catalog.char_length(v_model_clean) > 100 THEN
    RAISE EXCEPTION 'Invalid Parameter: model_name must be 1 to 100 non-blank characters.'
      USING ERRCODE = '22023';
  END IF;

  v_prompt_clean := pg_catalog.btrim(COALESCE(p_prompt_version, ''));
  IF pg_catalog.char_length(v_prompt_clean) < 1 OR pg_catalog.char_length(v_prompt_clean) > 64 THEN
    RAISE EXCEPTION 'Invalid Parameter: prompt_version must be 1 to 64 non-blank characters.'
      USING ERRCODE = '22023';
  END IF;

  v_stale_mins := COALESCE(p_stale_pending_minutes, 5);
  IF v_stale_mins < 1 OR v_stale_mins > 60 THEN
    RAISE EXCEPTION 'Invalid Parameter: p_stale_pending_minutes must be between 1 and 60.'
      USING ERRCODE = '22023';
  END IF;

  IF p_trigger_source = 'automatic' AND p_requested_by IS NOT NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: automatic checks must not supply requested_by.'
      USING ERRCODE = '22023';
  END IF;

  IF p_trigger_source = 'manual' THEN
    IF p_requested_by IS NULL THEN
      RAISE EXCEPTION 'Unauthorized: manual re-run requires verified admin requested_by.'
        USING ERRCODE = '42501';
    END IF;
    SELECT role INTO v_role FROM public.profiles WHERE id = p_requested_by;
    IF v_role IS DISTINCT FROM 'admin'::public.user_role THEN
      RAISE EXCEPTION 'Unauthorized: manual re-runs are restricted to administrators.'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  -- Serialize claim attempts per completion evidence record
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('ai_res_check_' || p_evidence_id::text));

  -- 1. Recover stale pending rows (both automatic and manual) without touching terminal rows
  SELECT pg_catalog.array_agg(id)
  INTO v_stale_ids
  FROM (
    SELECT id
    FROM public.complaint_resolution_ai_checks
    WHERE evidence_id = p_evidence_id
      AND status = 'pending'
      AND created_at < (pg_catalog.now() - pg_catalog.make_interval(mins => v_stale_mins))
    FOR UPDATE SKIP LOCKED
  ) stale_rows;

  IF v_stale_ids IS NOT NULL THEN
    UPDATE public.complaint_resolution_ai_checks
    SET status = 'failed',
        failure_category = 'timeout',
        completed_at = pg_catalog.now()
    WHERE id = ANY(v_stale_ids)
      AND status = 'pending';
  END IF;

  -- 2. Attempt atomic pending claim; returns NULL if duplicate automatic or active pending exists
  INSERT INTO public.complaint_resolution_ai_checks (
    complaint_id,
    evidence_id,
    status,
    model_name,
    prompt_version,
    trigger_source,
    requested_by,
    created_at
  ) VALUES (
    p_complaint_id,
    p_evidence_id,
    'pending',
    v_model_clean,
    v_prompt_clean,
    p_trigger_source,
    p_requested_by,
    pg_catalog.now()
  )
  ON CONFLICT DO NOTHING
  RETURNING id INTO v_check_id;

  RETURN v_check_id;
END;
$$;

ALTER FUNCTION public.claim_ai_resolution_check(UUID, UUID, TEXT, TEXT, TEXT, UUID, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.claim_ai_resolution_check(UUID, UUID, TEXT, TEXT, TEXT, UUID, INT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_ai_resolution_check(UUID, UUID, TEXT, TEXT, TEXT, UUID, INT) TO service_role;

COMMENT ON FUNCTION public.claim_ai_resolution_check(UUID, UUID, TEXT, TEXT, TEXT, UUID, INT) IS
  'Atomically claims a pending advisory AI comparison row (recovering stale pending rows as timeout) or returns NULL if duplicate/active. Restricted to service_role.';

CREATE OR REPLACE FUNCTION public.complete_ai_resolution_check(
  p_check_id UUID,
  p_status TEXT,
  p_verdict TEXT DEFAULT NULL,
  p_confidence DOUBLE PRECISION DEFAULT NULL,
  p_summary TEXT DEFAULT NULL,
  p_failure_category TEXT DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row RECORD;
  v_summary_clean TEXT;
  v_failure_clean TEXT;
BEGIN
  IF p_check_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: p_check_id is required.'
      USING ERRCODE = '22023';
  END IF;

  IF p_status IS NULL OR p_status NOT IN ('completed', 'failed') THEN
    RAISE EXCEPTION 'Invalid Parameter: status must be completed or failed.'
      USING ERRCODE = '22023';
  END IF;

  v_summary_clean := NULLIF(pg_catalog.btrim(COALESCE(p_summary, '')), '');
  IF v_summary_clean IS NOT NULL AND pg_catalog.char_length(v_summary_clean) > 300 THEN
    RAISE EXCEPTION 'Invalid Parameter: summary must not exceed 300 characters.'
      USING ERRCODE = '22023';
  END IF;

  IF p_status = 'completed' THEN
    IF p_verdict IS NULL OR p_verdict NOT IN ('appears_fixed', 'appears_not_fixed', 'unclear') THEN
      RAISE EXCEPTION 'Invalid Parameter: completed check requires a valid verdict.'
        USING ERRCODE = '22023';
    END IF;
    IF p_confidence IS NULL
       OR p_confidence = 'NaN'::double precision
       OR p_confidence = 'Infinity'::double precision
       OR p_confidence = '-Infinity'::double precision
       OR p_confidence < 0.0
       OR p_confidence > 1.0 THEN
      RAISE EXCEPTION 'Invalid Parameter: completed check requires finite confidence between 0.0 and 1.0.'
        USING ERRCODE = '22023';
    END IF;
    v_failure_clean := NULL;
  ELSE
    v_failure_clean := pg_catalog.btrim(COALESCE(p_failure_category, ''));
    IF pg_catalog.char_length(v_failure_clean) < 1 OR pg_catalog.char_length(v_failure_clean) > 64 THEN
      RAISE EXCEPTION 'Invalid Parameter: failed check requires a non-blank failure_category (max 64 chars).'
        USING ERRCODE = '22023';
    END IF;
  END IF;

  SELECT id, status
  INTO v_row
  FROM public.complaint_resolution_ai_checks
  WHERE id = p_check_id
  FOR UPDATE;

  IF NOT FOUND OR v_row.status <> 'pending' THEN
    RETURN FALSE;
  END IF;

  UPDATE public.complaint_resolution_ai_checks
  SET status = p_status,
      verdict = CASE WHEN p_status = 'completed' THEN p_verdict ELSE NULL END,
      confidence = CASE WHEN p_status = 'completed' THEN p_confidence ELSE NULL END,
      summary = v_summary_clean,
      failure_category = v_failure_clean,
      completed_at = pg_catalog.now()
  WHERE id = p_check_id
    AND status = 'pending';

  RETURN TRUE;
END;
$$;

ALTER FUNCTION public.complete_ai_resolution_check(UUID, TEXT, TEXT, DOUBLE PRECISION, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.complete_ai_resolution_check(UUID, TEXT, TEXT, DOUBLE PRECISION, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.complete_ai_resolution_check(UUID, TEXT, TEXT, DOUBLE PRECISION, TEXT, TEXT) TO service_role;

COMMENT ON FUNCTION public.complete_ai_resolution_check(UUID, TEXT, TEXT, DOUBLE PRECISION, TEXT, TEXT) IS
  'Finalizes a locked pending AI comparison row as completed or failed without modifying any other table. Restricted to service_role.';

-- -----------------------------------------------------------------------------
-- 7. Final Privilege & RLS Audit Block
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_relacl aclitem[];
  v_fn RECORD;
BEGIN
  SELECT c.relacl
  INTO v_relacl
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relname = 'complaint_resolution_ai_checks'
    AND c.relrowsecurity = TRUE
    AND c.relforcerowsecurity = TRUE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Audit Failed: RLS and FORCE ROW LEVEL SECURITY must both be enabled on public.complaint_resolution_ai_checks.';
  END IF;

  IF (
    v_relacl IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM pg_catalog.aclexplode(v_relacl) a
      WHERE a.grantee = 0
    )
  )
     OR pg_catalog.has_table_privilege('anon', 'public.complaint_resolution_ai_checks', 'SELECT')
     OR pg_catalog.has_table_privilege('anon', 'public.complaint_resolution_ai_checks', 'INSERT')
     OR pg_catalog.has_table_privilege('authenticated', 'public.complaint_resolution_ai_checks', 'INSERT')
     OR pg_catalog.has_table_privilege('authenticated', 'public.complaint_resolution_ai_checks', 'UPDATE')
     OR pg_catalog.has_table_privilege('authenticated', 'public.complaint_resolution_ai_checks', 'DELETE')
     OR pg_catalog.has_table_privilege('authenticated', 'public.complaint_resolution_ai_checks', 'TRUNCATE')
     OR pg_catalog.has_table_privilege('service_role', 'public.complaint_resolution_ai_checks', 'INSERT')
     OR pg_catalog.has_table_privilege('service_role', 'public.complaint_resolution_ai_checks', 'UPDATE')
     OR pg_catalog.has_table_privilege('service_role', 'public.complaint_resolution_ai_checks', 'DELETE')
     OR pg_catalog.has_table_privilege('service_role', 'public.complaint_resolution_ai_checks', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Audit Failed: Unauthorized table privileges detected on public.complaint_resolution_ai_checks.';
  END IF;

  FOR v_fn IN (
    SELECT p.oid, p.proname, p.proacl
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'guard_ai_resolution_check_evidence',
        'guard_ai_resolution_check_immutable',
        'guard_ai_resolution_check_truncate',
        'claim_ai_resolution_check',
        'complete_ai_resolution_check'
      )
  ) LOOP
    IF v_fn.proacl IS NULL
       OR EXISTS (
         SELECT 1
         FROM pg_catalog.aclexplode(v_fn.proacl) a
         WHERE a.grantee = 0
           AND a.privilege_type = 'EXECUTE'
       )
       OR pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE')
       OR pg_catalog.has_function_privilege('authenticated', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Audit Failed: Function public.%() grants EXECUTE to PUBLIC, anon, or authenticated.', v_fn.proname;
    END IF;
  END LOOP;
END $$;
$install$;
END;
$stage$;

-- Citizen verification
DO $stage$
BEGIN
  IF to_regclass('public.complaint_resolution_verifications') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Precondition Checks (Verify Every Referenced Object, Column, Enum & Func)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing TEXT;
BEGIN
  SELECT string_agg(req.label, ', ')
  INTO v_missing
  FROM (
    SELECT 'table public.complaints' AS label WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaints'
    )
    UNION ALL
    SELECT 'column public.complaints.id' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'id'
    )
    UNION ALL
    SELECT 'column public.complaints.citizen_id' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'citizen_id'
    )
    UNION ALL
    SELECT 'column public.complaints.status' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'status'
    )
    UNION ALL
    SELECT 'column public.complaints.department_id' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'department_id'
    )
    UNION ALL
    SELECT 'column public.complaints.assigned_officer_id' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'assigned_officer_id'
    )
    UNION ALL
    SELECT 'column public.complaints.image_url' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'image_url'
    )
    UNION ALL
    SELECT 'column public.complaints.completion_image_url' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'completion_image_url'
    )
    UNION ALL
    SELECT 'column public.complaints.updated_at' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'updated_at'
    )
    UNION ALL
    SELECT 'table public.complaint_resolution_evidence' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence'
    )
    UNION ALL
    SELECT 'column public.complaint_resolution_evidence.id' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence' AND column_name = 'id'
    )
    UNION ALL
    SELECT 'column public.complaint_resolution_evidence.complaint_id' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence' AND column_name = 'complaint_id'
    )
    UNION ALL
    SELECT 'column public.complaint_resolution_evidence.storage_path' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence' AND column_name = 'storage_path'
    )
    UNION ALL
    SELECT 'column public.complaint_resolution_evidence.upload_status' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence' AND column_name = 'upload_status'
    )
    UNION ALL
    SELECT 'column public.complaint_resolution_evidence.exif_stripped' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence' AND column_name = 'exif_stripped'
    )
    UNION ALL
    SELECT 'column public.complaint_resolution_evidence.created_at' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence' AND column_name = 'created_at'
    )
    UNION ALL
    SELECT 'table public.complaint_status_history' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_status_history'
    )
    UNION ALL
    SELECT 'table public.complaint_resolution_ai_checks' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_ai_checks'
    )
    UNION ALL
    SELECT 'table public.profiles' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'profiles'
    )
    UNION ALL
    SELECT 'column public.profiles.full_name' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'profiles' AND column_name = 'full_name'
    )
    UNION ALL
    SELECT 'column public.profiles.role' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'profiles' AND column_name = 'role'
    )
    UNION ALL
    SELECT 'enum complaint_status values' WHERE NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_type t
      JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
      JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
      WHERE n.nspname = 'public' AND t.typname = 'complaint_status' AND e.enumlabel = 'resolved'
    ) OR NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_type t
      JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
      JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
      WHERE n.nspname = 'public' AND t.typname = 'complaint_status' AND e.enumlabel = 'in_progress'
    ) OR NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_type t
      JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
      JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
      WHERE n.nspname = 'public' AND t.typname = 'complaint_status' AND e.enumlabel = 'under_review'
    )
    UNION ALL
    SELECT 'enum user_role citizen/admin' WHERE NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_type t
      JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
      JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
      WHERE n.nspname = 'public' AND t.typname = 'user_role' AND e.enumlabel = 'citizen'
    ) OR NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_type t
      JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
      JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
      WHERE n.nspname = 'public' AND t.typname = 'user_role' AND e.enumlabel = 'admin'
    )
    UNION ALL
    SELECT 'function public.is_admin()' WHERE NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'is_admin'
    )
    UNION ALL
    SELECT 'function public.get_current_officer_id()' WHERE NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'get_current_officer_id'
    )
  ) req;

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Missing required database object(s): %.', v_missing;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Part 0: Harden Automatic AI Check Retry & Service-Role Read/Count RPCs
-- -----------------------------------------------------------------------------
DROP INDEX IF EXISTS public.uidx_ai_res_check_auto_evidence_prompt;
CREATE UNIQUE INDEX IF NOT EXISTS uidx_ai_res_check_auto_evidence_prompt
  ON public.complaint_resolution_ai_checks (evidence_id, prompt_version)
  WHERE trigger_source = 'automatic' AND status IN ('pending', 'completed');

COMMENT ON INDEX public.uidx_ai_res_check_auto_evidence_prompt IS
  'Guarantees at most one active pending or completed automatic AI check per (evidence_id, prompt_version), allowing safe retry after failed attempts.';

CREATE OR REPLACE FUNCTION public.get_ai_resolution_check_inputs(
  p_complaint_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_comp RECORD;
  v_ev RECORD;
BEGIN
  IF p_complaint_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: complaint_id is required.'
      USING ERRCODE = '22023';
  END IF;

  SELECT id, status, image_url, completion_image_url
  INTO v_comp
  FROM public.complaints
  WHERE id = p_complaint_id;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  SELECT id, complaint_id, storage_path, upload_status, exif_stripped, created_at
  INTO v_ev
  FROM public.complaint_resolution_evidence
  WHERE complaint_id = p_complaint_id
    AND upload_status = 'completed'
    AND exif_stripped IS TRUE
  ORDER BY created_at DESC, id DESC
  LIMIT 1;

  RETURN pg_catalog.jsonb_build_object(
    'complaint', pg_catalog.jsonb_build_object(
      'id', v_comp.id,
      'status', v_comp.status::text,
      'image_url', v_comp.image_url,
      'completion_image_url', v_comp.completion_image_url
    ),
    'evidence', CASE
      WHEN v_ev.id IS NULL THEN NULL
      ELSE pg_catalog.jsonb_build_object(
        'id', v_ev.id,
        'complaint_id', v_ev.complaint_id,
        'storage_path', v_ev.storage_path,
        'upload_status', v_ev.upload_status,
        'exif_stripped', v_ev.exif_stripped,
        'created_at', v_ev.created_at
      )
    END
  );
END;
$$;

ALTER FUNCTION public.get_ai_resolution_check_inputs(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_ai_resolution_check_inputs(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_ai_resolution_check_inputs(UUID) TO service_role;

COMMENT ON FUNCTION public.get_ai_resolution_check_inputs(UUID) IS
  'Server-only lookup returning minimal complaint and latest verified evidence paths for AI comparison without exposing direct table grants.';

CREATE OR REPLACE FUNCTION public.count_ai_resolution_checks_since(
  p_since TIMESTAMPTZ,
  p_exclude_check_id UUID DEFAULT NULL
)
RETURNS INT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_count INT;
BEGIN
  IF p_since IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: p_since timestamp is required.'
      USING ERRCODE = '22023';
  END IF;

  SELECT pg_catalog.count(*)::int
  INTO v_count
  FROM public.complaint_resolution_ai_checks
  WHERE created_at >= p_since
    AND status IN ('pending', 'completed')
    AND (p_exclude_check_id IS NULL OR id <> p_exclude_check_id);

  RETURN COALESCE(v_count, 0);
END;
$$;

ALTER FUNCTION public.count_ai_resolution_checks_since(TIMESTAMPTZ, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.count_ai_resolution_checks_since(TIMESTAMPTZ, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.count_ai_resolution_checks_since(TIMESTAMPTZ, UUID) TO service_role;

COMMENT ON FUNCTION public.count_ai_resolution_checks_since(TIMESTAMPTZ, UUID) IS
  'Server-only count of active/completed AI comparison checks since p_since for fail-closed daily cap enforcement.';

-- -----------------------------------------------------------------------------
-- 3. Append-Only Citizen Verification History Table
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.complaint_resolution_verifications (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  evidence_id UUID NOT NULL REFERENCES public.complaint_resolution_evidence(id) ON DELETE RESTRICT,
  citizen_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  decision TEXT NOT NULL CHECK (decision IN ('verified', 'disputed')),
  reason TEXT NULL CHECK (reason IS NULL OR pg_catalog.char_length(reason) <= 1000),
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT uq_resolution_verification_evidence_citizen UNIQUE (evidence_id, citizen_id),
  CONSTRAINT chk_resolution_verification_reason CHECK (
    (
      decision = 'disputed'
      AND reason IS NOT NULL
      AND pg_catalog.char_length(pg_catalog.btrim(reason)) BETWEEN 1 AND 1000
    ) OR (
      decision = 'verified'
      AND (reason IS NULL OR pg_catalog.char_length(pg_catalog.btrim(reason)) <= 1000)
    )
  )
);

CREATE INDEX IF NOT EXISTS idx_res_verif_complaint_created
  ON public.complaint_resolution_verifications (complaint_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_res_verif_evidence
  ON public.complaint_resolution_verifications (evidence_id);

CREATE INDEX IF NOT EXISTS idx_res_verif_citizen
  ON public.complaint_resolution_verifications (citizen_id, created_at DESC);

COMMENT ON TABLE public.complaint_resolution_verifications IS
  'Append-only history of citizen verify/dispute decisions against verified municipal completion evidence.';

-- -----------------------------------------------------------------------------
-- 4. Triggers: Pre-Insert Guards & Strict Append-Only Immutability
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_resolution_verification_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_comp RECORD;
  v_ev RECORD;
  v_latest_ev_id UUID;
BEGIN
  SELECT id, citizen_id, status
  INTO v_comp
  FROM public.complaints
  WHERE id = NEW.complaint_id
  FOR SHARE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invalid Reference: Complaint % does not exist.', NEW.complaint_id
      USING ERRCODE = '23503';
  END IF;

  IF v_comp.citizen_id IS DISTINCT FROM NEW.citizen_id THEN
    RAISE EXCEPTION 'Unauthorized: Only the original reporting citizen can verify or dispute this resolution.'
      USING ERRCODE = '42501';
  END IF;

  IF v_comp.status IS DISTINCT FROM 'resolved'::public.complaint_status THEN
    RAISE EXCEPTION 'Invalid State: Resolution verification requires complaint % to be in resolved status.', NEW.complaint_id
      USING ERRCODE = 'P0001';
  END IF;

  SELECT id, complaint_id, upload_status, exif_stripped
  INTO v_ev
  FROM public.complaint_resolution_evidence
  WHERE id = NEW.evidence_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invalid Reference: Completion evidence % does not exist.', NEW.evidence_id
      USING ERRCODE = '23503';
  END IF;

  IF v_ev.complaint_id IS DISTINCT FROM NEW.complaint_id THEN
    RAISE EXCEPTION 'Evidence Mismatch: Completion evidence % does not belong to complaint %.', NEW.evidence_id, NEW.complaint_id
      USING ERRCODE = 'P0001';
  END IF;

  IF v_ev.upload_status IS DISTINCT FROM 'completed' OR v_ev.exif_stripped IS NOT TRUE THEN
    RAISE EXCEPTION 'Unverified Evidence: Completion evidence % is not completed and EXIF-stripped.', NEW.evidence_id
      USING ERRCODE = 'P0001';
  END IF;

  SELECT id
  INTO v_latest_ev_id
  FROM public.complaint_resolution_evidence
  WHERE complaint_id = NEW.complaint_id
    AND upload_status = 'completed'
    AND exif_stripped IS TRUE
  ORDER BY created_at DESC, id DESC
  LIMIT 1;

  IF v_latest_ev_id IS DISTINCT FROM NEW.evidence_id THEN
    RAISE EXCEPTION 'Stale Evidence: Decisions are allowed only on the latest verified completion evidence.'
      USING ERRCODE = 'P0001';
  END IF;

  IF NEW.reason IS NOT NULL THEN
    NEW.reason := NULLIF(pg_catalog.btrim(NEW.reason), '');
  END IF;

  IF NEW.decision = 'disputed' AND (NEW.reason IS NULL OR pg_catalog.char_length(NEW.reason) < 1) THEN
    RAISE EXCEPTION 'Invalid Parameter: A dispute reason is required.'
      USING ERRCODE = '22023';
  END IF;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.guard_resolution_verification_insert() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_resolution_verification_insert() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_resolution_verification_insert ON public.complaint_resolution_verifications;
CREATE TRIGGER trg_guard_resolution_verification_insert
  BEFORE INSERT ON public.complaint_resolution_verifications
  FOR EACH ROW EXECUTE FUNCTION public.guard_resolution_verification_insert();

CREATE OR REPLACE FUNCTION public.guard_resolution_verification_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Verification history records are strictly append-only and cannot be modified, deleted, or truncated.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_resolution_verification_immutable() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_resolution_verification_immutable() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_resolution_verification_immutable ON public.complaint_resolution_verifications;
CREATE TRIGGER trg_guard_resolution_verification_immutable
  BEFORE UPDATE OR DELETE ON public.complaint_resolution_verifications
  FOR EACH ROW EXECUTE FUNCTION public.guard_resolution_verification_immutable();

DROP TRIGGER IF EXISTS trg_guard_resolution_verification_truncate ON public.complaint_resolution_verifications;
CREATE TRIGGER trg_guard_resolution_verification_truncate
  BEFORE TRUNCATE ON public.complaint_resolution_verifications
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_resolution_verification_immutable();

-- -----------------------------------------------------------------------------
-- 5. RLS & Table Grants (No Direct INSERT/UPDATE/DELETE/TRUNCATE)
-- -----------------------------------------------------------------------------
ALTER TABLE public.complaint_resolution_verifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaint_resolution_verifications FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.complaint_resolution_verifications FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.complaint_resolution_verifications TO authenticated;

DROP POLICY IF EXISTS "Reporters can read own resolution verifications" ON public.complaint_resolution_verifications;
CREATE POLICY "Reporters can read own resolution verifications"
  ON public.complaint_resolution_verifications
  FOR SELECT
  TO authenticated
  USING (citizen_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "Admins can read all resolution verifications" ON public.complaint_resolution_verifications;
CREATE POLICY "Admins can read all resolution verifications"
  ON public.complaint_resolution_verifications
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_admin()));

DROP POLICY IF EXISTS "Assigned officers can read verifications for assigned complaints" ON public.complaint_resolution_verifications;
CREATE POLICY "Assigned officers can read verifications for assigned complaints"
  ON public.complaint_resolution_verifications
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.complaints c
      WHERE c.id = complaint_resolution_verifications.complaint_id
        AND c.assigned_officer_id = (SELECT public.get_current_officer_id())
    )
  );

-- -----------------------------------------------------------------------------
-- 6. Authenticated RPCs: submit_resolution_verification & Admin History Read
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.submit_resolution_verification(
  p_complaint_id UUID,
  p_evidence_id UUID,
  p_decision TEXT,
  p_reason TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_caller_id UUID;
  v_role public.user_role;
  v_decision TEXT;
  v_clean_reason TEXT;
  v_complaint RECORD;
  v_latest_ev_id UUID;
  v_verif_id UUID;
  v_created_at TIMESTAMPTZ;
  v_reopen_status public.complaint_status;
  v_final_status TEXT;
BEGIN
  v_caller_id := auth.uid();
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required: Anonymous callers cannot verify complaint resolutions.'
      USING ERRCODE = '42501';
  END IF;

  SELECT role INTO v_role
  FROM public.profiles
  WHERE id = v_caller_id;

  IF v_role IS DISTINCT FROM 'citizen'::public.user_role THEN
    RAISE EXCEPTION 'Unauthorized: Only citizen accounts may submit resolution verification decisions.'
      USING ERRCODE = '42501';
  END IF;

  IF p_complaint_id IS NULL OR p_evidence_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: complaint_id and evidence_id are required.'
      USING ERRCODE = '22023';
  END IF;

  v_decision := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_decision, '')));
  IF v_decision NOT IN ('verified', 'disputed') THEN
    RAISE EXCEPTION 'Invalid Parameter: decision must be verified or disputed.'
      USING ERRCODE = '22023';
  END IF;

  v_clean_reason := NULLIF(pg_catalog.btrim(COALESCE(p_reason, '')), '');
  IF v_decision = 'disputed' THEN
    IF v_clean_reason IS NULL OR pg_catalog.char_length(v_clean_reason) < 1 OR pg_catalog.char_length(v_clean_reason) > 1000 THEN
      RAISE EXCEPTION 'Invalid Parameter: A dispute reason between 1 and 1000 characters is required.'
        USING ERRCODE = '22023';
    END IF;
  ELSIF v_clean_reason IS NOT NULL AND pg_catalog.char_length(v_clean_reason) > 1000 THEN
    RAISE EXCEPTION 'Invalid Parameter: Verification note cannot exceed 1000 characters.'
      USING ERRCODE = '22023';
  END IF;

  -- Acquire row lock on complaint before checking ownership/status and inserting
  SELECT id, citizen_id, status, department_id, assigned_officer_id
  INTO v_complaint
  FROM public.complaints
  WHERE id = p_complaint_id
  FOR UPDATE;

  IF NOT FOUND OR v_complaint.citizen_id IS DISTINCT FROM v_caller_id THEN
    RAISE EXCEPTION 'Unauthorized: Complaint not found or you are not the reporting citizen.'
      USING ERRCODE = '42501';
  END IF;

  IF v_complaint.status IS DISTINCT FROM 'resolved'::public.complaint_status THEN
    RAISE EXCEPTION 'Invalid State: Only resolved complaints can be verified or disputed.'
      USING ERRCODE = 'P0001';
  END IF;

  SELECT id
  INTO v_latest_ev_id
  FROM public.complaint_resolution_evidence
  WHERE complaint_id = p_complaint_id
    AND upload_status = 'completed'
    AND exif_stripped IS TRUE
  ORDER BY created_at DESC, id DESC
  LIMIT 1;

  IF v_latest_ev_id IS NULL OR v_latest_ev_id IS DISTINCT FROM p_evidence_id THEN
    RAISE EXCEPTION 'Invalid Evidence: No matching latest verified completion photograph exists for this complaint.'
      USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO public.complaint_resolution_verifications (
    complaint_id,
    evidence_id,
    citizen_id,
    decision,
    reason,
    created_at
  ) VALUES (
    p_complaint_id,
    p_evidence_id,
    v_caller_id,
    v_decision,
    v_clean_reason,
    pg_catalog.now()
  )
  RETURNING id, created_at INTO v_verif_id, v_created_at;

  v_final_status := 'resolved';

  IF v_decision = 'disputed' THEN
    -- Reopen strictly to a valid active workflow status preserving Phase 4.3 invariants
    IF v_complaint.department_id IS NOT NULL AND v_complaint.assigned_officer_id IS NOT NULL THEN
      v_reopen_status := 'in_progress'::public.complaint_status;
    ELSE
      v_reopen_status := 'under_review'::public.complaint_status;
    END IF;

    UPDATE public.complaints
    SET status = v_reopen_status,
        updated_at = pg_catalog.now()
    WHERE id = p_complaint_id;

    INSERT INTO public.complaint_status_history (
      complaint_id,
      status,
      previous_status,
      title,
      public_description,
      internal_note,
      actor_id,
      created_at
    ) VALUES (
      p_complaint_id,
      v_reopen_status,
      'resolved'::public.complaint_status,
      'Resolution Disputed — Reopened',
      v_clean_reason,
      NULL,
      v_caller_id,
      pg_catalog.now()
    );

    v_final_status := v_reopen_status::text;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'verification_id', v_verif_id,
    'complaint_id', p_complaint_id,
    'evidence_id', p_evidence_id,
    'decision', v_decision,
    'reason', v_clean_reason,
    'complaint_status', v_final_status,
    'created_at', v_created_at
  );
END;
$$;

ALTER FUNCTION public.submit_resolution_verification(UUID, UUID, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.submit_resolution_verification(UUID, UUID, TEXT, TEXT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.submit_resolution_verification(UUID, UUID, TEXT, TEXT) TO authenticated;

COMMENT ON FUNCTION public.submit_resolution_verification(UUID, UUID, TEXT, TEXT) IS
  'Allows the reporting citizen to record a verified or disputed decision against the latest verified completion photo; disputes reopen the complaint to in_progress/under_review.';

CREATE OR REPLACE FUNCTION public.get_admin_complaint_verifications(
  p_complaint_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_comp RECORD;
  v_latest_ev_id UUID;
  v_latest_decision TEXT;
  v_history JSONB;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.'
      USING ERRCODE = '42501';
  END IF;

  IF p_complaint_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: complaint_id is required.'
      USING ERRCODE = '22023';
  END IF;

  SELECT id, status
  INTO v_comp
  FROM public.complaints
  WHERE id = p_complaint_id;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  SELECT id
  INTO v_latest_ev_id
  FROM public.complaint_resolution_evidence
  WHERE complaint_id = p_complaint_id
    AND upload_status = 'completed'
    AND exif_stripped IS TRUE
  ORDER BY created_at DESC, id DESC
  LIMIT 1;

  SELECT v.decision
  INTO v_latest_decision
  FROM public.complaint_resolution_verifications v
  WHERE v.complaint_id = p_complaint_id
  ORDER BY v.created_at DESC, v.id DESC
  LIMIT 1;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', row_data.id,
        'evidence_id', row_data.evidence_id,
        'decision', row_data.decision,
        'reason', row_data.reason,
        'citizen_display_name', row_data.citizen_display_name,
        'created_at', row_data.created_at
      )
      ORDER BY row_data.created_at DESC, row_data.id DESC
    ),
    '[]'::jsonb
  )
  INTO v_history
  FROM (
    SELECT
      v.id,
      v.evidence_id,
      v.decision,
      v.reason,
      COALESCE(NULLIF(pg_catalog.btrim(p.full_name), ''), 'Reporting Citizen') AS citizen_display_name,
      v.created_at
    FROM public.complaint_resolution_verifications v
    LEFT JOIN public.profiles p ON p.id = v.citizen_id
    WHERE v.complaint_id = p_complaint_id
    ORDER BY v.created_at DESC, v.id DESC
  ) row_data;

  RETURN pg_catalog.jsonb_build_object(
    'complaint_id', v_comp.id,
    'complaint_status', v_comp.status::text,
    'latest_evidence_id', v_latest_ev_id,
    'latest_decision', v_latest_decision,
    'history', v_history
  );
END;
$$;

ALTER FUNCTION public.get_admin_complaint_verifications(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_admin_complaint_verifications(UUID) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_admin_complaint_verifications(UUID) TO authenticated;

COMMENT ON FUNCTION public.get_admin_complaint_verifications(UUID) IS
  'Admin-only lookup returning complaint verification history with privacy-safe citizen display names (no phone, email, or citizen_id).';

-- -----------------------------------------------------------------------------
-- 7. Final Privilege & RLS Audit Block (aclexplode grantee = 0 for PUBLIC)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_relacl aclitem[];
  v_fn RECORD;
BEGIN
  SELECT c.relacl
  INTO v_relacl
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relname = 'complaint_resolution_verifications'
    AND c.relrowsecurity = TRUE
    AND c.relforcerowsecurity = TRUE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Audit Failed: RLS and FORCE ROW LEVEL SECURITY must both be enabled on public.complaint_resolution_verifications.';
  END IF;

  IF (
    v_relacl IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM pg_catalog.aclexplode(v_relacl) a
      WHERE a.grantee = 0
    )
  )
     OR pg_catalog.has_table_privilege('anon', 'public.complaint_resolution_verifications', 'SELECT')
     OR pg_catalog.has_table_privilege('anon', 'public.complaint_resolution_verifications', 'INSERT')
     OR pg_catalog.has_table_privilege('authenticated', 'public.complaint_resolution_verifications', 'INSERT')
     OR pg_catalog.has_table_privilege('authenticated', 'public.complaint_resolution_verifications', 'UPDATE')
     OR pg_catalog.has_table_privilege('authenticated', 'public.complaint_resolution_verifications', 'DELETE')
     OR pg_catalog.has_table_privilege('authenticated', 'public.complaint_resolution_verifications', 'TRUNCATE')
     OR pg_catalog.has_table_privilege('service_role', 'public.complaint_resolution_verifications', 'SELECT')
     OR pg_catalog.has_table_privilege('service_role', 'public.complaint_resolution_verifications', 'INSERT')
     OR pg_catalog.has_table_privilege('service_role', 'public.complaint_resolution_verifications', 'UPDATE')
     OR pg_catalog.has_table_privilege('service_role', 'public.complaint_resolution_verifications', 'DELETE')
     OR pg_catalog.has_table_privilege('service_role', 'public.complaint_resolution_verifications', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Audit Failed: Unauthorized table privileges detected on public.complaint_resolution_verifications.';
  END IF;

  -- Trigger functions + service_role RPCs must NOT grant EXECUTE to PUBLIC, anon, or authenticated
  FOR v_fn IN (
    SELECT p.oid, p.proname, p.proacl
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'guard_resolution_verification_insert',
        'guard_resolution_verification_immutable',
        'get_ai_resolution_check_inputs',
        'count_ai_resolution_checks_since'
      )
  ) LOOP
    IF v_fn.proacl IS NULL
       OR EXISTS (
         SELECT 1
         FROM pg_catalog.aclexplode(v_fn.proacl) a
         WHERE a.grantee = 0
           AND a.privilege_type = 'EXECUTE'
       )
       OR pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE')
       OR pg_catalog.has_function_privilege('authenticated', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Audit Failed: Function public.%() grants EXECUTE to PUBLIC, anon, or authenticated.', v_fn.proname;
    END IF;
  END LOOP;

  -- Authenticated RPCs must grant EXECUTE to authenticated ONLY (never PUBLIC, anon, or service_role)
  FOR v_fn IN (
    SELECT p.oid, p.proname, p.proacl
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'submit_resolution_verification',
        'get_admin_complaint_verifications'
      )
  ) LOOP
    IF v_fn.proacl IS NULL
       OR EXISTS (
         SELECT 1
         FROM pg_catalog.aclexplode(v_fn.proacl) a
         WHERE a.grantee = 0
           AND a.privilege_type = 'EXECUTE'
       )
       OR pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE')
       OR pg_catalog.has_function_privilege('service_role', v_fn.oid, 'EXECUTE')
       OR NOT pg_catalog.has_function_privilege('authenticated', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Audit Failed: Authenticated RPC public.%() has unexpected EXECUTE grants.', v_fn.proname;
    END IF;
  END LOOP;
END $$;
$install$;
END;
$stage$;

-- Unconfirmed closure status
ALTER TYPE public.complaint_status ADD VALUE IF NOT EXISTS 'not_confirmed_by_citizen';

COMMIT;

BEGIN;
SELECT pg_catalog.pg_advisory_xact_lock(731842, 1);

-- Disputes and verification history
DO $stage$
BEGIN
  IF to_regclass('public.complaint_verification_history') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Precondition Checks
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing TEXT;
BEGIN
  SELECT string_agg(req.label, ', ')
  INTO v_missing
  FROM (
    SELECT 'table public.complaints' AS label WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaints'
    )
    UNION ALL
    SELECT 'table public.complaint_resolution_evidence' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_evidence'
    )
    UNION ALL
    SELECT 'table public.complaint_resolution_verifications' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_verifications'
    )
    UNION ALL
    SELECT 'table public.complaint_resolution_ai_checks' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_resolution_ai_checks'
    )
    UNION ALL
    SELECT 'table public.complaint_sla_state' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_sla_state'
    )
    UNION ALL
    SELECT 'table public.complaint_escalations' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_escalations'
    )
    UNION ALL
    SELECT 'table public.category_sla_rules' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'category_sla_rules'
    )
    UNION ALL
    SELECT 'table public.notifications' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'notifications'
    )
    UNION ALL
    SELECT 'enum complaint_status.not_confirmed_by_citizen' WHERE NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_type t
      JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
      JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
      WHERE n.nspname = 'public'
        AND t.typname = 'complaint_status'
        AND e.enumlabel = 'not_confirmed_by_citizen'
    )
    UNION ALL
    SELECT 'function public.is_admin()' WHERE NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'is_admin'
    )
    UNION ALL
    SELECT 'function public.get_current_officer_id()' WHERE NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'get_current_officer_id'
    )
    UNION ALL
    SELECT 'function public.get_active_department_head(uuid)' WHERE NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'get_active_department_head'
    )
  ) req;

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Missing required database object(s): %.', v_missing;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Update Security-Barrier View public_complaint_history for New Status
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW public.public_complaint_history
WITH (security_barrier = TRUE) AS
  SELECT
    h.id,
    h.complaint_id,
    h.status,
    CASE h.status
      WHEN 'submitted'::public.complaint_status THEN 'Report Registered'
      WHEN 'under_review'::public.complaint_status THEN 'Under Municipal Review'
      WHEN 'in_progress'::public.complaint_status THEN 'Remediation In Progress'
      WHEN 'resolved'::public.complaint_status THEN 'Issue Resolved'
      WHEN 'rejected'::public.complaint_status THEN 'Report Rejected'
      WHEN 'not_confirmed_by_citizen'::public.complaint_status THEN 'Closed (Not Confirmed by Citizen)'
      ELSE 'Status Updated'
    END AS stage_title,
    h.created_at,
    h.public_description
  FROM public.complaint_status_history h
  WHERE EXISTS (
    SELECT 1 FROM public.complaints c
    WHERE c.id = h.complaint_id
      AND (
        c.citizen_id = (SELECT auth.uid()) OR
        c.assigned_officer_id = (SELECT public.get_current_officer_id()) OR
        (SELECT public.is_admin())
      )
  );

ALTER VIEW public.public_complaint_history OWNER TO postgres;
REVOKE ALL ON public.public_complaint_history FROM PUBLIC, anon;
GRANT SELECT ON public.public_complaint_history TO authenticated;

-- -----------------------------------------------------------------------------
-- 3. Dispute State Tracking & Unified Verification History Tables
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.complaint_dispute_cases (
  complaint_id UUID PRIMARY KEY REFERENCES public.complaints(id) ON DELETE RESTRICT,
  dispute_state TEXT NOT NULL CHECK (
    dispute_state IN ('open_dispute', 'reopened', 'escalated_to_admin', 'admin_resolved', 'closed_unconfirmed')
  ),
  reopen_count INT NOT NULL DEFAULT 0 CHECK (reopen_count >= 0),
  latest_verification_id UUID NULL REFERENCES public.complaint_resolution_verifications(id) ON DELETE RESTRICT,
  latest_evidence_id UUID NULL REFERENCES public.complaint_resolution_evidence(id) ON DELETE RESTRICT,
  latest_reason TEXT NULL CHECK (latest_reason IS NULL OR pg_catalog.char_length(latest_reason) <= 1000),
  admin_resolution_note TEXT NULL CHECK (admin_resolution_note IS NULL OR pg_catalog.char_length(admin_resolution_note) <= 1000),
  admin_decided_by UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  admin_decided_at TIMESTAMPTZ NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

CREATE INDEX IF NOT EXISTS idx_dispute_cases_state_updated
  ON public.complaint_dispute_cases (dispute_state, updated_at DESC);

ALTER TABLE public.complaint_dispute_cases ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaint_dispute_cases FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.complaint_dispute_cases FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.complaint_dispute_cases TO authenticated;

DROP POLICY IF EXISTS "Admins can read dispute cases" ON public.complaint_dispute_cases;
CREATE POLICY "Admins can read dispute cases"
  ON public.complaint_dispute_cases
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_admin()));

CREATE TABLE IF NOT EXISTS public.complaint_verification_history (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  evidence_id UUID NULL REFERENCES public.complaint_resolution_evidence(id) ON DELETE RESTRICT,
  event_type TEXT NOT NULL CHECK (
    event_type IN ('ai_suggestion', 'citizen_verified', 'citizen_disputed', 'auto_closed_unconfirmed', 'admin_decision')
  ),
  actor_type TEXT NOT NULL CHECK (actor_type IN ('ai', 'citizen', 'system', 'admin')),
  actor_id UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  result TEXT NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(result)) BETWEEN 1 AND 128),
  details TEXT NULL CHECK (details IS NULL OR pg_catalog.char_length(details) <= 1000),
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

CREATE INDEX IF NOT EXISTS idx_verif_history_complaint_created
  ON public.complaint_verification_history (complaint_id, created_at DESC, id DESC);

CREATE OR REPLACE FUNCTION public.guard_verification_history_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Unified verification history records are strictly append-only.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_verification_history_immutable() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_verification_history_immutable() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_verification_history_immutable ON public.complaint_verification_history;
CREATE TRIGGER trg_guard_verification_history_immutable
  BEFORE UPDATE OR DELETE ON public.complaint_verification_history
  FOR EACH ROW EXECUTE FUNCTION public.guard_verification_history_immutable();

DROP TRIGGER IF EXISTS trg_guard_verification_history_truncate ON public.complaint_verification_history;
CREATE TRIGGER trg_guard_verification_history_truncate
  BEFORE TRUNCATE ON public.complaint_verification_history
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_verification_history_immutable();

ALTER TABLE public.complaint_verification_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaint_verification_history FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.complaint_verification_history FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.complaint_verification_history TO authenticated;

-- Admin sees all events (including ai_suggestion); citizen & assigned officer never see ai_suggestion
DROP POLICY IF EXISTS "Admins read full verification history" ON public.complaint_verification_history;
CREATE POLICY "Admins read full verification history"
  ON public.complaint_verification_history
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_admin()));

DROP POLICY IF EXISTS "Reporters and officers read non-AI verification history" ON public.complaint_verification_history;
CREATE POLICY "Reporters and officers read non-AI verification history"
  ON public.complaint_verification_history
  FOR SELECT
  TO authenticated
  USING (
    event_type <> 'ai_suggestion'
    AND EXISTS (
      SELECT 1 FROM public.complaints c
      WHERE c.id = complaint_verification_history.complaint_id
        AND (
          c.citizen_id = (SELECT auth.uid())
          OR c.assigned_officer_id = (SELECT public.get_current_officer_id())
        )
    )
  );

-- -----------------------------------------------------------------------------
-- 4. Log AI Suggestions Automatically into Unified Verification History
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.complete_ai_resolution_check(
  p_check_id UUID,
  p_status TEXT,
  p_verdict TEXT DEFAULT NULL,
  p_confidence DOUBLE PRECISION DEFAULT NULL,
  p_summary TEXT DEFAULT NULL,
  p_failure_category TEXT DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row RECORD;
  v_summary_clean TEXT;
  v_failure_clean TEXT;
  v_now TIMESTAMPTZ := pg_catalog.now();
BEGIN
  IF p_check_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: p_check_id is required.'
      USING ERRCODE = '22023';
  END IF;

  IF p_status IS NULL OR p_status NOT IN ('completed', 'failed') THEN
    RAISE EXCEPTION 'Invalid Parameter: final status must be completed or failed.'
      USING ERRCODE = '22023';
  END IF;

  SELECT id, complaint_id, evidence_id, status
  INTO v_row
  FROM public.complaint_resolution_ai_checks
  WHERE id = p_check_id
  FOR UPDATE;

  IF NOT FOUND OR v_row.status <> 'pending' THEN
    RETURN FALSE;
  END IF;

  IF p_status = 'completed' THEN
    IF p_verdict IS NULL OR p_verdict NOT IN ('appears_fixed', 'appears_not_fixed', 'unclear') THEN
      RAISE EXCEPTION 'Invalid Parameter: completed check requires valid verdict.'
        USING ERRCODE = '22023';
    END IF;
    IF p_confidence IS NULL OR p_confidence < 0.0 OR p_confidence > 1.0
       OR p_confidence = 'NaN'::double precision
       OR p_confidence = 'Infinity'::double precision
       OR p_confidence = '-Infinity'::double precision THEN
      RAISE EXCEPTION 'Invalid Parameter: completed check requires finite confidence between 0 and 1.'
        USING ERRCODE = '22023';
    END IF;
    v_summary_clean := NULLIF(pg_catalog.btrim(COALESCE(p_summary, '')), '');
    IF v_summary_clean IS NOT NULL AND pg_catalog.char_length(v_summary_clean) > 300 THEN
      RAISE EXCEPTION 'Invalid Parameter: summary cannot exceed 300 characters.'
        USING ERRCODE = '22023';
    END IF;

    UPDATE public.complaint_resolution_ai_checks
    SET status = 'completed',
        verdict = p_verdict,
        confidence = p_confidence,
        summary = v_summary_clean,
        failure_category = NULL,
        completed_at = v_now
    WHERE id = p_check_id
      AND status = 'pending';

    INSERT INTO public.complaint_verification_history (
      complaint_id, evidence_id, event_type, actor_type, actor_id, result, details, created_at
    ) VALUES (
      v_row.complaint_id,
      v_row.evidence_id,
      'ai_suggestion',
      'ai',
      NULL,
      p_verdict || ' (' || pg_catalog.round((p_confidence * 100)::numeric, 0)::text || '%)',
      v_summary_clean,
      v_now
    );
  ELSE
    v_failure_clean := pg_catalog.btrim(COALESCE(p_failure_category, ''));
    IF pg_catalog.char_length(v_failure_clean) < 1 OR pg_catalog.char_length(v_failure_clean) > 64 THEN
      RAISE EXCEPTION 'Invalid Parameter: failed check requires failure_category (1..64 chars).'
        USING ERRCODE = '22023';
    END IF;

    UPDATE public.complaint_resolution_ai_checks
    SET status = 'failed',
        verdict = NULL,
        confidence = NULL,
        summary = NULL,
        failure_category = v_failure_clean,
        completed_at = v_now
    WHERE id = p_check_id
      AND status = 'pending';

    INSERT INTO public.complaint_verification_history (
      complaint_id, evidence_id, event_type, actor_type, actor_id, result, details, created_at
    ) VALUES (
      v_row.complaint_id,
      v_row.evidence_id,
      'ai_suggestion',
      'ai',
      NULL,
      'failed:' || v_failure_clean,
      NULL,
      v_now
    );
  END IF;

  RETURN TRUE;
END;
$$;

ALTER FUNCTION public.complete_ai_resolution_check(UUID, TEXT, TEXT, DOUBLE PRECISION, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.complete_ai_resolution_check(UUID, TEXT, TEXT, DOUBLE PRECISION, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.complete_ai_resolution_check(UUID, TEXT, TEXT, DOUBLE PRECISION, TEXT, TEXT) TO service_role;

-- -----------------------------------------------------------------------------
-- 5. Complete submit_resolution_verification (Reopen Limit, SLA Restart,
--    Escalation, Officer Notification, Admin Queue, Unified History)
-- -----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.submit_resolution_verification(UUID, UUID, TEXT, TEXT);

CREATE OR REPLACE FUNCTION public.submit_resolution_verification(
  p_complaint_id UUID,
  p_evidence_id UUID,
  p_decision TEXT,
  p_reason TEXT DEFAULT NULL,
  p_max_reopens INT DEFAULT 2
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_caller_id UUID;
  v_role public.user_role;
  v_decision TEXT;
  v_clean_reason TEXT;
  v_max_reopens INT;
  v_complaint RECORD;
  v_latest_ev_id UUID;
  v_verif_id UUID;
  v_created_at TIMESTAMPTZ;
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_reopen_count INT := 0;
  v_reopen_status public.complaint_status;
  v_final_status TEXT;
  v_sla_hours INT := 48;
  v_new_sla_deadline TIMESTAMPTZ := NULL;
  v_curr_level INT := 0;
  v_next_level INT := 1;
  v_esc_id UUID;
  v_off_profile UUID;
  v_head RECORD;
  v_admin RECORD;
  v_action TEXT;
BEGIN
  v_caller_id := auth.uid();
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required: Anonymous callers cannot verify complaint resolutions.'
      USING ERRCODE = '42501';
  END IF;

  SELECT role INTO v_role FROM public.profiles WHERE id = v_caller_id;
  IF v_role IS DISTINCT FROM 'citizen'::public.user_role THEN
    RAISE EXCEPTION 'Unauthorized: Only citizen accounts may submit resolution verification decisions.'
      USING ERRCODE = '42501';
  END IF;

  IF p_complaint_id IS NULL OR p_evidence_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: complaint_id and evidence_id are required.'
      USING ERRCODE = '22023';
  END IF;

  v_max_reopens := COALESCE(p_max_reopens, 2);
  IF v_max_reopens < 0 OR v_max_reopens > 20 THEN
    RAISE EXCEPTION 'Invalid Parameter: p_max_reopens must be between 0 and 20.'
      USING ERRCODE = '22023';
  END IF;

  v_decision := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_decision, '')));
  IF v_decision NOT IN ('verified', 'disputed') THEN
    RAISE EXCEPTION 'Invalid Parameter: decision must be verified or disputed.'
      USING ERRCODE = '22023';
  END IF;

  v_clean_reason := NULLIF(pg_catalog.btrim(COALESCE(p_reason, '')), '');
  IF v_decision = 'disputed' THEN
    IF v_clean_reason IS NULL OR pg_catalog.char_length(v_clean_reason) < 1 OR pg_catalog.char_length(v_clean_reason) > 1000 THEN
      RAISE EXCEPTION 'Invalid Parameter: A dispute reason between 1 and 1000 characters is required.'
        USING ERRCODE = '22023';
    END IF;
  ELSIF v_clean_reason IS NOT NULL AND pg_catalog.char_length(v_clean_reason) > 1000 THEN
    RAISE EXCEPTION 'Invalid Parameter: Verification note cannot exceed 1000 characters.'
      USING ERRCODE = '22023';
  END IF;

  SELECT id, complaint_number, citizen_id, category, status, department_id, assigned_officer_id, sla_deadline
  INTO v_complaint
  FROM public.complaints
  WHERE id = p_complaint_id
  FOR UPDATE;

  IF NOT FOUND OR v_complaint.citizen_id IS DISTINCT FROM v_caller_id THEN
    RAISE EXCEPTION 'Unauthorized: Complaint not found or you are not the reporting citizen.'
      USING ERRCODE = '42501';
  END IF;

  IF v_complaint.status IS DISTINCT FROM 'resolved'::public.complaint_status THEN
    RAISE EXCEPTION 'Invalid State: Only resolved complaints can be verified or disputed.'
      USING ERRCODE = 'P0001';
  END IF;

  SELECT id
  INTO v_latest_ev_id
  FROM public.complaint_resolution_evidence
  WHERE complaint_id = p_complaint_id
    AND upload_status = 'completed'
    AND exif_stripped IS TRUE
  ORDER BY created_at DESC, id DESC
  LIMIT 1;

  IF v_latest_ev_id IS NULL OR v_latest_ev_id IS DISTINCT FROM p_evidence_id THEN
    RAISE EXCEPTION 'Invalid Evidence: No matching latest verified completion photograph exists for this complaint.'
      USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO public.complaint_resolution_verifications (
    complaint_id, evidence_id, citizen_id, decision, reason, created_at
  ) VALUES (
    p_complaint_id, p_evidence_id, v_caller_id, v_decision, v_clean_reason, v_now
  )
  RETURNING id, created_at INTO v_verif_id, v_created_at;

  v_final_status := 'resolved';

  IF v_decision = 'verified' THEN
    v_action := 'verified';

    INSERT INTO public.complaint_verification_history (
      complaint_id, evidence_id, event_type, actor_type, actor_id, result, details, created_at
    ) VALUES (
      p_complaint_id, p_evidence_id, 'citizen_verified', 'citizen', v_caller_id, 'verified', v_clean_reason, v_now
    );

    UPDATE public.complaint_dispute_cases
    SET dispute_state = 'admin_resolved',
        latest_verification_id = v_verif_id,
        latest_evidence_id = p_evidence_id,
        updated_at = v_now
    WHERE complaint_id = p_complaint_id
      AND dispute_state <> 'admin_resolved';

    RETURN pg_catalog.jsonb_build_object(
      'verification_id', v_verif_id,
      'complaint_id', p_complaint_id,
      'evidence_id', p_evidence_id,
      'decision', v_decision,
      'reason', v_clean_reason,
      'complaint_status', v_final_status,
      'action', v_action,
      'reopened', FALSE,
      'escalated_to_admin', FALSE,
      'reopen_count', COALESCE((SELECT reopen_count FROM public.complaint_dispute_cases WHERE complaint_id = p_complaint_id), 0),
      'max_reopens', v_max_reopens,
      'sla_deadline', v_complaint.sla_deadline,
      'created_at', v_created_at
    );
  END IF;

  -- Dispute branch: check current reopen_count under row lock
  SELECT reopen_count
  INTO v_reopen_count
  FROM public.complaint_dispute_cases
  WHERE complaint_id = p_complaint_id
  FOR UPDATE;

  IF NOT FOUND THEN
    v_reopen_count := 0;
  END IF;

  IF v_reopen_count >= v_max_reopens THEN
    -- Limit reached: do NOT reopen automatically; route to admin queue & notify admins
    v_action := 'escalated_to_admin';

    INSERT INTO public.complaint_dispute_cases (
      complaint_id, dispute_state, reopen_count, latest_verification_id, latest_evidence_id, latest_reason, created_at, updated_at
    ) VALUES (
      p_complaint_id, 'escalated_to_admin', v_reopen_count, v_verif_id, p_evidence_id, v_clean_reason, v_now, v_now
    )
    ON CONFLICT (complaint_id) DO UPDATE
      SET dispute_state = 'escalated_to_admin',
          latest_verification_id = EXCLUDED.latest_verification_id,
          latest_evidence_id = EXCLUDED.latest_evidence_id,
          latest_reason = EXCLUDED.latest_reason,
          updated_at = v_now;

    INSERT INTO public.complaint_status_history (
      complaint_id, status, previous_status, title, public_description, internal_note, actor_id, created_at
    ) VALUES (
      p_complaint_id,
      v_complaint.status,
      v_complaint.status,
      'Dispute Escalated for Admin Review',
      v_clean_reason,
      NULL,
      v_caller_id,
      v_now
    );

    INSERT INTO public.complaint_verification_history (
      complaint_id, evidence_id, event_type, actor_type, actor_id, result, details, created_at
    ) VALUES (
      p_complaint_id, p_evidence_id, 'citizen_disputed', 'citizen', v_caller_id, 'escalated_to_admin', v_clean_reason, v_now
    );

    FOR v_admin IN SELECT id FROM public.profiles WHERE role = 'admin'::public.user_role LOOP
      INSERT INTO public.notifications (recipient_profile_id, complaint_id, kind, title, message, event_key)
      VALUES (
        v_admin.id,
        p_complaint_id,
        'escalation',
        'Repeated Citizen Dispute Requires Admin Review',
        'Complaint ' || v_complaint.complaint_number || ' reached the maximum automatic reopen limit and requires admin review.',
        'dispute_admin_queue:' || v_verif_id::text
      )
      ON CONFLICT (recipient_profile_id, event_key) DO NOTHING;
    END LOOP;

    RETURN pg_catalog.jsonb_build_object(
      'verification_id', v_verif_id,
      'complaint_id', p_complaint_id,
      'evidence_id', p_evidence_id,
      'decision', v_decision,
      'reason', v_clean_reason,
      'complaint_status', v_complaint.status::text,
      'action', v_action,
      'reopened', FALSE,
      'escalated_to_admin', TRUE,
      'reopen_count', v_reopen_count,
      'max_reopens', v_max_reopens,
      'sla_deadline', v_complaint.sla_deadline,
      'created_at', v_created_at
    );
  END IF;

  -- Within reopen limit: reopen complaint, restart SLA clock, escalate, and notify officer
  v_action := 'reopened';
  IF v_complaint.department_id IS NOT NULL AND v_complaint.assigned_officer_id IS NOT NULL THEN
    v_reopen_status := 'in_progress'::public.complaint_status;
  ELSE
    v_reopen_status := 'under_review'::public.complaint_status;
  END IF;

  SELECT sla_hours INTO v_sla_hours
  FROM public.category_sla_rules
  WHERE category = v_complaint.category;

  IF v_sla_hours IS NULL AND v_complaint.department_id IS NOT NULL THEN
    SELECT default_sla_hours INTO v_sla_hours
    FROM public.departments
    WHERE id = v_complaint.department_id;
  END IF;
  v_sla_hours := COALESCE(v_sla_hours, 48);
  v_new_sla_deadline := v_now + pg_catalog.make_interval(hours => v_sla_hours);

  UPDATE public.complaints
  SET status = v_reopen_status,
      sla_deadline = v_new_sla_deadline,
      updated_at = v_now
  WHERE id = p_complaint_id;

  INSERT INTO public.complaint_sla_state (complaint_id)
  VALUES (p_complaint_id)
  ON CONFLICT (complaint_id) DO NOTHING;

  SELECT current_level INTO v_curr_level
  FROM public.complaint_sla_state
  WHERE complaint_id = p_complaint_id
  FOR UPDATE;
  v_curr_level := COALESCE(v_curr_level, 0);
  v_next_level := LEAST(3, v_curr_level + 1);

  -- Reset overdue flag for restarted SLA clock
  UPDATE public.complaint_sla_state
  SET overdue_marked_at = NULL,
      updated_at = v_now
  WHERE complaint_id = p_complaint_id;

  -- Resolve assigned officer profile for Phase 7 escalation + notification
  v_off_profile := NULL;
  IF v_complaint.assigned_officer_id IS NOT NULL THEN
    SELECT o.profile_id INTO v_off_profile
    FROM public.officers o
    WHERE o.id = v_complaint.assigned_officer_id AND o.is_active = TRUE;
  END IF;

  IF v_next_level > v_curr_level THEN
    v_esc_id := NULL;
    IF v_next_level = 1 AND v_off_profile IS NOT NULL THEN
      INSERT INTO public.complaint_escalations (
        complaint_id, from_level, to_level, status, reason, triggered_by,
        triggered_by_profile_id, recipient_profile_id, recipient_officer_id, created_at
      ) VALUES (
        p_complaint_id, v_curr_level, 1, 'completed', 'citizen_dispute_reopened', 'system',
        NULL, v_off_profile, v_complaint.assigned_officer_id, v_now
      )
      ON CONFLICT (complaint_id, to_level) WHERE status = 'completed' DO NOTHING
      RETURNING id INTO v_esc_id;
    ELSIF v_next_level = 2 AND v_complaint.department_id IS NOT NULL THEN
      SELECT head_profile_id, head_officer_id INTO v_head
      FROM public.get_active_department_head(v_complaint.department_id);
      IF v_head.head_profile_id IS NOT NULL THEN
        INSERT INTO public.complaint_escalations (
          complaint_id, from_level, to_level, status, reason, triggered_by,
          triggered_by_profile_id, recipient_profile_id, recipient_officer_id, created_at
        ) VALUES (
          p_complaint_id, v_curr_level, 2, 'completed', 'citizen_dispute_reopened', 'system',
          NULL, v_head.head_profile_id, v_head.head_officer_id, v_now
        )
        ON CONFLICT (complaint_id, to_level) WHERE status = 'completed' DO NOTHING
        RETURNING id INTO v_esc_id;
      END IF;
    ELSIF v_next_level = 3 THEN
      SELECT id INTO v_head FROM public.profiles WHERE role = 'admin'::public.user_role LIMIT 1;
      IF v_head.id IS NOT NULL THEN
        INSERT INTO public.complaint_escalations (
          complaint_id, from_level, to_level, status, reason, triggered_by,
          triggered_by_profile_id, recipient_profile_id, recipient_officer_id, created_at
        ) VALUES (
          p_complaint_id, v_curr_level, 3, 'completed', 'citizen_dispute_reopened', 'system',
          NULL, v_head.id, NULL, v_now
        )
        ON CONFLICT (complaint_id, to_level) WHERE status = 'completed' DO NOTHING
        RETURNING id INTO v_esc_id;
      END IF;
    END IF;

    IF v_esc_id IS NOT NULL THEN
      UPDATE public.complaint_sla_state
      SET current_level = v_next_level,
          last_escalated_at = v_now,
          updated_at = v_now
      WHERE complaint_id = p_complaint_id;
    END IF;
  END IF;

  -- Notify assigned officer (Phase 7 notifications table)
  IF v_off_profile IS NOT NULL THEN
    INSERT INTO public.notifications (
      recipient_profile_id, complaint_id, kind, title, message, event_key
    ) VALUES (
      v_off_profile,
      p_complaint_id,
      'escalation',
      'Resolution Disputed — Complaint Reopened',
      'Complaint ' || v_complaint.complaint_number || ' was disputed by the citizen and reopened with a restarted SLA deadline.',
      'dispute_reopen:' || v_verif_id::text
    )
    ON CONFLICT (recipient_profile_id, event_key) DO NOTHING;
  END IF;

  INSERT INTO public.complaint_status_history (
    complaint_id, status, previous_status, title, public_description, internal_note, actor_id, created_at
  ) VALUES (
    p_complaint_id, v_reopen_status, 'resolved'::public.complaint_status,
    'Resolution Disputed — Reopened', v_clean_reason, NULL, v_caller_id, v_now
  );

  INSERT INTO public.complaint_dispute_cases (
    complaint_id, dispute_state, reopen_count, latest_verification_id, latest_evidence_id, latest_reason, created_at, updated_at
  ) VALUES (
    p_complaint_id, 'reopened', v_reopen_count + 1, v_verif_id, p_evidence_id, v_clean_reason, v_now, v_now
  )
  ON CONFLICT (complaint_id) DO UPDATE
    SET dispute_state = 'reopened',
        reopen_count = v_reopen_count + 1,
        latest_verification_id = EXCLUDED.latest_verification_id,
        latest_evidence_id = EXCLUDED.latest_evidence_id,
        latest_reason = EXCLUDED.latest_reason,
        updated_at = v_now;

  INSERT INTO public.complaint_verification_history (
    complaint_id, evidence_id, event_type, actor_type, actor_id, result, details, created_at
  ) VALUES (
    p_complaint_id, p_evidence_id, 'citizen_disputed', 'citizen', v_caller_id, 'reopened', v_clean_reason, v_now
  );

  RETURN pg_catalog.jsonb_build_object(
    'verification_id', v_verif_id,
    'complaint_id', p_complaint_id,
    'evidence_id', p_evidence_id,
    'decision', v_decision,
    'reason', v_clean_reason,
    'complaint_status', v_reopen_status::text,
    'action', v_action,
    'reopened', TRUE,
    'escalated_to_admin', FALSE,
    'reopen_count', v_reopen_count + 1,
    'max_reopens', v_max_reopens,
    'sla_deadline', v_new_sla_deadline,
    'created_at', v_created_at
  );
END;
$$;

ALTER FUNCTION public.submit_resolution_verification(UUID, UUID, TEXT, TEXT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.submit_resolution_verification(UUID, UUID, TEXT, TEXT, INT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.submit_resolution_verification(UUID, UUID, TEXT, TEXT, INT) TO authenticated;

-- -----------------------------------------------------------------------------
-- 6. Non-Response Auto-Close RPC (service_role only, supports dry-run)
-- -----------------------------------------------------------------------------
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

    SELECT id, status INTO v_comp
    FROM public.complaints
    WHERE id = v_cand.complaint_id
    FOR UPDATE SKIP LOCKED;

    IF NOT FOUND OR v_comp.status IS DISTINCT FROM 'resolved'::public.complaint_status THEN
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
    'eligible_count', pg_catalog.coalesce(pg_catalog.array_length(v_eligible_ids, 1), 0),
    'closed_count', pg_catalog.coalesce(pg_catalog.array_length(v_closed_ids, 1), 0),
    'complaint_ids', CASE WHEN COALESCE(p_dry_run, FALSE) THEN v_eligible_ids ELSE v_closed_ids END
  );
END;
$$;

ALTER FUNCTION public.close_unconfirmed_resolved_complaints(INT, INT, BOOLEAN) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.close_unconfirmed_resolved_complaints(INT, INT, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.close_unconfirmed_resolved_complaints(INT, INT, BOOLEAN) TO service_role;

-- -----------------------------------------------------------------------------
-- 7. Phase 8.4 Admin RPCs: Disputed List, Full Unified History, Admin Decision
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_admin_complaint_verifications(
  p_complaint_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_comp RECORD;
  v_latest_ev_id UUID;
  v_latest_decision TEXT;
  v_dispute_case RECORD;
  v_history JSONB;
  v_events JSONB;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.'
      USING ERRCODE = '42501';
  END IF;

  IF p_complaint_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: complaint_id is required.'
      USING ERRCODE = '22023';
  END IF;

  SELECT id, status INTO v_comp FROM public.complaints WHERE id = p_complaint_id;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  SELECT id INTO v_latest_ev_id
  FROM public.complaint_resolution_evidence
  WHERE complaint_id = p_complaint_id
    AND upload_status = 'completed'
    AND exif_stripped IS TRUE
  ORDER BY created_at DESC, id DESC
  LIMIT 1;

  SELECT v.decision INTO v_latest_decision
  FROM public.complaint_resolution_verifications v
  WHERE v.complaint_id = p_complaint_id
  ORDER BY v.created_at DESC, v.id DESC
  LIMIT 1;

  SELECT dispute_state, reopen_count, latest_reason, admin_resolution_note, admin_decided_at
  INTO v_dispute_case
  FROM public.complaint_dispute_cases
  WHERE complaint_id = p_complaint_id;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', row_data.id,
        'evidence_id', row_data.evidence_id,
        'decision', row_data.decision,
        'reason', row_data.reason,
        'citizen_display_name', row_data.citizen_display_name,
        'created_at', row_data.created_at
      )
      ORDER BY row_data.created_at DESC, row_data.id DESC
    ),
    '[]'::jsonb
  )
  INTO v_history
  FROM (
    SELECT
      v.id,
      v.evidence_id,
      v.decision,
      v.reason,
      COALESCE(NULLIF(pg_catalog.btrim(p.full_name), ''), 'Reporting Citizen') AS citizen_display_name,
      v.created_at
    FROM public.complaint_resolution_verifications v
    LEFT JOIN public.profiles p ON p.id = v.citizen_id
    WHERE v.complaint_id = p_complaint_id
    ORDER BY v.created_at DESC, v.id DESC
  ) row_data;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', ev_row.id,
        'evidence_id', ev_row.evidence_id,
        'event_type', ev_row.event_type,
        'actor_type', ev_row.actor_type,
        'actor_display_name', ev_row.actor_display_name,
        'result', ev_row.result,
        'details', ev_row.details,
        'created_at', ev_row.created_at
      )
      ORDER BY ev_row.created_at DESC, ev_row.id DESC
    ),
    '[]'::jsonb
  )
  INTO v_events
  FROM (
    SELECT
      h.id,
      h.evidence_id,
      h.event_type,
      h.actor_type,
      CASE h.actor_type
        WHEN 'ai' THEN 'Gemini Vision (Advisory)'
        WHEN 'system' THEN 'Automated System'
        ELSE COALESCE(NULLIF(pg_catalog.btrim(p.full_name), ''), pg_catalog.initcap(h.actor_type))
      END AS actor_display_name,
      h.result,
      h.details,
      h.created_at
    FROM public.complaint_verification_history h
    LEFT JOIN public.profiles p ON p.id = h.actor_id
    WHERE h.complaint_id = p_complaint_id
    ORDER BY h.created_at DESC, h.id DESC
  ) ev_row;

  RETURN pg_catalog.jsonb_build_object(
    'complaint_id', v_comp.id,
    'complaint_status', v_comp.status::text,
    'latest_evidence_id', v_latest_ev_id,
    'latest_decision', v_latest_decision,
    'dispute_state', v_dispute_case.dispute_state,
    'reopen_count', COALESCE(v_dispute_case.reopen_count, 0),
    'admin_resolution_note', v_dispute_case.admin_resolution_note,
    'admin_decided_at', v_dispute_case.admin_decided_at,
    'history', v_history,
    'events', v_events
  );
END;
$$;

ALTER FUNCTION public.get_admin_complaint_verifications(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_admin_complaint_verifications(UUID) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_admin_complaint_verifications(UUID) TO authenticated;

CREATE OR REPLACE FUNCTION public.list_admin_disputed_complaints(
  p_filter TEXT DEFAULT NULL,
  p_page INT DEFAULT 1,
  p_page_size INT DEFAULT 20
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_filter TEXT;
  v_page INT;
  v_size INT;
  v_offset INT;
  v_total INT;
  v_items JSONB;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.'
      USING ERRCODE = '42501';
  END IF;

  v_filter := NULLIF(pg_catalog.lower(pg_catalog.btrim(COALESCE(p_filter, ''))), '');
  IF v_filter IS NOT NULL AND v_filter NOT IN ('open_dispute', 'reopened', 'escalated_to_admin', 'admin_resolved', 'closed_unconfirmed') THEN
    RAISE EXCEPTION 'Invalid Parameter: unsupported dispute filter.'
      USING ERRCODE = '22023';
  END IF;

  v_page := GREATEST(1, COALESCE(p_page, 1));
  v_size := LEAST(100, GREATEST(1, COALESCE(p_page_size, 20)));
  v_offset := (v_page - 1) * v_size;

  SELECT pg_catalog.count(*)::int
  INTO v_total
  FROM public.complaint_dispute_cases dc
  WHERE (v_filter IS NULL OR dc.dispute_state = v_filter);

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'complaint_id', r.complaint_id,
        'complaint_reference', r.complaint_reference,
        'title', r.title,
        'category', r.category,
        'ward', r.ward,
        'complaint_status', r.complaint_status,
        'dispute_state', r.dispute_state,
        'reopen_count', r.reopen_count,
        'latest_reason', r.latest_reason,
        'citizen_display_name', r.citizen_display_name,
        'sla_deadline', r.sla_deadline,
        'updated_at', r.updated_at,
        'admin_decided_at', r.admin_decided_at
      )
      ORDER BY r.updated_at DESC, r.complaint_id DESC
    ),
    '[]'::jsonb
  )
  INTO v_items
  FROM (
    SELECT
      dc.complaint_id,
      COALESCE(c.complaint_number, c.id::text) AS complaint_reference,
      c.title,
      c.category,
      c.ward,
      c.status::text AS complaint_status,
      dc.dispute_state,
      dc.reopen_count,
      dc.latest_reason,
      COALESCE(NULLIF(pg_catalog.btrim(p.full_name), ''), 'Reporting Citizen') AS citizen_display_name,
      c.sla_deadline,
      dc.updated_at,
      dc.admin_decided_at
    FROM public.complaint_dispute_cases dc
    JOIN public.complaints c ON c.id = dc.complaint_id
    LEFT JOIN public.profiles p ON p.id = c.citizen_id
    WHERE (v_filter IS NULL OR dc.dispute_state = v_filter)
    ORDER BY dc.updated_at DESC, dc.complaint_id DESC
    LIMIT v_size OFFSET v_offset
  ) r;

  RETURN pg_catalog.jsonb_build_object(
    'items', v_items,
    'page', v_page,
    'page_size', v_size,
    'total', v_total,
    'total_pages', GREATEST(1, pg_catalog.ceil(v_total::numeric / v_size)::int)
  );
END;
$$;

ALTER FUNCTION public.list_admin_disputed_complaints(TEXT, INT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.list_admin_disputed_complaints(TEXT, INT, INT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.list_admin_disputed_complaints(TEXT, INT, INT) TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_decide_disputed_complaint(
  p_complaint_id UUID,
  p_action TEXT,
  p_note TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_admin_id UUID;
  v_action TEXT;
  v_clean_note TEXT;
  v_comp RECORD;
  v_dc RECORD;
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_new_status public.complaint_status;
  v_sla_hours INT := 48;
  v_off_profile UUID;
BEGIN
  v_admin_id := auth.uid();
  IF v_admin_id IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.'
      USING ERRCODE = '42501';
  END IF;

  IF p_complaint_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: p_complaint_id is required.'
      USING ERRCODE = '22023';
  END IF;

  v_action := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_action, '')));
  IF v_action NOT IN ('reopen', 'keep_resolved', 'close_unconfirmed') THEN
    RAISE EXCEPTION 'Invalid Parameter: action must be reopen, keep_resolved, or close_unconfirmed.'
      USING ERRCODE = '22023';
  END IF;

  v_clean_note := NULLIF(pg_catalog.btrim(COALESCE(p_note, '')), '');
  IF v_clean_note IS NULL OR pg_catalog.char_length(v_clean_note) < 5 OR pg_catalog.char_length(v_clean_note) > 1000 THEN
    RAISE EXCEPTION 'Invalid Parameter: Admin decision note (5..1000 chars) is required.'
      USING ERRCODE = '22023';
  END IF;

  SELECT id, complaint_number, category, status, department_id, assigned_officer_id
  INTO v_comp
  FROM public.complaints
  WHERE id = p_complaint_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Not Found: Complaint % does not exist.', p_complaint_id
      USING ERRCODE = 'P0002';
  END IF;

  SELECT * INTO v_dc
  FROM public.complaint_dispute_cases
  WHERE complaint_id = p_complaint_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invalid State: Complaint % has no dispute case.', p_complaint_id
      USING ERRCODE = 'P0001';
  END IF;

  IF v_action = 'reopen' THEN
    IF v_comp.department_id IS NOT NULL AND v_comp.assigned_officer_id IS NOT NULL THEN
      v_new_status := 'in_progress'::public.complaint_status;
    ELSE
      v_new_status := 'under_review'::public.complaint_status;
    END IF;

    SELECT sla_hours INTO v_sla_hours FROM public.category_sla_rules WHERE category = v_comp.category;
    v_sla_hours := COALESCE(v_sla_hours, 48);

    UPDATE public.complaints
    SET status = v_new_status,
        sla_deadline = v_now + pg_catalog.make_interval(hours => v_sla_hours),
        updated_at = v_now
    WHERE id = p_complaint_id;

    UPDATE public.complaint_sla_state
    SET overdue_marked_at = NULL,
        updated_at = v_now
    WHERE complaint_id = p_complaint_id;

    IF v_comp.assigned_officer_id IS NOT NULL THEN
      SELECT o.profile_id INTO v_off_profile
      FROM public.officers o
      WHERE o.id = v_comp.assigned_officer_id AND o.is_active = TRUE;
      IF v_off_profile IS NOT NULL THEN
        INSERT INTO public.notifications (recipient_profile_id, complaint_id, kind, title, message, event_key)
        VALUES (
          v_off_profile,
          p_complaint_id,
          'escalation',
          'Admin Reopened Disputed Complaint',
          'Administrator reopened disputed complaint ' || v_comp.complaint_number || ': ' || pg_catalog.left(v_clean_note, 200),
          'admin_reopen:' || p_complaint_id::text || ':' || v_now::text
        )
        ON CONFLICT (recipient_profile_id, event_key) DO NOTHING;
      END IF;
    END IF;

    INSERT INTO public.complaint_status_history (
      complaint_id, status, previous_status, title, public_description, internal_note, actor_id, created_at
    ) VALUES (
      p_complaint_id, v_new_status, v_comp.status, 'Admin Reopened After Dispute', v_clean_note, NULL, v_admin_id, v_now
    );

    UPDATE public.complaint_dispute_cases
    SET dispute_state = 'reopened',
        reopen_count = v_dc.reopen_count + 1,
        admin_resolution_note = v_clean_note,
        admin_decided_by = v_admin_id,
        admin_decided_at = v_now,
        updated_at = v_now
    WHERE complaint_id = p_complaint_id;

  ELSIF v_action = 'close_unconfirmed' THEN
    v_new_status := 'not_confirmed_by_citizen'::public.complaint_status;

    UPDATE public.complaints
    SET status = v_new_status,
        updated_at = v_now
    WHERE id = p_complaint_id;

    INSERT INTO public.complaint_status_history (
      complaint_id, status, previous_status, title, public_description, internal_note, actor_id, created_at
    ) VALUES (
      p_complaint_id, v_new_status, v_comp.status, 'Closed by Admin (Not Confirmed by Citizen)', v_clean_note, NULL, v_admin_id, v_now
    );

    UPDATE public.complaint_dispute_cases
    SET dispute_state = 'admin_resolved',
        admin_resolution_note = v_clean_note,
        admin_decided_by = v_admin_id,
        admin_decided_at = v_now,
        updated_at = v_now
    WHERE complaint_id = p_complaint_id;

  ELSE
    -- keep_resolved
    v_new_status := v_comp.status;

    INSERT INTO public.complaint_status_history (
      complaint_id, status, previous_status, title, public_description, internal_note, actor_id, created_at
    ) VALUES (
      p_complaint_id, v_comp.status, v_comp.status, 'Admin Reviewed Dispute — Resolution Upheld', v_clean_note, NULL, v_admin_id, v_now
    );

    UPDATE public.complaint_dispute_cases
    SET dispute_state = 'admin_resolved',
        admin_resolution_note = v_clean_note,
        admin_decided_by = v_admin_id,
        admin_decided_at = v_now,
        updated_at = v_now
    WHERE complaint_id = p_complaint_id;
  END IF;

  INSERT INTO public.complaint_verification_history (
    complaint_id, evidence_id, event_type, actor_type, actor_id, result, details, created_at
  ) VALUES (
    p_complaint_id, v_dc.latest_evidence_id, 'admin_decision', 'admin', v_admin_id, v_action, v_clean_note, v_now
  );

  RETURN pg_catalog.jsonb_build_object(
    'complaint_id', p_complaint_id,
    'action', v_action,
    'complaint_status', v_new_status::text,
    'dispute_state', CASE WHEN v_action = 'reopen' THEN 'reopened' ELSE 'admin_resolved' END,
    'admin_resolution_note', v_clean_note,
    'admin_decided_at', v_now
  );
END;
$$;

ALTER FUNCTION public.admin_decide_disputed_complaint(UUID, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.admin_decide_disputed_complaint(UUID, TEXT, TEXT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.admin_decide_disputed_complaint(UUID, TEXT, TEXT) TO authenticated;

-- -----------------------------------------------------------------------------
-- 8. Final Privilege & RLS Audit Block
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_tbl TEXT;
  v_relacl aclitem[];
  v_fn RECORD;
BEGIN
  FOREACH v_tbl IN ARRAY ARRAY['complaint_dispute_cases', 'complaint_verification_history'] LOOP
    SELECT c.relacl
    INTO v_relacl
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relname = v_tbl
      AND c.relrowsecurity = TRUE
      AND c.relforcerowsecurity = TRUE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Audit Failed: RLS + FORCE RLS must be enabled on public.%.', v_tbl;
    END IF;

    IF (v_relacl IS NOT NULL AND EXISTS (SELECT 1 FROM pg_catalog.aclexplode(v_relacl) a WHERE a.grantee = 0))
       OR pg_catalog.has_table_privilege('anon', 'public.' || v_tbl, 'SELECT')
       OR pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'INSERT')
       OR pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'UPDATE')
       OR pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'DELETE')
       OR pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'TRUNCATE')
       OR pg_catalog.has_table_privilege('service_role', 'public.' || v_tbl, 'SELECT')
       OR pg_catalog.has_table_privilege('service_role', 'public.' || v_tbl, 'INSERT') THEN
      RAISE EXCEPTION 'Audit Failed: Unauthorized table privilege on public.%.', v_tbl;
    END IF;
  END LOOP;

  FOR v_fn IN (
    SELECT p.oid, p.proname, p.proacl
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'guard_verification_history_immutable',
        'complete_ai_resolution_check',
        'close_unconfirmed_resolved_complaints'
      )
  ) LOOP
    IF v_fn.proacl IS NULL
       OR EXISTS (SELECT 1 FROM pg_catalog.aclexplode(v_fn.proacl) a WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE')
       OR pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE')
       OR pg_catalog.has_function_privilege('authenticated', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Audit Failed: Server function public.%() grants EXECUTE to PUBLIC/anon/authenticated.', v_fn.proname;
    END IF;
  END LOOP;

  FOR v_fn IN (
    SELECT p.oid, p.proname, p.proacl
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'submit_resolution_verification',
        'get_admin_complaint_verifications',
        'list_admin_disputed_complaints',
        'admin_decide_disputed_complaint'
      )
  ) LOOP
    IF v_fn.proacl IS NULL
       OR EXISTS (SELECT 1 FROM pg_catalog.aclexplode(v_fn.proacl) a WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE')
       OR pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE')
       OR pg_catalog.has_function_privilege('service_role', v_fn.oid, 'EXECUTE')
       OR NOT pg_catalog.has_function_privilege('authenticated', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Audit Failed: Authenticated RPC public.%() has unexpected EXECUTE grants.', v_fn.proname;
    END IF;
  END LOOP;
END $$;
$install$;
END;
$stage$;

-- Advisory AI decisions
DO $stage$
BEGIN
  IF to_regclass('public.ai_decisions') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Precondition Checks
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing TEXT;
BEGIN
  SELECT pg_catalog.string_agg(req.label, ', ')
  INTO v_missing
  FROM (
    SELECT 'table public.complaints' AS label WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaints'
    )
    UNION ALL
    SELECT 'column public.complaints.id' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'id'
    )
    UNION ALL
    SELECT 'column public.complaints.category' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'category'
    )
    UNION ALL
    SELECT 'column public.complaints.priority' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'priority'
    )
    UNION ALL
    SELECT 'column public.complaints.department_id' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'department_id'
    )
    UNION ALL
    SELECT 'column public.complaints.assigned_officer_id' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'assigned_officer_id'
    )
    UNION ALL
    SELECT 'column public.complaints.sla_deadline' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'sla_deadline'
    )
    UNION ALL
    SELECT 'column public.complaints.updated_at' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'updated_at'
    )
    UNION ALL
    SELECT 'table public.profiles' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'profiles'
    )
    UNION ALL
    SELECT 'enum public.complaint_priority' WHERE NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_type t
      JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
      WHERE n.nspname = 'public' AND t.typname = 'complaint_priority'
    )
    UNION ALL
    SELECT 'enum value public.user_role(admin)' WHERE NOT EXISTS (
      SELECT 1
      FROM pg_catalog.pg_type t
      JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
      JOIN pg_catalog.pg_enum e ON e.enumtypid = t.oid
      WHERE n.nspname = 'public' AND t.typname = 'user_role' AND e.enumlabel = 'admin'
    )
    UNION ALL
    SELECT 'function public.is_admin()' WHERE NOT EXISTS (
      SELECT 1
      FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'is_admin' AND p.pronargs = 0
    )
    UNION ALL
    SELECT 'function public.assign_complaint_admin(uuid,uuid,uuid,complaint_priority,timestamptz,timestamptz)' WHERE NOT EXISTS (
      SELECT 1
      FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'assign_complaint_admin' AND p.pronargs = 6
    )
  ) req;

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Missing required prerequisite(s): %', v_missing;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Generic Reusable AI Decisions Table (Phases 9.1 - 9.7)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.ai_decisions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  feature TEXT NOT NULL CHECK (
    pg_catalog.char_length(pg_catalog.btrim(feature)) BETWEEN 1 AND 64
  ),
  model_name TEXT NOT NULL CHECK (
    pg_catalog.char_length(pg_catalog.btrim(model_name)) BETWEEN 1 AND 100
  ),
  prompt_version TEXT NOT NULL DEFAULT 'v1.0' CHECK (
    pg_catalog.char_length(pg_catalog.btrim(prompt_version)) BETWEEN 1 AND 64
  ),
  status TEXT NOT NULL CHECK (status IN ('pending', 'completed', 'failed')),
  suggested_category VARCHAR(50) NULL CHECK (
    suggested_category IS NULL
    OR suggested_category IN ('potholes', 'garbage', 'streetlights', 'water_leakage', 'drainage', 'public_infrastructure')
  ),
  suggested_priority public.complaint_priority NULL,
  suggestion_payload JSONB NULL,
  confidence DOUBLE PRECISION NULL CHECK (
    confidence IS NULL OR (
      confidence >= 0.0
      AND confidence <= 1.0
      AND confidence <> 'NaN'::double precision
      AND confidence <> 'Infinity'::double precision
      AND confidence <> '-Infinity'::double precision
    )
  ),
  error_message TEXT NULL CHECK (
    error_message IS NULL OR pg_catalog.char_length(error_message) <= 500
  ),
  admin_decision TEXT NOT NULL DEFAULT 'pending' CHECK (
    admin_decision IN ('pending', 'accepted', 'overridden', 'ignored')
  ),
  final_category VARCHAR(50) NULL CHECK (
    final_category IS NULL
    OR final_category IN ('potholes', 'garbage', 'streetlights', 'water_leakage', 'drainage', 'public_infrastructure')
  ),
  final_priority public.complaint_priority NULL,
  decided_by UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  decided_at TIMESTAMPTZ NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  completed_at TIMESTAMPTZ NULL,
  CONSTRAINT chk_ai_decisions_state_consistency CHECK (
    (
      status = 'pending'
      AND confidence IS NULL
      AND suggested_category IS NULL
      AND suggested_priority IS NULL
      AND error_message IS NULL
      AND completed_at IS NULL
    ) OR (
      status = 'completed'
      AND confidence IS NOT NULL
      AND confidence >= 0.0
      AND confidence <= 1.0
      AND confidence <> 'NaN'::double precision
      AND confidence <> 'Infinity'::double precision
      AND confidence <> '-Infinity'::double precision
      AND completed_at IS NOT NULL
      AND error_message IS NULL
      AND (
        feature <> 'category_priority_suggestion'
        OR (suggested_category IS NOT NULL AND suggested_priority IS NOT NULL)
      )
    ) OR (
      status = 'failed'
      AND confidence IS NULL
      AND suggested_category IS NULL
      AND suggested_priority IS NULL
      AND error_message IS NOT NULL
      AND pg_catalog.char_length(pg_catalog.btrim(error_message)) >= 1
      AND completed_at IS NOT NULL
    )
  ),
  CONSTRAINT chk_ai_decisions_admin_outcome_consistency CHECK (
    (
      admin_decision = 'pending'
      AND final_category IS NULL
      AND final_priority IS NULL
      AND decided_by IS NULL
      AND decided_at IS NULL
    ) OR (
      admin_decision IN ('accepted', 'overridden')
      AND status = 'completed'
      AND decided_by IS NOT NULL
      AND decided_at IS NOT NULL
    ) OR (
      admin_decision = 'ignored'
      AND status IN ('completed', 'failed')
      AND decided_by IS NOT NULL
      AND decided_at IS NOT NULL
    )
  ),
  CONSTRAINT chk_ai_decisions_completed_after_created CHECK (
    completed_at IS NULL OR completed_at >= created_at
  ),
  CONSTRAINT chk_ai_decisions_decided_after_created CHECK (
    decided_at IS NULL OR decided_at >= created_at
  )
);

COMMENT ON TABLE public.ai_decisions IS
  'Shadow-mode and advisory AI decision log shared across Phase 9 features. Readable strictly by municipal administrators via RLS.';

-- -----------------------------------------------------------------------------
-- 3. Indexes
-- -----------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_ai_decisions_complaint_feature_created
  ON public.ai_decisions (complaint_id, feature, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_ai_decisions_created
  ON public.ai_decisions (created_at DESC);

CREATE UNIQUE INDEX IF NOT EXISTS uidx_ai_decisions_one_pending
  ON public.ai_decisions (complaint_id, feature)
  WHERE status = 'pending';

-- -----------------------------------------------------------------------------
-- 4. Immutability & Lifecycle Triggers
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_ai_decisions_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.complaints WHERE id = NEW.complaint_id) THEN
    RAISE EXCEPTION 'AI Decision Rejected: Referenced complaint does not exist.'
      USING ERRCODE = '23503';
  END IF;

  -- Force initial pending shadow state on INSERT
  NEW.status := 'pending';
  NEW.suggested_category := NULL;
  NEW.suggested_priority := NULL;
  NEW.suggestion_payload := NULL;
  NEW.confidence := NULL;
  NEW.error_message := NULL;
  NEW.completed_at := NULL;
  NEW.admin_decision := 'pending';
  NEW.final_category := NULL;
  NEW.final_priority := NULL;
  NEW.decided_by := NULL;
  NEW.decided_at := NULL;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.guard_ai_decisions_insert() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_ai_decisions_insert() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_ai_decisions_insert ON public.ai_decisions;
CREATE TRIGGER trg_guard_ai_decisions_insert
  BEFORE INSERT ON public.ai_decisions
  FOR EACH ROW EXECUTE FUNCTION public.guard_ai_decisions_insert();

CREATE OR REPLACE FUNCTION public.guard_ai_decisions_update_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_role public.user_role;
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'AI decision audit records cannot be deleted.'
      USING ERRCODE = '42501';
  END IF;

  -- Provenance metadata is strictly immutable
  IF NEW.id <> OLD.id
     OR NEW.complaint_id <> OLD.complaint_id
     OR NEW.feature <> OLD.feature
     OR NEW.model_name <> OLD.model_name
     OR NEW.prompt_version <> OLD.prompt_version
     OR NEW.created_at <> OLD.created_at THEN
    RAISE EXCEPTION 'AI decision metadata and provenance fields are immutable.'
      USING ERRCODE = '42501';
  END IF;

  -- Case A: Execution transition (pending -> completed | failed) while admin_decision stays pending
  IF OLD.status = 'pending' AND NEW.status IN ('completed', 'failed') THEN
    IF NEW.admin_decision IS DISTINCT FROM 'pending'
       OR NEW.decided_by IS NOT NULL
       OR NEW.decided_at IS NOT NULL
       OR NEW.final_category IS NOT NULL
       OR NEW.final_priority IS NOT NULL THEN
      RAISE EXCEPTION 'AI execution completion cannot set admin decision fields simultaneously.'
        USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  -- Case B: Admin review outcome transition (admin_decision: pending -> accepted | overridden | ignored)
  IF OLD.status IN ('completed', 'failed')
     AND OLD.admin_decision = 'pending'
     AND NEW.admin_decision IN ('accepted', 'overridden', 'ignored') THEN

    -- Original AI output columns must remain untouched
    IF NEW.status <> OLD.status
       OR NEW.suggested_category IS DISTINCT FROM OLD.suggested_category
       OR NEW.suggested_priority IS DISTINCT FROM OLD.suggested_priority
       OR NEW.suggestion_payload IS DISTINCT FROM OLD.suggestion_payload
       OR NEW.confidence IS DISTINCT FROM OLD.confidence
       OR NEW.error_message IS DISTINCT FROM OLD.error_message
       OR NEW.completed_at IS DISTINCT FROM OLD.completed_at THEN
      RAISE EXCEPTION 'Original AI suggestion output is immutable once recorded.'
        USING ERRCODE = '42501';
    END IF;

    IF NEW.decided_by IS NULL OR NEW.decided_at IS NULL THEN
      RAISE EXCEPTION 'Admin decision requires decided_by and decided_at.'
        USING ERRCODE = '22023';
    END IF;

    SELECT role INTO v_role FROM public.profiles WHERE id = NEW.decided_by;
    IF v_role IS DISTINCT FROM 'admin'::public.user_role THEN
      RAISE EXCEPTION 'Only verified administrators can record AI suggestion decisions.'
        USING ERRCODE = '42501';
    END IF;

    RETURN NEW;
  END IF;

  RAISE EXCEPTION 'Completed or decided AI decision rows are immutable and cannot be modified.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_ai_decisions_update_delete() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_ai_decisions_update_delete() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_ai_decisions_update_delete ON public.ai_decisions;
CREATE TRIGGER trg_guard_ai_decisions_update_delete
  BEFORE UPDATE OR DELETE ON public.ai_decisions
  FOR EACH ROW EXECUTE FUNCTION public.guard_ai_decisions_update_delete();

CREATE OR REPLACE FUNCTION public.guard_ai_decisions_truncate()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Truncating AI decision audit history is prohibited.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_ai_decisions_truncate() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_ai_decisions_truncate() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_ai_decisions_truncate ON public.ai_decisions;
CREATE TRIGGER trg_guard_ai_decisions_truncate
  BEFORE TRUNCATE ON public.ai_decisions
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_ai_decisions_truncate();

-- -----------------------------------------------------------------------------
-- 5. Row Level Security & Privileges (Admin SELECT only; Zero direct writes)
-- -----------------------------------------------------------------------------
ALTER TABLE public.ai_decisions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ai_decisions FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.ai_decisions FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.ai_decisions TO authenticated;

DROP POLICY IF EXISTS "Admins can read AI decisions" ON public.ai_decisions;
CREATE POLICY "Admins can read AI decisions"
  ON public.ai_decisions
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_admin()));

COMMENT ON POLICY "Admins can read AI decisions" ON public.ai_decisions IS
  'Restricts AI suggestion and decision visibility strictly to administrators; citizens, officers, and anon receive 0 rows.';

-- -----------------------------------------------------------------------------
-- 6. Server-Only Background Input Lookup, Quota Count, Claim, Complete RPCs
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_ai_suggestion_inputs(
  p_complaint_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_comp RECORD;
BEGIN
  IF p_complaint_id IS NULL THEN
    RETURN NULL;
  END IF;

  -- Strictly omit citizen_id, street location, coordinates, name, phone, and email.
  SELECT id, title, description, ward, category, priority::text AS priority, status::text AS status
  INTO v_comp
  FROM public.complaints
  WHERE id = p_complaint_id;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  RETURN jsonb_build_object(
    'id', v_comp.id,
    'title', v_comp.title,
    'description', v_comp.description,
    'ward', v_comp.ward,
    'category', v_comp.category,
    'priority', v_comp.priority,
    'status', v_comp.status
  );
END;
$$;

ALTER FUNCTION public.get_ai_suggestion_inputs(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_ai_suggestion_inputs(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_ai_suggestion_inputs(UUID) TO service_role;

CREATE OR REPLACE FUNCTION public.count_ai_decisions_since(
  p_since TIMESTAMPTZ,
  p_exclude_id UUID DEFAULT NULL
)
RETURNS INT
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT pg_catalog.count(*)::int
  FROM public.ai_decisions
  WHERE created_at >= p_since
    AND status IN ('pending', 'completed')
    AND (p_exclude_id IS NULL OR id <> p_exclude_id);
$$;

ALTER FUNCTION public.count_ai_decisions_since(TIMESTAMPTZ, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.count_ai_decisions_since(TIMESTAMPTZ, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.count_ai_decisions_since(TIMESTAMPTZ, UUID) TO service_role;

CREATE OR REPLACE FUNCTION public.claim_ai_decision(
  p_complaint_id UUID,
  p_feature TEXT,
  p_model_name TEXT,
  p_prompt_version TEXT DEFAULT 'v1.0',
  p_stale_pending_minutes INT DEFAULT 5
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_feature_clean TEXT;
  v_model_clean TEXT;
  v_prompt_clean TEXT;
  v_stale_mins INT;
  v_stale_ids UUID[];
  v_decision_id UUID;
BEGIN
  IF p_complaint_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: p_complaint_id is required.' USING ERRCODE = '22023';
  END IF;

  v_feature_clean := pg_catalog.btrim(COALESCE(p_feature, ''));
  IF pg_catalog.char_length(v_feature_clean) < 1 OR pg_catalog.char_length(v_feature_clean) > 64 THEN
    RAISE EXCEPTION 'Invalid Parameter: p_feature must be 1 to 64 characters.' USING ERRCODE = '22023';
  END IF;

  v_model_clean := pg_catalog.btrim(COALESCE(p_model_name, ''));
  IF pg_catalog.char_length(v_model_clean) < 1 OR pg_catalog.char_length(v_model_clean) > 100 THEN
    RAISE EXCEPTION 'Invalid Parameter: p_model_name must be 1 to 100 characters.' USING ERRCODE = '22023';
  END IF;

  v_prompt_clean := pg_catalog.btrim(COALESCE(p_prompt_version, ''));
  IF pg_catalog.char_length(v_prompt_clean) < 1 OR pg_catalog.char_length(v_prompt_clean) > 64 THEN
    RAISE EXCEPTION 'Invalid Parameter: p_prompt_version must be 1 to 64 characters.' USING ERRCODE = '22023';
  END IF;

  v_stale_mins := COALESCE(p_stale_pending_minutes, 5);
  IF v_stale_mins < 1 OR v_stale_mins > 60 THEN
    RAISE EXCEPTION 'Invalid Parameter: p_stale_pending_minutes must be between 1 and 60.' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtext('ai_decision_' || p_complaint_id::text || '_' || v_feature_clean)
  );

  -- Recover stale pending rows for this (complaint_id, feature)
  SELECT pg_catalog.array_agg(id)
  INTO v_stale_ids
  FROM (
    SELECT id
    FROM public.ai_decisions
    WHERE complaint_id = p_complaint_id
      AND feature = v_feature_clean
      AND status = 'pending'
      AND created_at < (pg_catalog.now() - pg_catalog.make_interval(mins => v_stale_mins))
    FOR UPDATE SKIP LOCKED
  ) stale_rows;

  IF v_stale_ids IS NOT NULL THEN
    UPDATE public.ai_decisions
    SET status = 'failed',
        error_message = 'timeout: stale pending AI task expired.',
        completed_at = pg_catalog.now()
    WHERE id = ANY(v_stale_ids)
      AND status = 'pending';
  END IF;

  -- Skip silently if a pending or completed decision already exists for this complaint & feature
  IF EXISTS (
    SELECT 1 FROM public.ai_decisions
    WHERE complaint_id = p_complaint_id
      AND feature = v_feature_clean
      AND status IN ('pending', 'completed')
  ) THEN
    RETURN NULL;
  END IF;

  INSERT INTO public.ai_decisions (
    complaint_id,
    feature,
    model_name,
    prompt_version,
    status,
    created_at
  ) VALUES (
    p_complaint_id,
    v_feature_clean,
    v_model_clean,
    v_prompt_clean,
    'pending',
    pg_catalog.now()
  )
  ON CONFLICT DO NOTHING
  RETURNING id INTO v_decision_id;

  RETURN v_decision_id;
END;
$$;

ALTER FUNCTION public.claim_ai_decision(UUID, TEXT, TEXT, TEXT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.claim_ai_decision(UUID, TEXT, TEXT, TEXT, INT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_ai_decision(UUID, TEXT, TEXT, TEXT, INT) TO service_role;

CREATE OR REPLACE FUNCTION public.complete_ai_decision(
  p_decision_id UUID,
  p_status TEXT,
  p_suggested_category TEXT DEFAULT NULL,
  p_suggested_priority public.complaint_priority DEFAULT NULL,
  p_confidence DOUBLE PRECISION DEFAULT NULL,
  p_suggestion_payload JSONB DEFAULT NULL,
  p_error_message TEXT DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row RECORD;
  v_err_clean TEXT;
BEGIN
  IF p_decision_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: p_decision_id is required.' USING ERRCODE = '22023';
  END IF;

  IF p_status IS NULL OR p_status NOT IN ('completed', 'failed') THEN
    RAISE EXCEPTION 'Invalid Parameter: p_status must be completed or failed.' USING ERRCODE = '22023';
  END IF;

  SELECT id, feature, status
  INTO v_row
  FROM public.ai_decisions
  WHERE id = p_decision_id
  FOR UPDATE;

  IF NOT FOUND OR v_row.status <> 'pending' THEN
    RETURN FALSE;
  END IF;

  IF p_status = 'completed' THEN
    IF p_confidence IS NULL
       OR p_confidence = 'NaN'::double precision
       OR p_confidence = 'Infinity'::double precision
       OR p_confidence = '-Infinity'::double precision
       OR p_confidence < 0.0
       OR p_confidence > 1.0 THEN
      RAISE EXCEPTION 'Invalid Parameter: completed decision requires finite confidence in [0, 1].' USING ERRCODE = '22023';
    END IF;

    IF v_row.feature = 'category_priority_suggestion' THEN
      IF p_suggested_category IS NULL
         OR p_suggested_category NOT IN ('potholes', 'garbage', 'streetlights', 'water_leakage', 'drainage', 'public_infrastructure') THEN
        RAISE EXCEPTION 'Invalid Parameter: suggested_category is not an allowed civic category.' USING ERRCODE = '22023';
      END IF;
      IF p_suggested_priority IS NULL THEN
        RAISE EXCEPTION 'Invalid Parameter: suggested_priority is required.' USING ERRCODE = '22023';
      END IF;
    END IF;

    UPDATE public.ai_decisions
    SET status = 'completed',
        suggested_category = p_suggested_category,
        suggested_priority = p_suggested_priority,
        suggestion_payload = p_suggestion_payload,
        confidence = p_confidence,
        error_message = NULL,
        completed_at = pg_catalog.now()
    WHERE id = p_decision_id
      AND status = 'pending';

    RETURN TRUE;
  ELSE
    v_err_clean := pg_catalog.left(pg_catalog.btrim(COALESCE(p_error_message, '')), 500);
    IF pg_catalog.char_length(v_err_clean) < 1 THEN
      v_err_clean := 'AI suggestion attempt failed.';
    END IF;

    UPDATE public.ai_decisions
    SET status = 'failed',
        suggested_category = NULL,
        suggested_priority = NULL,
        suggestion_payload = NULL,
        confidence = NULL,
        error_message = v_err_clean,
        completed_at = pg_catalog.now()
    WHERE id = p_decision_id
      AND status = 'pending';

    RETURN TRUE;
  END IF;
END;
$$;

ALTER FUNCTION public.complete_ai_decision(UUID, TEXT, TEXT, public.complaint_priority, DOUBLE PRECISION, JSONB, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.complete_ai_decision(UUID, TEXT, TEXT, public.complaint_priority, DOUBLE PRECISION, JSONB, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.complete_ai_decision(UUID, TEXT, TEXT, public.complaint_priority, DOUBLE PRECISION, JSONB, TEXT) TO service_role;

-- -----------------------------------------------------------------------------
-- 7. Admin Decision RPC (Accept / Override / Ignore) — Authenticated Admin Only
-- Routes priority updates strictly through public.assign_complaint_admin().
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.decide_ai_category_priority_suggestion(
  p_complaint_id UUID,
  p_decision TEXT,
  p_final_category TEXT DEFAULT NULL,
  p_final_priority public.complaint_priority DEFAULT NULL,
  p_expected_updated_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID;
  v_comp RECORD;
  v_ai RECORD;
  v_target_category VARCHAR(50);
  v_target_priority public.complaint_priority;
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_new_updated_at TIMESTAMPTZ;
BEGIN
  IF NOT (SELECT public.is_admin()) THEN
    RAISE EXCEPTION 'Security Violation: Only municipal administrators can decide AI suggestions.'
      USING ERRCODE = '42501';
  END IF;

  v_actor_id := auth.uid();
  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Security Violation: Missing authenticated actor.'
      USING ERRCODE = '42501';
  END IF;

  IF p_complaint_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: p_complaint_id is required.' USING ERRCODE = '22023';
  END IF;

  IF p_decision IS NULL OR p_decision NOT IN ('accepted', 'overridden', 'ignored') THEN
    RAISE EXCEPTION 'Invalid Parameter: p_decision must be accepted, overridden, or ignored.'
      USING ERRCODE = '22023';
  END IF;

  -- Lock complaint row
  SELECT id, category, priority, department_id, assigned_officer_id, sla_deadline, status, updated_at
  INTO v_comp
  FROM public.complaints
  WHERE id = p_complaint_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Complaint % not found.', p_complaint_id USING ERRCODE = 'P0002';
  END IF;

  IF p_expected_updated_at IS NOT NULL THEN
    IF date_trunc('milliseconds', v_comp.updated_at) <> date_trunc('milliseconds', p_expected_updated_at) THEN
      RAISE EXCEPTION 'Concurrency Conflict: Complaint was modified elsewhere. Please refresh and try again.'
        USING ERRCODE = 'P0004';
    END IF;
  END IF;

  -- Lock latest non-pending (completed/failed) suggestion for this complaint
  SELECT *
  INTO v_ai
  FROM public.ai_decisions
  WHERE complaint_id = p_complaint_id
    AND feature = 'category_priority_suggestion'
    AND status IN ('completed', 'failed')
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'No AI category/priority suggestion exists for complaint %.', p_complaint_id
      USING ERRCODE = 'P0002';
  END IF;

  IF v_ai.admin_decision <> 'pending' THEN
    RAISE EXCEPTION 'This AI suggestion already has a recorded admin decision (%).', v_ai.admin_decision
      USING ERRCODE = 'P0001';
  END IF;

  IF p_decision IN ('accepted', 'overridden') THEN
    IF v_ai.status <> 'completed' THEN
      RAISE EXCEPTION 'Cannot accept or override a failed AI suggestion.'
        USING ERRCODE = 'P0001';
    END IF;

    IF v_comp.status IN (
      'resolved'::public.complaint_status,
      'rejected'::public.complaint_status,
      'not_confirmed_by_citizen'::public.complaint_status
    ) THEN
      RAISE EXCEPTION 'Terminal State Violation: Cannot update category or priority on a % complaint.', v_comp.status
        USING ERRCODE = 'P0001';
    END IF;

    IF p_decision = 'accepted' THEN
      v_target_category := v_ai.suggested_category;
      v_target_priority := v_ai.suggested_priority;
    ELSE
      v_target_category := NULLIF(pg_catalog.btrim(COALESCE(p_final_category, '')), '');
      IF v_target_category IS NULL
         OR v_target_category NOT IN ('potholes', 'garbage', 'streetlights', 'water_leakage', 'drainage', 'public_infrastructure') THEN
        RAISE EXCEPTION 'Invalid Parameter: final_category is not an authorized civic category.'
          USING ERRCODE = '22023';
      END IF;
      IF p_final_priority IS NULL THEN
        RAISE EXCEPTION 'Invalid Parameter: final_priority is required when overriding.'
          USING ERRCODE = '22023';
      END IF;
      v_target_priority := p_final_priority;
    END IF;

    v_new_updated_at := v_comp.updated_at;

    -- Route priority updates strictly through existing admin update path (assign_complaint_admin)
    IF v_target_priority IS DISTINCT FROM v_comp.priority THEN
      PERFORM public.assign_complaint_admin(
        p_complaint_id,
        v_comp.department_id,
        v_comp.assigned_officer_id,
        v_target_priority,
        v_comp.sla_deadline,
        v_comp.updated_at
      );
      SELECT updated_at INTO v_new_updated_at FROM public.complaints WHERE id = p_complaint_id;
    END IF;

    -- Update category on complaints when changed
    IF v_target_category IS DISTINCT FROM v_comp.category THEN
      UPDATE public.complaints
      SET category = v_target_category,
          updated_at = v_now
      WHERE id = p_complaint_id
      RETURNING updated_at INTO v_new_updated_at;
    END IF;

    UPDATE public.ai_decisions
    SET admin_decision = p_decision,
        final_category = v_target_category,
        final_priority = v_target_priority,
        decided_by = v_actor_id,
        decided_at = v_now
    WHERE id = v_ai.id;
  ELSE
    -- Ignored: complaint remains untouched
    v_target_category := NULL;
    v_target_priority := NULL;
    v_new_updated_at := v_comp.updated_at;

    UPDATE public.ai_decisions
    SET admin_decision = 'ignored',
        final_category = NULL,
        final_priority = NULL,
        decided_by = v_actor_id,
        decided_at = v_now
    WHERE id = v_ai.id;
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'complaint_id', p_complaint_id,
    'decision_id', v_ai.id,
    'admin_decision', p_decision,
    'final_category', v_target_category,
    'final_priority', CASE WHEN v_target_priority IS NOT NULL THEN v_target_priority::text ELSE NULL END,
    'complaint_updated_at', v_new_updated_at,
    'decided_at', v_now
  );
END;
$$;

ALTER FUNCTION public.decide_ai_category_priority_suggestion(UUID, TEXT, TEXT, public.complaint_priority, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.decide_ai_category_priority_suggestion(UUID, TEXT, TEXT, public.complaint_priority, TIMESTAMPTZ) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.decide_ai_category_priority_suggestion(UUID, TEXT, TEXT, public.complaint_priority, TIMESTAMPTZ) TO authenticated;

-- -----------------------------------------------------------------------------
-- 8. Final Privilege & RLS Audit Block
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_relacl aclitem[];
  v_fn RECORD;
BEGIN
  SELECT c.relacl
  INTO v_relacl
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relname = 'ai_decisions'
    AND c.relrowsecurity = TRUE
    AND c.relforcerowsecurity = TRUE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Audit Failed: RLS and FORCE ROW LEVEL SECURITY must be enabled on public.ai_decisions.';
  END IF;

  IF (
    v_relacl IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM pg_catalog.aclexplode(v_relacl) a
      WHERE a.grantee = 0
    )
  )
     OR pg_catalog.has_table_privilege('anon', 'public.ai_decisions', 'SELECT')
     OR pg_catalog.has_table_privilege('anon', 'public.ai_decisions', 'INSERT')
     OR pg_catalog.has_table_privilege('authenticated', 'public.ai_decisions', 'INSERT')
     OR pg_catalog.has_table_privilege('authenticated', 'public.ai_decisions', 'UPDATE')
     OR pg_catalog.has_table_privilege('authenticated', 'public.ai_decisions', 'DELETE')
     OR pg_catalog.has_table_privilege('authenticated', 'public.ai_decisions', 'TRUNCATE')
     OR pg_catalog.has_table_privilege('service_role', 'public.ai_decisions', 'INSERT')
     OR pg_catalog.has_table_privilege('service_role', 'public.ai_decisions', 'UPDATE')
     OR pg_catalog.has_table_privilege('service_role', 'public.ai_decisions', 'DELETE')
     OR pg_catalog.has_table_privilege('service_role', 'public.ai_decisions', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Audit Failed: Unauthorized table privileges detected on public.ai_decisions.';
  END IF;

  -- Verify service_role-only RPCs do not grant EXECUTE to PUBLIC, anon, or authenticated
  FOR v_fn IN (
    SELECT p.oid, p.proname, p.proacl
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'guard_ai_decisions_insert',
        'guard_ai_decisions_update_delete',
        'guard_ai_decisions_truncate',
        'get_ai_suggestion_inputs',
        'count_ai_decisions_since',
        'claim_ai_decision',
        'complete_ai_decision'
      )
  ) LOOP
    IF v_fn.proacl IS NULL
       OR EXISTS (
         SELECT 1
         FROM pg_catalog.aclexplode(v_fn.proacl) a
         WHERE a.grantee = 0
           AND a.privilege_type = 'EXECUTE'
       )
       OR pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE')
       OR pg_catalog.has_function_privilege('authenticated', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Audit Failed: Function public.%() exposes EXECUTE to PUBLIC, anon, or authenticated.', v_fn.proname;
    END IF;
  END LOOP;

  -- Verify admin decision RPC grants EXECUTE only to authenticated (never PUBLIC/anon)
  FOR v_fn IN (
    SELECT p.oid, p.proname, p.proacl
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'decide_ai_category_priority_suggestion'
  ) LOOP
    IF v_fn.proacl IS NULL
       OR EXISTS (
         SELECT 1
         FROM pg_catalog.aclexplode(v_fn.proacl) a
         WHERE a.grantee = 0
           AND a.privilege_type = 'EXECUTE'
       )
       OR pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Audit Failed: Function public.%() exposes EXECUTE to PUBLIC or anon.', v_fn.proname;
    END IF;
  END LOOP;
END $$;
$install$;
END;
$stage$;

-- Duplicate detection
DO $stage$
BEGIN
  IF to_regclass('public.complaint_duplicate_links') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Precondition Checks
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing TEXT;
BEGIN
  SELECT pg_catalog.string_agg(req.label, ', ')
  INTO v_missing
  FROM (
    SELECT 'table public.complaints' AS label WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaints'
    )
    UNION ALL
    SELECT 'column public.complaints.latitude' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'latitude'
    )
    UNION ALL
    SELECT 'column public.complaints.longitude' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'complaints' AND column_name = 'longitude'
    )
    UNION ALL
    SELECT 'table public.ai_decisions' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'ai_decisions'
    )
    UNION ALL
    SELECT 'table public.profiles' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'profiles'
    )
    UNION ALL
    SELECT 'function public.is_admin()' WHERE NOT EXISTS (
      SELECT 1
      FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'is_admin' AND p.pronargs = 0
    )
  ) req;

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Missing required prerequisite(s): %', v_missing;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Duplicate Links Table
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.complaint_duplicate_links (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  candidate_complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  similarity_score DOUBLE PRECISION NOT NULL CHECK (
    similarity_score >= 0.0
    AND similarity_score <= 1.0
    AND similarity_score <> 'NaN'::double precision
    AND similarity_score <> 'Infinity'::double precision
    AND similarity_score <> '-Infinity'::double precision
  ),
  reason TEXT NOT NULL CHECK (
    pg_catalog.char_length(pg_catalog.btrim(reason)) BETWEEN 1 AND 500
  ),
  method TEXT NOT NULL CHECK (method IN ('rule', 'ai')),
  ai_decision_id UUID NULL REFERENCES public.ai_decisions(id) ON DELETE RESTRICT,
  status TEXT NOT NULL DEFAULT 'suspected' CHECK (
    status IN ('suspected', 'confirmed_duplicate', 'not_duplicate')
  ),
  decided_by UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  decided_at TIMESTAMPTZ NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT chk_no_self_duplicate_link CHECK (complaint_id <> candidate_complaint_id),
  CONSTRAINT chk_duplicate_link_decision_consistency CHECK (
    (
      status = 'suspected'
      AND decided_by IS NULL
      AND decided_at IS NULL
    ) OR (
      status IN ('confirmed_duplicate', 'not_duplicate')
      AND decided_by IS NOT NULL
      AND decided_at IS NOT NULL
    )
  )
);

COMMENT ON TABLE public.complaint_duplicate_links IS
  'Potential and admin-reviewed duplicate complaint pairs. Never rejects, merges, hides, or closes complaints; visible strictly to admins.';

-- -----------------------------------------------------------------------------
-- 3. Indexes & Symmetric Uniqueness
-- -----------------------------------------------------------------------------
CREATE UNIQUE INDEX IF NOT EXISTS uidx_complaint_duplicate_pair_symmetric
  ON public.complaint_duplicate_links (
    (LEAST(complaint_id, candidate_complaint_id)),
    (GREATEST(complaint_id, candidate_complaint_id))
  );

CREATE INDEX IF NOT EXISTS idx_dup_links_complaint_status
  ON public.complaint_duplicate_links (complaint_id, status, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_dup_links_candidate
  ON public.complaint_duplicate_links (candidate_complaint_id);

CREATE INDEX IF NOT EXISTS idx_dup_links_status_created
  ON public.complaint_duplicate_links (status, created_at DESC);

-- -----------------------------------------------------------------------------
-- 4. Immutability & Governance Triggers
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_duplicate_links_update_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_role public.user_role;
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'Duplicate link audit records cannot be deleted.'
      USING ERRCODE = '42501';
  END IF;

  IF NEW.id <> OLD.id
     OR NEW.complaint_id <> OLD.complaint_id
     OR NEW.candidate_complaint_id <> OLD.candidate_complaint_id
     OR NEW.created_at <> OLD.created_at THEN
    RAISE EXCEPTION 'Duplicate link identity and provenance fields are immutable.'
      USING ERRCODE = '42501';
  END IF;

  -- Case A: Enrich suspected rule link with AI evaluation while still suspected
  IF OLD.status = 'suspected' AND NEW.status = 'suspected' THEN
    IF NEW.decided_by IS NOT NULL OR NEW.decided_at IS NOT NULL THEN
      RAISE EXCEPTION 'Suspected duplicate links cannot set decision metadata.'
        USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  -- Case B: Admin review transition (suspected -> confirmed_duplicate | not_duplicate)
  IF OLD.status = 'suspected' AND NEW.status IN ('confirmed_duplicate', 'not_duplicate') THEN
    IF NEW.decided_by IS NULL OR NEW.decided_at IS NULL THEN
      RAISE EXCEPTION 'Duplicate link review requires decided_by and decided_at.'
        USING ERRCODE = '22023';
    END IF;

    SELECT role INTO v_role FROM public.profiles WHERE id = NEW.decided_by;
    IF v_role IS DISTINCT FROM 'admin'::public.user_role THEN
      RAISE EXCEPTION 'Only verified administrators can confirm or dismiss duplicate links.'
        USING ERRCODE = '42501';
    END IF;

    IF NEW.similarity_score IS DISTINCT FROM OLD.similarity_score
       OR NEW.reason IS DISTINCT FROM OLD.reason
       OR NEW.method IS DISTINCT FROM OLD.method
       OR NEW.ai_decision_id IS DISTINCT FROM OLD.ai_decision_id THEN
      RAISE EXCEPTION 'Original duplicate detection evidence is immutable during admin review.'
        USING ERRCODE = '42501';
    END IF;

    RETURN NEW;
  END IF;

  RAISE EXCEPTION 'Reviewed duplicate link rows are immutable and cannot be modified.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_duplicate_links_update_delete() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_duplicate_links_update_delete() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_duplicate_links_update_delete ON public.complaint_duplicate_links;
CREATE TRIGGER trg_guard_duplicate_links_update_delete
  BEFORE UPDATE OR DELETE ON public.complaint_duplicate_links
  FOR EACH ROW EXECUTE FUNCTION public.guard_duplicate_links_update_delete();

CREATE OR REPLACE FUNCTION public.guard_duplicate_links_truncate()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Truncating duplicate link history is prohibited.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_duplicate_links_truncate() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_duplicate_links_truncate() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_duplicate_links_truncate ON public.complaint_duplicate_links;
CREATE TRIGGER trg_guard_duplicate_links_truncate
  BEFORE TRUNCATE ON public.complaint_duplicate_links
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_duplicate_links_truncate();

-- -----------------------------------------------------------------------------
-- 5. Row Level Security & Privileges (Admin SELECT only; Zero direct writes)
-- -----------------------------------------------------------------------------
ALTER TABLE public.complaint_duplicate_links ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaint_duplicate_links FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.complaint_duplicate_links FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.complaint_duplicate_links TO authenticated;

DROP POLICY IF EXISTS "Admins can read duplicate links" ON public.complaint_duplicate_links;
CREATE POLICY "Admins can read duplicate links"
  ON public.complaint_duplicate_links
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_admin()));

COMMENT ON POLICY "Admins can read duplicate links" ON public.complaint_duplicate_links IS
  'Restricts duplicate complaint link visibility strictly to administrators; citizens and officers receive 0 rows.';

-- -----------------------------------------------------------------------------
-- 6. Server-Only Rule Candidate Search & Link Persistence RPCs (service_role)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.find_duplicate_complaint_candidates(
  p_complaint_id UUID,
  p_radius_meters DOUBLE PRECISION DEFAULT 250,
  p_window_days INT DEFAULT 14,
  p_limit INT DEFAULT 5
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_target RECORD;
  v_radius DOUBLE PRECISION;
  v_days INT;
  v_cap INT;
  v_candidates JSONB;
BEGIN
  IF p_complaint_id IS NULL THEN
    RETURN NULL;
  END IF;

  v_radius := GREATEST(1.0, LEAST(COALESCE(p_radius_meters, 250.0), 50000.0));
  v_days := GREATEST(1, LEAST(COALESCE(p_window_days, 14), 365));
  v_cap := GREATEST(1, LEAST(COALESCE(p_limit, 5), 10));

  -- Strictly omit citizen_id, street location, name, phone, and email
  SELECT id, complaint_number, category, title, description, ward, latitude, longitude, status::text AS status, created_at
  INTO v_target
  FROM public.complaints
  WHERE id = p_complaint_id;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  IF v_target.latitude IS NULL OR v_target.longitude IS NULL THEN
    RETURN jsonb_build_object(
      'target', jsonb_build_object(
        'id', v_target.id,
        'complaint_number', v_target.complaint_number,
        'category', v_target.category,
        'title', v_target.title,
        'description', v_target.description,
        'ward', v_target.ward,
        'status', v_target.status,
        'has_coordinates', false,
        'created_at', v_target.created_at
      ),
      'candidates', '[]'::jsonb
    );
  END IF;

  SELECT COALESCE(jsonb_agg(row_to_json(cand)), '[]'::jsonb)
  INTO v_candidates
  FROM (
    SELECT
      c.id,
      c.complaint_number,
      c.category,
      c.title,
      c.description,
      c.ward,
      c.status::text AS status,
      c.created_at,
      dist.distance_meters
    FROM public.complaints c
    CROSS JOIN LATERAL (
      SELECT (
        2.0 * 6371000.0 * pg_catalog.asin(
          pg_catalog.sqrt(
            pg_catalog.least(
              1.0::double precision,
              pg_catalog.power(pg_catalog.sin(pg_catalog.radians(c.latitude - v_target.latitude) / 2.0), 2)
              + pg_catalog.cos(pg_catalog.radians(v_target.latitude))
              * pg_catalog.cos(pg_catalog.radians(c.latitude))
              * pg_catalog.power(pg_catalog.sin(pg_catalog.radians(c.longitude - v_target.longitude) / 2.0), 2)
            )
          )
        )
      ) AS distance_meters
    ) dist
    WHERE c.id <> v_target.id
      AND c.category = v_target.category
      AND c.status IN (
        'submitted'::public.complaint_status,
        'under_review'::public.complaint_status,
        'in_progress'::public.complaint_status
      )
      AND c.latitude IS NOT NULL
      AND c.longitude IS NOT NULL
      AND c.created_at >= (v_target.created_at - pg_catalog.make_interval(days => v_days))
      AND c.created_at <= (v_target.created_at + INTERVAL '5 minutes')
      AND dist.distance_meters <= v_radius
      AND NOT EXISTS (
        SELECT 1
        FROM public.complaint_duplicate_links dl
        WHERE (
          LEAST(dl.complaint_id, dl.candidate_complaint_id) = LEAST(v_target.id, c.id)
          AND GREATEST(dl.complaint_id, dl.candidate_complaint_id) = GREATEST(v_target.id, c.id)
          AND dl.status IN ('confirmed_duplicate', 'not_duplicate')
        )
      )
    ORDER BY dist.distance_meters ASC, c.created_at DESC
    LIMIT v_cap
  ) cand;

  RETURN jsonb_build_object(
    'target', jsonb_build_object(
      'id', v_target.id,
      'complaint_number', v_target.complaint_number,
      'category', v_target.category,
      'title', v_target.title,
      'description', v_target.description,
      'ward', v_target.ward,
      'status', v_target.status,
      'has_coordinates', true,
      'created_at', v_target.created_at
    ),
    'candidates', v_candidates
  );
END;
$$;

ALTER FUNCTION public.find_duplicate_complaint_candidates(UUID, DOUBLE PRECISION, INT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.find_duplicate_complaint_candidates(UUID, DOUBLE PRECISION, INT, INT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.find_duplicate_complaint_candidates(UUID, DOUBLE PRECISION, INT, INT) TO service_role;

CREATE OR REPLACE FUNCTION public.record_duplicate_link(
  p_complaint_id UUID,
  p_candidate_complaint_id UUID,
  p_similarity_score DOUBLE PRECISION,
  p_reason TEXT,
  p_method TEXT,
  p_ai_decision_id UUID DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_existing RECORD;
  v_reason_clean TEXT;
  v_link_id UUID;
BEGIN
  IF p_complaint_id IS NULL OR p_candidate_complaint_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: complaint IDs are required.' USING ERRCODE = '22023';
  END IF;

  IF p_complaint_id = p_candidate_complaint_id THEN
    RAISE EXCEPTION 'Invalid Parameter: a complaint cannot be linked as a duplicate of itself.'
      USING ERRCODE = '22023';
  END IF;

  IF p_similarity_score IS NULL
     OR p_similarity_score = 'NaN'::double precision
     OR p_similarity_score = 'Infinity'::double precision
     OR p_similarity_score = '-Infinity'::double precision
     OR p_similarity_score < 0.0
     OR p_similarity_score > 1.0 THEN
    RAISE EXCEPTION 'Invalid Parameter: similarity_score must be finite in [0.0, 1.0].'
      USING ERRCODE = '22023';
  END IF;

  IF p_method IS NULL OR p_method NOT IN ('rule', 'ai') THEN
    RAISE EXCEPTION 'Invalid Parameter: method must be rule or ai.'
      USING ERRCODE = '22023';
  END IF;

  v_reason_clean := pg_catalog.left(pg_catalog.btrim(COALESCE(p_reason, '')), 500);
  IF pg_catalog.char_length(v_reason_clean) < 1 THEN
    RAISE EXCEPTION 'Invalid Parameter: reason is required.' USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.complaints WHERE id = p_complaint_id)
     OR NOT EXISTS (SELECT 1 FROM public.complaints WHERE id = p_candidate_complaint_id) THEN
    RAISE EXCEPTION 'Complaint reference not found.' USING ERRCODE = '23503';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtext(
      'dup_pair_' || LEAST(p_complaint_id, p_candidate_complaint_id)::text || '_' || GREATEST(p_complaint_id, p_candidate_complaint_id)::text
    )
  );

  SELECT id, status, method
  INTO v_existing
  FROM public.complaint_duplicate_links
  WHERE LEAST(complaint_id, candidate_complaint_id) = LEAST(p_complaint_id, p_candidate_complaint_id)
    AND GREATEST(complaint_id, candidate_complaint_id) = GREATEST(p_complaint_id, p_candidate_complaint_id)
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing.status = 'suspected' AND p_method = 'ai' AND v_existing.method = 'rule' THEN
      UPDATE public.complaint_duplicate_links
      SET similarity_score = p_similarity_score,
          reason = v_reason_clean,
          method = 'ai',
          ai_decision_id = p_ai_decision_id,
          updated_at = pg_catalog.now()
      WHERE id = v_existing.id;
    END IF;
    RETURN v_existing.id;
  END IF;

  INSERT INTO public.complaint_duplicate_links (
    complaint_id,
    candidate_complaint_id,
    similarity_score,
    reason,
    method,
    ai_decision_id,
    status
  ) VALUES (
    p_complaint_id,
    p_candidate_complaint_id,
    p_similarity_score,
    v_reason_clean,
    p_method,
    p_ai_decision_id,
    'suspected'
  )
  ON CONFLICT DO NOTHING
  RETURNING id INTO v_link_id;

  IF v_link_id IS NULL THEN
    SELECT id INTO v_link_id
    FROM public.complaint_duplicate_links
    WHERE LEAST(complaint_id, candidate_complaint_id) = LEAST(p_complaint_id, p_candidate_complaint_id)
      AND GREATEST(complaint_id, candidate_complaint_id) = GREATEST(p_complaint_id, p_candidate_complaint_id);
  END IF;

  RETURN v_link_id;
END;
$$;

ALTER FUNCTION public.record_duplicate_link(UUID, UUID, DOUBLE PRECISION, TEXT, TEXT, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.record_duplicate_link(UUID, UUID, DOUBLE PRECISION, TEXT, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_duplicate_link(UUID, UUID, DOUBLE PRECISION, TEXT, TEXT, UUID) TO service_role;

-- -----------------------------------------------------------------------------
-- 7. Admin Duplicate Read & Review RPCs (authenticated + public.is_admin())
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_admin_complaint_duplicates(
  p_complaint_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_links JSONB;
BEGIN
  IF NOT (SELECT public.is_admin()) THEN
    RAISE EXCEPTION 'Security Violation: Only municipal administrators can view duplicate links.'
      USING ERRCODE = '42501';
  END IF;

  IF p_complaint_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: p_complaint_id is required.' USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.complaints WHERE id = p_complaint_id) THEN
    RAISE EXCEPTION 'Complaint % not found.', p_complaint_id USING ERRCODE = 'P0002';
  END IF;

  SELECT COALESCE(jsonb_agg(row_to_json(lnk)), '[]'::jsonb)
  INTO v_links
  FROM (
    SELECT
      dl.id,
      dl.complaint_id,
      dl.candidate_complaint_id,
      dl.similarity_score,
      dl.reason,
      dl.method,
      dl.status,
      dl.decided_by,
      dl.decided_at,
      dl.created_at,
      CASE WHEN dl.complaint_id = p_complaint_id THEN c2.id ELSE c1.id END AS linked_complaint_id,
      CASE WHEN dl.complaint_id = p_complaint_id THEN c2.complaint_number ELSE c1.complaint_number END AS linked_complaint_number,
      CASE WHEN dl.complaint_id = p_complaint_id THEN c2.title ELSE c1.title END AS linked_title,
      CASE WHEN dl.complaint_id = p_complaint_id THEN c2.category ELSE c1.category END AS linked_category,
      CASE WHEN dl.complaint_id = p_complaint_id THEN c2.ward ELSE c1.ward END AS linked_ward,
      CASE WHEN dl.complaint_id = p_complaint_id THEN c2.status::text ELSE c1.status::text END AS linked_status,
      CASE WHEN dl.complaint_id = p_complaint_id THEN c2.priority::text ELSE c1.priority::text END AS linked_priority,
      CASE WHEN dl.complaint_id = p_complaint_id THEN c2.created_at ELSE c1.created_at END AS linked_created_at
    FROM public.complaint_duplicate_links dl
    JOIN public.complaints c1 ON c1.id = dl.complaint_id
    JOIN public.complaints c2 ON c2.id = dl.candidate_complaint_id
    WHERE dl.complaint_id = p_complaint_id
       OR dl.candidate_complaint_id = p_complaint_id
    ORDER BY
      CASE WHEN dl.status = 'suspected' THEN 0 ELSE 1 END,
      dl.similarity_score DESC,
      dl.created_at DESC
  ) lnk;

  RETURN v_links;
END;
$$;

ALTER FUNCTION public.get_admin_complaint_duplicates(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_admin_complaint_duplicates(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_complaint_duplicates(UUID) TO authenticated;

CREATE OR REPLACE FUNCTION public.list_admin_suspected_duplicates(
  p_status TEXT DEFAULT 'suspected',
  p_page INT DEFAULT 1,
  p_page_size INT DEFAULT 20
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_status TEXT;
  v_page INT;
  v_size INT;
  v_offset INT;
  v_total INT;
  v_items JSONB;
BEGIN
  IF NOT (SELECT public.is_admin()) THEN
    RAISE EXCEPTION 'Security Violation: Only municipal administrators can list duplicate links.'
      USING ERRCODE = '42501';
  END IF;

  v_status := COALESCE(NULLIF(pg_catalog.btrim(p_status), ''), 'suspected');
  IF v_status NOT IN ('all', 'suspected', 'confirmed_duplicate', 'not_duplicate') THEN
    RAISE EXCEPTION 'Invalid Parameter: unsupported duplicate status filter.' USING ERRCODE = '22023';
  END IF;

  v_page := GREATEST(1, COALESCE(p_page, 1));
  v_size := GREATEST(1, LEAST(COALESCE(p_page_size, 20), 100));
  v_offset := (v_page - 1) * v_size;

  SELECT pg_catalog.count(*)::int
  INTO v_total
  FROM public.complaint_duplicate_links dl
  WHERE v_status = 'all' OR dl.status = v_status;

  SELECT COALESCE(jsonb_agg(row_to_json(rows)), '[]'::jsonb)
  INTO v_items
  FROM (
    SELECT
      dl.id,
      dl.complaint_id,
      dl.candidate_complaint_id,
      dl.similarity_score,
      dl.reason,
      dl.method,
      dl.status,
      dl.decided_at,
      dl.created_at,
      c1.complaint_number AS complaint_number,
      c1.title AS complaint_title,
      c1.category AS complaint_category,
      c1.ward AS complaint_ward,
      c1.status::text AS complaint_status,
      c2.complaint_number AS candidate_complaint_number,
      c2.title AS candidate_title,
      c2.ward AS candidate_ward,
      c2.status::text AS candidate_status
    FROM public.complaint_duplicate_links dl
    JOIN public.complaints c1 ON c1.id = dl.complaint_id
    JOIN public.complaints c2 ON c2.id = dl.candidate_complaint_id
    WHERE v_status = 'all' OR dl.status = v_status
    ORDER BY
      CASE WHEN dl.status = 'suspected' THEN 0 ELSE 1 END,
      dl.created_at DESC
    LIMIT v_size OFFSET v_offset
  ) rows;

  RETURN jsonb_build_object(
    'items', v_items,
    'total', v_total,
    'page', v_page,
    'page_size', v_size,
    'total_pages', GREATEST(1, pg_catalog.ceil(v_total::numeric / v_size)::int)
  );
END;
$$;

ALTER FUNCTION public.list_admin_suspected_duplicates(TEXT, INT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.list_admin_suspected_duplicates(TEXT, INT, INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_admin_suspected_duplicates(TEXT, INT, INT) TO authenticated;

CREATE OR REPLACE FUNCTION public.decide_duplicate_link(
  p_link_id UUID,
  p_decision TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID;
  v_row RECORD;
  v_now TIMESTAMPTZ := pg_catalog.now();
BEGIN
  IF NOT (SELECT public.is_admin()) THEN
    RAISE EXCEPTION 'Security Violation: Only municipal administrators can decide duplicate links.'
      USING ERRCODE = '42501';
  END IF;

  v_actor_id := auth.uid();
  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Security Violation: Missing authenticated actor.' USING ERRCODE = '42501';
  END IF;

  IF p_link_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: p_link_id is required.' USING ERRCODE = '22023';
  END IF;

  IF p_decision IS NULL OR p_decision NOT IN ('confirmed_duplicate', 'not_duplicate') THEN
    RAISE EXCEPTION 'Invalid Parameter: p_decision must be confirmed_duplicate or not_duplicate.'
      USING ERRCODE = '22023';
  END IF;

  SELECT *
  INTO v_row
  FROM public.complaint_duplicate_links
  WHERE id = p_link_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Duplicate link % not found.', p_link_id USING ERRCODE = 'P0002';
  END IF;

  IF v_row.status <> 'suspected' THEN
    RAISE EXCEPTION 'Duplicate link has already been reviewed (%).', v_row.status
      USING ERRCODE = 'P0001';
  END IF;

  -- Strictly records the link review; NEVER closes, merges, rejects, or modifies complaints
  UPDATE public.complaint_duplicate_links
  SET status = p_decision,
      decided_by = v_actor_id,
      decided_at = v_now,
      updated_at = v_now
  WHERE id = p_link_id;

  RETURN jsonb_build_object(
    'success', true,
    'link_id', p_link_id,
    'complaint_id', v_row.complaint_id,
    'candidate_complaint_id', v_row.candidate_complaint_id,
    'status', p_decision,
    'decided_at', v_now
  );
END;
$$;

ALTER FUNCTION public.decide_duplicate_link(UUID, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.decide_duplicate_link(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.decide_duplicate_link(UUID, TEXT) TO authenticated;

-- -----------------------------------------------------------------------------
-- 8. Final Privilege & RLS Audit Block
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_relacl aclitem[];
  v_fn RECORD;
BEGIN
  SELECT c.relacl
  INTO v_relacl
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relname = 'complaint_duplicate_links'
    AND c.relrowsecurity = TRUE
    AND c.relforcerowsecurity = TRUE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Audit Failed: RLS and FORCE ROW LEVEL SECURITY must be enabled on public.complaint_duplicate_links.';
  END IF;

  IF (
    v_relacl IS NOT NULL
    AND EXISTS (
      SELECT 1 FROM pg_catalog.aclexplode(v_relacl) a WHERE a.grantee = 0
    )
  )
     OR pg_catalog.has_table_privilege('anon', 'public.complaint_duplicate_links', 'SELECT')
     OR pg_catalog.has_table_privilege('anon', 'public.complaint_duplicate_links', 'INSERT')
     OR pg_catalog.has_table_privilege('authenticated', 'public.complaint_duplicate_links', 'INSERT')
     OR pg_catalog.has_table_privilege('authenticated', 'public.complaint_duplicate_links', 'UPDATE')
     OR pg_catalog.has_table_privilege('authenticated', 'public.complaint_duplicate_links', 'DELETE')
     OR pg_catalog.has_table_privilege('authenticated', 'public.complaint_duplicate_links', 'TRUNCATE')
     OR pg_catalog.has_table_privilege('service_role', 'public.complaint_duplicate_links', 'INSERT')
     OR pg_catalog.has_table_privilege('service_role', 'public.complaint_duplicate_links', 'UPDATE')
     OR pg_catalog.has_table_privilege('service_role', 'public.complaint_duplicate_links', 'DELETE')
     OR pg_catalog.has_table_privilege('service_role', 'public.complaint_duplicate_links', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Audit Failed: Unauthorized privileges detected on public.complaint_duplicate_links.';
  END IF;

  FOR v_fn IN (
    SELECT p.oid, p.proname, p.proacl
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'guard_duplicate_links_update_delete',
        'guard_duplicate_links_truncate',
        'find_duplicate_complaint_candidates',
        'record_duplicate_link'
      )
  ) LOOP
    IF v_fn.proacl IS NULL
       OR EXISTS (
         SELECT 1 FROM pg_catalog.aclexplode(v_fn.proacl) a WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE'
       )
       OR pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE')
       OR pg_catalog.has_function_privilege('authenticated', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Audit Failed: Function public.%() exposes EXECUTE to PUBLIC, anon, or authenticated.', v_fn.proname;
    END IF;
  END LOOP;

  FOR v_fn IN (
    SELECT p.oid, p.proname, p.proacl
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'get_admin_complaint_duplicates',
        'list_admin_suspected_duplicates',
        'decide_duplicate_link'
      )
  ) LOOP
    IF v_fn.proacl IS NULL
       OR EXISTS (
         SELECT 1 FROM pg_catalog.aclexplode(v_fn.proacl) a WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE'
       )
       OR pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Audit Failed: Function public.%() exposes EXECUTE to PUBLIC or anon.', v_fn.proname;
    END IF;
  END LOOP;
END $$;
$install$;
END;
$stage$;

-- Caller-scoped public views
DO $stage$
BEGIN
  IF to_regprocedure('public.get_visible_complaint_history()') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Precondition Checks
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing TEXT;
BEGIN
  IF pg_catalog.current_setting('server_version_num')::int < 150000 THEN
    RAISE EXCEPTION 'Precondition Failed: PostgreSQL 15+ is required for view security_invoker.';
  END IF;

  SELECT pg_catalog.string_agg(req.label, ', ')
  INTO v_missing
  FROM (
    SELECT 'view public.public_officers' AS label WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.views
      WHERE table_schema = 'public' AND table_name = 'public_officers'
    )
    UNION ALL
    SELECT 'view public.public_complaints' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.views
      WHERE table_schema = 'public' AND table_name = 'public_complaints'
    )
    UNION ALL
    SELECT 'view public.public_complaint_history' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.views
      WHERE table_schema = 'public' AND table_name = 'public_complaint_history'
    )
    UNION ALL
    SELECT 'table public.officers' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'officers'
    )
    UNION ALL
    SELECT 'table public.departments' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'departments'
    )
    UNION ALL
    SELECT 'table public.complaints' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaints'
    )
    UNION ALL
    SELECT 'table public.complaint_status_history' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_status_history'
    )
    UNION ALL
    SELECT 'function public.is_admin()' WHERE NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'is_admin' AND p.pronargs = 0
    )
    UNION ALL
    SELECT 'function public.get_current_officer_id()' WHERE NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'get_current_officer_id' AND p.pronargs = 0
    )
  ) req;

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Missing required database object(s): %', v_missing;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Fix View 1: public.public_officers (SECURITY INVOKER + Revoke anon/PUBLIC)
-- -----------------------------------------------------------------------------
ALTER VIEW public.public_officers SET (security_barrier = TRUE, security_invoker = TRUE);

REVOKE ALL ON public.public_officers FROM PUBLIC, anon;
GRANT SELECT ON public.public_officers TO authenticated;

COMMENT ON VIEW public.public_officers IS
  'Security-invoker view over public.officers and public.departments; inherits strict officers RLS (self-officer or admin only).';

-- -----------------------------------------------------------------------------
-- 3. Fix View 2: public.public_complaints (SECURITY INVOKER + Preserve Anon Revoke)
-- -----------------------------------------------------------------------------
ALTER VIEW public.public_complaints SET (security_barrier = TRUE, security_invoker = TRUE);

REVOKE ALL ON public.public_complaints FROM PUBLIC, anon;
GRANT SELECT ON public.public_complaints TO authenticated;

COMMENT ON VIEW public.public_complaints IS
  'Security-invoker view over public.complaints, departments, and officers; inherits strict complaints and officers RLS with zero cross-citizen or unauthorized officer exposure.';

-- -----------------------------------------------------------------------------
-- 4. Fix View 3: public.public_complaint_history
--    Hardened SECURITY DEFINER projection function + SECURITY INVOKER view
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_visible_complaint_history()
RETURNS TABLE (
  id UUID,
  complaint_id UUID,
  status public.complaint_status,
  stage_title TEXT,
  created_at TIMESTAMPTZ,
  public_description TEXT
)
LANGUAGE sql
STABLE
SECURITY DEFINER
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
  WHERE (SELECT auth.uid()) IS NOT NULL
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

ALTER FUNCTION public.get_visible_complaint_history() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_visible_complaint_history() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_visible_complaint_history() TO authenticated;

COMMENT ON FUNCTION public.get_visible_complaint_history() IS
  'Returns strictly sanitized complaint status timeline rows (omitting internal_note, notes, and actor_id) only for the complaint owner, assigned officer, or admin, while keeping base complaint_status_history RLS admin-only.';

CREATE OR REPLACE VIEW public.public_complaint_history
WITH (security_barrier = TRUE, security_invoker = TRUE) AS
  SELECT
    t.id,
    t.complaint_id,
    t.status,
    t.stage_title,
    t.created_at,
    t.public_description
  FROM public.get_visible_complaint_history() t;

ALTER VIEW public.public_complaint_history OWNER TO postgres;
REVOKE ALL ON public.public_complaint_history FROM PUBLIC, anon;
GRANT SELECT ON public.public_complaint_history TO authenticated;

COMMENT ON VIEW public.public_complaint_history IS
  'Security-invoker & security-barrier timeline view backed by get_visible_complaint_history(); preserves Phase 7.4 admin-only isolation on public.complaint_status_history.';

-- -----------------------------------------------------------------------------
-- 5. Post-Migration Security Verification Block
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_view RECORD;
  v_fn RECORD;
  v_relacl aclitem[];
BEGIN
  -- 5.1 Verify all 3 views have security_invoker=true, security_barrier=true, and zero PUBLIC/anon grants
  FOR v_view IN (
    SELECT c.oid, c.relname, c.reloptions, c.relacl
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relkind = 'v'
      AND c.relname IN ('public_officers', 'public_complaints', 'public_complaint_history')
  ) LOOP
    IF v_view.reloptions IS NULL
       OR NOT ('security_invoker=true' = ANY(v_view.reloptions))
       OR NOT ('security_barrier=true' = ANY(v_view.reloptions)) THEN
      RAISE EXCEPTION 'Audit Failed: View public.% must have security_invoker=true and security_barrier=true.', v_view.relname;
    END IF;

    v_relacl := v_view.relacl;
    IF (
      v_relacl IS NOT NULL
      AND EXISTS (
        SELECT 1 FROM pg_catalog.aclexplode(v_relacl) a WHERE a.grantee = 0
      )
    ) OR pg_catalog.has_table_privilege('anon', 'public.' || v_view.relname, 'SELECT') THEN
      RAISE EXCEPTION 'Audit Failed: View public.% must not grant access to PUBLIC or anon.', v_view.relname;
    END IF;
  END LOOP;

  -- 5.2 Verify get_visible_complaint_history() security attributes and ACLs
  SELECT p.oid, p.prosecdef, p.proconfig, p.proacl
  INTO v_fn
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname = 'get_visible_complaint_history'
    AND p.pronargs = 0;

  IF NOT FOUND OR v_fn.prosecdef IS NOT TRUE THEN
    RAISE EXCEPTION 'Audit Failed: public.get_visible_complaint_history() must be SECURITY DEFINER.';
  END IF;

  -- PostgreSQL stores SET search_path = '' in pg_proc.proconfig as 'search_path=""' (or 'search_path=')
  IF v_fn.proconfig IS NULL OR NOT EXISTS (
    SELECT 1
    FROM pg_catalog.unnest(v_fn.proconfig) cfg
    WHERE cfg ~ '^search_path=(|"")$'
  ) THEN
    RAISE EXCEPTION 'Audit Failed: public.get_visible_complaint_history() must fix SET search_path = ''''.';
  END IF;

  IF (
    v_fn.proacl IS NOT NULL
    AND EXISTS (
      SELECT 1 FROM pg_catalog.aclexplode(v_fn.proacl) a
      WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE'
    )
  ) OR pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'Audit Failed: public.get_visible_complaint_history() must not be executable by PUBLIC or anon.';
  END IF;

  -- 5.3 Verify Phase 7.4 base-table RLS policy on complaint_status_history remains strictly intact
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'complaint_status_history'
      AND policyname = 'History with internal notes readable by admin only'
  ) THEN
    RAISE EXCEPTION 'Audit Failed: Expected admin-only RLS policy on public.complaint_status_history is missing.';
  END IF;
END $$;
$install$;
END;
$stage$;

-- Duplicate candidate distance calculation
CREATE OR REPLACE FUNCTION public.find_duplicate_complaint_candidates(
  p_complaint_id UUID,
  p_radius_meters DOUBLE PRECISION DEFAULT 250,
  p_window_days INT DEFAULT 14,
  p_limit INT DEFAULT 5
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_target RECORD;
  v_radius DOUBLE PRECISION;
  v_days INT;
  v_cap INT;
  v_candidates JSONB;
BEGIN
  IF p_complaint_id IS NULL THEN
    RETURN NULL;
  END IF;

  v_radius := GREATEST(1.0, LEAST(COALESCE(p_radius_meters, 250.0), 50000.0));
  v_days := GREATEST(1, LEAST(COALESCE(p_window_days, 14), 365));
  v_cap := GREATEST(1, LEAST(COALESCE(p_limit, 5), 10));

  -- Strictly omit citizen_id, street location, name, phone, and email
  SELECT id, complaint_number, category, title, description, ward, latitude, longitude, status::text AS status, created_at
  INTO v_target
  FROM public.complaints
  WHERE id = p_complaint_id;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  IF v_target.latitude IS NULL OR v_target.longitude IS NULL THEN
    RETURN jsonb_build_object(
      'target', jsonb_build_object(
        'id', v_target.id,
        'complaint_number', v_target.complaint_number,
        'category', v_target.category,
        'title', v_target.title,
        'description', v_target.description,
        'ward', v_target.ward,
        'status', v_target.status,
        'has_coordinates', false,
        'created_at', v_target.created_at
      ),
      'candidates', '[]'::jsonb
    );
  END IF;

  SELECT COALESCE(jsonb_agg(row_to_json(cand)), '[]'::jsonb)
  INTO v_candidates
  FROM (
    SELECT
      c.id,
      c.complaint_number,
      c.category,
      c.title,
      c.description,
      c.ward,
      c.status::text AS status,
      c.created_at,
      dist.distance_meters
    FROM public.complaints c
    CROSS JOIN LATERAL (
      SELECT (
        2.0 * 6371000.0 * pg_catalog.asin(
          pg_catalog.sqrt(
            -- FIX: use bare LEAST (SQL keyword), not schema-qualified form (not a function)
            LEAST(
              1.0::double precision,
              pg_catalog.power(pg_catalog.sin(pg_catalog.radians(c.latitude - v_target.latitude) / 2.0), 2)
              + pg_catalog.cos(pg_catalog.radians(v_target.latitude))
              * pg_catalog.cos(pg_catalog.radians(c.latitude))
              * pg_catalog.power(pg_catalog.sin(pg_catalog.radians(c.longitude - v_target.longitude) / 2.0), 2)
            )
          )
        )
      ) AS distance_meters
    ) dist
    WHERE c.id <> v_target.id
      AND c.category = v_target.category
      AND c.status IN (
        'submitted'::public.complaint_status,
        'under_review'::public.complaint_status,
        'in_progress'::public.complaint_status
      )
      AND c.latitude IS NOT NULL
      AND c.longitude IS NOT NULL
      AND c.created_at >= (v_target.created_at - pg_catalog.make_interval(days => v_days))
      AND c.created_at <= (v_target.created_at + INTERVAL '5 minutes')
      AND dist.distance_meters <= v_radius
      AND NOT EXISTS (
        SELECT 1
        FROM public.complaint_duplicate_links dl
        WHERE (
          LEAST(dl.complaint_id, dl.candidate_complaint_id) = LEAST(v_target.id, c.id)
          AND GREATEST(dl.complaint_id, dl.candidate_complaint_id) = GREATEST(v_target.id, c.id)
          AND dl.status IN ('confirmed_duplicate', 'not_duplicate')
        )
      )
    ORDER BY dist.distance_meters ASC, c.created_at DESC
    LIMIT v_cap
  ) cand;

  RETURN jsonb_build_object(
    'target', jsonb_build_object(
      'id', v_target.id,
      'complaint_number', v_target.complaint_number,
      'category', v_target.category,
      'title', v_target.title,
      'description', v_target.description,
      'ward', v_target.ward,
      'status', v_target.status,
      'has_coordinates', true,
      'created_at', v_target.created_at
    ),
    'candidates', v_candidates
  );
END;
$$;

-- Re-assert ownership and grants (idempotent, matches 20261204)
ALTER FUNCTION public.find_duplicate_complaint_candidates(UUID, DOUBLE PRECISION, INT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.find_duplicate_complaint_candidates(UUID, DOUBLE PRECISION, INT, INT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.find_duplicate_complaint_candidates(UUID, DOUBLE PRECISION, INT, INT) TO service_role;

-- Verify the function compiles and is callable by service_role
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'find_duplicate_complaint_candidates'
  ) THEN
    RAISE EXCEPTION 'Audit Failed: public.find_duplicate_complaint_candidates does not exist after migration.';
  END IF;

  IF NOT pg_catalog.has_function_privilege(
    'service_role',
    'public.find_duplicate_complaint_candidates(UUID, DOUBLE PRECISION, INT, INT)',
    'EXECUTE'
  ) THEN
    RAISE EXCEPTION 'Audit Failed: service_role lacks EXECUTE on public.find_duplicate_complaint_candidates.';
  END IF;
END $$;

-- Department routing
DO $stage$
BEGIN
  IF to_regclass('public.department_assignment_events') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Preconditions Check (fail fast if prior dependencies missing)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing TEXT;
BEGIN
  SELECT string_agg(req, ', ')
  INTO v_missing
  FROM (
    SELECT 'table public.complaints' AS req WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'complaints'
    )
    UNION ALL
    SELECT 'table public.departments' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'departments'
    )
    UNION ALL
    SELECT 'table public.complaint_assignment_audit' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'complaint_assignment_audit'
    )
    UNION ALL
    SELECT 'table public.ai_decisions' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'ai_decisions'
    )
    UNION ALL
    SELECT 'function public.is_admin()' WHERE NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'is_admin'
    )
  ) checks;

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed for Phase 9.2: missing %', v_missing;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Category -> Department Mappings (Ward-Aware, Admin-Activated)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.category_department_mappings (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  category VARCHAR(50) NOT NULL CHECK (
    category IN ('potholes', 'garbage', 'streetlights', 'water_leakage', 'drainage', 'public_infrastructure')
  ),
  ward VARCHAR(100) NULL CHECK (
    ward IS NULL OR pg_catalog.char_length(pg_catalog.btrim(ward)) BETWEEN 1 AND 100
  ),
  department_id UUID NOT NULL REFERENCES public.departments(id) ON DELETE RESTRICT,
  is_active BOOLEAN NOT NULL DEFAULT FALSE,
  updated_by UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

COMMENT ON TABLE public.category_department_mappings IS
  'Admin-managed category (and optional ward) to department routing mappings. Rows default to is_active = FALSE until verified by an administrator.';

-- Prevent duplicate (category, ward, department_id) rows while allowing detection of
-- multiple distinct active departments mapped to the same (category, ward) -> ambiguous_mapping.
CREATE UNIQUE INDEX IF NOT EXISTS uidx_cat_dept_map_pair
  ON public.category_department_mappings (category, COALESCE(ward, ''), department_id);

CREATE INDEX IF NOT EXISTS idx_cat_dept_map_lookup
  ON public.category_department_mappings (category, is_active, ward);

ALTER TABLE public.category_department_mappings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.category_department_mappings FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.category_department_mappings FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.category_department_mappings TO authenticated;

DROP POLICY IF EXISTS "Admins can view category department mappings" ON public.category_department_mappings;
CREATE POLICY "Admins can view category department mappings"
  ON public.category_department_mappings
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));

-- Seed conservative inactive placeholders for known seeded department codes.
-- Admins must explicitly verify and activate mappings before active routing can use them.
INSERT INTO public.category_department_mappings (category, ward, department_id, is_active)
SELECT seed.category, NULL, d.id, FALSE
FROM (
  VALUES
    ('potholes', 'roads_infrastructure'),
    ('garbage', 'solid_waste'),
    ('streetlights', 'electrical_lighting'),
    ('water_leakage', 'water_sewerage'),
    ('drainage', 'stormwater_drainage'),
    ('public_infrastructure', 'pwd_infrastructure')
) AS seed(category, dept_code)
JOIN public.departments d ON d.code = seed.dept_code
ON CONFLICT DO NOTHING;

-- -----------------------------------------------------------------------------
-- 3. Per-Category / Per-Ward Accuracy Metrics (Ground-Truth Evaluated)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.ai_category_accuracy_metrics (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  category VARCHAR(50) NOT NULL CHECK (
    category IN ('potholes', 'garbage', 'streetlights', 'water_leakage', 'drainage', 'public_infrastructure')
  ),
  ward VARCHAR(100) NULL CHECK (
    ward IS NULL OR pg_catalog.char_length(pg_catalog.btrim(ward)) BETWEEN 1 AND 100
  ),
  model_name TEXT NOT NULL CHECK (
    pg_catalog.char_length(pg_catalog.btrim(model_name)) BETWEEN 1 AND 100
  ),
  prompt_version TEXT NOT NULL CHECK (
    pg_catalog.char_length(pg_catalog.btrim(prompt_version)) BETWEEN 1 AND 64
  ),
  sample_size INT NOT NULL CHECK (sample_size >= 0),
  correct_count INT NOT NULL CHECK (correct_count >= 0 AND correct_count <= sample_size),
  accuracy DOUBLE PRECISION NOT NULL CHECK (
    accuracy >= 0.0
    AND accuracy <= 1.0
    AND accuracy <> 'NaN'::double precision
    AND accuracy <> 'Infinity'::double precision
    AND accuracy <> '-Infinity'::double precision
  ),
  measured_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

COMMENT ON TABLE public.ai_category_accuracy_metrics IS
  'Per-category (and per-ward when ward IS NOT NULL) accuracy metrics for Phase 9.1 suggestions evaluated against human-assigned departments.';

CREATE UNIQUE INDEX IF NOT EXISTS uidx_ai_cat_acc_metrics_key
  ON public.ai_category_accuracy_metrics (category, COALESCE(ward, ''), model_name, prompt_version);

CREATE INDEX IF NOT EXISTS idx_ai_cat_acc_metrics_lookup
  ON public.ai_category_accuracy_metrics (category, model_name, prompt_version, measured_at DESC);

ALTER TABLE public.ai_category_accuracy_metrics ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ai_category_accuracy_metrics FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.ai_category_accuracy_metrics FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.ai_category_accuracy_metrics TO authenticated;

DROP POLICY IF EXISTS "Admins can view AI category accuracy metrics" ON public.ai_category_accuracy_metrics;
CREATE POLICY "Admins can view AI category accuracy metrics"
  ON public.ai_category_accuracy_metrics
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));

-- -----------------------------------------------------------------------------
-- 4. Immutable Department Assignment Events (AI + Staff + Override Tracking)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.department_assignment_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  actor_type TEXT NOT NULL CHECK (actor_type IN ('system_ai', 'staff')),
  actor_id UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  ai_decision_id UUID NULL REFERENCES public.ai_decisions(id) ON DELETE RESTRICT,
  prev_department_id UUID NULL REFERENCES public.departments(id) ON DELETE RESTRICT,
  new_department_id UUID NULL REFERENCES public.departments(id) ON DELETE RESTRICT,
  suggested_department_id UUID NULL REFERENCES public.departments(id) ON DELETE RESTRICT,
  model_name TEXT NULL,
  prompt_version TEXT NULL,
  confidence DOUBLE PRECISION NULL,
  mode TEXT NULL CHECK (mode IS NULL OR mode IN ('off', 'shadow', 'active')),
  gate_snapshot JSONB NULL,
  applied BOOLEAN NOT NULL DEFAULT FALSE,
  is_ai_override BOOLEAN NOT NULL DEFAULT FALSE,
  reason_code TEXT NULL CHECK (
    reason_code IS NULL OR pg_catalog.char_length(pg_catalog.btrim(reason_code)) BETWEEN 1 AND 64
  ),
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT chk_dept_assign_event_actor CHECK (
    (actor_type = 'system_ai' AND actor_id IS NULL)
    OR (actor_type = 'staff' AND is_ai_override IN (TRUE, FALSE))
  )
);

COMMENT ON TABLE public.department_assignment_events IS
  'Immutable audit log of AI department routing evaluations/assignments and staff assignments/overrides.';

-- Idempotency: at most one system_ai event per ai_decision_id; staff events unrestricted.
CREATE UNIQUE INDEX IF NOT EXISTS uidx_dept_assign_events_system_ai_decision
  ON public.department_assignment_events (ai_decision_id)
  WHERE actor_type = 'system_ai' AND ai_decision_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_dept_assign_events_complaint
  ON public.department_assignment_events (complaint_id, created_at DESC);

CREATE OR REPLACE FUNCTION public.guard_immutable_dept_assign_events()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Department assignment events are strictly immutable.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_dept_assign_events() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_dept_assign_events() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_immutable_dept_assign_events ON public.department_assignment_events;
CREATE TRIGGER trg_guard_immutable_dept_assign_events
  BEFORE UPDATE OR DELETE ON public.department_assignment_events
  FOR EACH ROW EXECUTE FUNCTION public.guard_immutable_dept_assign_events();

DROP TRIGGER IF EXISTS trg_guard_immutable_dept_assign_events_truncate ON public.department_assignment_events;
CREATE TRIGGER trg_guard_immutable_dept_assign_events_truncate
  BEFORE TRUNCATE ON public.department_assignment_events
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_immutable_dept_assign_events();

ALTER TABLE public.department_assignment_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.department_assignment_events FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.department_assignment_events FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.department_assignment_events TO authenticated;

DROP POLICY IF EXISTS "Admins can view department assignment events" ON public.department_assignment_events;
CREATE POLICY "Admins can view department assignment events"
  ON public.department_assignment_events
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));

-- -----------------------------------------------------------------------------
-- 5. Additive Manual Triage Queue (Every Non-Assign Fallback Recorded)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.complaint_department_triage_queue (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL UNIQUE REFERENCES public.complaints(id) ON DELETE RESTRICT,
  ai_decision_id UUID NULL REFERENCES public.ai_decisions(id) ON DELETE RESTRICT,
  reason_code TEXT NOT NULL CHECK (
    reason_code IN (
      'shadow_mode',
      'ai_pending',
      'no_suggestion',
      'low_confidence',
      'insufficient_samples',
      'low_accuracy',
      'stale_metrics',
      'ambiguous_mapping',
      'unmapped',
      'inactive_department',
      'already_assigned',
      'terminal_status',
      'error'
    )
  ),
  mode TEXT NOT NULL CHECK (mode IN ('off', 'shadow', 'active')),
  suggested_department_id UUID NULL REFERENCES public.departments(id) ON DELETE RESTRICT,
  gate_snapshot JSONB NULL,
  resolved_at TIMESTAMPTZ NULL,
  resolved_by UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

COMMENT ON TABLE public.complaint_department_triage_queue IS
  'Additive manual triage queue records with explicit fallback reason codes for complaints not auto-assigned by Phase 9.2.';

CREATE INDEX IF NOT EXISTS idx_dept_triage_queue_open
  ON public.complaint_department_triage_queue (resolved_at, created_at DESC);

ALTER TABLE public.complaint_department_triage_queue ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaint_department_triage_queue FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.complaint_department_triage_queue FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.complaint_department_triage_queue TO authenticated;

DROP POLICY IF EXISTS "Admins can view department triage queue" ON public.complaint_department_triage_queue;
CREATE POLICY "Admins can view department triage queue"
  ON public.complaint_department_triage_queue
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));

-- -----------------------------------------------------------------------------
-- 6. Additive Staff Assignment & AI Override Trigger on public.complaints
-- Wrapped in EXCEPTION WHEN OTHERS so it can NEVER break assign_complaint_admin.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.phase9_2_track_staff_department_change()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_tag TEXT;
  v_actor_id UUID;
  v_is_override BOOLEAN := FALSE;
  v_ai_decision_id UUID := NULL;
BEGIN
  IF pg_catalog.current_setting('reportly.dept_assign_actor', true) = 'system_ai' THEN
    RETURN NEW;
  END IF;

  IF OLD.department_id IS NOT DISTINCT FROM NEW.department_id THEN
    RETURN NEW;
  END IF;

  v_actor_id := auth.uid();

  BEGIN
    -- An assignment is an AI override ONLY if the prior department_id was set by system_ai
    -- with no intervening staff department assignment on this complaint.
    IF OLD.department_id IS NOT NULL THEN
      SELECT e.ai_decision_id
      INTO v_ai_decision_id
      FROM public.department_assignment_events e
      WHERE e.complaint_id = NEW.id
        AND e.actor_type = 'system_ai'
        AND e.applied = TRUE
        AND e.new_department_id = OLD.department_id
        AND NOT EXISTS (
          SELECT 1
          FROM public.department_assignment_events s
          WHERE s.complaint_id = NEW.id
            AND s.actor_type = 'staff'
            AND s.created_at >= e.created_at
        )
      ORDER BY e.created_at DESC
      LIMIT 1;

      IF FOUND THEN
        v_is_override := TRUE;
      END IF;
    END IF;

    INSERT INTO public.department_assignment_events (
      complaint_id,
      actor_type,
      actor_id,
      ai_decision_id,
      prev_department_id,
      new_department_id,
      applied,
      is_ai_override,
      reason_code,
      created_at
    ) VALUES (
      NEW.id,
      'staff',
      v_actor_id,
      v_ai_decision_id,
      OLD.department_id,
      NEW.department_id,
      TRUE,
      v_is_override,
      CASE WHEN v_is_override THEN 'staff_override' ELSE 'staff_manual_assign' END,
      pg_catalog.now()
    );

    -- Close any open manual triage queue row when staff resolves the department assignment
    IF NEW.department_id IS NOT NULL THEN
      UPDATE public.complaint_department_triage_queue
      SET resolved_at = pg_catalog.now(),
          resolved_by = v_actor_id,
          updated_at = pg_catalog.now()
      WHERE complaint_id = NEW.id
        AND resolved_at IS NULL;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    -- Safety guard: never allow telemetry/audit failures to break assign_complaint_admin
    RETURN NEW;
  END;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.phase9_2_track_staff_department_change() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.phase9_2_track_staff_department_change() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_phase9_2_track_staff_department_change ON public.complaints;
CREATE TRIGGER trg_phase9_2_track_staff_department_change
  AFTER UPDATE OF department_id ON public.complaints
  FOR EACH ROW EXECUTE FUNCTION public.phase9_2_track_staff_department_change();

-- -----------------------------------------------------------------------------
-- 7. Accuracy Metric Computation RPC (Ground-Truth Department Formula)
--
-- EXACT FORMULA DOCUMENTED:
--   For each complaint c, take AT MOST ONE Phase 9.1 AI suggestion:
--   the latest completed decision (DISTINCT ON complaint_id ordered by
--   COALESCE(completed_at, created_at) DESC, created_at DESC, id DESC) where
--   feature = 'category_priority_suggestion', status = 'completed', and
--   suggested_category IS NOT NULL.
--     1) Human ground truth exists ONLY when:
--        - c.department_id IS NOT NULL, AND
--        - A human staff member recorded a department assignment matching
--          c.department_id via EITHER:
--          (a) public.complaint_assignment_audit (new_department_id = c.department_id), OR
--          (b) public.department_assignment_events (actor_type = 'staff' AND
--              new_department_id = c.department_id), AND
--        - Explicitly EXCLUDE complaints whose current c.department_id was set
--          by actor_type = 'system_ai' (applied = TRUE) with NO subsequent
--          'staff' assignment event or complaint_assignment_audit row at or
--          after that AI assignment.
--        Category review alone (ai_decisions.admin_decision) NEVER counts as
--        department ground truth so the AI never validates its own predictions.
--     2) Predicted department pred_dept_id(d.suggested_category, c.ward) is resolved
--        from active, unambiguous rows in public.category_department_mappings:
--        - If exactly 1 active ward mapping exists for (suggested_category, c.ward),
--          use that department_id (if >1 ward mappings, NULL / incorrect).
--        - Else if exactly 1 active citywide mapping exists for (suggested_category, NULL),
--          use that department_id (if >1 citywide mappings, NULL / incorrect).
--        - Also require target department.is_active = TRUE.
--     3) Sample correctness:
--        is_correct = (pred_dept_id IS NOT NULL AND pred_dept_id = c.department_id)
--     4) Aggregations computed separately per (category, model_name, prompt_version):
--        - Ward-scoped rows (ward = c.ward):
--            sample_size   = COUNT(*) in that ward
--            correct_count = COUNT(*) FILTER (WHERE is_correct) in that ward
--            accuracy      = correct_count::double precision / sample_size::double precision
--        - Citywide rows (ward = NULL):
--            sample_size   = COUNT(*) across all wards
--            correct_count = COUNT(*) FILTER (WHERE is_correct) across all wards
--            accuracy      = correct_count::double precision / sample_size::double precision
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.refresh_ai_category_accuracy_metrics()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_rows_upserted INT := 0;
  v_ward_rows INT := 0;
  v_city_rows INT := 0;
BEGIN
  -- Ward-level metrics (strictly evaluated from validated samples within each ward)
  WITH latest_completed_ai AS (
    SELECT DISTINCT ON (d.complaint_id)
      d.complaint_id,
      d.suggested_category,
      d.model_name,
      d.prompt_version
    FROM public.ai_decisions d
    WHERE d.feature = 'category_priority_suggestion'
      AND d.status = 'completed'
      AND d.suggested_category IS NOT NULL
    ORDER BY
      d.complaint_id,
      COALESCE(d.completed_at, d.created_at) DESC,
      d.created_at DESC,
      d.id DESC
  ),
  validated_samples AS (
    SELECT
      d.suggested_category AS category,
      c.ward AS ward,
      d.model_name,
      d.prompt_version,
      c.department_id AS human_dept_id,
      (
        CASE
          WHEN (
            SELECT pg_catalog.count(*)
            FROM public.category_department_mappings mw
            JOIN public.departments dw ON dw.id = mw.department_id
            WHERE mw.category = d.suggested_category
              AND mw.ward = c.ward
              AND mw.is_active = TRUE
              AND dw.is_active = TRUE
          ) = 1 THEN (
            SELECT mw.department_id
            FROM public.category_department_mappings mw
            JOIN public.departments dw ON dw.id = mw.department_id
            WHERE mw.category = d.suggested_category
              AND mw.ward = c.ward
              AND mw.is_active = TRUE
              AND dw.is_active = TRUE
            LIMIT 1
          )
          WHEN (
            SELECT pg_catalog.count(*)
            FROM public.category_department_mappings mw_any
            WHERE mw_any.category = d.suggested_category
              AND mw_any.ward = c.ward
              AND mw_any.is_active = TRUE
          ) > 1 THEN NULL
          WHEN (
            SELECT pg_catalog.count(*)
            FROM public.category_department_mappings mg
            JOIN public.departments dg ON dg.id = mg.department_id
            WHERE mg.category = d.suggested_category
              AND mg.ward IS NULL
              AND mg.is_active = TRUE
              AND dg.is_active = TRUE
          ) = 1 THEN (
            SELECT mg.department_id
            FROM public.category_department_mappings mg
            JOIN public.departments dg ON dg.id = mg.department_id
            WHERE mg.category = d.suggested_category
              AND mg.ward IS NULL
              AND mg.is_active = TRUE
              AND dg.is_active = TRUE
            LIMIT 1
          )
          ELSE NULL
        END
      ) AS pred_dept_id
    FROM latest_completed_ai d
    JOIN public.complaints c ON c.id = d.complaint_id
    WHERE c.department_id IS NOT NULL
      AND (
        EXISTS (
          SELECT 1 FROM public.complaint_assignment_audit a
          WHERE a.complaint_id = c.id
            AND a.new_department_id = c.department_id
        )
        OR EXISTS (
          SELECT 1 FROM public.department_assignment_events ev
          WHERE ev.complaint_id = c.id
            AND ev.actor_type = 'staff'
            AND ev.new_department_id = c.department_id
        )
      )
      AND NOT EXISTS (
        SELECT 1
        FROM public.department_assignment_events ai_ev
        WHERE ai_ev.complaint_id = c.id
          AND ai_ev.actor_type = 'system_ai'
          AND ai_ev.applied = TRUE
          AND ai_ev.new_department_id = c.department_id
          AND NOT EXISTS (
            SELECT 1
            FROM public.department_assignment_events st_ev
            WHERE st_ev.complaint_id = c.id
              AND st_ev.actor_type = 'staff'
              AND st_ev.created_at >= ai_ev.created_at
          )
          AND NOT EXISTS (
            SELECT 1
            FROM public.complaint_assignment_audit st_aud
            WHERE st_aud.complaint_id = c.id
              AND st_aud.new_department_id = c.department_id
              AND st_aud.created_at >= ai_ev.created_at
          )
      )
  ),
  ward_agg AS (
    SELECT
      category,
      ward,
      model_name,
      prompt_version,
      pg_catalog.count(*)::int AS sample_size,
      pg_catalog.count(*) FILTER (WHERE pred_dept_id IS NOT NULL AND pred_dept_id = human_dept_id)::int AS correct_count
    FROM validated_samples
    WHERE ward IS NOT NULL
    GROUP BY category, ward, model_name, prompt_version
  )
  INSERT INTO public.ai_category_accuracy_metrics (
    category, ward, model_name, prompt_version, sample_size, correct_count, accuracy, measured_at, created_at, updated_at
  )
  SELECT
    category,
    ward,
    model_name,
    prompt_version,
    sample_size,
    correct_count,
    CASE WHEN sample_size > 0 THEN correct_count::double precision / sample_size::double precision ELSE 0.0 END,
    v_now,
    v_now,
    v_now
  FROM ward_agg
  ON CONFLICT (category, COALESCE(ward, ''), model_name, prompt_version)
  DO UPDATE SET
    sample_size = EXCLUDED.sample_size,
    correct_count = EXCLUDED.correct_count,
    accuracy = EXCLUDED.accuracy,
    measured_at = EXCLUDED.measured_at,
    updated_at = EXCLUDED.updated_at;

  GET DIAGNOSTICS v_ward_rows = ROW_COUNT;

  -- Citywide metrics (ward IS NULL)
  WITH latest_completed_ai AS (
    SELECT DISTINCT ON (d.complaint_id)
      d.complaint_id,
      d.suggested_category,
      d.model_name,
      d.prompt_version
    FROM public.ai_decisions d
    WHERE d.feature = 'category_priority_suggestion'
      AND d.status = 'completed'
      AND d.suggested_category IS NOT NULL
    ORDER BY
      d.complaint_id,
      COALESCE(d.completed_at, d.created_at) DESC,
      d.created_at DESC,
      d.id DESC
  ),
  validated_samples AS (
    SELECT
      d.suggested_category AS category,
      d.model_name,
      d.prompt_version,
      c.department_id AS human_dept_id,
      (
        CASE
          WHEN (
            SELECT pg_catalog.count(*)
            FROM public.category_department_mappings mw
            JOIN public.departments dw ON dw.id = mw.department_id
            WHERE mw.category = d.suggested_category
              AND mw.ward = c.ward
              AND mw.is_active = TRUE
              AND dw.is_active = TRUE
          ) = 1 THEN (
            SELECT mw.department_id
            FROM public.category_department_mappings mw
            JOIN public.departments dw ON dw.id = mw.department_id
            WHERE mw.category = d.suggested_category
              AND mw.ward = c.ward
              AND mw.is_active = TRUE
              AND dw.is_active = TRUE
            LIMIT 1
          )
          WHEN (
            SELECT pg_catalog.count(*)
            FROM public.category_department_mappings mw_any
            WHERE mw_any.category = d.suggested_category
              AND mw_any.ward = c.ward
              AND mw_any.is_active = TRUE
          ) > 1 THEN NULL
          WHEN (
            SELECT pg_catalog.count(*)
            FROM public.category_department_mappings mg
            JOIN public.departments dg ON dg.id = mg.department_id
            WHERE mg.category = d.suggested_category
              AND mg.ward IS NULL
              AND mg.is_active = TRUE
              AND dg.is_active = TRUE
          ) = 1 THEN (
            SELECT mg.department_id
            FROM public.category_department_mappings mg
            JOIN public.departments dg ON dg.id = mg.department_id
            WHERE mg.category = d.suggested_category
              AND mg.ward IS NULL
              AND mg.is_active = TRUE
              AND dg.is_active = TRUE
            LIMIT 1
          )
          ELSE NULL
        END
      ) AS pred_dept_id
    FROM latest_completed_ai d
    JOIN public.complaints c ON c.id = d.complaint_id
    WHERE c.department_id IS NOT NULL
      AND (
        EXISTS (
          SELECT 1 FROM public.complaint_assignment_audit a
          WHERE a.complaint_id = c.id
            AND a.new_department_id = c.department_id
        )
        OR EXISTS (
          SELECT 1 FROM public.department_assignment_events ev
          WHERE ev.complaint_id = c.id
            AND ev.actor_type = 'staff'
            AND ev.new_department_id = c.department_id
        )
      )
      AND NOT EXISTS (
        SELECT 1
        FROM public.department_assignment_events ai_ev
        WHERE ai_ev.complaint_id = c.id
          AND ai_ev.actor_type = 'system_ai'
          AND ai_ev.applied = TRUE
          AND ai_ev.new_department_id = c.department_id
          AND NOT EXISTS (
            SELECT 1
            FROM public.department_assignment_events st_ev
            WHERE st_ev.complaint_id = c.id
              AND st_ev.actor_type = 'staff'
              AND st_ev.created_at >= ai_ev.created_at
          )
          AND NOT EXISTS (
            SELECT 1
            FROM public.complaint_assignment_audit st_aud
            WHERE st_aud.complaint_id = c.id
              AND st_aud.new_department_id = c.department_id
              AND st_aud.created_at >= ai_ev.created_at
          )
      )
  ),
  city_agg AS (
    SELECT
      category,
      model_name,
      prompt_version,
      pg_catalog.count(*)::int AS sample_size,
      pg_catalog.count(*) FILTER (WHERE pred_dept_id IS NOT NULL AND pred_dept_id = human_dept_id)::int AS correct_count
    FROM validated_samples
    GROUP BY category, model_name, prompt_version
  )
  INSERT INTO public.ai_category_accuracy_metrics (
    category, ward, model_name, prompt_version, sample_size, correct_count, accuracy, measured_at, created_at, updated_at
  )
  SELECT
    category,
    NULL,
    model_name,
    prompt_version,
    sample_size,
    correct_count,
    CASE WHEN sample_size > 0 THEN correct_count::double precision / sample_size::double precision ELSE 0.0 END,
    v_now,
    v_now,
    v_now
  FROM city_agg
  ON CONFLICT (category, COALESCE(ward, ''), model_name, prompt_version)
  DO UPDATE SET
    sample_size = EXCLUDED.sample_size,
    correct_count = EXCLUDED.correct_count,
    accuracy = EXCLUDED.accuracy,
    measured_at = EXCLUDED.measured_at,
    updated_at = EXCLUDED.updated_at;

  GET DIAGNOSTICS v_city_rows = ROW_COUNT;
  v_rows_upserted := v_ward_rows + v_city_rows;

  RETURN jsonb_build_object(
    'success', true,
    'ward_metrics_updated', v_ward_rows,
    'citywide_metrics_updated', v_city_rows,
    'total_updated', v_rows_upserted,
    'measured_at', v_now
  );
END;
$$;

ALTER FUNCTION public.refresh_ai_category_accuracy_metrics() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.refresh_ai_category_accuracy_metrics() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_ai_category_accuracy_metrics() TO service_role;

-- -----------------------------------------------------------------------------
-- 8. Core Phase 9.2 Evaluation & Atomic Department Assignment RPC (service_role)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.evaluate_and_assign_department_ai(
  p_complaint_id UUID,
  p_mode TEXT DEFAULT 'shadow',
  p_min_samples INT DEFAULT 50,
  p_min_accuracy DOUBLE PRECISION DEFAULT 0.95,
  p_metrics_max_age_days INT DEFAULT 14,
  p_min_confidence DOUBLE PRECISION DEFAULT 0.85
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_mode TEXT;
  v_min_samples INT;
  v_min_acc DOUBLE PRECISION;
  v_max_age_days INT;
  v_min_conf DOUBLE PRECISION;
  v_comp RECORD;
  v_ai RECORD;
  v_ward_active_count INT := 0;
  v_global_active_count INT := 0;
  v_ward_inactive_count INT := 0;
  v_global_inactive_count INT := 0;
  v_mapping_scope TEXT := NULL;
  v_target_dept_id UUID := NULL;
  v_dept_active BOOLEAN := NULL;
  v_metric RECORD;
  v_has_metric BOOLEAN := FALSE;
  v_reason_code TEXT := NULL;
  v_all_gates_passed BOOLEAN := FALSE;
  v_applied BOOLEAN := FALSE;
  v_rows_updated INT := 0;
  v_gate_snapshot JSONB;
BEGIN
  IF p_complaint_id IS NULL THEN
    RETURN jsonb_build_object('outcome', 'invalid_complaint_id');
  END IF;

  v_mode := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_mode, 'shadow')));
  IF v_mode NOT IN ('off', 'shadow', 'active') THEN
    v_mode := 'shadow';
  END IF;

  IF v_mode = 'off' THEN
    RETURN jsonb_build_object('mode', 'off', 'skipped', true, 'applied', false);
  END IF;

  v_min_samples := GREATEST(1, COALESCE(p_min_samples, 50));
  v_min_acc := GREATEST(0.0::double precision, LEAST(1.0::double precision, COALESCE(p_min_accuracy, 0.95::double precision)));
  v_max_age_days := GREATEST(1, COALESCE(p_metrics_max_age_days, 14));
  v_min_conf := GREATEST(0.0::double precision, LEAST(1.0::double precision, COALESCE(p_min_confidence, 0.85::double precision)));

  -- Lock complaint row (Amendment 7)
  SELECT id, category, ward, status, department_id, assigned_officer_id, updated_at
  INTO v_comp
  FROM public.complaints
  WHERE id = p_complaint_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('found', false, 'applied', false);
  END IF;

  -- Fetch latest Phase 9.1 decision
  SELECT id, status, suggested_category, confidence, model_name, prompt_version, created_at, completed_at
  INTO v_ai
  FROM public.ai_decisions
  WHERE complaint_id = p_complaint_id
    AND feature = 'category_priority_suggestion'
  ORDER BY created_at DESC
  LIMIT 1;

  -- Amendment 5: Pending / Failed / Absent 9.1 suggestion -> triage queue
  IF NOT FOUND OR v_ai.status = 'failed' THEN
    INSERT INTO public.complaint_department_triage_queue (
      complaint_id, ai_decision_id, reason_code, mode, gate_snapshot, created_at, updated_at
    ) VALUES (
      p_complaint_id,
      CASE WHEN FOUND THEN v_ai.id ELSE NULL END,
      'no_suggestion',
      v_mode,
      jsonb_build_object('reason', 'no_suggestion', 'mode', v_mode),
      v_now,
      v_now
    )
    ON CONFLICT (complaint_id) DO UPDATE SET
      ai_decision_id = EXCLUDED.ai_decision_id,
      reason_code = CASE WHEN public.complaint_department_triage_queue.resolved_at IS NULL THEN EXCLUDED.reason_code ELSE public.complaint_department_triage_queue.reason_code END,
      mode = EXCLUDED.mode,
      gate_snapshot = EXCLUDED.gate_snapshot,
      updated_at = v_now;

    IF FOUND AND v_ai.id IS NOT NULL THEN
      INSERT INTO public.department_assignment_events (
        complaint_id, actor_type, ai_decision_id, model_name, prompt_version, mode, gate_snapshot, applied, reason_code, created_at
      ) VALUES (
        p_complaint_id, 'system_ai', v_ai.id, v_ai.model_name, v_ai.prompt_version, v_mode,
        jsonb_build_object('reason', 'no_suggestion'), FALSE, 'no_suggestion', v_now
      )
      ON CONFLICT (ai_decision_id) WHERE actor_type = 'system_ai' AND ai_decision_id IS NOT NULL DO NOTHING;
    END IF;

    RETURN jsonb_build_object('mode', v_mode, 'reason_code', 'no_suggestion', 'applied', false);
  END IF;

  IF v_ai.status = 'pending' THEN
    -- Record ai_pending in triage queue WITHOUT consuming the (ai_decision_id) system_ai slot
    INSERT INTO public.complaint_department_triage_queue (
      complaint_id, ai_decision_id, reason_code, mode, gate_snapshot, created_at, updated_at
    ) VALUES (
      p_complaint_id,
      v_ai.id,
      'ai_pending',
      v_mode,
      jsonb_build_object('reason', 'ai_pending', 'mode', v_mode),
      v_now,
      v_now
    )
    ON CONFLICT (complaint_id) DO UPDATE SET
      ai_decision_id = EXCLUDED.ai_decision_id,
      reason_code = CASE WHEN public.complaint_department_triage_queue.resolved_at IS NULL THEN 'ai_pending' ELSE public.complaint_department_triage_queue.reason_code END,
      mode = EXCLUDED.mode,
      gate_snapshot = EXCLUDED.gate_snapshot,
      updated_at = v_now;

    RETURN jsonb_build_object('mode', v_mode, 'reason_code', 'ai_pending', 'applied', false);
  END IF;

  -- Idempotency check for completed ai_decision_id (Amendment 4)
  IF EXISTS (
    SELECT 1 FROM public.department_assignment_events
    WHERE actor_type = 'system_ai' AND ai_decision_id = v_ai.id
  ) THEN
    RETURN jsonb_build_object('mode', v_mode, 'idempotent_hit', true, 'applied', false);
  END IF;

  -- Reject terminal complaint states (Amendment 7)
  IF v_comp.status IN (
    'resolved'::public.complaint_status,
    'rejected'::public.complaint_status,
    'not_confirmed_by_citizen'::public.complaint_status
  ) THEN
    v_gate_snapshot := jsonb_build_object('reason', 'terminal_status', 'status', v_comp.status::text, 'mode', v_mode);
    INSERT INTO public.department_assignment_events (
      complaint_id, actor_type, ai_decision_id, model_name, prompt_version, confidence, mode, gate_snapshot, applied, reason_code, created_at
    ) VALUES (
      p_complaint_id, 'system_ai', v_ai.id, v_ai.model_name, v_ai.prompt_version, v_ai.confidence, v_mode, v_gate_snapshot, FALSE, 'terminal_status', v_now
    )
    ON CONFLICT (ai_decision_id) WHERE actor_type = 'system_ai' AND ai_decision_id IS NOT NULL DO NOTHING;
    RETURN jsonb_build_object('mode', v_mode, 'reason_code', 'terminal_status', 'applied', false);
  END IF;

  -- Never re-run on or overwrite an already-assigned complaint
  IF v_comp.department_id IS NOT NULL THEN
    v_gate_snapshot := jsonb_build_object('reason', 'already_assigned', 'department_id', v_comp.department_id, 'mode', v_mode);
    INSERT INTO public.department_assignment_events (
      complaint_id, actor_type, ai_decision_id, prev_department_id, new_department_id, model_name, prompt_version, confidence, mode, gate_snapshot, applied, reason_code, created_at
    ) VALUES (
      p_complaint_id, 'system_ai', v_ai.id, v_comp.department_id, v_comp.department_id, v_ai.model_name, v_ai.prompt_version, v_ai.confidence, v_mode, v_gate_snapshot, FALSE, 'already_assigned', v_now
    )
    ON CONFLICT (ai_decision_id) WHERE actor_type = 'system_ai' AND ai_decision_id IS NOT NULL DO NOTHING;
    RETURN jsonb_build_object('mode', v_mode, 'reason_code', 'already_assigned', 'applied', false);
  END IF;

  -- Resolve category -> department mapping (ward-specific first, then citywide)
  SELECT pg_catalog.count(*)::int
  INTO v_ward_active_count
  FROM public.category_department_mappings m
  WHERE m.category = v_ai.suggested_category
    AND m.ward = v_comp.ward
    AND m.is_active = TRUE;

  IF v_ward_active_count > 1 THEN
    v_reason_code := 'ambiguous_mapping';
  ELSIF v_ward_active_count = 1 THEN
    v_mapping_scope := 'ward';
    SELECT m.department_id INTO v_target_dept_id
    FROM public.category_department_mappings m
    WHERE m.category = v_ai.suggested_category
      AND m.ward = v_comp.ward
      AND m.is_active = TRUE
    LIMIT 1;
  ELSE
    SELECT pg_catalog.count(*)::int
    INTO v_global_active_count
    FROM public.category_department_mappings m
    WHERE m.category = v_ai.suggested_category
      AND m.ward IS NULL
      AND m.is_active = TRUE;

    IF v_global_active_count > 1 THEN
      v_reason_code := 'ambiguous_mapping';
    ELSIF v_global_active_count = 1 THEN
      v_mapping_scope := 'citywide';
      SELECT m.department_id INTO v_target_dept_id
      FROM public.category_department_mappings m
      WHERE m.category = v_ai.suggested_category
        AND m.ward IS NULL
        AND m.is_active = TRUE
      LIMIT 1;
    ELSE
      SELECT pg_catalog.count(*)::int
      INTO v_ward_inactive_count
      FROM public.category_department_mappings m
      WHERE m.category = v_ai.suggested_category
        AND (m.ward = v_comp.ward OR m.ward IS NULL)
        AND m.is_active = FALSE;

      v_reason_code := 'unmapped';
    END IF;
  END IF;

  -- Check target department active state
  IF v_reason_code IS NULL AND v_target_dept_id IS NOT NULL THEN
    SELECT is_active INTO v_dept_active
    FROM public.departments
    WHERE id = v_target_dept_id;

    IF NOT FOUND OR v_dept_active IS DISTINCT FROM TRUE THEN
      v_reason_code := 'inactive_department';
    END IF;
  END IF;

  -- Evaluate accuracy, sample size, staleness (exact model_name + prompt_version, Amendments 3 & 6)
  IF v_mapping_scope = 'ward' THEN
    SELECT * INTO v_metric
    FROM public.ai_category_accuracy_metrics
    WHERE category = v_ai.suggested_category
      AND ward = v_comp.ward
      AND model_name = v_ai.model_name
      AND prompt_version = v_ai.prompt_version
    LIMIT 1;
    v_has_metric := FOUND;
  ELSIF v_mapping_scope = 'citywide' THEN
    SELECT * INTO v_metric
    FROM public.ai_category_accuracy_metrics
    WHERE category = v_ai.suggested_category
      AND ward IS NULL
      AND model_name = v_ai.model_name
      AND prompt_version = v_ai.prompt_version
    LIMIT 1;
    v_has_metric := FOUND;
  END IF;

  IF v_reason_code IS NULL THEN
    IF NOT v_has_metric OR v_metric.sample_size < v_min_samples THEN
      v_reason_code := 'insufficient_samples';
    ELSIF v_metric.measured_at < (v_now - pg_catalog.make_interval(days => v_max_age_days)) THEN
      v_reason_code := 'stale_metrics';
    ELSIF v_metric.accuracy < v_min_acc THEN
      v_reason_code := 'low_accuracy';
    ELSIF v_ai.confidence IS NULL OR v_ai.confidence < v_min_conf THEN
      v_reason_code := 'low_confidence';
    ELSE
      v_all_gates_passed := TRUE;
    END IF;
  END IF;

  v_gate_snapshot := jsonb_build_object(
    'mode', v_mode,
    'category', v_ai.suggested_category,
    'ward', v_comp.ward,
    'mapping_scope', v_mapping_scope,
    'suggested_department_id', v_target_dept_id,
    'model_name', v_ai.model_name,
    'prompt_version', v_ai.prompt_version,
    'confidence', v_ai.confidence,
    'min_confidence', v_min_conf,
    'sample_size', CASE WHEN v_has_metric THEN v_metric.sample_size ELSE 0 END,
    'min_samples', v_min_samples,
    'accuracy', CASE WHEN v_has_metric THEN v_metric.accuracy ELSE NULL END,
    'min_accuracy', v_min_acc,
    'measured_at', CASE WHEN v_has_metric THEN v_metric.measured_at ELSE NULL END,
    'max_age_days', v_max_age_days,
    'all_gates_passed', v_all_gates_passed,
    'gate_failure_reason', v_reason_code
  );

  -- Amendment 11: In shadow mode, always evaluate gates and store snapshot, never change department_id
  IF v_mode = 'shadow' THEN
    v_reason_code := COALESCE(v_reason_code, 'shadow_mode');

    INSERT INTO public.department_assignment_events (
      complaint_id, actor_type, ai_decision_id, suggested_department_id,
      model_name, prompt_version, confidence, mode, gate_snapshot, applied, reason_code, created_at
    ) VALUES (
      p_complaint_id, 'system_ai', v_ai.id, v_target_dept_id,
      v_ai.model_name, v_ai.prompt_version, v_ai.confidence, 'shadow', v_gate_snapshot, FALSE, v_reason_code, v_now
    )
    ON CONFLICT (ai_decision_id) WHERE actor_type = 'system_ai' AND ai_decision_id IS NOT NULL DO NOTHING;

    INSERT INTO public.complaint_department_triage_queue (
      complaint_id, ai_decision_id, reason_code, mode, suggested_department_id, gate_snapshot, created_at, updated_at
    ) VALUES (
      p_complaint_id, v_ai.id, v_reason_code, 'shadow', v_target_dept_id, v_gate_snapshot, v_now, v_now
    )
    ON CONFLICT (complaint_id) DO UPDATE SET
      ai_decision_id = EXCLUDED.ai_decision_id,
      reason_code = CASE WHEN public.complaint_department_triage_queue.resolved_at IS NULL THEN EXCLUDED.reason_code ELSE public.complaint_department_triage_queue.reason_code END,
      mode = EXCLUDED.mode,
      suggested_department_id = EXCLUDED.suggested_department_id,
      gate_snapshot = EXCLUDED.gate_snapshot,
      updated_at = v_now;

    RETURN jsonb_build_object(
      'mode', 'shadow',
      'applied', false,
      'all_gates_passed', v_all_gates_passed,
      'reason_code', v_reason_code,
      'suggested_department_id', v_target_dept_id,
      'gate_snapshot', v_gate_snapshot
    );
  END IF;

  -- Active mode: assign ONLY if all gates passed
  IF v_all_gates_passed AND v_target_dept_id IS NOT NULL THEN
    PERFORM pg_catalog.set_config('reportly.dept_assign_actor', 'system_ai', true);

    UPDATE public.complaints
    SET department_id = v_target_dept_id,
        updated_at = v_now
    WHERE id = p_complaint_id
      AND department_id IS NULL
      AND status NOT IN (
        'resolved'::public.complaint_status,
        'rejected'::public.complaint_status,
        'not_confirmed_by_citizen'::public.complaint_status
      );

    GET DIAGNOSTICS v_rows_updated = ROW_COUNT;

    IF v_rows_updated = 1 THEN
      v_applied := TRUE;

      INSERT INTO public.department_assignment_events (
        complaint_id, actor_type, ai_decision_id, prev_department_id, new_department_id,
        suggested_department_id, model_name, prompt_version, confidence, mode, gate_snapshot,
        applied, is_ai_override, reason_code, created_at
      ) VALUES (
        p_complaint_id, 'system_ai', v_ai.id, NULL, v_target_dept_id,
        v_target_dept_id, v_ai.model_name, v_ai.prompt_version, v_ai.confidence, 'active', v_gate_snapshot,
        TRUE, FALSE, 'assigned', v_now
      )
      ON CONFLICT (ai_decision_id) WHERE actor_type = 'system_ai' AND ai_decision_id IS NOT NULL DO NOTHING;

      -- Close any prior pending triage row (e.g. ai_pending)
      UPDATE public.complaint_department_triage_queue
      SET resolved_at = v_now,
          updated_at = v_now
      WHERE complaint_id = p_complaint_id
        AND resolved_at IS NULL;

      RETURN jsonb_build_object(
        'mode', 'active',
        'applied', true,
        'all_gates_passed', true,
        'department_id', v_target_dept_id,
        'gate_snapshot', v_gate_snapshot
      );
    ELSE
      v_reason_code := 'already_assigned';
    END IF;
  END IF;

  -- Non-assign fallback in active mode -> manual triage queue
  v_reason_code := COALESCE(v_reason_code, 'error');

  INSERT INTO public.department_assignment_events (
    complaint_id, actor_type, ai_decision_id, suggested_department_id,
    model_name, prompt_version, confidence, mode, gate_snapshot, applied, reason_code, created_at
  ) VALUES (
    p_complaint_id, 'system_ai', v_ai.id, v_target_dept_id,
    v_ai.model_name, v_ai.prompt_version, v_ai.confidence, 'active', v_gate_snapshot, FALSE, v_reason_code, v_now
  )
  ON CONFLICT (ai_decision_id) WHERE actor_type = 'system_ai' AND ai_decision_id IS NOT NULL DO NOTHING;

  INSERT INTO public.complaint_department_triage_queue (
    complaint_id, ai_decision_id, reason_code, mode, suggested_department_id, gate_snapshot, created_at, updated_at
  ) VALUES (
    p_complaint_id, v_ai.id, v_reason_code, 'active', v_target_dept_id, v_gate_snapshot, v_now, v_now
  )
  ON CONFLICT (complaint_id) DO UPDATE SET
    ai_decision_id = EXCLUDED.ai_decision_id,
    reason_code = CASE WHEN public.complaint_department_triage_queue.resolved_at IS NULL THEN EXCLUDED.reason_code ELSE public.complaint_department_triage_queue.reason_code END,
    mode = EXCLUDED.mode,
    suggested_department_id = EXCLUDED.suggested_department_id,
    gate_snapshot = EXCLUDED.gate_snapshot,
    updated_at = v_now;

  RETURN jsonb_build_object(
    'mode', 'active',
    'applied', false,
    'all_gates_passed', v_all_gates_passed,
    'reason_code', v_reason_code,
    'suggested_department_id', v_target_dept_id,
    'gate_snapshot', v_gate_snapshot
  );
END;
$$;

ALTER FUNCTION public.evaluate_and_assign_department_ai(UUID, TEXT, INT, DOUBLE PRECISION, INT, DOUBLE PRECISION) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.evaluate_and_assign_department_ai(UUID, TEXT, INT, DOUBLE PRECISION, INT, DOUBLE PRECISION) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.evaluate_and_assign_department_ai(UUID, TEXT, INT, DOUBLE PRECISION, INT, DOUBLE PRECISION) TO service_role;

-- -----------------------------------------------------------------------------
-- 9. Admin Mapping Activation / Edit RPC & Read RPC (authenticated + is_admin())
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.upsert_category_department_mapping(
  p_category TEXT,
  p_department_id UUID,
  p_ward TEXT DEFAULT NULL,
  p_is_active BOOLEAN DEFAULT FALSE,
  p_mapping_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID;
  v_clean_cat TEXT;
  v_clean_ward TEXT;
  v_dept_exists BOOLEAN;
  v_row public.category_department_mappings%ROWTYPE;
BEGIN
  IF NOT (SELECT public.is_admin()) THEN
    RAISE EXCEPTION 'Security Violation: Only municipal administrators can manage category-department mappings.'
      USING ERRCODE = '42501';
  END IF;

  v_actor_id := auth.uid();
  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Security Violation: Missing authenticated actor.' USING ERRCODE = '42501';
  END IF;

  v_clean_cat := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_category, '')));
  IF v_clean_cat NOT IN ('potholes', 'garbage', 'streetlights', 'water_leakage', 'drainage', 'public_infrastructure') THEN
    RAISE EXCEPTION 'Invalid Parameter: category is not an allowed civic category.' USING ERRCODE = '22023';
  END IF;

  v_clean_ward := NULLIF(pg_catalog.btrim(COALESCE(p_ward, '')), '');

  IF p_department_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: department_id is required.' USING ERRCODE = '22023';
  END IF;

  SELECT EXISTS (SELECT 1 FROM public.departments WHERE id = p_department_id) INTO v_dept_exists;
  IF NOT v_dept_exists THEN
    RAISE EXCEPTION 'Department % not found.', p_department_id USING ERRCODE = 'P0002';
  END IF;

  IF p_mapping_id IS NOT NULL THEN
    UPDATE public.category_department_mappings
    SET category = v_clean_cat,
        ward = v_clean_ward,
        department_id = p_department_id,
        is_active = COALESCE(p_is_active, FALSE),
        updated_by = v_actor_id,
        updated_at = pg_catalog.now()
    WHERE id = p_mapping_id
    RETURNING * INTO v_row;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Mapping % not found.', p_mapping_id USING ERRCODE = 'P0002';
    END IF;
  ELSE
    INSERT INTO public.category_department_mappings (
      category, ward, department_id, is_active, updated_by, created_at, updated_at
    ) VALUES (
      v_clean_cat, v_clean_ward, p_department_id, COALESCE(p_is_active, FALSE), v_actor_id, pg_catalog.now(), pg_catalog.now()
    )
    ON CONFLICT (category, COALESCE(ward, ''), department_id)
    DO UPDATE SET
      is_active = EXCLUDED.is_active,
      updated_by = EXCLUDED.updated_by,
      updated_at = pg_catalog.now()
    RETURNING * INTO v_row;
  END IF;

  RETURN jsonb_build_object(
    'id', v_row.id,
    'category', v_row.category,
    'ward', v_row.ward,
    'department_id', v_row.department_id,
    'is_active', v_row.is_active,
    'updated_at', v_row.updated_at
  );
END;
$$;

ALTER FUNCTION public.upsert_category_department_mapping(TEXT, UUID, TEXT, BOOLEAN, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.upsert_category_department_mapping(TEXT, UUID, TEXT, BOOLEAN, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.upsert_category_department_mapping(TEXT, UUID, TEXT, BOOLEAN, UUID) TO authenticated;

-- -----------------------------------------------------------------------------
-- 10. Final Privilege & RLS Audit Block
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_tbl TEXT;
  v_relacl aclitem[];
  v_fn RECORD;
BEGIN
  FOREACH v_tbl IN ARRAY ARRAY[
    'category_department_mappings',
    'ai_category_accuracy_metrics',
    'department_assignment_events',
    'complaint_department_triage_queue'
  ] LOOP
    SELECT c.relacl
    INTO v_relacl
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relname = v_tbl
      AND c.relrowsecurity = TRUE
      AND c.relforcerowsecurity = TRUE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Audit Failed: RLS and FORCE ROW LEVEL SECURITY must be enabled on public.%', v_tbl;
    END IF;

    IF pg_catalog.has_table_privilege('anon', 'public.' || v_tbl, 'SELECT')
       OR pg_catalog.has_table_privilege('anon', 'public.' || v_tbl, 'INSERT')
       OR pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'INSERT')
       OR pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'UPDATE')
       OR pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'DELETE') THEN
      RAISE EXCEPTION 'Audit Failed: Excessive table privilege detected on public.%', v_tbl;
    END IF;
  END LOOP;

  FOR v_fn IN (
    SELECT p.oid, p.proname, p.proacl
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'evaluate_and_assign_department_ai',
        'refresh_ai_category_accuracy_metrics'
      )
  ) LOOP
    IF pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE')
       OR pg_catalog.has_function_privilege('authenticated', v_fn.oid, 'EXECUTE')
       OR NOT pg_catalog.has_function_privilege('service_role', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Audit Failed: Function public.%() must allow EXECUTE strictly for service_role.', v_fn.proname;
    END IF;
  END LOOP;
END $$;
$install$;
END;
$stage$;

-- Department routing record handling
CREATE OR REPLACE FUNCTION public.evaluate_and_assign_department_ai(
  p_complaint_id UUID,
  p_mode TEXT DEFAULT 'shadow',
  p_min_samples INT DEFAULT 50,
  p_min_accuracy DOUBLE PRECISION DEFAULT 0.95,
  p_metrics_max_age_days INT DEFAULT 14,
  p_min_confidence DOUBLE PRECISION DEFAULT 0.85
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_mode TEXT;
  v_min_samples INT;
  v_min_acc DOUBLE PRECISION;
  v_max_age_days INT;
  v_min_conf DOUBLE PRECISION;

  -- Scalar complaint fields (replaces v_comp RECORD)
  v_comp_ward VARCHAR(100) := NULL;
  v_comp_status public.complaint_status := NULL;
  v_comp_department_id UUID := NULL;

  -- Scalar Phase 9.1 decision fields (replaces v_ai RECORD)
  v_ai_found BOOLEAN := FALSE;
  v_ai_id UUID := NULL;
  v_ai_status TEXT := NULL;
  v_ai_suggested_category VARCHAR(50) := NULL;
  v_ai_confidence DOUBLE PRECISION := NULL;
  v_ai_model_name TEXT := NULL;
  v_ai_prompt_version TEXT := NULL;

  -- Mapping resolution scalars
  v_ward_active_count INT := 0;
  v_global_active_count INT := 0;
  v_mapping_scope TEXT := NULL;
  v_target_dept_id UUID := NULL;
  v_dept_active BOOLEAN := NULL;

  -- Scalar accuracy metric fields (replaces v_metric RECORD)
  v_metric_found BOOLEAN := FALSE;
  v_metric_sample_size INT := 0;
  v_metric_accuracy DOUBLE PRECISION := NULL;
  v_metric_measured_at TIMESTAMPTZ := NULL;

  v_reason_code TEXT := NULL;
  v_all_gates_passed BOOLEAN := FALSE;
  v_rows_updated INT := 0;
  v_gate_snapshot JSONB;
BEGIN
  IF p_complaint_id IS NULL THEN
    RETURN jsonb_build_object('outcome', 'invalid_complaint_id', 'applied', false);
  END IF;

  v_mode := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_mode, 'shadow')));
  IF v_mode NOT IN ('off', 'shadow', 'active') THEN
    v_mode := 'shadow';
  END IF;

  IF v_mode = 'off' THEN
    RETURN jsonb_build_object('mode', 'off', 'skipped', true, 'applied', false);
  END IF;

  v_min_samples := GREATEST(1, COALESCE(p_min_samples, 50));
  v_min_acc := GREATEST(0.0::double precision, LEAST(1.0::double precision, COALESCE(p_min_accuracy, 0.95::double precision)));
  v_max_age_days := GREATEST(1, COALESCE(p_metrics_max_age_days, 14));
  v_min_conf := GREATEST(0.0::double precision, LEAST(1.0::double precision, COALESCE(p_min_confidence, 0.85::double precision)));

  BEGIN
    -- Lock complaint row (Amendment 7)
    SELECT ward, status, department_id
    INTO v_comp_ward, v_comp_status, v_comp_department_id
    FROM public.complaints
    WHERE id = p_complaint_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RETURN jsonb_build_object('found', false, 'applied', false);
    END IF;

    -- Fetch latest Phase 9.1 decision into scalars
    SELECT id, status, suggested_category, confidence, model_name, prompt_version
    INTO v_ai_id, v_ai_status, v_ai_suggested_category, v_ai_confidence, v_ai_model_name, v_ai_prompt_version
    FROM public.ai_decisions
    WHERE complaint_id = p_complaint_id
      AND feature = 'category_priority_suggestion'
    ORDER BY created_at DESC
    LIMIT 1;
    v_ai_found := FOUND;

    -- Amendment 5: Failed / Absent 9.1 suggestion -> triage queue
    IF NOT v_ai_found OR v_ai_status = 'failed' THEN
      INSERT INTO public.complaint_department_triage_queue (
        complaint_id, ai_decision_id, reason_code, mode, gate_snapshot, created_at, updated_at
      ) VALUES (
        p_complaint_id,
        CASE WHEN v_ai_found THEN v_ai_id ELSE NULL END,
        'no_suggestion',
        v_mode,
        jsonb_build_object('reason', 'no_suggestion', 'mode', v_mode),
        v_now,
        v_now
      )
      ON CONFLICT (complaint_id) DO UPDATE SET
        ai_decision_id = EXCLUDED.ai_decision_id,
        reason_code = CASE WHEN public.complaint_department_triage_queue.resolved_at IS NULL THEN EXCLUDED.reason_code ELSE public.complaint_department_triage_queue.reason_code END,
        mode = EXCLUDED.mode,
        gate_snapshot = EXCLUDED.gate_snapshot,
        updated_at = v_now;

      IF v_ai_found AND v_ai_id IS NOT NULL THEN
        INSERT INTO public.department_assignment_events (
          complaint_id, actor_type, ai_decision_id, model_name, prompt_version, mode, gate_snapshot, applied, reason_code, created_at
        ) VALUES (
          p_complaint_id, 'system_ai', v_ai_id, v_ai_model_name, v_ai_prompt_version, v_mode,
          jsonb_build_object('reason', 'no_suggestion'), FALSE, 'no_suggestion', v_now
        )
        ON CONFLICT (ai_decision_id) WHERE actor_type = 'system_ai' AND ai_decision_id IS NOT NULL DO NOTHING;
      END IF;

      RETURN jsonb_build_object('mode', v_mode, 'reason_code', 'no_suggestion', 'applied', false);
    END IF;

    IF v_ai_status = 'pending' THEN
      -- Record ai_pending in triage queue WITHOUT consuming the (ai_decision_id) system_ai slot
      INSERT INTO public.complaint_department_triage_queue (
        complaint_id, ai_decision_id, reason_code, mode, gate_snapshot, created_at, updated_at
      ) VALUES (
        p_complaint_id,
        v_ai_id,
        'ai_pending',
        v_mode,
        jsonb_build_object('reason', 'ai_pending', 'mode', v_mode),
        v_now,
        v_now
      )
      ON CONFLICT (complaint_id) DO UPDATE SET
        ai_decision_id = EXCLUDED.ai_decision_id,
        reason_code = CASE WHEN public.complaint_department_triage_queue.resolved_at IS NULL THEN 'ai_pending' ELSE public.complaint_department_triage_queue.reason_code END,
        mode = EXCLUDED.mode,
        gate_snapshot = EXCLUDED.gate_snapshot,
        updated_at = v_now;

      RETURN jsonb_build_object('mode', v_mode, 'reason_code', 'ai_pending', 'applied', false);
    END IF;

    -- Idempotency check for completed ai_decision_id (Amendment 4)
    IF EXISTS (
      SELECT 1 FROM public.department_assignment_events
      WHERE actor_type = 'system_ai' AND ai_decision_id = v_ai_id
    ) THEN
      RETURN jsonb_build_object('mode', v_mode, 'idempotent_hit', true, 'applied', false);
    END IF;

    -- Reject terminal complaint states (Amendment 7)
    IF v_comp_status IN (
      'resolved'::public.complaint_status,
      'rejected'::public.complaint_status,
      'not_confirmed_by_citizen'::public.complaint_status
    ) THEN
      v_gate_snapshot := jsonb_build_object('reason', 'terminal_status', 'status', v_comp_status::text, 'mode', v_mode);
      INSERT INTO public.department_assignment_events (
        complaint_id, actor_type, ai_decision_id, model_name, prompt_version, confidence, mode, gate_snapshot, applied, reason_code, created_at
      ) VALUES (
        p_complaint_id, 'system_ai', v_ai_id, v_ai_model_name, v_ai_prompt_version, v_ai_confidence, v_mode, v_gate_snapshot, FALSE, 'terminal_status', v_now
      )
      ON CONFLICT (ai_decision_id) WHERE actor_type = 'system_ai' AND ai_decision_id IS NOT NULL DO NOTHING;
      RETURN jsonb_build_object('mode', v_mode, 'reason_code', 'terminal_status', 'applied', false);
    END IF;

    -- Never re-run on or overwrite an already-assigned complaint
    IF v_comp_department_id IS NOT NULL THEN
      v_gate_snapshot := jsonb_build_object('reason', 'already_assigned', 'department_id', v_comp_department_id, 'mode', v_mode);
      INSERT INTO public.department_assignment_events (
        complaint_id, actor_type, ai_decision_id, prev_department_id, new_department_id, model_name, prompt_version, confidence, mode, gate_snapshot, applied, reason_code, created_at
      ) VALUES (
        p_complaint_id, 'system_ai', v_ai_id, v_comp_department_id, v_comp_department_id, v_ai_model_name, v_ai_prompt_version, v_ai_confidence, v_mode, v_gate_snapshot, FALSE, 'already_assigned', v_now
      )
      ON CONFLICT (ai_decision_id) WHERE actor_type = 'system_ai' AND ai_decision_id IS NOT NULL DO NOTHING;
      RETURN jsonb_build_object('mode', v_mode, 'reason_code', 'already_assigned', 'applied', false);
    END IF;

    -- Resolve category -> department mapping (ward-specific first, then citywide)
    SELECT pg_catalog.count(*)::int
    INTO v_ward_active_count
    FROM public.category_department_mappings m
    WHERE m.category = v_ai_suggested_category
      AND m.ward = v_comp_ward
      AND m.is_active = TRUE;

    IF v_ward_active_count > 1 THEN
      v_reason_code := 'ambiguous_mapping';
    ELSIF v_ward_active_count = 1 THEN
      v_mapping_scope := 'ward';
      SELECT m.department_id INTO v_target_dept_id
      FROM public.category_department_mappings m
      WHERE m.category = v_ai_suggested_category
        AND m.ward = v_comp_ward
        AND m.is_active = TRUE
      LIMIT 1;
    ELSE
      SELECT pg_catalog.count(*)::int
      INTO v_global_active_count
      FROM public.category_department_mappings m
      WHERE m.category = v_ai_suggested_category
        AND m.ward IS NULL
        AND m.is_active = TRUE;

      IF v_global_active_count > 1 THEN
        v_reason_code := 'ambiguous_mapping';
      ELSIF v_global_active_count = 1 THEN
        v_mapping_scope := 'citywide';
        SELECT m.department_id INTO v_target_dept_id
        FROM public.category_department_mappings m
        WHERE m.category = v_ai_suggested_category
          AND m.ward IS NULL
          AND m.is_active = TRUE
        LIMIT 1;
      ELSE
        v_reason_code := 'unmapped';
      END IF;
    END IF;

    -- Check target department active state
    IF v_reason_code IS NULL AND v_target_dept_id IS NOT NULL THEN
      SELECT is_active INTO v_dept_active
      FROM public.departments
      WHERE id = v_target_dept_id;

      IF NOT FOUND OR v_dept_active IS DISTINCT FROM TRUE THEN
        v_reason_code := 'inactive_department';
      END IF;
    END IF;

    -- Evaluate accuracy, sample size, staleness into typed scalars (Amendments 3 & 6)
    IF v_mapping_scope = 'ward' THEN
      SELECT sample_size, accuracy, measured_at
      INTO v_metric_sample_size, v_metric_accuracy, v_metric_measured_at
      FROM public.ai_category_accuracy_metrics
      WHERE category = v_ai_suggested_category
        AND ward = v_comp_ward
        AND model_name = v_ai_model_name
        AND prompt_version = v_ai_prompt_version
      LIMIT 1;
      v_metric_found := FOUND;
    ELSIF v_mapping_scope = 'citywide' THEN
      SELECT sample_size, accuracy, measured_at
      INTO v_metric_sample_size, v_metric_accuracy, v_metric_measured_at
      FROM public.ai_category_accuracy_metrics
      WHERE category = v_ai_suggested_category
        AND ward IS NULL
        AND model_name = v_ai_model_name
        AND prompt_version = v_ai_prompt_version
      LIMIT 1;
      v_metric_found := FOUND;
    END IF;

    IF NOT v_metric_found THEN
      v_metric_sample_size := 0;
      v_metric_accuracy := NULL;
      v_metric_measured_at := NULL;
    END IF;

    IF v_reason_code IS NULL THEN
      IF NOT v_metric_found OR v_metric_sample_size < v_min_samples THEN
        v_reason_code := 'insufficient_samples';
      ELSIF v_metric_measured_at < (v_now - pg_catalog.make_interval(days => v_max_age_days)) THEN
        v_reason_code := 'stale_metrics';
      ELSIF v_metric_accuracy < v_min_acc THEN
        v_reason_code := 'low_accuracy';
      ELSIF v_ai_confidence IS NULL OR v_ai_confidence < v_min_conf THEN
        v_reason_code := 'low_confidence';
      ELSE
        v_all_gates_passed := TRUE;
      END IF;
    END IF;

    v_gate_snapshot := jsonb_build_object(
      'mode', v_mode,
      'category', v_ai_suggested_category,
      'ward', v_comp_ward,
      'mapping_scope', v_mapping_scope,
      'suggested_department_id', v_target_dept_id,
      'model_name', v_ai_model_name,
      'prompt_version', v_ai_prompt_version,
      'confidence', v_ai_confidence,
      'min_confidence', v_min_conf,
      'sample_size', v_metric_sample_size,
      'min_samples', v_min_samples,
      'accuracy', v_metric_accuracy,
      'min_accuracy', v_min_acc,
      'measured_at', v_metric_measured_at,
      'max_age_days', v_max_age_days,
      'all_gates_passed', v_all_gates_passed,
      'gate_failure_reason', v_reason_code
    );

    -- Amendment 11: In shadow mode, always evaluate gates and store snapshot, never change department_id
    IF v_mode = 'shadow' THEN
      v_reason_code := COALESCE(v_reason_code, 'shadow_mode');

      INSERT INTO public.department_assignment_events (
        complaint_id, actor_type, ai_decision_id, suggested_department_id,
        model_name, prompt_version, confidence, mode, gate_snapshot, applied, reason_code, created_at
      ) VALUES (
        p_complaint_id, 'system_ai', v_ai_id, v_target_dept_id,
        v_ai_model_name, v_ai_prompt_version, v_ai_confidence, 'shadow', v_gate_snapshot, FALSE, v_reason_code, v_now
      )
      ON CONFLICT (ai_decision_id) WHERE actor_type = 'system_ai' AND ai_decision_id IS NOT NULL DO NOTHING;

      INSERT INTO public.complaint_department_triage_queue (
        complaint_id, ai_decision_id, reason_code, mode, suggested_department_id, gate_snapshot, created_at, updated_at
      ) VALUES (
        p_complaint_id, v_ai_id, v_reason_code, 'shadow', v_target_dept_id, v_gate_snapshot, v_now, v_now
      )
      ON CONFLICT (complaint_id) DO UPDATE SET
        ai_decision_id = EXCLUDED.ai_decision_id,
        reason_code = CASE WHEN public.complaint_department_triage_queue.resolved_at IS NULL THEN EXCLUDED.reason_code ELSE public.complaint_department_triage_queue.reason_code END,
        mode = EXCLUDED.mode,
        suggested_department_id = EXCLUDED.suggested_department_id,
        gate_snapshot = EXCLUDED.gate_snapshot,
        updated_at = v_now;

      RETURN jsonb_build_object(
        'mode', 'shadow',
        'applied', false,
        'all_gates_passed', v_all_gates_passed,
        'reason_code', v_reason_code,
        'suggested_department_id', v_target_dept_id,
        'gate_snapshot', v_gate_snapshot
      );
    END IF;

    -- Active mode: assign ONLY if all gates passed
    IF v_all_gates_passed AND v_target_dept_id IS NOT NULL THEN
      PERFORM pg_catalog.set_config('reportly.dept_assign_actor', 'system_ai', true);

      UPDATE public.complaints
      SET department_id = v_target_dept_id,
          updated_at = v_now
      WHERE id = p_complaint_id
        AND department_id IS NULL
        AND status NOT IN (
          'resolved'::public.complaint_status,
          'rejected'::public.complaint_status,
          'not_confirmed_by_citizen'::public.complaint_status
        );

      GET DIAGNOSTICS v_rows_updated = ROW_COUNT;

      IF v_rows_updated = 1 THEN
        INSERT INTO public.department_assignment_events (
          complaint_id, actor_type, ai_decision_id, prev_department_id, new_department_id,
          suggested_department_id, model_name, prompt_version, confidence, mode, gate_snapshot,
          applied, is_ai_override, reason_code, created_at
        ) VALUES (
          p_complaint_id, 'system_ai', v_ai_id, NULL, v_target_dept_id,
          v_target_dept_id, v_ai_model_name, v_ai_prompt_version, v_ai_confidence, 'active', v_gate_snapshot,
          TRUE, FALSE, 'assigned', v_now
        )
        ON CONFLICT (ai_decision_id) WHERE actor_type = 'system_ai' AND ai_decision_id IS NOT NULL DO NOTHING;

        -- Close any prior pending triage row (e.g. ai_pending)
        UPDATE public.complaint_department_triage_queue
        SET resolved_at = v_now,
            updated_at = v_now
        WHERE complaint_id = p_complaint_id
          AND resolved_at IS NULL;

        RETURN jsonb_build_object(
          'mode', 'active',
          'applied', true,
          'all_gates_passed', true,
          'department_id', v_target_dept_id,
          'gate_snapshot', v_gate_snapshot
        );
      ELSE
        v_reason_code := 'already_assigned';
      END IF;
    END IF;

    -- Non-assign fallback in active mode -> manual triage queue
    v_reason_code := COALESCE(v_reason_code, 'error');

    INSERT INTO public.department_assignment_events (
      complaint_id, actor_type, ai_decision_id, suggested_department_id,
      model_name, prompt_version, confidence, mode, gate_snapshot, applied, reason_code, created_at
    ) VALUES (
      p_complaint_id, 'system_ai', v_ai_id, v_target_dept_id,
      v_ai_model_name, v_ai_prompt_version, v_ai_confidence, 'active', v_gate_snapshot, FALSE, v_reason_code, v_now
    )
    ON CONFLICT (ai_decision_id) WHERE actor_type = 'system_ai' AND ai_decision_id IS NOT NULL DO NOTHING;

    INSERT INTO public.complaint_department_triage_queue (
      complaint_id, ai_decision_id, reason_code, mode, suggested_department_id, gate_snapshot, created_at, updated_at
    ) VALUES (
      p_complaint_id, v_ai_id, v_reason_code, 'active', v_target_dept_id, v_gate_snapshot, v_now, v_now
    )
    ON CONFLICT (complaint_id) DO UPDATE SET
      ai_decision_id = EXCLUDED.ai_decision_id,
      reason_code = CASE WHEN public.complaint_department_triage_queue.resolved_at IS NULL THEN EXCLUDED.reason_code ELSE public.complaint_department_triage_queue.reason_code END,
      mode = EXCLUDED.mode,
      suggested_department_id = EXCLUDED.suggested_department_id,
      gate_snapshot = EXCLUDED.gate_snapshot,
      updated_at = v_now;

    RETURN jsonb_build_object(
      'mode', 'active',
      'applied', false,
      'all_gates_passed', v_all_gates_passed,
      'reason_code', v_reason_code,
      'suggested_department_id', v_target_dept_id,
      'gate_snapshot', v_gate_snapshot
    );

  EXCEPTION WHEN OTHERS THEN
    BEGIN
      INSERT INTO public.complaint_department_triage_queue (
        complaint_id, ai_decision_id, reason_code, mode, gate_snapshot, created_at, updated_at
      ) VALUES (
        p_complaint_id,
        v_ai_id,
        'error',
        v_mode,
        jsonb_build_object('reason', 'error', 'sqlstate', SQLSTATE, 'mode', v_mode),
        v_now,
        v_now
      )
      ON CONFLICT (complaint_id) DO NOTHING;
    EXCEPTION WHEN OTHERS THEN
      NULL;
    END;

    RETURN jsonb_build_object(
      'mode', v_mode,
      'applied', false,
      'all_gates_passed', false,
      'reason_code', 'error',
      'error_sqlstate', SQLSTATE
    );
  END;
END;
$$;

ALTER FUNCTION public.evaluate_and_assign_department_ai(UUID, TEXT, INT, DOUBLE PRECISION, INT, DOUBLE PRECISION) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.evaluate_and_assign_department_ai(UUID, TEXT, INT, DOUBLE PRECISION, INT, DOUBLE PRECISION) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.evaluate_and_assign_department_ai(UUID, TEXT, INT, DOUBLE PRECISION, INT, DOUBLE PRECISION) TO service_role;

-- Officer assignment
DO $stage$
BEGIN
  IF to_regclass('public.officer_assignment_events') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Preconditions Check
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing TEXT;
BEGIN
  SELECT string_agg(req, ', ')
  INTO v_missing
  FROM (
    SELECT 'table public.complaints' AS req WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'complaints'
    )
    UNION ALL
    SELECT 'table public.officers' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'officers'
    )
    UNION ALL
    SELECT 'table public.departments' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'departments'
    )
    UNION ALL
    SELECT 'table public.complaint_assignment_audit' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'complaint_assignment_audit'
    )
    UNION ALL
    SELECT 'function public.is_admin()' WHERE NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'is_admin'
    )
  ) checks;

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed for Phase 9.3: missing %', v_missing;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Immutable Officer Assignment Events (AI + Staff + Override Tracking)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.officer_assignment_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  actor_type TEXT NOT NULL CHECK (actor_type IN ('system_ai', 'staff')),
  actor_id UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  department_id UUID NULL REFERENCES public.departments(id) ON DELETE RESTRICT,
  prev_officer_id UUID NULL REFERENCES public.officers(id) ON DELETE RESTRICT,
  new_officer_id UUID NULL REFERENCES public.officers(id) ON DELETE RESTRICT,
  proposed_officer_id UUID NULL REFERENCES public.officers(id) ON DELETE RESTRICT,
  mode TEXT NULL CHECK (mode IS NULL OR mode IN ('off', 'shadow', 'active')),
  workload_snapshot JSONB NULL,
  applied BOOLEAN NOT NULL DEFAULT FALSE,
  is_ai_override BOOLEAN NOT NULL DEFAULT FALSE,
  reason_code TEXT NULL CHECK (
    reason_code IS NULL OR pg_catalog.char_length(pg_catalog.btrim(reason_code)) BETWEEN 1 AND 64
  ),
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT chk_officer_assign_event_actor CHECK (
    (actor_type = 'system_ai' AND actor_id IS NULL)
    OR (actor_type = 'staff' AND is_ai_override IN (TRUE, FALSE))
  )
);

COMMENT ON TABLE public.officer_assignment_events IS
  'Immutable audit log of automated officer routing evaluations/assignments and staff officer assignments/overrides.';

-- Idempotency: at most one system_ai officer routing event per complaint; staff events unrestricted.
CREATE UNIQUE INDEX IF NOT EXISTS uidx_officer_assign_events_system_ai_complaint
  ON public.officer_assignment_events (complaint_id)
  WHERE actor_type = 'system_ai';

CREATE INDEX IF NOT EXISTS idx_officer_assign_events_complaint
  ON public.officer_assignment_events (complaint_id, created_at DESC);

CREATE OR REPLACE FUNCTION public.guard_immutable_officer_assign_events()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Officer assignment events are strictly immutable.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_officer_assign_events() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_officer_assign_events() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_guard_immutable_officer_assign_events ON public.officer_assignment_events;
CREATE TRIGGER trg_guard_immutable_officer_assign_events
  BEFORE UPDATE OR DELETE ON public.officer_assignment_events
  FOR EACH ROW EXECUTE FUNCTION public.guard_immutable_officer_assign_events();

DROP TRIGGER IF EXISTS trg_guard_immutable_officer_assign_events_truncate ON public.officer_assignment_events;
CREATE TRIGGER trg_guard_immutable_officer_assign_events_truncate
  BEFORE TRUNCATE ON public.officer_assignment_events
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_immutable_officer_assign_events();

ALTER TABLE public.officer_assignment_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.officer_assignment_events FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.officer_assignment_events FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.officer_assignment_events TO authenticated;

DROP POLICY IF EXISTS "Admins can view officer assignment events" ON public.officer_assignment_events;
CREATE POLICY "Admins can view officer assignment events"
  ON public.officer_assignment_events
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));

-- -----------------------------------------------------------------------------
-- 3. Additive Officer Manual Triage Queue
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.complaint_officer_triage_queue (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL UNIQUE REFERENCES public.complaints(id) ON DELETE RESTRICT,
  department_id UUID NULL REFERENCES public.departments(id) ON DELETE RESTRICT,
  reason_code TEXT NOT NULL CHECK (
    reason_code IN (
      'shadow_mode',
      'no_department',
      'no_officer',
      'no_eligible_ward',
      'all_at_capacity',
      'ambiguous',
      'already_assigned',
      'terminal_status',
      'error'
    )
  ),
  mode TEXT NOT NULL CHECK (mode IN ('off', 'shadow', 'active')),
  proposed_officer_id UUID NULL REFERENCES public.officers(id) ON DELETE RESTRICT,
  workload_snapshot JSONB NULL,
  resolved_at TIMESTAMPTZ NULL,
  resolved_by UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

COMMENT ON TABLE public.complaint_officer_triage_queue IS
  'Additive manual triage queue records with explicit fallback reason codes for complaints not auto-assigned an officer by Phase 9.3.';

CREATE INDEX IF NOT EXISTS idx_officer_triage_queue_open
  ON public.complaint_officer_triage_queue (resolved_at, created_at DESC);

ALTER TABLE public.complaint_officer_triage_queue ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaint_officer_triage_queue FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.complaint_officer_triage_queue FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.complaint_officer_triage_queue TO authenticated;

DROP POLICY IF EXISTS "Admins can view officer triage queue" ON public.complaint_officer_triage_queue;
CREATE POLICY "Admins can view officer triage queue"
  ON public.complaint_officer_triage_queue
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));

-- -----------------------------------------------------------------------------
-- 4. Additive Staff Officer Assignment & Override Trigger on public.complaints
-- Zero RECORD variables. Wrapped in EXCEPTION WHEN OTHERS.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.phase9_3_track_staff_officer_change()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID := NULL;
  v_is_override BOOLEAN := FALSE;
  v_prior_ai_event_found BOOLEAN := FALSE;
  v_prior_ai_event_id UUID := NULL;
BEGIN
  IF pg_catalog.current_setting('reportly.officer_assign_actor', true) = 'system_ai' THEN
    RETURN NEW;
  END IF;

  IF OLD.assigned_officer_id IS NOT DISTINCT FROM NEW.assigned_officer_id THEN
    RETURN NEW;
  END IF;

  v_actor_id := auth.uid();

  BEGIN
    IF OLD.assigned_officer_id IS NOT NULL THEN
      SELECT e.id
      INTO v_prior_ai_event_id
      FROM public.officer_assignment_events e
      WHERE e.complaint_id = NEW.id
        AND e.actor_type = 'system_ai'
        AND e.applied = TRUE
        AND e.new_officer_id = OLD.assigned_officer_id
        AND NOT EXISTS (
          SELECT 1
          FROM public.officer_assignment_events s
          WHERE s.complaint_id = NEW.id
            AND s.actor_type = 'staff'
            AND s.created_at >= e.created_at
        )
      ORDER BY e.created_at DESC
      LIMIT 1;
      v_prior_ai_event_found := FOUND;

      IF v_prior_ai_event_found THEN
        v_is_override := TRUE;
      END IF;
    END IF;

    INSERT INTO public.officer_assignment_events (
      complaint_id,
      actor_type,
      actor_id,
      department_id,
      prev_officer_id,
      new_officer_id,
      applied,
      is_ai_override,
      reason_code,
      created_at
    ) VALUES (
      NEW.id,
      'staff',
      v_actor_id,
      NEW.department_id,
      OLD.assigned_officer_id,
      NEW.assigned_officer_id,
      TRUE,
      v_is_override,
      CASE WHEN v_is_override THEN 'staff_override' ELSE 'staff_manual_assign' END,
      pg_catalog.now()
    );

    IF NEW.assigned_officer_id IS NOT NULL THEN
      UPDATE public.complaint_officer_triage_queue
      SET resolved_at = pg_catalog.now(),
          resolved_by = v_actor_id,
          updated_at = pg_catalog.now()
      WHERE complaint_id = NEW.id
        AND resolved_at IS NULL;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RETURN NEW;
  END;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.phase9_3_track_staff_officer_change() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.phase9_3_track_staff_officer_change() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_phase9_3_track_staff_officer_change ON public.complaints;
CREATE TRIGGER trg_phase9_3_track_staff_officer_change
  AFTER UPDATE OF assigned_officer_id ON public.complaints
  FOR EACH ROW EXECUTE FUNCTION public.phase9_3_track_staff_officer_change();

-- -----------------------------------------------------------------------------
-- 5. Core Phase 9.3 Officer Auto-Assignment RPC (service_role only)
-- Zero RECORD variables. Advisory lock per department_id. Outer EXCEPTION handler.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.evaluate_and_assign_officer_ai(
  p_complaint_id UUID,
  p_mode TEXT DEFAULT 'shadow',
  p_max_open_complaints INT DEFAULT 10,
  p_allow_ward_fallback BOOLEAN DEFAULT TRUE
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_mode TEXT;
  v_max_open INT;
  v_allow_null_ward BOOLEAN;

  -- Scalar complaint fields (zero RECORD variables)
  v_comp_found BOOLEAN := FALSE;
  v_comp_ward VARCHAR(100) := NULL;
  v_comp_status public.complaint_status := NULL;
  v_comp_department_id UUID := NULL;
  v_comp_officer_id UUID := NULL;

  -- Eligibility counts
  v_dept_active_officers INT := 0;
  v_ward_eligible_officers INT := 0;
  v_under_capacity_officers INT := 0;

  -- Selected officer scalars
  v_selected_found BOOLEAN := FALSE;
  v_selected_officer_id UUID := NULL;
  v_selected_ward VARCHAR(100) := NULL;
  v_selected_open_count INT := 0;
  v_selected_tier INT := NULL;
  v_selected_last_assigned TIMESTAMPTZ := NULL;

  v_reason_code TEXT := NULL;
  v_rows_updated INT := 0;
  v_workload_snapshot JSONB := NULL;
BEGIN
  IF p_complaint_id IS NULL THEN
    RETURN jsonb_build_object('outcome', 'invalid_complaint_id', 'applied', false);
  END IF;

  v_mode := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_mode, 'shadow')));
  IF v_mode NOT IN ('off', 'shadow', 'active') THEN
    v_mode := 'shadow';
  END IF;

  IF v_mode = 'off' THEN
    RETURN jsonb_build_object('mode', 'off', 'skipped', true, 'applied', false);
  END IF;

  v_max_open := GREATEST(1, COALESCE(p_max_open_complaints, 10));
  v_allow_null_ward := COALESCE(p_allow_ward_fallback, TRUE);

  BEGIN
    -- Lock complaint row first
    SELECT ward, status, department_id, assigned_officer_id
    INTO v_comp_ward, v_comp_status, v_comp_department_id, v_comp_officer_id
    FROM public.complaints
    WHERE id = p_complaint_id
    FOR UPDATE;
    v_comp_found := FOUND;

    IF NOT v_comp_found THEN
      RETURN jsonb_build_object('found', false, 'applied', false);
    END IF;

    -- Idempotency check: at most one system_ai officer routing evaluation per complaint
    IF EXISTS (
      SELECT 1 FROM public.officer_assignment_events
      WHERE complaint_id = p_complaint_id AND actor_type = 'system_ai'
    ) THEN
      RETURN jsonb_build_object('mode', v_mode, 'idempotent_hit', true, 'applied', false);
    END IF;

    -- Terminal status check
    IF v_comp_status IN (
      'resolved'::public.complaint_status,
      'rejected'::public.complaint_status,
      'not_confirmed_by_citizen'::public.complaint_status
    ) THEN
      v_workload_snapshot := jsonb_build_object('reason', 'terminal_status', 'status', v_comp_status::text, 'mode', v_mode);
      INSERT INTO public.officer_assignment_events (
        complaint_id, actor_type, department_id, mode, workload_snapshot, applied, reason_code, created_at
      ) VALUES (
        p_complaint_id, 'system_ai', v_comp_department_id, v_mode, v_workload_snapshot, FALSE, 'terminal_status', v_now
      )
      ON CONFLICT (complaint_id) WHERE actor_type = 'system_ai' DO NOTHING;

      RETURN jsonb_build_object('mode', v_mode, 'reason_code', 'terminal_status', 'applied', false);
    END IF;

    -- Never overwrite or re-run on an already officer-assigned complaint
    IF v_comp_officer_id IS NOT NULL THEN
      v_workload_snapshot := jsonb_build_object('reason', 'already_assigned', 'assigned_officer_id', v_comp_officer_id, 'mode', v_mode);
      INSERT INTO public.officer_assignment_events (
        complaint_id, actor_type, department_id, prev_officer_id, new_officer_id, mode, workload_snapshot, applied, reason_code, created_at
      ) VALUES (
        p_complaint_id, 'system_ai', v_comp_department_id, v_comp_officer_id, v_comp_officer_id, v_mode, v_workload_snapshot, FALSE, 'already_assigned', v_now
      )
      ON CONFLICT (complaint_id) WHERE actor_type = 'system_ai' DO NOTHING;

      RETURN jsonb_build_object('mode', v_mode, 'reason_code', 'already_assigned', 'applied', false);
    END IF;

    -- Require a department first (never assign officer to complaint without department)
    IF v_comp_department_id IS NULL THEN
      v_workload_snapshot := jsonb_build_object('reason', 'no_department', 'mode', v_mode);
      INSERT INTO public.complaint_officer_triage_queue (
        complaint_id, department_id, reason_code, mode, workload_snapshot, created_at, updated_at
      ) VALUES (
        p_complaint_id, NULL, 'no_department', v_mode, v_workload_snapshot, v_now, v_now
      )
      ON CONFLICT (complaint_id) DO UPDATE SET
        department_id = NULL,
        reason_code = CASE WHEN public.complaint_officer_triage_queue.resolved_at IS NULL THEN 'no_department' ELSE public.complaint_officer_triage_queue.reason_code END,
        mode = EXCLUDED.mode,
        workload_snapshot = EXCLUDED.workload_snapshot,
        updated_at = v_now;

      RETURN jsonb_build_object('mode', v_mode, 'reason_code', 'no_department', 'applied', false);
    END IF;

    -- Serialize concurrent officer selection within the same department
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtext('phase9_3_dept_' || v_comp_department_id::text)
    );

    -- Count active officers in department
    SELECT pg_catalog.count(*)::int
    INTO v_dept_active_officers
    FROM public.officers o
    WHERE o.department_id = v_comp_department_id
      AND o.is_active = TRUE;

    IF v_dept_active_officers = 0 THEN
      v_reason_code := 'no_officer';
    ELSE
      -- Count ward-eligible officers (exact ward match OR NULL-ward fallback only if enabled)
      SELECT pg_catalog.count(*)::int
      INTO v_ward_eligible_officers
      FROM public.officers o
      WHERE o.department_id = v_comp_department_id
        AND o.is_active = TRUE
        AND (
          (o.assigned_ward IS NOT NULL AND o.assigned_ward = v_comp_ward)
          OR (v_allow_null_ward AND o.assigned_ward IS NULL)
        );

      IF v_ward_eligible_officers = 0 THEN
        v_reason_code := 'no_eligible_ward';
      END IF;
    END IF;

    -- Select lowest-workload eligible officer (exact ward tier=0 before NULL-ward tier=1)
    IF v_reason_code IS NULL THEN
      WITH officer_pool AS (
        SELECT
          o.id AS officer_id,
          o.assigned_ward,
          o.created_at AS officer_created_at,
          CASE WHEN o.assigned_ward IS NOT NULL AND o.assigned_ward = v_comp_ward THEN 0 ELSE 1 END AS ward_tier,
          (
            SELECT pg_catalog.count(*)::int
            FROM public.complaints oc
            WHERE oc.assigned_officer_id = o.id
              AND oc.status NOT IN (
                'resolved'::public.complaint_status,
                'rejected'::public.complaint_status,
                'not_confirmed_by_citizen'::public.complaint_status
              )
          ) AS open_count,
          (
            SELECT pg_catalog.max(caa.created_at)
            FROM public.complaint_assignment_audit caa
            WHERE caa.new_officer_id = o.id
          ) AS last_assigned_at
        FROM public.officers o
        WHERE o.department_id = v_comp_department_id
          AND o.is_active = TRUE
          AND (
            (o.assigned_ward IS NOT NULL AND o.assigned_ward = v_comp_ward)
            OR (v_allow_null_ward AND o.assigned_ward IS NULL)
          )
      ),
      under_cap AS (
        SELECT *
        FROM officer_pool
        WHERE open_count < v_max_open
      )
      SELECT
        (SELECT pg_catalog.count(*)::int FROM under_cap),
        uc.officer_id,
        uc.assigned_ward,
        uc.open_count,
        uc.ward_tier,
        uc.last_assigned_at
      INTO
        v_under_capacity_officers,
        v_selected_officer_id,
        v_selected_ward,
        v_selected_open_count,
        v_selected_tier,
        v_selected_last_assigned
      FROM under_cap uc
      ORDER BY
        uc.ward_tier ASC,
        uc.open_count ASC,
        uc.last_assigned_at ASC NULLS FIRST,
        uc.officer_created_at ASC,
        uc.officer_id ASC
      LIMIT 1;
      v_selected_found := FOUND;

      IF NOT v_selected_found THEN
        v_selected_officer_id := NULL;
        v_under_capacity_officers := 0;
        v_reason_code := 'all_at_capacity';
      END IF;
    END IF;

    v_workload_snapshot := jsonb_build_object(
      'mode', v_mode,
      'department_id', v_comp_department_id,
      'complaint_ward', v_comp_ward,
      'allow_null_ward_fallback', v_allow_null_ward,
      'max_open_complaints', v_max_open,
      'dept_active_officers', v_dept_active_officers,
      'ward_eligible_officers', v_ward_eligible_officers,
      'under_capacity_officers', v_under_capacity_officers,
      'proposed_officer_id', v_selected_officer_id,
      'proposed_officer_ward', v_selected_ward,
      'proposed_officer_tier', v_selected_tier,
      'proposed_officer_open_count', CASE WHEN v_selected_found THEN v_selected_open_count ELSE NULL END,
      'proposed_officer_last_assigned_at', v_selected_last_assigned,
      'fallback_reason', v_reason_code
    );

    -- Shadow mode: record proposed officer + workload snapshot, never mutate complaints
    IF v_mode = 'shadow' THEN
      v_reason_code := COALESCE(v_reason_code, 'shadow_mode');

      INSERT INTO public.officer_assignment_events (
        complaint_id, actor_type, department_id, proposed_officer_id,
        mode, workload_snapshot, applied, reason_code, created_at
      ) VALUES (
        p_complaint_id, 'system_ai', v_comp_department_id, v_selected_officer_id,
        'shadow', v_workload_snapshot, FALSE, v_reason_code, v_now
      )
      ON CONFLICT (complaint_id) WHERE actor_type = 'system_ai' DO NOTHING;

      INSERT INTO public.complaint_officer_triage_queue (
        complaint_id, department_id, reason_code, mode, proposed_officer_id, workload_snapshot, created_at, updated_at
      ) VALUES (
        p_complaint_id, v_comp_department_id, v_reason_code, 'shadow', v_selected_officer_id, v_workload_snapshot, v_now, v_now
      )
      ON CONFLICT (complaint_id) DO UPDATE SET
        department_id = EXCLUDED.department_id,
        reason_code = CASE WHEN public.complaint_officer_triage_queue.resolved_at IS NULL THEN EXCLUDED.reason_code ELSE public.complaint_officer_triage_queue.reason_code END,
        mode = EXCLUDED.mode,
        proposed_officer_id = EXCLUDED.proposed_officer_id,
        workload_snapshot = EXCLUDED.workload_snapshot,
        updated_at = v_now;

      RETURN jsonb_build_object(
        'mode', 'shadow',
        'applied', false,
        'reason_code', v_reason_code,
        'proposed_officer_id', v_selected_officer_id,
        'workload_snapshot', v_workload_snapshot
      );
    END IF;

    -- Active mode: atomic conditional UPDATE re-verifying officer & complaint state
    IF v_reason_code IS NULL AND v_selected_officer_id IS NOT NULL THEN
      PERFORM pg_catalog.set_config('reportly.officer_assign_actor', 'system_ai', true);

      UPDATE public.complaints c
      SET assigned_officer_id = v_selected_officer_id,
          updated_at = v_now
      WHERE c.id = p_complaint_id
        AND c.department_id = v_comp_department_id
        AND c.assigned_officer_id IS NULL
        AND c.status NOT IN (
          'resolved'::public.complaint_status,
          'rejected'::public.complaint_status,
          'not_confirmed_by_citizen'::public.complaint_status
        )
        AND EXISTS (
          SELECT 1
          FROM public.officers o
          WHERE o.id = v_selected_officer_id
            AND o.is_active = TRUE
            AND o.department_id = c.department_id
        );

      GET DIAGNOSTICS v_rows_updated = ROW_COUNT;

      IF v_rows_updated = 1 THEN
        INSERT INTO public.officer_assignment_events (
          complaint_id, actor_type, department_id, prev_officer_id, new_officer_id,
          proposed_officer_id, mode, workload_snapshot, applied, is_ai_override, reason_code, created_at
        ) VALUES (
          p_complaint_id, 'system_ai', v_comp_department_id, NULL, v_selected_officer_id,
          v_selected_officer_id, 'active', v_workload_snapshot, TRUE, FALSE, 'assigned', v_now
        )
        ON CONFLICT (complaint_id) WHERE actor_type = 'system_ai' DO NOTHING;

        UPDATE public.complaint_officer_triage_queue
        SET resolved_at = v_now,
            updated_at = v_now
        WHERE complaint_id = p_complaint_id
          AND resolved_at IS NULL;

        RETURN jsonb_build_object(
          'mode', 'active',
          'applied', true,
          'assigned_officer_id', v_selected_officer_id,
          'workload_snapshot', v_workload_snapshot
        );
      ELSE
        v_reason_code := 'already_assigned';
      END IF;
    END IF;

    -- Active mode fallback -> manual officer triage queue
    v_reason_code := COALESCE(v_reason_code, 'error');

    INSERT INTO public.officer_assignment_events (
      complaint_id, actor_type, department_id, proposed_officer_id,
      mode, workload_snapshot, applied, reason_code, created_at
    ) VALUES (
      p_complaint_id, 'system_ai', v_comp_department_id, v_selected_officer_id,
      'active', v_workload_snapshot, FALSE, v_reason_code, v_now
    )
    ON CONFLICT (complaint_id) WHERE actor_type = 'system_ai' DO NOTHING;

    INSERT INTO public.complaint_officer_triage_queue (
      complaint_id, department_id, reason_code, mode, proposed_officer_id, workload_snapshot, created_at, updated_at
    ) VALUES (
      p_complaint_id, v_comp_department_id, v_reason_code, 'active', v_selected_officer_id, v_workload_snapshot, v_now, v_now
    )
    ON CONFLICT (complaint_id) DO UPDATE SET
      department_id = EXCLUDED.department_id,
      reason_code = CASE WHEN public.complaint_officer_triage_queue.resolved_at IS NULL THEN EXCLUDED.reason_code ELSE public.complaint_officer_triage_queue.reason_code END,
      mode = EXCLUDED.mode,
      proposed_officer_id = EXCLUDED.proposed_officer_id,
      workload_snapshot = EXCLUDED.workload_snapshot,
      updated_at = v_now;

    RETURN jsonb_build_object(
      'mode', 'active',
      'applied', false,
      'reason_code', v_reason_code,
      'proposed_officer_id', v_selected_officer_id,
      'workload_snapshot', v_workload_snapshot
    );

  EXCEPTION WHEN OTHERS THEN
    BEGIN
      INSERT INTO public.complaint_officer_triage_queue (
        complaint_id, department_id, reason_code, mode, workload_snapshot, created_at, updated_at
      ) VALUES (
        p_complaint_id,
        v_comp_department_id,
        'error',
        v_mode,
        jsonb_build_object('reason', 'error', 'sqlstate', SQLSTATE, 'mode', v_mode),
        v_now,
        v_now
      )
      ON CONFLICT (complaint_id) DO NOTHING;
    EXCEPTION WHEN OTHERS THEN
      NULL;
    END;

    RETURN jsonb_build_object(
      'mode', v_mode,
      'applied', false,
      'reason_code', 'error',
      'error_sqlstate', SQLSTATE
    );
  END;
END;
$$;

ALTER FUNCTION public.evaluate_and_assign_officer_ai(UUID, TEXT, INT, BOOLEAN) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.evaluate_and_assign_officer_ai(UUID, TEXT, INT, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.evaluate_and_assign_officer_ai(UUID, TEXT, INT, BOOLEAN) TO service_role;

-- -----------------------------------------------------------------------------
-- 6. Final Privilege & RLS Audit Block
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_tbl TEXT;
  v_relacl aclitem[];
  v_fn RECORD;
BEGIN
  FOREACH v_tbl IN ARRAY ARRAY[
    'officer_assignment_events',
    'complaint_officer_triage_queue'
  ] LOOP
    SELECT c.relacl
    INTO v_relacl
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relname = v_tbl
      AND c.relrowsecurity = TRUE
      AND c.relforcerowsecurity = TRUE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Audit Failed: RLS and FORCE ROW LEVEL SECURITY must be enabled on public.%', v_tbl;
    END IF;

    IF pg_catalog.has_table_privilege('anon', 'public.' || v_tbl, 'SELECT')
       OR pg_catalog.has_table_privilege('anon', 'public.' || v_tbl, 'INSERT')
       OR pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'INSERT')
       OR pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'UPDATE')
       OR pg_catalog.has_table_privilege('authenticated', 'public.' || v_tbl, 'DELETE') THEN
      RAISE EXCEPTION 'Audit Failed: Excessive table privilege detected on public.%', v_tbl;
    END IF;
  END LOOP;

  FOR v_fn IN (
    SELECT p.oid, p.proname
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'evaluate_and_assign_officer_ai'
  ) LOOP
    IF pg_catalog.has_function_privilege('anon', v_fn.oid, 'EXECUTE')
       OR pg_catalog.has_function_privilege('authenticated', v_fn.oid, 'EXECUTE')
       OR NOT pg_catalog.has_function_privilege('service_role', v_fn.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Audit Failed: Function public.%() must allow EXECUTE strictly for service_role.', v_fn.proname;
    END IF;
  END LOOP;
END $$;
$install$;
END;
$stage$;

-- Complaint screening
DO $stage$
BEGIN
  IF to_regclass('public.complaint_screening_events') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Precondition Checks
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing TEXT;
BEGIN
  SELECT pg_catalog.string_agg(req.label, ', ')
  INTO v_missing
  FROM (
    SELECT 'table public.complaints' AS label WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaints'
    )
    UNION ALL
    SELECT 'table public.profiles' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'profiles'
    )
    UNION ALL
    SELECT 'table public.ai_decisions' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'ai_decisions'
    )
    UNION ALL
    SELECT 'table public.complaint_duplicate_links' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_duplicate_links'
    )
    UNION ALL
    SELECT 'table public.complaint_status_history' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_status_history'
    )
    UNION ALL
    SELECT 'table public.complaint_assignment_audit' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_assignment_audit'
    )
    UNION ALL
    SELECT 'table storage.objects' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'storage' AND table_name = 'objects'
    )
    UNION ALL
    SELECT 'function public.is_admin()' WHERE NOT EXISTS (
      SELECT 1
      FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'is_admin' AND p.pronargs = 0
    )
  ) req;

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Missing required prerequisite(s): %', v_missing;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Phase 9.5 Tables (Admin-Only via FORCE RLS)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.complaint_screening_reviews (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  screening_version TEXT NOT NULL DEFAULT 'v1.0' CHECK (
    pg_catalog.char_length(pg_catalog.btrim(screening_version)) BETWEEN 1 AND 64
  ),
  model_name TEXT NOT NULL DEFAULT 'deterministic_rules' CHECK (
    pg_catalog.char_length(pg_catalog.btrim(model_name)) BETWEEN 1 AND 100
  ),
  prompt_version TEXT NOT NULL DEFAULT 'v1.0' CHECK (
    pg_catalog.char_length(pg_catalog.btrim(prompt_version)) BETWEEN 1 AND 64
  ),
  mode TEXT NOT NULL CHECK (mode IN ('shadow', 'active')),
  risk_level TEXT NOT NULL CHECK (risk_level IN ('low', 'medium', 'high')),
  confidence DOUBLE PRECISION NOT NULL CHECK (
    confidence >= 0.0
    AND confidence <= 1.0
    AND confidence <> 'NaN'::double precision
    AND confidence <> 'Infinity'::double precision
    AND confidence <> '-Infinity'::double precision
  ),
  reason_codes TEXT[] NOT NULL DEFAULT ARRAY[]::TEXT[] CHECK (
    reason_codes <@ ARRAY[
      'duplicate_spam',
      'no_evidence',
      'gibberish',
      'rate_abuse',
      'needs_clarification'
    ]::TEXT[]
  ),
  operational_flags TEXT[] NOT NULL DEFAULT ARRAY[]::TEXT[] CHECK (
    operational_flags <@ ARRAY[
      'duplicate_suspected',
      'duplicate_confirmed',
      'duplicate_missing',
      'outside_service_area',
      'low_confidence',
      'insufficient_metrics',
      'error'
    ]::TEXT[]
  ),
  used_gemini BOOLEAN NOT NULL DEFAULT FALSE,
  ai_decision_id UUID NULL REFERENCES public.ai_decisions(id) ON DELETE RESTRICT,
  would_advance BOOLEAN NOT NULL DEFAULT FALSE,
  applied_advance BOOLEAN NOT NULL DEFAULT FALSE,
  review_status TEXT NOT NULL CHECK (
    review_status IN (
      'clear',
      'needs_review',
      'priority_review',
      'ai_advanced',
      'dismissed',
      'confirmed_suspicious',
      'needs_info_resolved',
      'reverted'
    )
  ),
  admin_decision TEXT NOT NULL DEFAULT 'none' CHECK (
    admin_decision IN ('none', 'confirmed_suspicious', 'false_alarm', 'needs_info_resolved')
  ),
  advancement_outcome TEXT NOT NULL DEFAULT 'none' CHECK (
    advancement_outcome IN ('none', 'pending_review', 'kept', 'reverted')
  ),
  decided_by UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  decided_at TIMESTAMPTZ NULL,
  decision_reason TEXT NULL CHECK (
    decision_reason IS NULL OR pg_catalog.char_length(decision_reason) <= 500
  ),
  signals_snapshot JSONB NULL,
  accuracy_snapshot JSONB NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT uidx_screening_complaint_version UNIQUE (complaint_id, screening_version)
);

COMMENT ON TABLE public.complaint_screening_reviews IS
  'Phase 9.5 screening state per (complaint_id, screening_version). Fairness rule: ward, language, name, and demographics are NEVER risk inputs. Admin-only via FORCE RLS.';

CREATE INDEX IF NOT EXISTS idx_screening_reviews_status_risk_created
  ON public.complaint_screening_reviews (review_status, risk_level, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_screening_reviews_complaint_updated
  ON public.complaint_screening_reviews (complaint_id, updated_at DESC);

CREATE TABLE IF NOT EXISTS public.complaint_screening_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  screening_review_id UUID NULL REFERENCES public.complaint_screening_reviews(id) ON DELETE RESTRICT,
  ai_decision_id UUID NULL REFERENCES public.ai_decisions(id) ON DELETE RESTRICT,
  actor_type TEXT NOT NULL CHECK (actor_type IN ('system_ai', 'staff')),
  actor_id UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  event_type TEXT NOT NULL CHECK (
    event_type IN (
      'evaluated',
      'flagged_for_review',
      'workflow_advanced',
      'admin_confirmed_suspicious',
      'admin_dismissed_flag',
      'admin_resolved_info',
      'admin_kept_advancement',
      'admin_reverted_advancement',
      'error'
    )
  ),
  mode TEXT NOT NULL CHECK (mode IN ('off', 'shadow', 'active')),
  screening_version TEXT NOT NULL DEFAULT 'v1.0',
  model_name TEXT NULL,
  prompt_version TEXT NULL,
  risk_level TEXT NULL CHECK (risk_level IS NULL OR risk_level IN ('low', 'medium', 'high')),
  confidence DOUBLE PRECISION NULL CHECK (
    confidence IS NULL OR (
      confidence >= 0.0
      AND confidence <= 1.0
      AND confidence <> 'NaN'::double precision
      AND confidence <> 'Infinity'::double precision
      AND confidence <> '-Infinity'::double precision
    )
  ),
  reason_codes TEXT[] NOT NULL DEFAULT ARRAY[]::TEXT[],
  operational_flags TEXT[] NOT NULL DEFAULT ARRAY[]::TEXT[],
  would_advance BOOLEAN NOT NULL DEFAULT FALSE,
  applied BOOLEAN NOT NULL DEFAULT FALSE,
  previous_status public.complaint_status NULL,
  resulting_status public.complaint_status NULL,
  signals_snapshot JSONB NULL,
  accuracy_snapshot JSONB NULL,
  notes TEXT NULL CHECK (notes IS NULL OR pg_catalog.char_length(notes) <= 500),
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

COMMENT ON TABLE public.complaint_screening_events IS
  'Immutable append-only audit log of Phase 9.5 system_ai evaluations, submitted -> under_review advancements, and staff screening reviews/overrides.';

CREATE INDEX IF NOT EXISTS idx_screening_events_complaint_created
  ON public.complaint_screening_events (complaint_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.ai_screening_accuracy_metrics (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  model_name TEXT NOT NULL CHECK (
    pg_catalog.char_length(pg_catalog.btrim(model_name)) BETWEEN 1 AND 100
  ),
  prompt_version TEXT NOT NULL CHECK (
    pg_catalog.char_length(pg_catalog.btrim(prompt_version)) BETWEEN 1 AND 64
  ),
  screening_version TEXT NOT NULL CHECK (
    pg_catalog.char_length(pg_catalog.btrim(screening_version)) BETWEEN 1 AND 64
  ),
  sample_size INT NOT NULL DEFAULT 0 CHECK (sample_size >= 0),
  agreed_count INT NOT NULL DEFAULT 0 CHECK (agreed_count >= 0),
  disagreed_count INT NOT NULL DEFAULT 0 CHECK (disagreed_count >= 0),
  rejected_count INT NOT NULL DEFAULT 0 CHECK (rejected_count >= 0),
  rejection_rate DOUBLE PRECISION NULL CHECK (
    rejection_rate IS NULL OR (rejection_rate >= 0.0 AND rejection_rate <= 1.0)
  ),
  accuracy DOUBLE PRECISION NULL CHECK (
    accuracy IS NULL OR (accuracy >= 0.0 AND accuracy <= 1.0)
  ),
  measured_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT uidx_screening_accuracy_version UNIQUE (model_name, prompt_version, screening_version)
);

COMMENT ON TABLE public.ai_screening_accuracy_metrics IS
  'Measured workflow-advancement accuracy per (model_name, prompt_version, screening_version). Intentionally NEVER segmented by ward or demographics.';

-- -----------------------------------------------------------------------------
-- 3. Immutability Guards on complaint_screening_events
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_immutable_screening_events()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Complaint screening events are append-only and cannot be updated or deleted.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_screening_events() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_screening_events() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_immutable_screening_events ON public.complaint_screening_events;
CREATE TRIGGER trg_guard_immutable_screening_events
  BEFORE UPDATE OR DELETE ON public.complaint_screening_events
  FOR EACH ROW EXECUTE FUNCTION public.guard_immutable_screening_events();

CREATE OR REPLACE FUNCTION public.guard_immutable_screening_events_truncate()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Truncating complaint screening events is prohibited.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_screening_events_truncate() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_screening_events_truncate() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_immutable_screening_events_truncate ON public.complaint_screening_events;
CREATE TRIGGER trg_guard_immutable_screening_events_truncate
  BEFORE TRUNCATE ON public.complaint_screening_events
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_immutable_screening_events_truncate();

-- -----------------------------------------------------------------------------
-- 4. FORCE Row Level Security (Admin SELECT Only; Zero Direct Writes)
-- -----------------------------------------------------------------------------
ALTER TABLE public.complaint_screening_reviews ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaint_screening_reviews FORCE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.complaint_screening_reviews FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.complaint_screening_reviews TO authenticated;

DROP POLICY IF EXISTS "Admins can read screening reviews" ON public.complaint_screening_reviews;
CREATE POLICY "Admins can read screening reviews"
  ON public.complaint_screening_reviews
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_admin()));

ALTER TABLE public.complaint_screening_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaint_screening_events FORCE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.complaint_screening_events FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.complaint_screening_events TO authenticated;

DROP POLICY IF EXISTS "Admins can read screening events" ON public.complaint_screening_events;
CREATE POLICY "Admins can read screening events"
  ON public.complaint_screening_events
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_admin()));

ALTER TABLE public.ai_screening_accuracy_metrics ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ai_screening_accuracy_metrics FORCE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.ai_screening_accuracy_metrics FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.ai_screening_accuracy_metrics TO authenticated;

DROP POLICY IF EXISTS "Admins can read screening accuracy metrics" ON public.ai_screening_accuracy_metrics;
CREATE POLICY "Admins can read screening accuracy metrics"
  ON public.ai_screening_accuracy_metrics
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_admin()));

-- -----------------------------------------------------------------------------
-- 5. Read-Only Helper: public.is_complaint_screening_flagged(UUID)
-- -----------------------------------------------------------------------------
-- Returns TRUE if an unresolved suspicious/borderline/reverted Phase 9.5 state
-- exists for the complaint. Strictly service_role only so citizens cannot probe.
CREATE OR REPLACE FUNCTION public.is_complaint_screening_flagged(
  p_complaint_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_flagged BOOLEAN := FALSE;
BEGIN
  IF p_complaint_id IS NULL THEN
    RETURN TRUE;
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM public.complaint_screening_reviews r
    WHERE r.complaint_id = p_complaint_id
      AND (
        r.review_status IN ('needs_review', 'priority_review', 'confirmed_suspicious', 'reverted')
        OR r.admin_decision = 'confirmed_suspicious'
        OR r.advancement_outcome = 'reverted'
      )
  ) INTO v_flagged;

  RETURN COALESCE(v_flagged, FALSE);
EXCEPTION WHEN OTHERS THEN
  -- Fail closed on helper error; Python checks handle mode semantics (off/shadow vs active)
  RETURN TRUE;
END;
$$;

ALTER FUNCTION public.is_complaint_screening_flagged(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.is_complaint_screening_flagged(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_complaint_screening_flagged(UUID) TO service_role;

-- -----------------------------------------------------------------------------
-- 6. Read-Only Gate State Helper for 9.2 / 9.3 Ordering & Active Mode Guard
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_complaint_screening_gate_state(
  p_complaint_id UUID,
  p_screening_version TEXT DEFAULT 'v1.0'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_version TEXT := COALESCE(NULLIF(pg_catalog.btrim(p_screening_version), ''), 'v1.0');
  v_found BOOLEAN := FALSE;
  v_mode TEXT := NULL;
  v_risk_level TEXT := NULL;
  v_review_status TEXT := NULL;
  v_admin_decision TEXT := NULL;
  v_adv_outcome TEXT := NULL;
  v_flagged BOOLEAN := FALSE;
  v_completed BOOLEAN := FALSE;
BEGIN
  IF p_complaint_id IS NULL THEN
    RETURN jsonb_build_object('found', false, 'completed', false, 'flagged', true);
  END IF;

  SELECT
    r.mode,
    r.risk_level,
    r.review_status,
    r.admin_decision,
    r.advancement_outcome
  INTO
    v_mode,
    v_risk_level,
    v_review_status,
    v_admin_decision,
    v_adv_outcome
  FROM public.complaint_screening_reviews r
  WHERE r.complaint_id = p_complaint_id
    AND r.screening_version = v_version
  LIMIT 1;
  v_found := FOUND;

  IF v_found THEN
    v_completed := NOT ('error' = ANY (
      COALESCE(
        (SELECT sr.operational_flags FROM public.complaint_screening_reviews sr
         WHERE sr.complaint_id = p_complaint_id AND sr.screening_version = v_version LIMIT 1),
        ARRAY[]::TEXT[]
      )
    ));
    v_flagged := (
      v_review_status IN ('needs_review', 'priority_review', 'confirmed_suspicious', 'reverted')
      OR v_admin_decision = 'confirmed_suspicious'
      OR v_adv_outcome = 'reverted'
    );
  END IF;

  RETURN jsonb_build_object(
    'found', v_found,
    'completed', v_completed,
    'flagged', v_flagged,
    'mode', v_mode,
    'risk_level', v_risk_level,
    'review_status', v_review_status,
    'admin_decision', v_admin_decision,
    'advancement_outcome', v_adv_outcome
  );
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object('found', false, 'completed', false, 'flagged', true, 'error', SQLSTATE);
END;
$$;

ALTER FUNCTION public.get_complaint_screening_gate_state(UUID, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_complaint_screening_gate_state(UUID, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_complaint_screening_gate_state(UUID, TEXT) TO service_role;

-- -----------------------------------------------------------------------------
-- 7. Per-Citizen AI Quota Count Helper (service_role only, omits citizen_id)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.count_screening_ai_decisions_for_citizen_since(
  p_complaint_id UUID,
  p_since TIMESTAMPTZ,
  p_exclude_id UUID DEFAULT NULL
)
RETURNS INT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_citizen_id UUID := NULL;
  v_count INT := 0;
BEGIN
  IF p_complaint_id IS NULL OR p_since IS NULL THEN
    RETURN 0;
  END IF;

  SELECT citizen_id INTO v_citizen_id
  FROM public.complaints
  WHERE id = p_complaint_id;

  IF NOT FOUND OR v_citizen_id IS NULL THEN
    RETURN 0;
  END IF;

  SELECT pg_catalog.count(*)::int
  INTO v_count
  FROM public.ai_decisions d
  JOIN public.complaints c ON c.id = d.complaint_id
  WHERE c.citizen_id = v_citizen_id
    AND d.feature = 'suspicious_claim_screening'
    AND d.created_at >= p_since
    AND d.status IN ('pending', 'completed')
    AND (p_exclude_id IS NULL OR d.id <> p_exclude_id);

  RETURN COALESCE(v_count, 0);
END;
$$;

ALTER FUNCTION public.count_screening_ai_decisions_for_citizen_since(UUID, TIMESTAMPTZ, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.count_screening_ai_decisions_for_citizen_since(UUID, TIMESTAMPTZ, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.count_screening_ai_decisions_for_citizen_since(UUID, TIMESTAMPTZ, UUID) TO service_role;

-- -----------------------------------------------------------------------------
-- 8. Read-Only Deterministic Signal & Duplicate Check RPC (service_role only)
-- -----------------------------------------------------------------------------
-- Gathers strictly non-demographic operational & abuse signals + runs the
-- read-only Phase 9.4 duplicate candidate search and existing link inspection.
-- Ward, language, name, phone, email are intentionally omitted from risk signals.
CREATE OR REPLACE FUNCTION public.get_screening_deterministic_signals(
  p_complaint_id UUID,
  p_screening_version TEXT DEFAULT 'v1.0',
  p_text_window_hours INT DEFAULT 24,
  p_dup_radius_meters DOUBLE PRECISION DEFAULT 250.0,
  p_dup_window_days INT DEFAULT 14
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_version TEXT := COALESCE(NULLIF(pg_catalog.btrim(p_screening_version), ''), 'v1.0');
  v_text_hours INT := GREATEST(1, LEAST(COALESCE(p_text_window_hours, 24), 168));
  v_radius DOUBLE PRECISION := GREATEST(1.0, LEAST(COALESCE(p_dup_radius_meters, 250.0), 50000.0));
  v_dup_days INT := GREATEST(1, LEAST(COALESCE(p_dup_window_days, 14), 365));

  -- Target complaint scalars (NO RECORD variables)
  v_comp_found BOOLEAN := FALSE;
  v_comp_citizen_id UUID := NULL;
  v_comp_title VARCHAR(255) := NULL;
  v_comp_category VARCHAR(50) := NULL;
  v_comp_description TEXT := NULL;
  v_comp_priority TEXT := NULL;
  v_comp_status TEXT := NULL;
  v_comp_image_url TEXT := NULL;
  v_comp_latitude DOUBLE PRECISION := NULL;
  v_comp_longitude DOUBLE PRECISION := NULL;
  v_comp_created_at TIMESTAMPTZ := NULL;

  -- Prior admin decision / review state
  v_review_found BOOLEAN := FALSE;
  v_existing_admin_decision TEXT := 'none';
  v_existing_adv_outcome TEXT := 'none';
  v_admin_touched BOOLEAN := FALSE;

  -- Evidence check scalars
  v_storage_found BOOLEAN := FALSE;
  v_storage_mime TEXT := NULL;
  v_storage_size BIGINT := -1;
  v_storage_etag TEXT := NULL;
  v_reused_photo_count INT := 0;

  -- Rate & repeated-text scalars
  v_rate_1h INT := 0;
  v_rate_24h INT := 0;
  v_recent_texts JSONB := '[]'::jsonb;

  -- Duplicate check scalars
  v_dup_suspected_count INT := 0;
  v_dup_confirmed_count INT := 0;
  v_dup_candidate_count INT := 0;
  v_dup_check_ok BOOLEAN := TRUE;
BEGIN
  IF p_complaint_id IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT
    c.citizen_id,
    c.title,
    c.category,
    c.description,
    c.priority::text,
    c.status::text,
    c.image_url,
    c.latitude,
    c.longitude,
    c.created_at
  INTO
    v_comp_citizen_id,
    v_comp_title,
    v_comp_category,
    v_comp_description,
    v_comp_priority,
    v_comp_status,
    v_comp_image_url,
    v_comp_latitude,
    v_comp_longitude,
    v_comp_created_at
  FROM public.complaints c
  WHERE c.id = p_complaint_id;
  v_comp_found := FOUND;

  IF NOT v_comp_found THEN
    RETURN NULL;
  END IF;

  -- Check existing screening decision (protect dismissed/decided flags from re-flagging)
  SELECT r.admin_decision, r.advancement_outcome
  INTO v_existing_admin_decision, v_existing_adv_outcome
  FROM public.complaint_screening_reviews r
  WHERE r.complaint_id = p_complaint_id
    AND r.screening_version = v_version
  LIMIT 1;
  v_review_found := FOUND;

  -- Check if staff already acted on status or assignment
  SELECT (
    EXISTS (
      SELECT 1 FROM public.complaint_status_history h
      WHERE h.complaint_id = p_complaint_id
        AND (h.status <> 'submitted'::public.complaint_status OR h.actor_id IS DISTINCT FROM v_comp_citizen_id)
    )
    OR EXISTS (
      SELECT 1 FROM public.complaint_assignment_audit caa
      WHERE caa.complaint_id = p_complaint_id
    )
  ) INTO v_admin_touched;

  -- Citizen submission rates (including target complaint)
  SELECT pg_catalog.count(*)::int
  INTO v_rate_1h
  FROM public.complaints c
  WHERE c.citizen_id = v_comp_citizen_id
    AND c.created_at >= (v_comp_created_at - INTERVAL '1 hour')
    AND c.created_at <= (v_comp_created_at + INTERVAL '5 minutes');

  SELECT pg_catalog.count(*)::int
  INTO v_rate_24h
  FROM public.complaints c
  WHERE c.citizen_id = v_comp_citizen_id
    AND c.created_at >= (v_comp_created_at - INTERVAL '24 hours')
    AND c.created_at <= (v_comp_created_at + INTERVAL '5 minutes');

  -- Recent complaints by the same citizen for deterministic near-identical text check
  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', prev.id,
        'title', prev.title,
        'description', prev.description
      )
      ORDER BY prev.created_at DESC
    ),
    '[]'::jsonb
  )
  INTO v_recent_texts
  FROM (
    SELECT c.id, c.title, c.description, c.created_at
    FROM public.complaints c
    WHERE c.citizen_id = v_comp_citizen_id
      AND c.id <> p_complaint_id
      AND c.created_at >= (v_comp_created_at - pg_catalog.make_interval(hours => v_text_hours))
      AND c.created_at <= (v_comp_created_at + INTERVAL '5 minutes')
    ORDER BY c.created_at DESC
    LIMIT 20
  ) prev;

  -- Storage object & photo reuse checks (no demographic or citizen PII returned)
  IF v_comp_image_url IS NOT NULL AND pg_catalog.btrim(v_comp_image_url) <> '' THEN
    SELECT
      COALESCE(so.metadata->>'mimetype', ''),
      COALESCE((so.metadata->>'size')::bigint, -1),
      NULLIF(pg_catalog.btrim(COALESCE(so.metadata->>'eTag', '')), '')
    INTO v_storage_mime, v_storage_size, v_storage_etag
    FROM storage.objects so
    WHERE so.bucket_id = 'complaint-images'
      AND so.name = v_comp_image_url
    LIMIT 1;
    v_storage_found := FOUND;

    SELECT pg_catalog.count(*)::int
    INTO v_reused_photo_count
    FROM public.complaints c
    LEFT JOIN storage.objects so
      ON so.bucket_id = 'complaint-images' AND so.name = c.image_url
    WHERE c.citizen_id = v_comp_citizen_id
      AND c.id <> p_complaint_id
      AND c.created_at >= (v_comp_created_at - INTERVAL '30 days')
      AND (
        c.image_url = v_comp_image_url
        OR (
          v_storage_etag IS NOT NULL
          AND v_storage_size > 0
          AND NULLIF(pg_catalog.btrim(COALESCE(so.metadata->>'eTag', '')), '') = v_storage_etag
          AND COALESCE((so.metadata->>'size')::bigint, -1) = v_storage_size
        )
      );
  END IF;

  -- Existing 9.4 duplicate links check (suspected / confirmed block; not_duplicate does not)
  BEGIN
    SELECT
      pg_catalog.count(*) FILTER (WHERE dl.status = 'suspected')::int,
      pg_catalog.count(*) FILTER (WHERE dl.status = 'confirmed_duplicate')::int
    INTO v_dup_suspected_count, v_dup_confirmed_count
    FROM public.complaint_duplicate_links dl
    WHERE dl.complaint_id = p_complaint_id
       OR dl.candidate_complaint_id = p_complaint_id;

    -- Read-only geospatial candidate check matching Phase 9.4 rules (fails closed on error)
    IF v_comp_latitude IS NOT NULL AND v_comp_longitude IS NOT NULL THEN
      SELECT pg_catalog.count(*)::int
      INTO v_dup_candidate_count
      FROM public.complaints c
      WHERE c.id <> p_complaint_id
        AND c.category = v_comp_category
        AND c.status IN (
          'submitted'::public.complaint_status,
          'under_review'::public.complaint_status,
          'in_progress'::public.complaint_status
        )
        AND c.latitude IS NOT NULL
        AND c.longitude IS NOT NULL
        AND c.created_at >= (v_comp_created_at - pg_catalog.make_interval(days => v_dup_days))
        AND c.created_at <= (v_comp_created_at + INTERVAL '5 minutes')
        AND (
          2.0 * 6371000.0 * pg_catalog.asin(
            pg_catalog.sqrt(
              LEAST(
                1.0::double precision,
                pg_catalog.power(pg_catalog.sin(pg_catalog.radians(c.latitude - v_comp_latitude) / 2.0), 2)
                + pg_catalog.cos(pg_catalog.radians(v_comp_latitude))
                * pg_catalog.cos(pg_catalog.radians(c.latitude))
                * pg_catalog.power(pg_catalog.sin(pg_catalog.radians(c.longitude - v_comp_longitude) / 2.0), 2)
              )
            )
          )
        ) <= v_radius
        AND NOT EXISTS (
          SELECT 1
          FROM public.complaint_duplicate_links dl
          WHERE LEAST(dl.complaint_id, dl.candidate_complaint_id) = LEAST(p_complaint_id, c.id)
            AND GREATEST(dl.complaint_id, dl.candidate_complaint_id) = GREATEST(p_complaint_id, c.id)
            AND dl.status = 'not_duplicate'
        );
    END IF;
  EXCEPTION WHEN OTHERS THEN
    v_dup_check_ok := FALSE;
  END;

  -- Note: strictly omit citizen_id, ward, full_name, phone, email, and street location
  RETURN jsonb_build_object(
    'id', p_complaint_id,
    'title', v_comp_title,
    'category', v_comp_category,
    'description', v_comp_description,
    'priority', v_comp_priority,
    'status', v_comp_status,
    'has_coordinates', (v_comp_latitude IS NOT NULL AND v_comp_longitude IS NOT NULL),
    'latitude', v_comp_latitude,
    'longitude', v_comp_longitude,
    'image_url_present', (v_comp_image_url IS NOT NULL AND pg_catalog.btrim(v_comp_image_url) <> ''),
    'storage_object_found', v_storage_found,
    'storage_mime', v_storage_mime,
    'storage_size', v_storage_size,
    'reused_photo_count', v_reused_photo_count,
    'rate_1h', v_rate_1h,
    'rate_24h', v_rate_24h,
    'recent_texts', v_recent_texts,
    'dup_check_ok', v_dup_check_ok,
    'dup_suspected_count', v_dup_suspected_count,
    'dup_confirmed_count', v_dup_confirmed_count,
    'dup_candidate_count', v_dup_candidate_count,
    'review_found', v_review_found,
    'existing_admin_decision', COALESCE(v_existing_admin_decision, 'none'),
    'existing_advancement_outcome', COALESCE(v_existing_adv_outcome, 'none'),
    'admin_touched', COALESCE(v_admin_touched, FALSE)
  );
END;
$$;

ALTER FUNCTION public.get_screening_deterministic_signals(UUID, TEXT, INT, DOUBLE PRECISION, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_screening_deterministic_signals(UUID, TEXT, INT, DOUBLE PRECISION, INT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_screening_deterministic_signals(UUID, TEXT, INT, DOUBLE PRECISION, INT) TO service_role;

-- -----------------------------------------------------------------------------
-- 9. Refresh Workflow-Advancement Accuracy Metrics (Amendment C & Decision 6)
-- -----------------------------------------------------------------------------
-- Exact formula:
--   Includes reviewed predictions where would_advance = TRUE, grouped strictly
--   by (model_name, prompt_version, screening_version) -- NEVER by ward.
--   - Disagree: admin rejected at ANY stage (current status = 'rejected' OR
--               rejected history entry), OR admin_decision = 'confirmed_suspicious',
--               OR advancement_outcome = 'reverted'.
--   - Agree: NOT disagreed AND (admin moved complaint to under_review with
--            actor_id IS NOT NULL, OR advancement_outcome = 'kept').
--   - Excluded: untouched complaints without admin outcome / review.
--   Stores sample_size, agreed_count, disagreed_count, rejected_count,
--   rejection_rate = rejected_count / sample_size, and accuracy = agreed / sample_size.
CREATE OR REPLACE FUNCTION public.refresh_ai_screening_accuracy_metrics(
  p_model_name TEXT DEFAULT NULL,
  p_prompt_version TEXT DEFAULT NULL,
  p_screening_version TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_upserted INT := 0;
BEGIN
  WITH labeled_samples AS (
    SELECT
      r.model_name,
      r.prompt_version,
      r.screening_version,
      (
        c.status = 'rejected'::public.complaint_status
        OR EXISTS (
          SELECT 1
          FROM public.complaint_status_history hr
          WHERE hr.complaint_id = r.complaint_id
            AND hr.status = 'rejected'::public.complaint_status
        )
      ) AS is_rejected,
      (
        c.status = 'rejected'::public.complaint_status
        OR EXISTS (
          SELECT 1
          FROM public.complaint_status_history hr
          WHERE hr.complaint_id = r.complaint_id
            AND hr.status = 'rejected'::public.complaint_status
        )
        OR r.admin_decision = 'confirmed_suspicious'
        OR r.advancement_outcome = 'reverted'
      ) AS is_disagree,
      (
        EXISTS (
          SELECT 1
          FROM public.complaint_status_history hu
          WHERE hu.complaint_id = r.complaint_id
            AND hu.status = 'under_review'::public.complaint_status
            AND hu.actor_id IS NOT NULL
        )
        OR r.advancement_outcome = 'kept'
      ) AS is_admin_moved_under_review
    FROM public.complaint_screening_reviews r
    JOIN public.complaints c ON c.id = r.complaint_id
    WHERE r.would_advance = TRUE
      AND (p_model_name IS NULL OR r.model_name = pg_catalog.btrim(p_model_name))
      AND (p_prompt_version IS NULL OR r.prompt_version = pg_catalog.btrim(p_prompt_version))
      AND (p_screening_version IS NULL OR r.screening_version = pg_catalog.btrim(p_screening_version))
  ),
  evaluated_samples AS (
    SELECT
      model_name,
      prompt_version,
      screening_version,
      is_rejected,
      is_disagree,
      (NOT is_disagree AND is_admin_moved_under_review) AS is_agree
    FROM labeled_samples
    WHERE is_disagree OR is_admin_moved_under_review
  ),
  aggregated AS (
    SELECT
      model_name,
      prompt_version,
      screening_version,
      pg_catalog.count(*)::int AS sample_size,
      pg_catalog.count(*) FILTER (WHERE is_agree)::int AS agreed_count,
      pg_catalog.count(*) FILTER (WHERE is_disagree)::int AS disagreed_count,
      pg_catalog.count(*) FILTER (WHERE is_rejected)::int AS rejected_count
    FROM evaluated_samples
    GROUP BY model_name, prompt_version, screening_version
  )
  INSERT INTO public.ai_screening_accuracy_metrics (
    model_name,
    prompt_version,
    screening_version,
    sample_size,
    agreed_count,
    disagreed_count,
    rejected_count,
    rejection_rate,
    accuracy,
    measured_at
  )
  SELECT
    a.model_name,
    a.prompt_version,
    a.screening_version,
    a.sample_size,
    a.agreed_count,
    a.disagreed_count,
    a.rejected_count,
    CASE WHEN a.sample_size > 0 THEN (a.rejected_count::double precision / a.sample_size::double precision) ELSE NULL END,
    CASE WHEN a.sample_size > 0 THEN (a.agreed_count::double precision / a.sample_size::double precision) ELSE NULL END,
    v_now
  FROM aggregated a
  ON CONFLICT (model_name, prompt_version, screening_version) DO UPDATE SET
    sample_size = EXCLUDED.sample_size,
    agreed_count = EXCLUDED.agreed_count,
    disagreed_count = EXCLUDED.disagreed_count,
    rejected_count = EXCLUDED.rejected_count,
    rejection_rate = EXCLUDED.rejection_rate,
    accuracy = EXCLUDED.accuracy,
    measured_at = EXCLUDED.measured_at;

  GET DIAGNOSTICS v_upserted = ROW_COUNT;

  RETURN jsonb_build_object('upserted_groups', v_upserted, 'measured_at', v_now);
END;
$$;

ALTER FUNCTION public.refresh_ai_screening_accuracy_metrics(TEXT, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.refresh_ai_screening_accuracy_metrics(TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_ai_screening_accuracy_metrics(TEXT, TEXT, TEXT) TO service_role;

-- -----------------------------------------------------------------------------
-- 10. Core Atomic Screening Record & Gated Advancement RPC (service_role only)
-- -----------------------------------------------------------------------------
-- Zero RECORD variables; scalar defaults + FOUND checks; no updated_at equality check.
-- Decision (1): When advancing submitted -> under_review, updates complaints.status
-- + complaints.updated_at and inserts into complaint_status_history copying the
-- exact manual under_review structure (title = 'Under Municipal Review',
-- public_description = NULL, internal_note = NULL, actor_id = NULL).
CREATE OR REPLACE FUNCTION public.record_and_evaluate_complaint_screening(
  p_complaint_id UUID,
  p_screening_version TEXT DEFAULT 'v1.0',
  p_mode TEXT DEFAULT 'shadow',
  p_risk_level TEXT DEFAULT 'low',
  p_confidence DOUBLE PRECISION DEFAULT 0.0,
  p_reason_codes TEXT[] DEFAULT ARRAY[]::TEXT[],
  p_operational_flags TEXT[] DEFAULT ARRAY[]::TEXT[],
  p_used_gemini BOOLEAN DEFAULT FALSE,
  p_ai_decision_id UUID DEFAULT NULL,
  p_model_name TEXT DEFAULT 'deterministic_rules',
  p_prompt_version TEXT DEFAULT 'v1.0',
  p_would_advance BOOLEAN DEFAULT FALSE,
  p_signals_snapshot JSONB DEFAULT NULL,
  p_min_samples INT DEFAULT 50,
  p_min_accuracy DOUBLE PRECISION DEFAULT 0.95,
  p_metrics_max_age_days INT DEFAULT 14,
  p_min_advance_confidence DOUBLE PRECISION DEFAULT 0.90
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_version TEXT := COALESCE(NULLIF(pg_catalog.btrim(p_screening_version), ''), 'v1.0');
  v_mode TEXT := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_mode, 'shadow')));
  v_risk TEXT := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_risk_level, 'medium')));
  v_conf DOUBLE PRECISION := GREATEST(0.0::double precision, LEAST(1.0::double precision, COALESCE(p_confidence, 0.0::double precision)));
  v_model TEXT := COALESCE(NULLIF(pg_catalog.btrim(p_model_name), ''), 'deterministic_rules');
  v_prompt_ver TEXT := COALESCE(NULLIF(pg_catalog.btrim(p_prompt_version), ''), 'v1.0');
  v_reasons TEXT[] := COALESCE(p_reason_codes, ARRAY[]::TEXT[]);
  v_op_flags TEXT[] := COALESCE(p_operational_flags, ARRAY[]::TEXT[]);
  v_would_advance BOOLEAN := COALESCE(p_would_advance, FALSE);
  v_min_samples INT := GREATEST(1, COALESCE(p_min_samples, 50));
  v_min_acc DOUBLE PRECISION := GREATEST(0.0::double precision, LEAST(1.0::double precision, COALESCE(p_min_accuracy, 0.95::double precision)));
  v_max_age_days INT := GREATEST(1, COALESCE(p_metrics_max_age_days, 14));
  v_min_adv_conf DOUBLE PRECISION := GREATEST(0.0::double precision, LEAST(1.0::double precision, COALESCE(p_min_advance_confidence, 0.90::double precision)));

  -- Complaint lock scalars (NO RECORD vars)
  v_comp_found BOOLEAN := FALSE;
  v_comp_citizen_id UUID := NULL;
  v_comp_status public.complaint_status := NULL;

  -- Existing review scalars
  v_existing_found BOOLEAN := FALSE;
  v_existing_id UUID := NULL;
  v_existing_admin_decision TEXT := 'none';
  v_existing_adv_outcome TEXT := 'none';
  v_existing_review_status TEXT := NULL;
  v_existing_op_flags TEXT[] := ARRAY[]::TEXT[];

  -- Metric gate scalars
  v_metric_found BOOLEAN := FALSE;
  v_metric_samples INT := 0;
  v_metric_acc DOUBLE PRECISION := NULL;
  v_metric_rej_rate DOUBLE PRECISION := NULL;
  v_metric_measured_at TIMESTAMPTZ := NULL;
  v_acc_gate_ok BOOLEAN := FALSE;
  v_acc_gate_reason TEXT := NULL;

  -- State transition & persistence scalars
  v_admin_touched BOOLEAN := FALSE;
  v_target_review_status TEXT := 'clear';
  v_applied_advance BOOLEAN := FALSE;
  v_adv_outcome TEXT := 'none';
  v_rows_updated INT := 0;
  v_review_id UUID := NULL;
  v_accuracy_snapshot JSONB := NULL;
  v_event_type TEXT := 'evaluated';
  v_prev_status public.complaint_status := NULL;
  v_res_status public.complaint_status := NULL;
BEGIN
  IF p_complaint_id IS NULL THEN
    RETURN jsonb_build_object('applied_advance', false, 'reason', 'invalid_complaint_id');
  END IF;

  IF v_mode NOT IN ('off', 'shadow', 'active') THEN
    v_mode := 'shadow';
  END IF;
  IF v_mode = 'off' THEN
    RETURN jsonb_build_object('mode', 'off', 'skipped', true, 'applied_advance', false);
  END IF;

  IF v_risk NOT IN ('low', 'medium', 'high') THEN
    v_risk := 'medium';
  END IF;

  BEGIN
    -- Lock complaint row atomically (Amendment E)
    SELECT c.citizen_id, c.status
    INTO v_comp_citizen_id, v_comp_status
    FROM public.complaints c
    WHERE c.id = p_complaint_id
    FOR UPDATE;
    v_comp_found := FOUND;

    IF NOT v_comp_found THEN
      RETURN jsonb_build_object('found', false, 'applied_advance', false);
    END IF;

    -- Idempotency & dismissed-flag protection
    SELECT
      r.id,
      r.admin_decision,
      r.advancement_outcome,
      r.review_status,
      r.operational_flags
    INTO
      v_existing_id,
      v_existing_admin_decision,
      v_existing_adv_outcome,
      v_existing_review_status,
      v_existing_op_flags
    FROM public.complaint_screening_reviews r
    WHERE r.complaint_id = p_complaint_id
      AND r.screening_version = v_version
    FOR UPDATE;
    v_existing_found := FOUND;

    IF v_existing_found THEN
      -- Dismissed or already decided flag MUST NEVER be overwritten / re-flagged for same version
      IF v_existing_admin_decision <> 'none'
         OR v_existing_adv_outcome <> 'none'
         OR NOT ('error' = ANY (COALESCE(v_existing_op_flags, ARRAY[]::TEXT[]))) THEN
        RETURN jsonb_build_object(
          'idempotent_hit', true,
          'review_id', v_existing_id,
          'review_status', v_existing_review_status,
          'admin_decision', v_existing_admin_decision,
          'applied_advance', false
        );
      END IF;
    END IF;

    -- Compute accuracy gate snapshot (always measured even in shadow for observability)
    SELECT m.sample_size, m.accuracy, m.rejection_rate, m.measured_at
    INTO v_metric_samples, v_metric_acc, v_metric_rej_rate, v_metric_measured_at
    FROM public.ai_screening_accuracy_metrics m
    WHERE m.model_name = v_model
      AND m.prompt_version = v_prompt_ver
      AND m.screening_version = v_version
    LIMIT 1;
    v_metric_found := FOUND;

    IF NOT v_metric_found THEN
      v_metric_samples := 0;
      v_metric_acc := NULL;
      v_metric_rej_rate := NULL;
      v_metric_measured_at := NULL;
      v_acc_gate_reason := 'no_metrics';
    ELSIF v_metric_samples < v_min_samples THEN
      v_acc_gate_reason := 'insufficient_samples';
    ELSIF v_metric_measured_at IS NULL OR v_metric_measured_at < (v_now - pg_catalog.make_interval(days => v_max_age_days)) THEN
      v_acc_gate_reason := 'stale_metrics';
    ELSIF v_metric_acc IS NULL OR v_metric_acc < v_min_acc THEN
      v_acc_gate_reason := 'low_accuracy';
    ELSIF v_conf < v_min_adv_conf THEN
      v_acc_gate_reason := 'low_confidence';
    ELSE
      v_acc_gate_ok := TRUE;
      v_acc_gate_reason := 'passed';
    END IF;

    v_accuracy_snapshot := jsonb_build_object(
      'model_name', v_model,
      'prompt_version', v_prompt_ver,
      'screening_version', v_version,
      'sample_size', v_metric_samples,
      'min_samples', v_min_samples,
      'accuracy', v_metric_acc,
      'min_accuracy', v_min_acc,
      'rejection_rate', v_metric_rej_rate,
      'measured_at', v_metric_measured_at,
      'max_age_days', v_max_age_days,
      'confidence', v_conf,
      'min_advance_confidence', v_min_adv_conf,
      'passed', v_acc_gate_ok,
      'gate_reason', v_acc_gate_reason
    );

    -- Determine target review_status & whether active advancement executes
    IF v_risk = 'high' THEN
      v_target_review_status := 'priority_review';
      v_event_type := 'flagged_for_review';
    ELSIF v_risk = 'medium' OR COALESCE(pg_catalog.array_length(v_reasons, 1), 0) > 0 THEN
      v_target_review_status := 'needs_review';
      v_event_type := 'flagged_for_review';
    ELSE
      v_target_review_status := 'clear';
      v_event_type := 'evaluated';
    END IF;

    IF v_mode = 'active'
       AND v_risk = 'low'
       AND v_would_advance
       AND COALESCE(pg_catalog.array_length(v_reasons, 1), 0) = 0
       AND COALESCE(pg_catalog.array_length(v_op_flags, 1), 0) = 0
       AND v_acc_gate_ok
       AND v_comp_status = 'submitted'::public.complaint_status THEN

      -- Amendment E: verify untouched by admin in history or assignment audit (no updated_at equality check)
      SELECT (
        EXISTS (
          SELECT 1 FROM public.complaint_status_history h
          WHERE h.complaint_id = p_complaint_id
            AND (h.status <> 'submitted'::public.complaint_status OR h.actor_id IS DISTINCT FROM v_comp_citizen_id)
        )
        OR EXISTS (
          SELECT 1 FROM public.complaint_assignment_audit caa
          WHERE caa.complaint_id = p_complaint_id
        )
      ) INTO v_admin_touched;

      IF NOT COALESCE(v_admin_touched, FALSE) THEN
        -- Exact copy of manual submitted -> under_review columns + history insert
        UPDATE public.complaints
        SET status = 'under_review'::public.complaint_status,
            updated_at = v_now
        WHERE id = p_complaint_id
          AND status = 'submitted'::public.complaint_status;

        GET DIAGNOSTICS v_rows_updated = ROW_COUNT;

        IF v_rows_updated = 1 THEN
          INSERT INTO public.complaint_status_history (
            complaint_id,
            status,
            previous_status,
            title,
            public_description,
            internal_note,
            actor_id,
            created_at
          ) VALUES (
            p_complaint_id,
            'under_review'::public.complaint_status,
            'submitted'::public.complaint_status,
            'Under Municipal Review',
            NULL,
            NULL,
            NULL,
            v_now
          );

          v_applied_advance := TRUE;
          v_target_review_status := 'ai_advanced';
          v_adv_outcome := 'pending_review';
          v_event_type := 'workflow_advanced';
          v_prev_status := 'submitted'::public.complaint_status;
          v_res_status := 'under_review'::public.complaint_status;
        END IF;
      END IF;
    ELSIF v_mode = 'active' AND NOT v_acc_gate_ok AND v_risk = 'low' AND v_would_advance THEN
      IF NOT ('insufficient_metrics' = ANY (v_op_flags)) THEN
        v_op_flags := pg_catalog.array_append(v_op_flags, 'insufficient_metrics');
      END IF;
    END IF;

    INSERT INTO public.complaint_screening_reviews (
      complaint_id,
      screening_version,
      model_name,
      prompt_version,
      mode,
      risk_level,
      confidence,
      reason_codes,
      operational_flags,
      used_gemini,
      ai_decision_id,
      would_advance,
      applied_advance,
      review_status,
      advancement_outcome,
      signals_snapshot,
      accuracy_snapshot,
      created_at,
      updated_at
    ) VALUES (
      p_complaint_id,
      v_version,
      v_model,
      v_prompt_ver,
      v_mode,
      v_risk,
      v_conf,
      v_reasons,
      v_op_flags,
      COALESCE(p_used_gemini, FALSE),
      p_ai_decision_id,
      v_would_advance,
      v_applied_advance,
      v_target_review_status,
      v_adv_outcome,
      p_signals_snapshot,
      v_accuracy_snapshot,
      v_now,
      v_now
    )
    ON CONFLICT (complaint_id, screening_version) DO UPDATE SET
      model_name = EXCLUDED.model_name,
      prompt_version = EXCLUDED.prompt_version,
      mode = EXCLUDED.mode,
      risk_level = EXCLUDED.risk_level,
      confidence = EXCLUDED.confidence,
      reason_codes = EXCLUDED.reason_codes,
      operational_flags = EXCLUDED.operational_flags,
      used_gemini = EXCLUDED.used_gemini,
      ai_decision_id = EXCLUDED.ai_decision_id,
      would_advance = EXCLUDED.would_advance,
      applied_advance = EXCLUDED.applied_advance,
      review_status = EXCLUDED.review_status,
      advancement_outcome = EXCLUDED.advancement_outcome,
      signals_snapshot = EXCLUDED.signals_snapshot,
      accuracy_snapshot = EXCLUDED.accuracy_snapshot,
      updated_at = v_now
    RETURNING id INTO v_review_id;

    INSERT INTO public.complaint_screening_events (
      complaint_id,
      screening_review_id,
      ai_decision_id,
      actor_type,
      event_type,
      mode,
      screening_version,
      model_name,
      prompt_version,
      risk_level,
      confidence,
      reason_codes,
      operational_flags,
      would_advance,
      applied,
      previous_status,
      resulting_status,
      signals_snapshot,
      accuracy_snapshot,
      created_at
    ) VALUES (
      p_complaint_id,
      v_review_id,
      p_ai_decision_id,
      'system_ai',
      v_event_type,
      v_mode,
      v_version,
      v_model,
      v_prompt_ver,
      v_risk,
      v_conf,
      v_reasons,
      v_op_flags,
      v_would_advance,
      v_applied_advance,
      v_prev_status,
      v_res_status,
      p_signals_snapshot,
      v_accuracy_snapshot,
      v_now
    );

    RETURN jsonb_build_object(
      'review_id', v_review_id,
      'mode', v_mode,
      'risk_level', v_risk,
      'review_status', v_target_review_status,
      'would_advance', v_would_advance,
      'applied_advance', v_applied_advance,
      'accuracy_gate_passed', v_acc_gate_ok,
      'accuracy_gate_reason', v_acc_gate_reason
    );

  EXCEPTION WHEN OTHERS THEN
    BEGIN
      INSERT INTO public.complaint_screening_reviews (
        complaint_id,
        screening_version,
        model_name,
        prompt_version,
        mode,
        risk_level,
        confidence,
        reason_codes,
        operational_flags,
        used_gemini,
        would_advance,
        applied_advance,
        review_status,
        signals_snapshot,
        created_at,
        updated_at
      ) VALUES (
        p_complaint_id,
        v_version,
        v_model,
        v_prompt_ver,
        v_mode,
        'low',
        0.0,
        ARRAY[]::TEXT[],
        ARRAY['error']::TEXT[],
        FALSE,
        FALSE,
        FALSE,
        'needs_review',
        jsonb_build_object('reason', 'error', 'sqlstate', SQLSTATE, 'mode', v_mode),
        v_now,
        v_now
      )
      ON CONFLICT (complaint_id, screening_version) DO NOTHING;

      INSERT INTO public.complaint_screening_events (
        complaint_id,
        actor_type,
        event_type,
        mode,
        screening_version,
        operational_flags,
        applied,
        notes,
        created_at
      ) VALUES (
        p_complaint_id,
        'system_ai',
        'error',
        v_mode,
        v_version,
        ARRAY['error']::TEXT[],
        FALSE,
        'sqlstate:' || SQLSTATE,
        v_now
      );
    EXCEPTION WHEN OTHERS THEN
      NULL;
    END;

    RETURN jsonb_build_object(
      'mode', v_mode,
      'applied_advance', false,
      'review_status', 'needs_review',
      'error_sqlstate', SQLSTATE
    );
  END;
END;
$$;

ALTER FUNCTION public.record_and_evaluate_complaint_screening(
  UUID, TEXT, TEXT, TEXT, DOUBLE PRECISION, TEXT[], TEXT[], BOOLEAN, UUID, TEXT, TEXT, BOOLEAN, JSONB, INT, DOUBLE PRECISION, INT, DOUBLE PRECISION
) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.record_and_evaluate_complaint_screening(
  UUID, TEXT, TEXT, TEXT, DOUBLE PRECISION, TEXT[], TEXT[], BOOLEAN, UUID, TEXT, TEXT, BOOLEAN, JSONB, INT, DOUBLE PRECISION, INT, DOUBLE PRECISION
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_and_evaluate_complaint_screening(
  UUID, TEXT, TEXT, TEXT, DOUBLE PRECISION, TEXT[], TEXT[], BOOLEAN, UUID, TEXT, TEXT, BOOLEAN, JSONB, INT, DOUBLE PRECISION, INT, DOUBLE PRECISION
) TO service_role;

-- -----------------------------------------------------------------------------
-- 11. Admin Screening Review & Revert RPCs (authenticated + is_admin() ONLY)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_decide_complaint_screening(
  p_complaint_id UUID,
  p_decision TEXT,
  p_reason TEXT DEFAULT NULL,
  p_screening_version TEXT DEFAULT 'v1.0'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID := auth.uid();
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_version TEXT := COALESCE(NULLIF(pg_catalog.btrim(p_screening_version), ''), 'v1.0');
  v_dec TEXT := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_decision, '')));
  v_clean_reason TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_reason, '')), '');

  v_comp_found BOOLEAN := FALSE;
  v_comp_status public.complaint_status := NULL;

  v_rev_found BOOLEAN := FALSE;
  v_rev_id UUID := NULL;
  v_rev_mode TEXT := NULL;
  v_rev_risk TEXT := NULL;
  v_rev_conf DOUBLE PRECISION := NULL;
  v_rev_applied BOOLEAN := FALSE;
  v_rev_admin_decision TEXT := 'none';
  v_rev_adv_outcome TEXT := 'none';
  v_rev_status TEXT := NULL;

  v_new_review_status TEXT := NULL;
  v_new_admin_decision TEXT := NULL;
  v_new_adv_outcome TEXT := NULL;
  v_event_type TEXT := NULL;
BEGIN
  IF v_actor_id IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.'
      USING ERRCODE = '42501';
  END IF;

  IF p_complaint_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: complaint_id is required.'
      USING ERRCODE = '22023';
  END IF;

  IF v_dec NOT IN (
    'confirmed_suspicious',
    'dismiss',
    'needs_info_resolved',
    'keep_advancement',
    'revert_advancement'
  ) THEN
    RAISE EXCEPTION 'Invalid Parameter: unsupported screening decision "%".', v_dec
      USING ERRCODE = '22023';
  END IF;

  SELECT c.status INTO v_comp_status
  FROM public.complaints c
  WHERE c.id = p_complaint_id
  FOR UPDATE;
  v_comp_found := FOUND;

  IF NOT v_comp_found THEN
    RAISE EXCEPTION 'Not Found: Complaint does not exist.'
      USING ERRCODE = 'P0002';
  END IF;

  SELECT
    r.id, r.mode, r.risk_level, r.confidence, r.applied_advance,
    r.admin_decision, r.advancement_outcome, r.review_status
  INTO
    v_rev_id, v_rev_mode, v_rev_risk, v_rev_conf, v_rev_applied,
    v_rev_admin_decision, v_rev_adv_outcome, v_rev_status
  FROM public.complaint_screening_reviews r
  WHERE r.complaint_id = p_complaint_id
    AND r.screening_version = v_version
  FOR UPDATE;
  v_rev_found := FOUND;

  IF NOT v_rev_found THEN
    RAISE EXCEPTION 'Not Found: No screening review record exists for this complaint.'
      USING ERRCODE = 'P0002';
  END IF;

  v_new_review_status := v_rev_status;
  v_new_admin_decision := v_rev_admin_decision;
  v_new_adv_outcome := v_rev_adv_outcome;

  IF v_dec = 'dismiss' THEN
    v_new_admin_decision := 'false_alarm';
    v_new_review_status := 'dismissed';
    v_event_type := 'admin_dismissed_flag';
  ELSIF v_dec = 'confirmed_suspicious' THEN
    v_new_admin_decision := 'confirmed_suspicious';
    v_new_review_status := 'confirmed_suspicious';
    IF v_rev_applied AND v_rev_adv_outcome <> 'reverted' THEN
      v_new_adv_outcome := 'reverted';
    END IF;
    v_event_type := 'admin_confirmed_suspicious';
  ELSIF v_dec = 'needs_info_resolved' THEN
    v_new_admin_decision := 'needs_info_resolved';
    v_new_review_status := 'needs_info_resolved';
    v_event_type := 'admin_resolved_info';
  ELSIF v_dec = 'keep_advancement' THEN
    IF NOT v_rev_applied THEN
      RAISE EXCEPTION 'Conflict: This complaint was not auto-advanced by AI.'
        USING ERRCODE = 'P0001';
    END IF;
    v_new_adv_outcome := 'kept';
    v_event_type := 'admin_kept_advancement';
  ELSIF v_dec = 'revert_advancement' THEN
    IF NOT v_rev_applied THEN
      RAISE EXCEPTION 'Conflict: This complaint was not auto-advanced by AI.'
        USING ERRCODE = 'P0001';
    END IF;
    IF v_clean_reason IS NULL OR pg_catalog.char_length(v_clean_reason) < 5 THEN
      RAISE EXCEPTION 'Invalid Parameter: A revert reason (minimum 5 characters) is required.'
        USING ERRCODE = '22023';
    END IF;
    v_new_adv_outcome := 'reverted';
    v_new_review_status := 'reverted';
    v_event_type := 'admin_reverted_advancement';
  END IF;

  -- Note: Revert NEVER rolls status backward from under_review -> submitted (preserves state machine & history).
  UPDATE public.complaint_screening_reviews
  SET admin_decision = v_new_admin_decision,
      advancement_outcome = v_new_adv_outcome,
      review_status = v_new_review_status,
      decided_by = v_actor_id,
      decided_at = v_now,
      decision_reason = COALESCE(v_clean_reason, decision_reason),
      updated_at = v_now
  WHERE id = v_rev_id;

  INSERT INTO public.complaint_screening_events (
    complaint_id,
    screening_review_id,
    actor_type,
    actor_id,
    event_type,
    mode,
    screening_version,
    risk_level,
    confidence,
    applied,
    previous_status,
    resulting_status,
    notes,
    created_at
  ) VALUES (
    p_complaint_id,
    v_rev_id,
    'staff',
    v_actor_id,
    v_event_type,
    v_rev_mode,
    v_version,
    v_rev_risk,
    v_rev_conf,
    FALSE,
    v_comp_status,
    v_comp_status,
    v_clean_reason,
    v_now
  );

  RETURN jsonb_build_object(
    'success', true,
    'complaint_id', p_complaint_id,
    'review_id', v_rev_id,
    'review_status', v_new_review_status,
    'admin_decision', v_new_admin_decision,
    'advancement_outcome', v_new_adv_outcome,
    'complaint_status', v_comp_status::text,
    'decided_at', v_now
  );
END;
$$;

ALTER FUNCTION public.admin_decide_complaint_screening(UUID, TEXT, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.admin_decide_complaint_screening(UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.admin_decide_complaint_screening(UUID, TEXT, TEXT, TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.list_admin_screening_queue(
  p_filter TEXT DEFAULT 'needs_review',
  p_page INT DEFAULT 1,
  p_page_size INT DEFAULT 20
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_filter TEXT := COALESCE(NULLIF(pg_catalog.lower(pg_catalog.btrim(p_filter)), ''), 'needs_review');
  v_page INT := GREATEST(1, COALESCE(p_page, 1));
  v_size INT := LEAST(100, GREATEST(1, COALESCE(p_page_size, 20)));
  v_offset INT;
  v_total INT := 0;
  v_items JSONB := '[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.'
      USING ERRCODE = '42501';
  END IF;

  IF v_filter NOT IN (
    'needs_review',
    'priority_review',
    'ai_advanced',
    'dismissed',
    'confirmed_suspicious',
    'reverted',
    'all'
  ) THEN
    RAISE EXCEPTION 'Invalid Parameter: unsupported screening filter.'
      USING ERRCODE = '22023';
  END IF;

  v_offset := (v_page - 1) * v_size;

  SELECT pg_catalog.count(*)::int
  INTO v_total
  FROM public.complaint_screening_reviews r
  WHERE (
    v_filter = 'all'
    OR (v_filter = 'needs_review' AND r.review_status IN ('needs_review', 'priority_review'))
    OR r.review_status = v_filter
  );

  SELECT COALESCE(
    pg_catalog.jsonb_agg(pg_catalog.to_jsonb(q)),
    '[]'::jsonb
  )
  INTO v_items
  FROM (
    SELECT
      r.id AS review_id,
      r.complaint_id,
      c.complaint_number,
      c.title AS complaint_title,
      c.category AS complaint_category,
      c.status::text AS complaint_status,
      c.created_at AS complaint_created_at,
      r.screening_version,
      r.model_name,
      r.prompt_version,
      r.mode,
      r.risk_level,
      r.confidence,
      r.reason_codes,
      r.operational_flags,
      r.used_gemini,
      r.would_advance,
      r.applied_advance,
      r.review_status,
      r.admin_decision,
      r.advancement_outcome,
      r.decision_reason,
      r.decided_at,
      r.created_at,
      r.updated_at
    FROM public.complaint_screening_reviews r
    JOIN public.complaints c ON c.id = r.complaint_id
    WHERE (
      v_filter = 'all'
      OR (v_filter = 'needs_review' AND r.review_status IN ('needs_review', 'priority_review'))
      OR r.review_status = v_filter
    )
    ORDER BY
      CASE WHEN r.risk_level = 'high' THEN 0 WHEN r.risk_level = 'medium' THEN 1 ELSE 2 END ASC,
      r.created_at DESC
    OFFSET v_offset
    LIMIT v_size
  ) q;

  RETURN jsonb_build_object(
    'items', v_items,
    'total', v_total,
    'page', v_page,
    'page_size', v_size,
    'total_pages', GREATEST(1, pg_catalog.ceil(v_total::numeric / v_size)::int)
  );
END;
$$;

ALTER FUNCTION public.list_admin_screening_queue(TEXT, INT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.list_admin_screening_queue(TEXT, INT, INT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.list_admin_screening_queue(TEXT, INT, INT) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_admin_complaint_screening(
  p_complaint_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_comp_found BOOLEAN := FALSE;
  v_comp_status TEXT := NULL;
  v_rev_found BOOLEAN := FALSE;
  v_review JSONB := NULL;
  v_events JSONB := '[]'::jsonb;
  v_metrics JSONB := NULL;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.'
      USING ERRCODE = '42501';
  END IF;

  IF p_complaint_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: complaint_id is required.' USING ERRCODE = '22023';
  END IF;

  SELECT c.status::text INTO v_comp_status
  FROM public.complaints c
  WHERE c.id = p_complaint_id;
  v_comp_found := FOUND;

  IF NOT v_comp_found THEN
    RAISE EXCEPTION 'Not Found: Complaint does not exist.' USING ERRCODE = 'P0002';
  END IF;

  SELECT pg_catalog.to_jsonb(r)
  INTO v_review
  FROM (
    SELECT
      sr.id AS review_id,
      sr.complaint_id,
      sr.screening_version,
      sr.model_name,
      sr.prompt_version,
      sr.mode,
      sr.risk_level,
      sr.confidence,
      sr.reason_codes,
      sr.operational_flags,
      sr.used_gemini,
      sr.ai_decision_id,
      sr.would_advance,
      sr.applied_advance,
      sr.review_status,
      sr.admin_decision,
      sr.advancement_outcome,
      sr.decided_by,
      sr.decided_at,
      sr.decision_reason,
      sr.signals_snapshot,
      sr.accuracy_snapshot,
      sr.created_at,
      sr.updated_at
    FROM public.complaint_screening_reviews sr
    WHERE sr.complaint_id = p_complaint_id
    ORDER BY sr.updated_at DESC
    LIMIT 1
  ) r;
  v_rev_found := FOUND;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(pg_catalog.to_jsonb(ev) ORDER BY ev.created_at DESC),
    '[]'::jsonb
  )
  INTO v_events
  FROM (
    SELECT
      e.id,
      e.actor_type,
      e.event_type,
      e.mode,
      e.screening_version,
      e.model_name,
      e.prompt_version,
      e.risk_level,
      e.confidence,
      e.reason_codes,
      e.operational_flags,
      e.would_advance,
      e.applied,
      e.previous_status::text AS previous_status,
      e.resulting_status::text AS resulting_status,
      e.notes,
      e.created_at
    FROM public.complaint_screening_events e
    WHERE e.complaint_id = p_complaint_id
    ORDER BY e.created_at DESC
    LIMIT 25
  ) ev;

  SELECT pg_catalog.to_jsonb(m)
  INTO v_metrics
  FROM (
    SELECT
      am.model_name,
      am.prompt_version,
      am.screening_version,
      am.sample_size,
      am.agreed_count,
      am.disagreed_count,
      am.rejected_count,
      am.rejection_rate,
      am.accuracy,
      am.measured_at
    FROM public.ai_screening_accuracy_metrics am
    ORDER BY am.measured_at DESC
    LIMIT 1
  ) m;

  RETURN jsonb_build_object(
    'complaint_id', p_complaint_id,
    'complaint_status', v_comp_status,
    'review', v_review,
    'events', v_events,
    'latest_metrics', v_metrics
  );
END;
$$;

ALTER FUNCTION public.get_admin_complaint_screening(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_admin_complaint_screening(UUID) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_admin_complaint_screening(UUID) TO authenticated;
$install$;
END;
$stage$;

-- Appeals and accuracy tracking
DO $stage$
BEGIN
  IF to_regclass('public.complaint_review_appeal_decisions') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
-- -----------------------------------------------------------------------------
-- 1. Precondition Checks
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing TEXT;
BEGIN
  SELECT pg_catalog.string_agg(req.label, ', ')
  INTO v_missing
  FROM (
    SELECT 'table public.complaints' AS label WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaints'
    )
    UNION ALL
    SELECT 'table public.profiles' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'profiles'
    )
    UNION ALL
    SELECT 'table public.ai_decisions' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'ai_decisions'
    )
    UNION ALL
    SELECT 'table public.department_assignment_events' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'department_assignment_events'
    )
    UNION ALL
    SELECT 'table public.officer_assignment_events' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'officer_assignment_events'
    )
    UNION ALL
    SELECT 'table public.complaint_duplicate_links' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_duplicate_links'
    )
    UNION ALL
    SELECT 'table public.complaint_screening_reviews' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_screening_reviews'
    )
    UNION ALL
    SELECT 'table public.complaint_screening_events' WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = 'complaint_screening_events'
    )
    UNION ALL
    SELECT 'function public.is_admin()' WHERE NOT EXISTS (
      SELECT 1
      FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'is_admin' AND p.pronargs = 0
    )
  ) req;

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Missing required prerequisite(s): %', v_missing;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 2. Additive DB Feature Toggle Table (Default OFF for screening_appeal)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.phase9_feature_settings (
  feature_key TEXT PRIMARY KEY CHECK (
    pg_catalog.char_length(pg_catalog.btrim(feature_key)) BETWEEN 1 AND 64
  ),
  is_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  updated_by UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

INSERT INTO public.phase9_feature_settings (feature_key, is_enabled)
VALUES ('screening_appeal', FALSE)
ON CONFLICT (feature_key) DO NOTHING;

ALTER TABLE public.phase9_feature_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.phase9_feature_settings FORCE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.phase9_feature_settings FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.phase9_feature_settings TO authenticated;

DROP POLICY IF EXISTS "Admins can read phase9 feature settings" ON public.phase9_feature_settings;
CREATE POLICY "Admins can read phase9 feature settings"
  ON public.phase9_feature_settings
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));

-- -----------------------------------------------------------------------------
-- 3. Citizen Review Appeals & Immutable Admin Appeal Decisions
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.complaint_review_appeals (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  citizen_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  appeal_text TEXT NOT NULL CHECK (
    pg_catalog.char_length(pg_catalog.btrim(appeal_text)) BETWEEN 10 AND 500
  ),
  status TEXT NOT NULL DEFAULT 'open' CHECK (
    status IN ('open', 'needs_more_info', 'released', 'upheld', 'reviewed')
  ),
  had_active_flag BOOLEAN NOT NULL DEFAULT FALSE,
  screening_review_id UUID NULL REFERENCES public.complaint_screening_reviews(id) ON DELETE RESTRICT,
  screening_version TEXT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

COMMENT ON TABLE public.complaint_review_appeals IS
  'Neutral citizen review appeals for aged submitted complaints. Strict lifetime cap (3) and max 1 open per complaint enforced in DB. Admin-only readable via FORCE RLS.';

-- At most one OPEN appeal per complaint at any time (idempotent duplicate key)
CREATE UNIQUE INDEX IF NOT EXISTS uidx_open_appeal_per_complaint
  ON public.complaint_review_appeals (complaint_id)
  WHERE status = 'open';

CREATE INDEX IF NOT EXISTS idx_review_appeals_complaint_created
  ON public.complaint_review_appeals (complaint_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_review_appeals_citizen_created
  ON public.complaint_review_appeals (citizen_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_review_appeals_status_created
  ON public.complaint_review_appeals (status, created_at DESC);

ALTER TABLE public.complaint_review_appeals ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaint_review_appeals FORCE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.complaint_review_appeals FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.complaint_review_appeals TO authenticated;

DROP POLICY IF EXISTS "Admins can read complaint review appeals" ON public.complaint_review_appeals;
CREATE POLICY "Admins can read complaint review appeals"
  ON public.complaint_review_appeals
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));

CREATE TABLE IF NOT EXISTS public.complaint_review_appeal_decisions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  appeal_id UUID NOT NULL REFERENCES public.complaint_review_appeals(id) ON DELETE RESTRICT,
  complaint_id UUID NOT NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  screening_review_id UUID NULL REFERENCES public.complaint_screening_reviews(id) ON DELETE RESTRICT,
  screening_version TEXT NULL,
  previous_decision_id UUID NULL REFERENCES public.complaint_review_appeal_decisions(id) ON DELETE RESTRICT,
  is_correction BOOLEAN NOT NULL DEFAULT FALSE,
  outcome TEXT NOT NULL CHECK (
    outcome IN ('upheld', 'released', 'needs_more_info', 'reviewed')
  ),
  is_ai_held BOOLEAN NOT NULL DEFAULT FALSE,
  reason TEXT NULL CHECK (
    reason IS NULL OR pg_catalog.char_length(pg_catalog.btrim(reason)) BETWEEN 3 AND 500
  ),
  decided_by UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  decided_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT chk_appeal_decision_flagged_semantics CHECK (
    (is_ai_held = TRUE AND outcome IN ('upheld', 'released', 'needs_more_info'))
    OR (is_ai_held = FALSE AND outcome IN ('reviewed', 'needs_more_info'))
  )
);

COMMENT ON TABLE public.complaint_review_appeal_decisions IS
  'Strictly immutable append-only admin decisions on review appeals. Original decisions can never be edited or deleted; corrections append a new row referencing previous_decision_id.';

CREATE INDEX IF NOT EXISTS idx_appeal_decisions_appeal_decided
  ON public.complaint_review_appeal_decisions (appeal_id, decided_at DESC, id DESC);

CREATE INDEX IF NOT EXISTS idx_appeal_decisions_complaint_decided
  ON public.complaint_review_appeal_decisions (complaint_id, decided_at DESC, id DESC);

ALTER TABLE public.complaint_review_appeal_decisions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.complaint_review_appeal_decisions FORCE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.complaint_review_appeal_decisions FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.complaint_review_appeal_decisions TO authenticated;

DROP POLICY IF EXISTS "Admins can read appeal decisions" ON public.complaint_review_appeal_decisions;
CREATE POLICY "Admins can read appeal decisions"
  ON public.complaint_review_appeal_decisions
  FOR SELECT TO authenticated
  USING ((SELECT public.is_admin()));

-- -----------------------------------------------------------------------------
-- 4. Immutability Triggers on Decisions & Lifetime / Open-Appeal Enforcement
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_immutable_appeal_decisions()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Appeal decisions are strictly immutable and cannot be updated, deleted, or truncated.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_appeal_decisions() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_appeal_decisions() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_immutable_appeal_decisions ON public.complaint_review_appeal_decisions;
CREATE TRIGGER trg_guard_immutable_appeal_decisions
  BEFORE UPDATE OR DELETE ON public.complaint_review_appeal_decisions
  FOR EACH ROW EXECUTE FUNCTION public.guard_immutable_appeal_decisions();

DROP TRIGGER IF EXISTS trg_guard_immutable_appeal_decisions_truncate ON public.complaint_review_appeal_decisions;
CREATE TRIGGER trg_guard_immutable_appeal_decisions_truncate
  BEFORE TRUNCATE ON public.complaint_review_appeal_decisions
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_immutable_appeal_decisions();

CREATE OR REPLACE FUNCTION public.guard_complaint_review_appeals_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Appeal audit records cannot be deleted or truncated.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_complaint_review_appeals_delete() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_complaint_review_appeals_delete() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_review_appeals_delete ON public.complaint_review_appeals;
CREATE TRIGGER trg_guard_review_appeals_delete
  BEFORE DELETE ON public.complaint_review_appeals
  FOR EACH ROW EXECUTE FUNCTION public.guard_complaint_review_appeals_delete();

DROP TRIGGER IF EXISTS trg_guard_review_appeals_truncate ON public.complaint_review_appeals;
CREATE TRIGGER trg_guard_review_appeals_truncate
  BEFORE TRUNCATE ON public.complaint_review_appeals
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_complaint_review_appeals_delete();

-- -----------------------------------------------------------------------------
-- 5. Admin RPC: Toggle Appeal Feature Flag (DB-level enforcement)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_set_appeal_feature_enabled(
  p_enabled BOOLEAN
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID := auth.uid();
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_enabled BOOLEAN := COALESCE(p_enabled, FALSE);
  v_rows INT := 0;
BEGIN
  IF v_actor_id IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.'
      USING ERRCODE = '42501';
  END IF;

  INSERT INTO public.phase9_feature_settings (feature_key, is_enabled, updated_by, updated_at)
  VALUES ('screening_appeal', v_enabled, v_actor_id, v_now)
  ON CONFLICT (feature_key) DO UPDATE SET
    is_enabled = EXCLUDED.is_enabled,
    updated_by = EXCLUDED.updated_by,
    updated_at = EXCLUDED.updated_at;

  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 1 THEN
    RAISE EXCEPTION 'Failed to update screening_appeal feature setting.'
      USING ERRCODE = 'P0001';
  END IF;

  RETURN jsonb_build_object(
    'feature_key', 'screening_appeal',
    'is_enabled', v_enabled,
    'updated_at', v_now
  );
END;
$$;

ALTER FUNCTION public.admin_set_appeal_feature_enabled(BOOLEAN) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.admin_set_appeal_feature_enabled(BOOLEAN) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.admin_set_appeal_feature_enabled(BOOLEAN) TO authenticated;

-- -----------------------------------------------------------------------------
-- 6. Citizen RPCs: Neutral Eligibility Check & Review Appeal Submission
--    ZERO AI/flag data returned. Non-owner gets 42501 (mapped to 404 by backend).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_citizen_review_appeal_status(
  p_complaint_id UUID,
  p_min_age_days INT DEFAULT 3,
  p_cooldown_hours INT DEFAULT 72,
  p_lifetime_cap INT DEFAULT 3
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_min_days INT := GREATEST(1, COALESCE(p_min_age_days, 3));
  v_cooldown_hrs INT := GREATEST(1, COALESCE(p_cooldown_hours, 72));
  v_life_cap INT := GREATEST(1, COALESCE(p_lifetime_cap, 3));

  v_feature_on BOOLEAN := FALSE;
  v_comp_found BOOLEAN := FALSE;
  v_comp_citizen_id UUID := NULL;
  v_comp_status public.complaint_status := NULL;
  v_comp_created_at TIMESTAMPTZ := NULL;

  v_open_status TEXT := NULL;
  v_latest_status TEXT := NULL;
  v_total_appeals INT := 0;
  v_last_decided_at TIMESTAMPTZ := NULL;
  v_has_open BOOLEAN := FALSE;
  v_eligible BOOLEAN := FALSE;
BEGIN
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required.' USING ERRCODE = '42501';
  END IF;
  IF p_complaint_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: complaint_id is required.' USING ERRCODE = '22023';
  END IF;

  SELECT s.is_enabled INTO v_feature_on
  FROM public.phase9_feature_settings s
  WHERE s.feature_key = 'screening_appeal';

  SELECT c.citizen_id, c.status, c.created_at
  INTO v_comp_citizen_id, v_comp_status, v_comp_created_at
  FROM public.complaints c
  WHERE c.id = p_complaint_id;
  v_comp_found := FOUND;

  IF NOT v_comp_found OR v_comp_citizen_id IS DISTINCT FROM v_caller_id THEN
    RAISE EXCEPTION 'Complaint not found or access denied.' USING ERRCODE = '42501';
  END IF;

  SELECT a.status
  INTO v_open_status
  FROM public.complaint_review_appeals a
  WHERE a.complaint_id = p_complaint_id
    AND a.status = 'open'
  LIMIT 1;
  v_has_open := FOUND;

  SELECT a.status
  INTO v_latest_status
  FROM public.complaint_review_appeals a
  WHERE a.complaint_id = p_complaint_id
  ORDER BY a.created_at DESC, a.id DESC
  LIMIT 1;

  SELECT pg_catalog.count(*)::int
  INTO v_total_appeals
  FROM public.complaint_review_appeals a
  WHERE a.complaint_id = p_complaint_id;

  SELECT d.decided_at
  INTO v_last_decided_at
  FROM public.complaint_review_appeal_decisions d
  WHERE d.complaint_id = p_complaint_id
  ORDER BY d.decided_at DESC, d.id DESC
  LIMIT 1;

  v_eligible := (
    COALESCE(v_feature_on, FALSE) = TRUE
    AND v_comp_status = 'submitted'::public.complaint_status
    AND (v_now - v_comp_created_at) >= pg_catalog.make_interval(days => v_min_days)
    AND NOT v_has_open
    AND COALESCE(v_total_appeals, 0) < v_life_cap
    AND (
      v_last_decided_at IS NULL
      OR (v_now - v_last_decided_at) >= pg_catalog.make_interval(hours => v_cooldown_hrs)
    )
  );

  -- Strictly neutral payload: zero flag/risk/AI fields
  RETURN jsonb_build_object(
    'eligible', COALESCE(v_eligible, FALSE),
    'has_open_appeal', COALESCE(v_has_open, FALSE),
    'appeal_status', CASE
      WHEN v_has_open THEN 'open'
      WHEN v_latest_status IS NOT NULL THEN 'reviewed'
      ELSE 'none'
    END
  );
END;
$$;

ALTER FUNCTION public.get_citizen_review_appeal_status(UUID, INT, INT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_citizen_review_appeal_status(UUID, INT, INT, INT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_citizen_review_appeal_status(UUID, INT, INT, INT) TO authenticated;

-- Fail-loud transactional submission RPC
CREATE OR REPLACE FUNCTION public.submit_complaint_review_appeal(
  p_complaint_id UUID,
  p_appeal_text TEXT,
  p_min_age_days INT DEFAULT 3,
  p_daily_cap INT DEFAULT 3,
  p_cooldown_hours INT DEFAULT 72,
  p_lifetime_cap INT DEFAULT 3
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_clean_text TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_appeal_text, '')), '');
  v_min_days INT := GREATEST(1, COALESCE(p_min_age_days, 3));
  v_daily_cap INT := GREATEST(1, COALESCE(p_daily_cap, 3));
  v_cooldown_hrs INT := GREATEST(1, COALESCE(p_cooldown_hours, 72));
  v_life_cap INT := GREATEST(1, COALESCE(p_lifetime_cap, 3));

  v_feature_on BOOLEAN := FALSE;
  v_comp_found BOOLEAN := FALSE;
  v_comp_citizen_id UUID := NULL;
  v_comp_status public.complaint_status := NULL;
  v_comp_created_at TIMESTAMPTZ := NULL;

  v_open_found BOOLEAN := FALSE;
  v_open_id UUID := NULL;
  v_lifetime_count INT := 0;
  v_daily_count INT := 0;
  v_last_decided_at TIMESTAMPTZ := NULL;

  v_flag_found BOOLEAN := FALSE;
  v_flag_review_id UUID := NULL;
  v_flag_version TEXT := NULL;
  v_flag_status TEXT := NULL;
  v_had_active_flag BOOLEAN := FALSE;

  v_inserted_id UUID := NULL;
  v_rows INT := 0;
BEGIN
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required.' USING ERRCODE = '42501';
  END IF;

  IF p_complaint_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: complaint_id is required.' USING ERRCODE = '22023';
  END IF;

  IF v_clean_text IS NULL
     OR pg_catalog.char_length(v_clean_text) < 10
     OR pg_catalog.char_length(v_clean_text) > 500 THEN
    RAISE EXCEPTION 'Invalid Parameter: Review request note must be between 10 and 500 characters.'
      USING ERRCODE = '22023';
  END IF;

  -- Enforce DB feature toggle
  SELECT s.is_enabled INTO v_feature_on
  FROM public.phase9_feature_settings s
  WHERE s.feature_key = 'screening_appeal';

  IF COALESCE(v_feature_on, FALSE) IS NOT TRUE THEN
    RAISE EXCEPTION 'Feature Disabled: Review appeal requests are currently disabled.'
      USING ERRCODE = 'P0001';
  END IF;

  -- Serialize per complaint
  SELECT c.citizen_id, c.status, c.created_at
  INTO v_comp_citizen_id, v_comp_status, v_comp_created_at
  FROM public.complaints c
  WHERE c.id = p_complaint_id
  FOR UPDATE;
  v_comp_found := FOUND;

  IF NOT v_comp_found OR v_comp_citizen_id IS DISTINCT FROM v_caller_id THEN
    RAISE EXCEPTION 'Complaint not found or access denied.' USING ERRCODE = '42501';
  END IF;

  -- Eligibility re-check inside DB (UTC timestamp comparison)
  IF v_comp_status IS DISTINCT FROM 'submitted'::public.complaint_status THEN
    RAISE EXCEPTION 'Ineligible: Review requests apply only to complaints currently in submitted status.'
      USING ERRCODE = 'P0001';
  END IF;

  IF (v_now - v_comp_created_at) < pg_catalog.make_interval(days => v_min_days) THEN
    RAISE EXCEPTION 'Ineligible: Complaint must remain submitted for at least % day(s) before requesting review.', v_min_days
      USING ERRCODE = 'P0001';
  END IF;

  -- Clarification 2: Idempotent retry when an open appeal already exists
  -- (does NOT insert a row, and does NOT consume daily, lifetime, or cooldown limits)
  SELECT a.id INTO v_open_id
  FROM public.complaint_review_appeals a
  WHERE a.complaint_id = p_complaint_id
    AND a.status = 'open'
  LIMIT 1;
  v_open_found := FOUND;

  IF v_open_found THEN
    RETURN jsonb_build_object(
      'submitted', TRUE,
      'status', 'open'
    );
  END IF;

  -- Lifetime cap across all historical appeals on this complaint (Amendment A)
  SELECT pg_catalog.count(*)::int
  INTO v_lifetime_count
  FROM public.complaint_review_appeals a
  WHERE a.complaint_id = p_complaint_id;

  IF COALESCE(v_lifetime_count, 0) >= v_life_cap THEN
    RAISE EXCEPTION 'Limit Exceeded: Maximum lifetime review requests (%) reached for this complaint.', v_life_cap
      USING ERRCODE = 'P0001';
  END IF;

  -- Cooldown since last decision on this complaint
  SELECT d.decided_at
  INTO v_last_decided_at
  FROM public.complaint_review_appeal_decisions d
  WHERE d.complaint_id = p_complaint_id
  ORDER BY d.decided_at DESC, d.id DESC
  LIMIT 1;

  IF v_last_decided_at IS NOT NULL
     AND (v_now - v_last_decided_at) < pg_catalog.make_interval(hours => v_cooldown_hrs) THEN
    RAISE EXCEPTION 'Cooldown Active: Please wait before submitting another review request for this complaint.'
      USING ERRCODE = 'P0001';
  END IF;

  -- Per-citizen rolling 24h cap (counts newly created rows)
  SELECT pg_catalog.count(*)::int
  INTO v_daily_count
  FROM public.complaint_review_appeals a
  WHERE a.citizen_id = v_caller_id
    AND a.created_at >= (v_now - INTERVAL '24 hours');

  IF COALESCE(v_daily_count, 0) >= v_daily_cap THEN
    RAISE EXCEPTION 'Daily Limit Exceeded: You have reached the daily limit of review requests.'
      USING ERRCODE = 'P0001';
  END IF;

  -- Internal snapshot of whether Phase 9.5 flagged/held this complaint (NEVER returned to citizen)
  SELECT sr.id, sr.screening_version, sr.review_status
  INTO v_flag_review_id, v_flag_version, v_flag_status
  FROM public.complaint_screening_reviews sr
  WHERE sr.complaint_id = p_complaint_id
    AND (
      sr.review_status IN ('needs_review', 'priority_review', 'confirmed_suspicious')
      OR sr.admin_decision = 'confirmed_suspicious'
    )
  ORDER BY sr.updated_at DESC
  LIMIT 1;
  v_flag_found := FOUND;

  v_had_active_flag := v_flag_found;

  INSERT INTO public.complaint_review_appeals (
    complaint_id,
    citizen_id,
    appeal_text,
    status,
    had_active_flag,
    screening_review_id,
    screening_version,
    created_at
  ) VALUES (
    p_complaint_id,
    v_caller_id,
    v_clean_text,
    'open',
    v_had_active_flag,
    v_flag_review_id,
    v_flag_version,
    v_now
  )
  RETURNING id INTO v_inserted_id;

  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 1 OR v_inserted_id IS NULL THEN
    RAISE EXCEPTION 'Appeal persistence failed.' USING ERRCODE = 'P0001';
  END IF;

  -- Strictly neutral acknowledgement (no flag/screening/ID metadata needed)
  RETURN jsonb_build_object(
    'submitted', TRUE,
    'status', 'open'
  );
END;
$$;

ALTER FUNCTION public.submit_complaint_review_appeal(UUID, TEXT, INT, INT, INT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.submit_complaint_review_appeal(UUID, TEXT, INT, INT, INT, INT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.submit_complaint_review_appeal(UUID, TEXT, INT, INT, INT, INT) TO authenticated;

-- -----------------------------------------------------------------------------
-- 7. Admin Appeals Queue & Immutable Decision / Correction RPCs
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.list_admin_review_appeals(
  p_status TEXT DEFAULT 'open',
  p_page INT DEFAULT 1,
  p_page_size INT DEFAULT 20
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_filter TEXT := COALESCE(NULLIF(pg_catalog.lower(pg_catalog.btrim(p_status)), ''), 'open');
  v_page INT := GREATEST(1, COALESCE(p_page, 1));
  v_size INT := LEAST(100, GREATEST(1, COALESCE(p_page_size, 20)));
  v_offset INT;
  v_total INT := 0;
  v_feature_on BOOLEAN := FALSE;
  v_items JSONB := '[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;

  IF v_filter NOT IN ('open', 'needs_more_info', 'released', 'upheld', 'reviewed', 'all') THEN
    RAISE EXCEPTION 'Invalid Parameter: unsupported appeal status filter.' USING ERRCODE = '22023';
  END IF;

  SELECT s.is_enabled INTO v_feature_on
  FROM public.phase9_feature_settings s
  WHERE s.feature_key = 'screening_appeal';

  v_offset := (v_page - 1) * v_size;

  SELECT pg_catalog.count(*)::int
  INTO v_total
  FROM public.complaint_review_appeals a
  WHERE v_filter = 'all' OR a.status = v_filter;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(pg_catalog.to_jsonb(row_data)),
    '[]'::jsonb
  )
  INTO v_items
  FROM (
    SELECT
      a.id AS appeal_id,
      a.complaint_id,
      c.complaint_number,
      c.title AS complaint_title,
      c.category AS complaint_category,
      c.ward AS complaint_ward,
      c.status::text AS complaint_status,
      a.appeal_text,
      a.status AS appeal_status,
      a.had_active_flag,
      a.screening_review_id,
      a.screening_version,
      sr.risk_level,
      sr.reason_codes,
      sr.review_status,
      ld.id AS latest_decision_id,
      ld.outcome AS latest_outcome,
      ld.reason AS latest_reason,
      ld.is_correction AS latest_is_correction,
      ld.decided_at AS latest_decided_at,
      a.created_at
    FROM public.complaint_review_appeals a
    JOIN public.complaints c ON c.id = a.complaint_id
    LEFT JOIN public.complaint_screening_reviews sr ON sr.id = a.screening_review_id
    LEFT JOIN LATERAL (
      SELECT d.id, d.outcome, d.reason, d.is_correction, d.decided_at
      FROM public.complaint_review_appeal_decisions d
      WHERE d.appeal_id = a.id
      ORDER BY d.decided_at DESC, d.id DESC
      LIMIT 1
    ) ld ON TRUE
    WHERE v_filter = 'all' OR a.status = v_filter
    ORDER BY a.had_active_flag DESC, a.created_at DESC
    OFFSET v_offset
    LIMIT v_size
  ) row_data;

  RETURN jsonb_build_object(
    'appeal_feature_enabled', COALESCE(v_feature_on, FALSE),
    'items', v_items,
    'total', v_total,
    'page', v_page,
    'page_size', v_size,
    'total_pages', GREATEST(1, pg_catalog.ceil(v_total::numeric / v_size)::int)
  );
END;
$$;

ALTER FUNCTION public.list_admin_review_appeals(TEXT, INT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.list_admin_review_appeals(TEXT, INT, INT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.list_admin_review_appeals(TEXT, INT, INT) TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_decide_complaint_review_appeal(
  p_appeal_id UUID,
  p_outcome TEXT,
  p_reason TEXT DEFAULT NULL,
  p_is_correction BOOLEAN DEFAULT FALSE
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID := auth.uid();
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_outcome TEXT := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_outcome, '')));
  v_clean_reason TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_reason, '')), '');
  v_is_correction BOOLEAN := COALESCE(p_is_correction, FALSE);

  v_app_found BOOLEAN := FALSE;
  v_app_complaint_id UUID := NULL;
  v_app_status TEXT := NULL;
  v_app_had_flag BOOLEAN := FALSE;
  v_app_rev_id UUID := NULL;
  v_app_ver TEXT := NULL;

  v_comp_status public.complaint_status := NULL;
  v_prev_dec_id UUID := NULL;
  v_new_dec_id UUID := NULL;
  v_rows INT := 0;
  v_new_rev_status TEXT := NULL;
  v_new_admin_dec TEXT := NULL;
  v_event_type TEXT := NULL;
BEGIN
  IF v_actor_id IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;
  IF p_appeal_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: appeal_id is required.' USING ERRCODE = '22023';
  END IF;
  IF v_outcome NOT IN ('upheld', 'released', 'needs_more_info', 'reviewed') THEN
    RAISE EXCEPTION 'Invalid Parameter: unsupported appeal decision "%".', v_outcome USING ERRCODE = '22023';
  END IF;
  IF v_clean_reason IS NOT NULL AND pg_catalog.char_length(v_clean_reason) < 3 THEN
    RAISE EXCEPTION 'Invalid Parameter: reason must be at least 3 characters when provided.' USING ERRCODE = '22023';
  END IF;

  -- Lock appeal row atomically (race safety for concurrent admins)
  SELECT
    a.complaint_id, a.status, a.had_active_flag, a.screening_review_id, a.screening_version
  INTO
    v_app_complaint_id, v_app_status, v_app_had_flag, v_app_rev_id, v_app_ver
  FROM public.complaint_review_appeals a
  WHERE a.id = p_appeal_id
  FOR UPDATE;
  v_app_found := FOUND;

  IF NOT v_app_found THEN
    RAISE EXCEPTION 'Not Found: Review appeal does not exist.' USING ERRCODE = 'P0002';
  END IF;

  SELECT c.status INTO v_comp_status
  FROM public.complaints c
  WHERE c.id = v_app_complaint_id;

  IF v_app_had_flag AND v_outcome NOT IN ('upheld', 'released', 'needs_more_info') THEN
    RAISE EXCEPTION 'Invalid Parameter: flagged appeal outcome must be upheld, released, or needs_more_info.'
      USING ERRCODE = '22023';
  ELSIF NOT v_app_had_flag AND v_outcome NOT IN ('reviewed', 'needs_more_info') THEN
    RAISE EXCEPTION 'Invalid Parameter: unflagged appeal outcome must be reviewed or needs_more_info.'
      USING ERRCODE = '22023';
  END IF;

  IF NOT v_is_correction THEN
    IF v_app_status NOT IN ('open', 'needs_more_info')
       OR (v_app_status = 'needs_more_info' AND v_outcome = 'needs_more_info') THEN
      RAISE EXCEPTION 'Conflict: This review appeal has already been decided.' USING ERRCODE = 'P0001';
    END IF;
    -- Find previous non-final decision (if transitioning out of needs_more_info)
    SELECT d.id INTO v_prev_dec_id
    FROM public.complaint_review_appeal_decisions d
    WHERE d.appeal_id = p_appeal_id
    ORDER BY d.decided_at DESC, d.id DESC
    LIMIT 1;
  ELSE
    -- Explicit correction of an already-decided appeal creates a NEW immutable row
    IF v_app_status NOT IN ('upheld', 'released', 'reviewed') THEN
      RAISE EXCEPTION 'Conflict: Corrections apply only to already decided appeals.' USING ERRCODE = 'P0001';
    END IF;
    IF v_clean_reason IS NULL OR pg_catalog.char_length(v_clean_reason) < 5 THEN
      RAISE EXCEPTION 'Invalid Parameter: Correction requires a reason (minimum 5 characters).' USING ERRCODE = '22023';
    END IF;
    SELECT d.id INTO v_prev_dec_id
    FROM public.complaint_review_appeal_decisions d
    WHERE d.appeal_id = p_appeal_id
    ORDER BY d.decided_at DESC, d.id DESC
    LIMIT 1;
  END IF;

  -- Insert strictly immutable decision row
  INSERT INTO public.complaint_review_appeal_decisions (
    appeal_id,
    complaint_id,
    screening_review_id,
    screening_version,
    previous_decision_id,
    is_correction,
    outcome,
    is_ai_held,
    reason,
    decided_by,
    decided_at
  ) VALUES (
    p_appeal_id,
    v_app_complaint_id,
    v_app_rev_id,
    v_app_ver,
    v_prev_dec_id,
    v_is_correction,
    v_outcome,
    v_app_had_flag,
    v_clean_reason,
    v_actor_id,
    v_now
  )
  RETURNING id INTO v_new_dec_id;

  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 1 OR v_new_dec_id IS NULL THEN
    RAISE EXCEPTION 'Failed to persist appeal decision.' USING ERRCODE = 'P0001';
  END IF;

  UPDATE public.complaint_review_appeals
  SET status = v_outcome
  WHERE id = p_appeal_id;

  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 1 THEN
    RAISE EXCEPTION 'Failed to update appeal state.' USING ERRCODE = 'P0001';
  END IF;

  -- Sync flag status when flagged & final decision made (without modifying complaint_status or old events)
  IF v_app_had_flag AND v_app_rev_id IS NOT NULL AND v_outcome IN ('released', 'upheld') THEN
    IF v_outcome = 'released' THEN
      v_new_rev_status := 'dismissed';
      v_new_admin_dec := 'false_alarm';
      v_event_type := 'admin_dismissed_flag';
    ELSE
      v_new_rev_status := 'confirmed_suspicious';
      v_new_admin_dec := 'confirmed_suspicious';
      v_event_type := 'admin_confirmed_suspicious';
    END IF;

    UPDATE public.complaint_screening_reviews
    SET review_status = v_new_rev_status,
        admin_decision = v_new_admin_dec,
        updated_at = v_now
    WHERE id = v_app_rev_id;

    INSERT INTO public.complaint_screening_events (
      complaint_id,
      screening_review_id,
      actor_type,
      actor_id,
      event_type,
      mode,
      screening_version,
      applied,
      previous_status,
      resulting_status,
      notes,
      created_at
    )
    SELECT
      v_app_complaint_id,
      v_app_rev_id,
      'staff',
      v_actor_id,
      v_event_type,
      sr.mode,
      sr.screening_version,
      FALSE,
      v_comp_status,
      v_comp_status,
      COALESCE(v_clean_reason, 'appeal_outcome:' || v_outcome),
      v_now
    FROM public.complaint_screening_reviews sr
    WHERE sr.id = v_app_rev_id;
  END IF;

  -- Note: never modifies public.complaints.status
  RETURN jsonb_build_object(
    'success', TRUE,
    'appeal_id', p_appeal_id,
    'decision_id', v_new_dec_id,
    'complaint_id', v_app_complaint_id,
    'outcome', v_outcome,
    'is_ai_held', v_app_had_flag,
    'is_correction', v_is_correction,
    'complaint_status', v_comp_status::text,
    'decided_at', v_now
  );
END;
$$;

ALTER FUNCTION public.admin_decide_complaint_review_appeal(UUID, TEXT, TEXT, BOOLEAN) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.admin_decide_complaint_review_appeal(UUID, TEXT, TEXT, BOOLEAN) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.admin_decide_complaint_review_appeal(UUID, TEXT, TEXT, BOOLEAN) TO authenticated;

-- -----------------------------------------------------------------------------
-- 8. Read-Only Admin Accuracy Dashboard RPC (authenticated + is_admin() ONLY)
--    Computes 6 independent feature cards (no combined score, no backfilled history).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_admin_accuracy_dashboard(
  p_window TEXT DEFAULT '30d',
  p_min_samples INT DEFAULT 20
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_window TEXT := COALESCE(NULLIF(pg_catalog.lower(pg_catalog.btrim(p_window)), ''), '30d');
  v_min_samples INT := GREATEST(5, COALESCE(p_min_samples, 20));
  v_from TIMESTAMPTZ := NULL;

  -- Card 1: 9.1 Category & Priority
  c91_agree INT := 0; c91_disagree INT := 0; c91_excl INT := 0; c91_sample INT := 0;
  -- Card 2: 9.2 Department Routing
  c92_agree INT := 0; c92_disagree INT := 0; c92_excl INT := 0; c92_sample INT := 0;
  -- Card 3: 9.3 Officer Routing (Clarification 5 & Amendment F)
  c93_agree INT := 0; c93_disagree INT := 0; c93_excl INT := 0; c93_sample INT := 0;
  -- Card 4: 9.4 Duplicate Detection
  c94_agree INT := 0; c94_disagree INT := 0; c94_excl INT := 0; c94_sample INT := 0;
  -- Card 5: 9.5A Workflow Advancement
  c95a_agree INT := 0; c95a_disagree INT := 0; c95a_rej INT := 0; c95a_excl INT := 0; c95a_sample INT := 0;
  -- Card 6: 9.5B Flag + Appeal Accuracy (Clarification 1 & 4)
  c95b_agree INT := 0; c95b_disagree INT := 0; c95b_excl INT := 0; c95b_sample INT := 0; c95b_corrected INT := 0;
  c96_plain_appeals INT := 0;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;

  IF v_window NOT IN ('7d', '30d', '90d', 'all') THEN
    RAISE EXCEPTION 'Invalid Parameter: window must be 7d, 30d, 90d, or all.' USING ERRCODE = '22023';
  END IF;

  v_from := CASE v_window
    WHEN '7d' THEN v_now - INTERVAL '7 days'
    WHEN '30d' THEN v_now - INTERVAL '30 days'
    WHEN '90d' THEN v_now - INTERVAL '90 days'
    ELSE TIMESTAMPTZ '1970-01-01 00:00:00+00'
  END;

  -- 1) 9.1 Category & Priority
  SELECT
    pg_catalog.count(*) FILTER (WHERE d.admin_decision = 'accepted')::int,
    pg_catalog.count(*) FILTER (WHERE d.admin_decision = 'overridden')::int,
    pg_catalog.count(*) FILTER (WHERE d.admin_decision IN ('pending', 'ignored') OR d.status <> 'completed')::int
  INTO c91_agree, c91_disagree, c91_excl
  FROM public.ai_decisions d
  WHERE d.feature = 'category_priority_suggestion'
    AND d.created_at >= v_from;
  c91_sample := COALESCE(c91_agree, 0) + COALESCE(c91_disagree, 0);

  -- 2) 9.2 Department Routing (human ground truth vs AI suggestion)
  WITH latest_91 AS (
    SELECT DISTINCT ON (d.complaint_id)
      d.complaint_id,
      d.suggested_category,
      d.created_at
    FROM public.ai_decisions d
    WHERE d.feature = 'category_priority_suggestion'
      AND d.status = 'completed'
      AND d.suggested_category IS NOT NULL
      AND d.created_at >= v_from
    ORDER BY d.complaint_id, COALESCE(d.completed_at, d.created_at) DESC, d.id DESC
  ),
  eval_92 AS (
    SELECT
      c.department_id AS human_dept_id,
      (
        c.department_id IS NOT NULL
        AND (
          EXISTS (SELECT 1 FROM public.complaint_assignment_audit a WHERE a.complaint_id = c.id AND a.new_department_id = c.department_id)
          OR EXISTS (SELECT 1 FROM public.department_assignment_events ev WHERE ev.complaint_id = c.id AND ev.actor_type = 'staff' AND ev.new_department_id = c.department_id)
        )
        AND NOT EXISTS (
          SELECT 1 FROM public.department_assignment_events ai_ev
          WHERE ai_ev.complaint_id = c.id AND ai_ev.actor_type = 'system_ai' AND ai_ev.applied = TRUE AND ai_ev.new_department_id = c.department_id
            AND NOT EXISTS (SELECT 1 FROM public.department_assignment_events st WHERE st.complaint_id = c.id AND st.actor_type = 'staff' AND st.created_at >= ai_ev.created_at)
            AND NOT EXISTS (SELECT 1 FROM public.complaint_assignment_audit au WHERE au.complaint_id = c.id AND au.new_department_id = c.department_id AND au.created_at >= ai_ev.created_at)
        )
      ) AS has_human_truth,
      COALESCE(
        (SELECT ev.suggested_department_id FROM public.department_assignment_events ev
         WHERE ev.complaint_id = c.id AND ev.actor_type = 'system_ai' AND ev.suggested_department_id IS NOT NULL
         ORDER BY ev.created_at DESC LIMIT 1),
        (SELECT mg.department_id FROM public.category_department_mappings mg
         JOIN public.departments dg ON dg.id = mg.department_id
         WHERE mg.category = l.suggested_category AND mg.ward IS NULL AND mg.is_active = TRUE AND dg.is_active = TRUE
         LIMIT 1)
      ) AS pred_dept_id
    FROM latest_91 l
    JOIN public.complaints c ON c.id = l.complaint_id
  )
  SELECT
    pg_catalog.count(*) FILTER (WHERE has_human_truth AND pred_dept_id IS NOT NULL AND pred_dept_id = human_dept_id)::int,
    pg_catalog.count(*) FILTER (WHERE has_human_truth AND (pred_dept_id IS NULL OR pred_dept_id <> human_dept_id))::int,
    pg_catalog.count(*) FILTER (WHERE NOT has_human_truth)::int
  INTO c92_agree, c92_disagree, c92_excl
  FROM eval_92;
  c92_sample := COALESCE(c92_agree, 0) + COALESCE(c92_disagree, 0);

  -- 3) 9.3 Officer Routing (Amendment F + Clarification 5)
  WITH eval_93 AS (
    SELECT
      e.complaint_id,
      e.new_officer_id,
      e.created_at AS ai_at,
      c.assigned_officer_id AS current_officer_id,
      EXISTS (
        SELECT 1 FROM public.officer_assignment_events s
        WHERE s.complaint_id = e.complaint_id
          AND s.actor_type = 'staff'
          AND s.created_at >= e.created_at
          AND (s.is_ai_override = TRUE OR s.new_officer_id IS DISTINCT FROM e.new_officer_id)
      ) AS has_staff_override,
      (
        SELECT pg_catalog.min(h.created_at)
        FROM public.complaint_status_history h
        WHERE h.complaint_id = e.complaint_id
          AND h.status IN ('in_progress'::public.complaint_status, 'resolved'::public.complaint_status)
          AND h.created_at >= e.created_at
      ) AS acted_at
    FROM public.officer_assignment_events e
    JOIN public.complaints c ON c.id = e.complaint_id
    WHERE e.actor_type = 'system_ai'
      AND e.applied = TRUE
      AND e.new_officer_id IS NOT NULL
      AND e.created_at >= v_from
  )
  SELECT
    pg_catalog.count(*) FILTER (
      WHERE NOT has_staff_override
        AND acted_at IS NOT NULL
        AND current_officer_id = new_officer_id
        AND NOT EXISTS (
          SELECT 1 FROM public.officer_assignment_events sb
          WHERE sb.complaint_id = eval_93.complaint_id
            AND sb.actor_type = 'staff'
            AND sb.created_at >= ai_at
            AND sb.created_at <= acted_at
        )
    )::int,
    pg_catalog.count(*) FILTER (WHERE has_staff_override)::int,
    pg_catalog.count(*) FILTER (
      WHERE NOT has_staff_override
        AND (acted_at IS NULL OR current_officer_id IS DISTINCT FROM new_officer_id)
    )::int
  INTO c93_agree, c93_disagree, c93_excl
  FROM eval_93;
  c93_sample := COALESCE(c93_agree, 0) + COALESCE(c93_disagree, 0);

  -- 4) 9.4 Duplicate Detection
  SELECT
    pg_catalog.count(*) FILTER (WHERE dl.status = 'confirmed_duplicate')::int,
    pg_catalog.count(*) FILTER (WHERE dl.status = 'not_duplicate')::int,
    pg_catalog.count(*) FILTER (WHERE dl.status = 'suspected')::int
  INTO c94_agree, c94_disagree, c94_excl
  FROM public.complaint_duplicate_links dl
  WHERE dl.created_at >= v_from;
  c94_sample := COALESCE(c94_agree, 0) + COALESCE(c94_disagree, 0);

  -- 5) 9.5A Workflow Advancement Accuracy
  WITH eval_95a AS (
    SELECT
      (
        c.status = 'rejected'::public.complaint_status
        OR EXISTS (SELECT 1 FROM public.complaint_status_history hr WHERE hr.complaint_id = r.complaint_id AND hr.status = 'rejected'::public.complaint_status)
      ) AS is_rejected,
      (
        c.status = 'rejected'::public.complaint_status
        OR EXISTS (SELECT 1 FROM public.complaint_status_history hr WHERE hr.complaint_id = r.complaint_id AND hr.status = 'rejected'::public.complaint_status)
        OR r.admin_decision = 'confirmed_suspicious'
        OR r.advancement_outcome = 'reverted'
      ) AS is_disagree,
      (
        EXISTS (SELECT 1 FROM public.complaint_status_history hu WHERE hu.complaint_id = r.complaint_id AND hu.status = 'under_review'::public.complaint_status AND hu.actor_id IS NOT NULL)
        OR r.advancement_outcome = 'kept'
      ) AS is_agree_path
    FROM public.complaint_screening_reviews r
    JOIN public.complaints c ON c.id = r.complaint_id
    WHERE r.would_advance = TRUE
      AND r.created_at >= v_from
  )
  SELECT
    pg_catalog.count(*) FILTER (WHERE NOT is_disagree AND is_agree_path)::int,
    pg_catalog.count(*) FILTER (WHERE is_disagree)::int,
    pg_catalog.count(*) FILTER (WHERE is_rejected)::int,
    pg_catalog.count(*) FILTER (WHERE NOT is_disagree AND NOT is_agree_path)::int
  INTO c95a_agree, c95a_disagree, c95a_rej, c95a_excl
  FROM eval_95a;
  c95a_sample := COALESCE(c95a_agree, 0) + COALESCE(c95a_disagree, 0);

  -- 6) 9.5B Flag + Appeal Accuracy (Clarifications 1 & 4: latest decided_at DESC, id DESC)
  WITH flagged_cases AS (
    SELECT
      r.id AS review_id,
      r.complaint_id,
      r.screening_version
    FROM public.complaint_screening_reviews r
    WHERE r.created_at >= v_from
      AND (
        r.risk_level IN ('medium', 'high')
        OR COALESCE(pg_catalog.array_length(r.reason_codes, 1), 0) > 0
        OR r.review_status IN ('needs_review', 'priority_review', 'confirmed_suspicious', 'dismissed', 'reverted')
      )
  ),
  final_verdict_per_case AS (
    SELECT
      fc.complaint_id,
      fc.screening_version,
      fv.verdict
    FROM flagged_cases fc
    LEFT JOIN LATERAL (
      SELECT cand.verdict
      FROM (
        -- Direct screening review events
        SELECT
          CASE e.event_type
            WHEN 'admin_confirmed_suspicious' THEN 'agree'
            ELSE 'disagree'
          END AS verdict,
          e.created_at AS decided_at,
          e.id AS row_id
        FROM public.complaint_screening_events e
        WHERE e.complaint_id = fc.complaint_id
          AND e.screening_version = fc.screening_version
          AND e.event_type IN ('admin_confirmed_suspicious', 'admin_dismissed_flag')
        UNION ALL
        -- Appeal final decisions (needs_more_info excluded!)
        SELECT
          CASE d.outcome
            WHEN 'upheld' THEN 'agree'
            ELSE 'disagree'
          END AS verdict,
          d.decided_at,
          d.id AS row_id
        FROM public.complaint_review_appeal_decisions d
        WHERE d.complaint_id = fc.complaint_id
          AND (d.screening_version IS NULL OR d.screening_version = fc.screening_version)
          AND d.is_ai_held = TRUE
          AND d.outcome IN ('upheld', 'released')
      ) cand
      ORDER BY cand.decided_at DESC, cand.row_id DESC
      LIMIT 1
    ) fv ON TRUE
  )
  SELECT
    pg_catalog.count(*) FILTER (WHERE verdict = 'agree')::int,
    pg_catalog.count(*) FILTER (WHERE verdict = 'disagree')::int,
    pg_catalog.count(*) FILTER (WHERE verdict IS NULL)::int
  INTO c95b_agree, c95b_disagree, c95b_excl
  FROM final_verdict_per_case;
  c95b_sample := COALESCE(c95b_agree, 0) + COALESCE(c95b_disagree, 0);

  SELECT pg_catalog.count(*)::int
  INTO c95b_corrected
  FROM public.complaint_review_appeal_decisions d
  WHERE d.is_correction = TRUE
    AND d.is_ai_held = TRUE
    AND d.decided_at >= v_from;

  SELECT pg_catalog.count(*)::int
  INTO c96_plain_appeals
  FROM public.complaint_review_appeals a
  WHERE a.had_active_flag = FALSE
    AND a.created_at >= v_from;

  RETURN jsonb_build_object(
    'window', v_window,
    'date_from', v_from,
    'date_to', v_now,
    'min_samples', v_min_samples,
    'plain_review_appeals_count', COALESCE(c96_plain_appeals, 0),
    'cards', pg_catalog.jsonb_build_array(
      jsonb_build_object(
        'feature', 'category_priority',
        'label', '9.1 Category & Priority',
        'sample_size', c91_sample,
        'agreed_count', c91_agree,
        'disagreed_count', c91_disagree,
        'excluded_count', c91_excl,
        'enough_data', (c91_sample >= v_min_samples),
        'agreement_rate', CASE WHEN c91_sample >= v_min_samples THEN (c91_agree::double precision / c91_sample) ELSE NULL END,
        'override_rate', CASE WHEN c91_sample >= v_min_samples THEN (c91_disagree::double precision / c91_sample) ELSE NULL END
      ),
      jsonb_build_object(
        'feature', 'department_routing',
        'label', '9.2 Department Routing',
        'sample_size', c92_sample,
        'agreed_count', c92_agree,
        'disagreed_count', c92_disagree,
        'excluded_count', c92_excl,
        'enough_data', (c92_sample >= v_min_samples),
        'agreement_rate', CASE WHEN c92_sample >= v_min_samples THEN (c92_agree::double precision / c92_sample) ELSE NULL END,
        'disagreement_rate', CASE WHEN c92_sample >= v_min_samples THEN (c92_disagree::double precision / c92_sample) ELSE NULL END
      ),
      jsonb_build_object(
        'feature', 'officer_routing',
        'label', '9.3 Officer Routing',
        'sample_size', c93_sample,
        'agreed_count', c93_agree,
        'disagreed_count', c93_disagree,
        'excluded_count', c93_excl,
        'enough_data', (c93_sample >= v_min_samples),
        'agreement_rate', CASE WHEN c93_sample >= v_min_samples THEN (c93_agree::double precision / c93_sample) ELSE NULL END,
        'override_rate', CASE WHEN c93_sample >= v_min_samples THEN (c93_disagree::double precision / c93_sample) ELSE NULL END
      ),
      jsonb_build_object(
        'feature', 'duplicate_detection',
        'label', '9.4 Duplicate Detection',
        'sample_size', c94_sample,
        'agreed_count', c94_agree,
        'disagreed_count', c94_disagree,
        'excluded_count', c94_excl,
        'enough_data', (c94_sample >= v_min_samples),
        'agreement_rate', CASE WHEN c94_sample >= v_min_samples THEN (c94_agree::double precision / c94_sample) ELSE NULL END,
        'false_positive_rate', CASE WHEN c94_sample >= v_min_samples THEN (c94_disagree::double precision / c94_sample) ELSE NULL END
      ),
      jsonb_build_object(
        'feature', 'screening_advancement',
        'label', '9.5A Workflow Advancement',
        'sample_size', c95a_sample,
        'agreed_count', c95a_agree,
        'disagreed_count', c95a_disagree,
        'rejected_count', c95a_rej,
        'excluded_count', c95a_excl,
        'enough_data', (c95a_sample >= v_min_samples),
        'agreement_rate', CASE WHEN c95a_sample >= v_min_samples THEN (c95a_agree::double precision / c95a_sample) ELSE NULL END,
        'disagreement_rate', CASE WHEN c95a_sample >= v_min_samples THEN (c95a_disagree::double precision / c95a_sample) ELSE NULL END,
        'rejection_rate', CASE WHEN c95a_sample >= v_min_samples THEN (c95a_rej::double precision / c95a_sample) ELSE NULL END
      ),
      jsonb_build_object(
        'feature', 'screening_flag_and_appeal',
        'label', '9.5B Screening Flags & Appeals',
        'sample_size', c95b_sample,
        'agreed_count', c95b_agree,
        'disagreed_count', c95b_disagree,
        'excluded_count', c95b_excl,
        'corrected_decisions_count', c95b_corrected,
        'enough_data', (c95b_sample >= v_min_samples),
        'agreement_rate', CASE WHEN c95b_sample >= v_min_samples THEN (c95b_agree::double precision / c95b_sample) ELSE NULL END,
        'false_positive_rate', CASE WHEN c95b_sample >= v_min_samples THEN (c95b_disagree::double precision / c95b_sample) ELSE NULL END
      )
    )
  );
END;
$$;

ALTER FUNCTION public.get_admin_accuracy_dashboard(TEXT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_admin_accuracy_dashboard(TEXT, INT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_admin_accuracy_dashboard(TEXT, INT) TO authenticated;

-- -----------------------------------------------------------------------------
-- 9. Read-Only Ward Fairness Monitoring RPC (ONE fixed window, anti-subtraction)
--    Informational only. Never read by any 9.1 - 9.5 AI decision function.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_admin_ward_accuracy_fairness(
  p_ward_min_samples INT DEFAULT 20
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_min INT := GREATEST(5, COALESCE(p_ward_min_samples, 20));
  v_overall_agree INT := 0;
  v_overall_total INT := 0;
  v_overall_rate DOUBLE PRECISION := NULL;
  v_wards JSONB := '[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;

  -- Evaluates verified 9.1 category/priority decisions grouped by submitted complaints.ward
  -- over ONE fixed all-time window (never filtered dynamically, preventing subtraction attacks).
  WITH base AS (
    SELECT
      COALESCE(
        NULLIF(pg_catalog.lower(pg_catalog.regexp_replace(pg_catalog.btrim(c.ward), '\s+', ' ', 'g')), ''),
        'unspecified'
      ) AS ward_key,
      (d.admin_decision = 'accepted') AS is_agree
    FROM public.ai_decisions d
    JOIN public.complaints c ON c.id = d.complaint_id
    WHERE d.feature = 'category_priority_suggestion'
      AND d.admin_decision IN ('accepted', 'overridden')
  ),
  per_ward AS (
    SELECT
      ward_key,
      pg_catalog.count(*)::int AS sample_size,
      pg_catalog.count(*) FILTER (WHERE is_agree)::int AS agreed_count
    FROM base
    GROUP BY ward_key
  ),
  major_wards AS (
    SELECT
      ward_key AS ward,
      sample_size,
      agreed_count,
      FALSE AS is_other
    FROM per_ward
    WHERE sample_size >= v_min
  ),
  other_bucket AS (
    SELECT
      'Other'::text AS ward,
      pg_catalog.sum(sample_size)::int AS sample_size,
      pg_catalog.sum(agreed_count)::int AS agreed_count,
      TRUE AS is_other
    FROM per_ward
    WHERE sample_size < v_min
    HAVING pg_catalog.sum(sample_size) >= v_min
  ),
  displayed AS (
    SELECT * FROM major_wards
    UNION ALL
    SELECT * FROM other_bucket
  )
  SELECT
    COALESCE(pg_catalog.sum(sample_size), 0)::int,
    COALESCE(pg_catalog.sum(agreed_count), 0)::int,
    COALESCE(
      pg_catalog.jsonb_agg(
        jsonb_build_object(
          'ward', ward,
          'is_other', is_other,
          'sample_size', sample_size,
          'agreed_count', agreed_count,
          'agreement_rate', (agreed_count::double precision / sample_size::double precision)
        )
        ORDER BY is_other ASC, sample_size DESC, ward ASC
      ),
      '[]'::jsonb
    )
  INTO v_overall_total, v_overall_agree, v_wards
  FROM displayed;

  IF COALESCE(v_overall_total, 0) >= v_min THEN
    v_overall_rate := v_overall_agree::double precision / v_overall_total::double precision;
  END IF;

  -- Attach disparity vs displayed overall baseline (informational only)
  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      (elem || jsonb_build_object(
        'disparity_vs_overall',
        CASE
          WHEN v_overall_rate IS NOT NULL THEN ((elem->>'agreement_rate')::double precision - v_overall_rate)
          ELSE NULL
        END
      ))
    ),
    '[]'::jsonb
  )
  INTO v_wards
  FROM pg_catalog.jsonb_array_elements(v_wards) elem;

  RETURN jsonb_build_object(
    'scope', 'category_priority',
    'fixed_window', 'all_time',
    'ward_min_samples', v_min,
    'fairness_notice', 'Fairness monitoring, informational only. Ward data never feeds any AI decision, threshold, or gate.',
    'displayed_sample_total', COALESCE(v_overall_total, 0),
    'displayed_overall_rate', v_overall_rate,
    'enough_data', (COALESCE(v_overall_total, 0) >= v_min),
    'wards', v_wards
  );
END;
$$;

ALTER FUNCTION public.get_admin_ward_accuracy_fairness(INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_admin_ward_accuracy_fairness(INT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_admin_ward_accuracy_fairness(INT) TO authenticated;
$install$;
END;
$stage$;

-- Citizen rewards
DO $stage$
BEGIN
  IF to_regprocedure('public.admin_get_citizen_rewards_audit(text,integer,integer)') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
DO $$
DECLARE
  v_missing TEXT := NULL;
BEGIN
  SELECT string_agg(req.item, ', ')
  INTO v_missing
  FROM (
    SELECT 'table public.complaints' AS item WHERE to_regclass('public.complaints') IS NULL
    UNION ALL
    SELECT 'table public.profiles' WHERE to_regclass('public.profiles') IS NULL
    UNION ALL
    SELECT 'table public.complaint_resolution_verifications' WHERE to_regclass('public.complaint_resolution_verifications') IS NULL
    UNION ALL
    SELECT 'table public.complaint_dispute_cases' WHERE to_regclass('public.complaint_dispute_cases') IS NULL
    UNION ALL
    SELECT 'table public.complaint_duplicate_links' WHERE to_regclass('public.complaint_duplicate_links') IS NULL
    UNION ALL
    SELECT 'table public.complaint_screening_reviews' WHERE to_regclass('public.complaint_screening_reviews') IS NULL
    UNION ALL
    SELECT 'table public.complaint_review_appeal_decisions' WHERE to_regclass('public.complaint_review_appeal_decisions') IS NULL
    UNION ALL
    SELECT 'function public.is_admin()' WHERE NOT EXISTS (
      SELECT 1
      FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'is_admin' AND p.pronargs = 0
    )
  ) req;

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'Precondition Failed: Missing required prerequisite(s): %', v_missing;
  END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 1. Feature Settings Table (Default OFF; first_enabled_at set once)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.phase10_rewards_settings (
  feature_key TEXT PRIMARY KEY,
  is_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  first_enabled_at TIMESTAMPTZ NULL,
  updated_by UUID NULL REFERENCES public.profiles(id) ON DELETE SET NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

INSERT INTO public.phase10_rewards_settings (feature_key, is_enabled, first_enabled_at)
VALUES ('citizen_rewards', FALSE, NULL)
ON CONFLICT (feature_key) DO NOTHING;

ALTER TABLE public.phase10_rewards_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.phase10_rewards_settings FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Admins can read phase10 rewards settings" ON public.phase10_rewards_settings;
CREATE POLICY "Admins can read phase10 rewards settings"
  ON public.phase10_rewards_settings
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_admin()));

GRANT SELECT ON TABLE public.phase10_rewards_settings TO authenticated;

-- -----------------------------------------------------------------------------
-- 2. Citizen Reward Accounts (Random Anonymous Handle — Never Derived from PII/Ward)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.citizen_reward_accounts (
  citizen_id UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE RESTRICT,
  anonymous_handle TEXT NOT NULL UNIQUE CHECK (
    anonymous_handle ~ '^Civic-Member-[A-Z0-9]{6}$'
  ),
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

ALTER TABLE public.citizen_reward_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.citizen_reward_accounts FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Citizens can read own reward account" ON public.citizen_reward_accounts;
CREATE POLICY "Citizens can read own reward account"
  ON public.citizen_reward_accounts
  FOR SELECT
  TO authenticated
  USING (citizen_id = auth.uid() OR (SELECT public.is_admin()));

GRANT SELECT ON TABLE public.citizen_reward_accounts TO authenticated;

-- -----------------------------------------------------------------------------
-- 3. Immutable Badge Definitions (Seed Fixed Non-Challenge Milestone Badges Only)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.reward_badge_definitions (
  badge_code TEXT PRIMARY KEY CHECK (badge_code ~ '^[a-z0-9_]{3,64}$'),
  title TEXT NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(title)) BETWEEN 3 AND 80),
  description TEXT NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(description)) BETWEEN 5 AND 240),
  badge_kind TEXT NOT NULL CHECK (badge_kind IN ('milestone', 'challenge')),
  required_verified_reports INT NULL CHECK (required_verified_reports IS NULL OR required_verified_reports > 0),
  required_points INT NULL CHECK (required_points IS NULL OR required_points > 0),
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

-- Amendment D: Only fixed non-challenge milestone badges are seeded.
INSERT INTO public.reward_badge_definitions (
  badge_code, title, description, badge_kind, required_verified_reports, required_points, is_active
) VALUES
  ('first_verified_report', 'First Verified Report', 'Earned after your first resolution verification.', 'milestone', 1, NULL, TRUE),
  ('verified_contributor_5', 'Trusted Civic Reporter', 'Earned after 5 verified complaint resolutions.', 'milestone', 5, NULL, TRUE),
  ('verified_champion_10', 'Neighborhood Guardian', 'Earned after 10 verified complaint resolutions.', 'milestone', 10, NULL, TRUE),
  ('civic_points_250', 'Civic Builder 250', 'Earned after reaching 250 active reward points.', 'milestone', NULL, 250, TRUE)
ON CONFLICT (badge_code) DO NOTHING;

ALTER TABLE public.reward_badge_definitions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reward_badge_definitions FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Authenticated users can read badge definitions" ON public.reward_badge_definitions;
CREATE POLICY "Authenticated users can read badge definitions"
  ON public.reward_badge_definitions
  FOR SELECT
  TO authenticated
  USING (TRUE);

GRANT SELECT ON TABLE public.reward_badge_definitions TO authenticated;

-- -----------------------------------------------------------------------------
-- 4. Community Challenges Table (Linked 1:1 to Admin-Created Challenge Badge)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.community_challenges (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  title TEXT NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(title)) BETWEEN 3 AND 120),
  description TEXT NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(description)) BETWEEN 10 AND 500),
  target_ward TEXT NULL,
  target_category VARCHAR(50) NULL CHECK (
    target_category IS NULL
    OR target_category IN (
      'potholes',
      'garbage',
      'streetlights',
      'water_leakage',
      'drainage',
      'public_infrastructure'
    )
  ),
  required_verified_reports INT NOT NULL CHECK (required_verified_reports BETWEEN 1 AND 100),
  bonus_points INT NOT NULL CHECK (bonus_points BETWEEN 5 AND 200),
  badge_code TEXT NOT NULL UNIQUE REFERENCES public.reward_badge_definitions(badge_code) ON DELETE RESTRICT,
  starts_at TIMESTAMPTZ NOT NULL,
  ends_at TIMESTAMPTZ NOT NULL,
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  created_by UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT chk_challenge_window CHECK (ends_at > starts_at)
);

CREATE INDEX IF NOT EXISTS idx_community_challenges_active_window
  ON public.community_challenges (is_active, starts_at, ends_at);

ALTER TABLE public.community_challenges ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.community_challenges FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Authenticated users can read active challenges" ON public.community_challenges;
CREATE POLICY "Authenticated users can read active challenges"
  ON public.community_challenges
  FOR SELECT
  TO authenticated
  USING (is_active = TRUE OR (SELECT public.is_admin()));

GRANT SELECT ON TABLE public.community_challenges TO authenticated;

-- -----------------------------------------------------------------------------
-- 5. Append-Only Citizen Reward Ledger (Audit Trail of Positive & Reversal Deltas)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.citizen_reward_ledger (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  citizen_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  complaint_id UUID NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  verification_id UUID NULL REFERENCES public.complaint_resolution_verifications(id) ON DELETE RESTRICT,
  challenge_id UUID NULL REFERENCES public.community_challenges(id) ON DELETE RESTRICT,
  event_type TEXT NOT NULL CHECK (
    event_type IN (
      'verified_award',
      'duplicate_reversal',
      'screening_reversal',
      'admin_bonus',
      'admin_reversal',
      'challenge_bonus'
    )
  ),
  points_delta INT NOT NULL CHECK (points_delta <> 0),
  submission_ward TEXT NULL,
  reason_note TEXT NULL,
  created_by UUID NULL REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

CREATE INDEX IF NOT EXISTS idx_reward_ledger_citizen_created
  ON public.citizen_reward_ledger (citizen_id, created_at DESC, id DESC);

CREATE INDEX IF NOT EXISTS idx_reward_ledger_complaint
  ON public.citizen_reward_ledger (complaint_id, created_at DESC)
  WHERE complaint_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_reward_ledger_ward_active
  ON public.citizen_reward_ledger (submission_ward, citizen_id)
  WHERE submission_ward IS NOT NULL;

-- Guarantees a complaint can earn verified_award at most once ever
CREATE UNIQUE INDEX IF NOT EXISTS uidx_reward_ledger_verified_award_per_complaint
  ON public.citizen_reward_ledger (complaint_id)
  WHERE event_type = 'verified_award' AND complaint_id IS NOT NULL;

-- Guarantees a citizen can claim a community challenge bonus at most once
CREATE UNIQUE INDEX IF NOT EXISTS uidx_reward_ledger_challenge_bonus_per_citizen
  ON public.citizen_reward_ledger (citizen_id, challenge_id)
  WHERE event_type = 'challenge_bonus' AND challenge_id IS NOT NULL;

ALTER TABLE public.citizen_reward_ledger ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.citizen_reward_ledger FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Citizens can read own reward ledger" ON public.citizen_reward_ledger;
CREATE POLICY "Citizens can read own reward ledger"
  ON public.citizen_reward_ledger
  FOR SELECT
  TO authenticated
  USING (citizen_id = auth.uid() OR (SELECT public.is_admin()));

GRANT SELECT ON TABLE public.citizen_reward_ledger TO authenticated;

CREATE OR REPLACE FUNCTION public.guard_immutable_reward_ledger()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'citizen_reward_ledger is append-only; updates, deletes, and truncates are forbidden.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_reward_ledger() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_reward_ledger() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_immutable_reward_ledger ON public.citizen_reward_ledger;
CREATE TRIGGER trg_guard_immutable_reward_ledger
  BEFORE UPDATE OR DELETE ON public.citizen_reward_ledger
  FOR EACH ROW EXECUTE FUNCTION public.guard_immutable_reward_ledger();

DROP TRIGGER IF EXISTS trg_guard_immutable_reward_ledger_truncate ON public.citizen_reward_ledger;
CREATE TRIGGER trg_guard_immutable_reward_ledger_truncate
  BEFORE TRUNCATE ON public.citizen_reward_ledger
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_immutable_reward_ledger();

-- -----------------------------------------------------------------------------
-- 6. Append-Only Citizen Badge Events
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.citizen_badge_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  citizen_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  badge_code TEXT NOT NULL REFERENCES public.reward_badge_definitions(badge_code) ON DELETE RESTRICT,
  event_type TEXT NOT NULL CHECK (event_type IN ('granted', 'revoked')),
  complaint_id UUID NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  challenge_id UUID NULL REFERENCES public.community_challenges(id) ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

CREATE INDEX IF NOT EXISTS idx_citizen_badge_events_citizen_badge
  ON public.citizen_badge_events (citizen_id, badge_code, created_at DESC, id DESC);

ALTER TABLE public.citizen_badge_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.citizen_badge_events FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Citizens can read own badge events" ON public.citizen_badge_events;
CREATE POLICY "Citizens can read own badge events"
  ON public.citizen_badge_events
  FOR SELECT
  TO authenticated
  USING (citizen_id = auth.uid() OR (SELECT public.is_admin()));

GRANT SELECT ON TABLE public.citizen_badge_events TO authenticated;

CREATE OR REPLACE FUNCTION public.guard_immutable_badge_events()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'citizen_badge_events is append-only; updates, deletes, and truncates are forbidden.'
    USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.guard_immutable_badge_events() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_immutable_badge_events() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guard_immutable_badge_events ON public.citizen_badge_events;
CREATE TRIGGER trg_guard_immutable_badge_events
  BEFORE UPDATE OR DELETE ON public.citizen_badge_events
  FOR EACH ROW EXECUTE FUNCTION public.guard_immutable_badge_events();

DROP TRIGGER IF EXISTS trg_guard_immutable_badge_events_truncate ON public.citizen_badge_events;
CREATE TRIGGER trg_guard_immutable_badge_events_truncate
  BEFORE TRUNCATE ON public.citizen_badge_events
  FOR EACH STATEMENT EXECUTE FUNCTION public.guard_immutable_badge_events();

-- -----------------------------------------------------------------------------
-- 7. Strictly Admin-Only Reward Evaluations Audit Log (Amendments A, F, G, I, P)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.citizen_reward_evaluations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  complaint_id UUID NULL REFERENCES public.complaints(id) ON DELETE RESTRICT,
  citizen_id UUID NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  verification_id UUID NULL,
  source_table TEXT NOT NULL,
  outcome TEXT NOT NULL CHECK (
    outcome IN (
      'awarded',
      'reversed',
      'pending_flag_hold',
      'blocked_duplicate',
      'blocked_screening',
      'ineligible_pre_enable',
      'ineligible_not_owner',
      'ineligible_disputed',
      'skipped_daily_count_cap',
      'skipped_daily_points_cap',
      'skipped_weekly_count_cap',
      'skipped_weekly_points_cap',
      'reversal_noop',
      'feature_disabled',
      'award_failed',
      'already_awarded'
    )
  ),
  points_delta INT NOT NULL DEFAULT 0,
  detail TEXT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

CREATE INDEX IF NOT EXISTS idx_reward_evaluations_created
  ON public.citizen_reward_evaluations (created_at DESC, id DESC);

CREATE INDEX IF NOT EXISTS idx_reward_evaluations_outcome_created
  ON public.citizen_reward_evaluations (outcome, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_reward_evaluations_complaint
  ON public.citizen_reward_evaluations (complaint_id, created_at DESC)
  WHERE complaint_id IS NOT NULL;

ALTER TABLE public.citizen_reward_evaluations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.citizen_reward_evaluations FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Admins can read reward evaluations" ON public.citizen_reward_evaluations;
CREATE POLICY "Admins can read reward evaluations"
  ON public.citizen_reward_evaluations
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_admin()));

GRANT SELECT ON TABLE public.citizen_reward_evaluations TO authenticated;

-- -----------------------------------------------------------------------------
-- 8. Internal Helper: Ensure Random Anonymous Handle Exists for Citizen
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.ensure_citizen_reward_handle(
  p_citizen_id UUID
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_handle TEXT := NULL;
  v_candidate TEXT := NULL;
  v_attempt INT := 0;
BEGIN
  IF p_citizen_id IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT a.anonymous_handle
  INTO v_handle
  FROM public.citizen_reward_accounts a
  WHERE a.citizen_id = p_citizen_id;

  IF v_handle IS NOT NULL THEN
    RETURN v_handle;
  END IF;

  -- Generate strictly random handle unrelated to PII, ward, or citizen_id
  WHILE v_attempt < 10 LOOP
    v_attempt := v_attempt + 1;
    v_candidate := 'Civic-Member-' || pg_catalog.upper(
      pg_catalog.substr(
        pg_catalog.md5(pg_catalog.gen_random_uuid()::text || pg_catalog.clock_timestamp()::text || pg_catalog.random()::text),
        1,
        6
      )
    );

    BEGIN
      INSERT INTO public.citizen_reward_accounts (citizen_id, anonymous_handle)
      VALUES (p_citizen_id, v_candidate)
      ON CONFLICT (citizen_id) DO NOTHING;

      SELECT a.anonymous_handle
      INTO v_handle
      FROM public.citizen_reward_accounts a
      WHERE a.citizen_id = p_citizen_id;

      IF v_handle IS NOT NULL THEN
        RETURN v_handle;
      END IF;
    EXCEPTION
      WHEN unique_violation THEN
        v_handle := NULL;
    END;
  END LOOP;

  RAISE EXCEPTION 'Unable to allocate unique anonymous reward handle for citizen.'
    USING ERRCODE = 'P0001';
END;
$$;

ALTER FUNCTION public.ensure_citizen_reward_handle(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.ensure_citizen_reward_handle(UUID) FROM PUBLIC, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 9. Internal Helper: Sync Milestone Badges & Community Challenge Bonuses
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sync_citizen_badges_and_challenges(
  p_citizen_id UUID,
  p_complaint_id UUID DEFAULT NULL,
  p_now TIMESTAMPTZ DEFAULT pg_catalog.now()
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_now TIMESTAMPTZ := COALESCE(p_now, pg_catalog.now());
  v_total_points INT := 0;
  v_verified_count INT := 0;

  v_badge_code TEXT;
  v_req_reports INT;
  v_req_points INT;
  v_current_event TEXT;
  v_should_hold BOOLEAN;

  v_ch_id UUID;
  v_ch_badge TEXT;
  v_ch_ward TEXT;
  v_ch_cat VARCHAR(50);
  v_ch_req INT;
  v_ch_bonus INT;
  v_ch_start TIMESTAMPTZ;
  v_ch_end TIMESTAMPTZ;
  v_ch_progress INT;
  v_ch_awarded BOOLEAN;
  v_ch_badge_held BOOLEAN;
BEGIN
  IF p_citizen_id IS NULL THEN
    RETURN;
  END IF;

  -- Active net points (never negative for threshold comparisons)
  SELECT GREATEST(0, COALESCE(pg_catalog.sum(l.points_delta), 0)::int)
  INTO v_total_points
  FROM public.citizen_reward_ledger l
  WHERE l.citizen_id = p_citizen_id;

  -- Distinct complaints whose verified_award currently stands (positive net complaint reward)
  SELECT COALESCE(pg_catalog.count(*)::int, 0)
  INTO v_verified_count
  FROM (
    SELECT l.complaint_id
    FROM public.citizen_reward_ledger l
    WHERE l.citizen_id = p_citizen_id
      AND l.complaint_id IS NOT NULL
      AND l.event_type IN ('verified_award', 'duplicate_reversal', 'screening_reversal')
    GROUP BY l.complaint_id
    HAVING COALESCE(pg_catalog.sum(l.points_delta), 0) > 0
  ) active_verified;

  -- Milestone badges: evaluate cleanly in order (zero RECORD variables)
  FOR v_badge_code, v_req_reports, v_req_points IN
    SELECT d.badge_code, d.required_verified_reports, d.required_points
    FROM public.reward_badge_definitions d
    WHERE d.badge_kind = 'milestone'
      AND d.is_active = TRUE
    ORDER BY d.created_at ASC, d.badge_code ASC
  LOOP
    v_should_hold := TRUE;
    IF v_req_reports IS NOT NULL AND v_verified_count < v_req_reports THEN
      v_should_hold := FALSE;
    END IF;
    IF v_req_points IS NOT NULL AND v_total_points < v_req_points THEN
      v_should_hold := FALSE;
    END IF;

    v_current_event := NULL;
    SELECT e.event_type
    INTO v_current_event
    FROM public.citizen_badge_events e
    WHERE e.citizen_id = p_citizen_id
      AND e.badge_code = v_badge_code
    ORDER BY e.created_at DESC, e.id DESC
    LIMIT 1;

    IF v_should_hold AND COALESCE(v_current_event, 'revoked') <> 'granted' THEN
      INSERT INTO public.citizen_badge_events (
        citizen_id, badge_code, event_type, complaint_id, created_at
      ) VALUES (
        p_citizen_id, v_badge_code, 'granted', p_complaint_id, v_now
      );
    ELSIF NOT v_should_hold AND v_current_event = 'granted' THEN
      INSERT INTO public.citizen_badge_events (
        citizen_id, badge_code, event_type, complaint_id, created_at
      ) VALUES (
        p_citizen_id, v_badge_code, 'revoked', p_complaint_id, v_now
      );
    END IF;
  END LOOP;

  -- Active community challenges
  FOR v_ch_id, v_ch_badge, v_ch_ward, v_ch_cat, v_ch_req, v_ch_bonus, v_ch_start, v_ch_end IN
    SELECT
      ch.id, ch.badge_code, ch.target_ward, ch.target_category,
      ch.required_verified_reports, ch.bonus_points, ch.starts_at, ch.ends_at
    FROM public.community_challenges ch
    WHERE ch.is_active = TRUE
      AND ch.starts_at <= v_now
      AND ch.ends_at >= v_now
    ORDER BY ch.starts_at ASC, ch.id ASC
  LOOP
    SELECT EXISTS (
      SELECT 1
      FROM public.citizen_reward_ledger l
      WHERE l.citizen_id = p_citizen_id
        AND l.challenge_id = v_ch_id
        AND l.event_type = 'challenge_bonus'
    ) INTO v_ch_awarded;

    IF NOT v_ch_awarded THEN
      SELECT COALESCE(pg_catalog.count(*)::int, 0)
      INTO v_ch_progress
      FROM (
        SELECT l.complaint_id
        FROM public.citizen_reward_ledger l
        JOIN public.complaints c ON c.id = l.complaint_id
        WHERE l.citizen_id = p_citizen_id
          AND l.complaint_id IS NOT NULL
          AND l.event_type IN ('verified_award', 'duplicate_reversal', 'screening_reversal')
          AND c.created_at >= v_ch_start
          AND c.created_at <= v_ch_end
          AND (
            v_ch_ward IS NULL
            OR pg_catalog.lower(pg_catalog.btrim(COALESCE(l.submission_ward, c.ward))) = pg_catalog.lower(pg_catalog.btrim(v_ch_ward))
          )
          AND (v_ch_cat IS NULL OR c.category = v_ch_cat)
        GROUP BY l.complaint_id
        HAVING COALESCE(pg_catalog.sum(l.points_delta), 0) > 0
      ) ch_verified;

      IF v_ch_progress >= v_ch_req THEN
        INSERT INTO public.citizen_reward_ledger (
          citizen_id, complaint_id, challenge_id, event_type,
          points_delta, submission_ward, reason_note, created_at
        ) VALUES (
          p_citizen_id,
          NULL,
          v_ch_id,
          'challenge_bonus',
          v_ch_bonus,
          NULLIF(pg_catalog.btrim(COALESCE(v_ch_ward, '')), ''),
          'Community challenge milestone achieved',
          v_now
        )
        ON CONFLICT DO NOTHING;

        SELECT EXISTS (
          SELECT 1
          FROM public.citizen_badge_events e
          WHERE e.citizen_id = p_citizen_id
            AND e.badge_code = v_ch_badge
            AND e.event_type = 'granted'
        ) INTO v_ch_badge_held;

        IF NOT v_ch_badge_held THEN
          INSERT INTO public.citizen_badge_events (
            citizen_id, badge_code, event_type, challenge_id, created_at
          ) VALUES (
            p_citizen_id, v_ch_badge, 'granted', v_ch_id, v_now
          );
        END IF;
      END IF;
    END IF;
  END LOOP;
END;
$$;

ALTER FUNCTION public.sync_citizen_badges_and_challenges(UUID, UUID, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.sync_citizen_badges_and_challenges(UUID, UUID, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 10. Core Lifecycle Function (Idempotent, Cap-Enforced, Flag-Aware)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.process_complaint_reward_lifecycle(
  p_complaint_id UUID,
  p_source_table TEXT DEFAULT 'manual',
  p_verification_id UUID DEFAULT NULL,
  p_verification_created_at TIMESTAMPTZ DEFAULT NULL,
  p_points_per_verified INT DEFAULT 50,
  p_daily_max_points INT DEFAULT 150,
  p_daily_max_awards INT DEFAULT 3,
  p_weekly_max_points INT DEFAULT 500,
  p_weekly_max_awards INT DEFAULT 10,
  p_timezone TEXT DEFAULT 'Asia/Kolkata'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_source TEXT := COALESCE(NULLIF(pg_catalog.btrim(p_source_table), ''), 'manual');
  v_pts INT := GREATEST(1, COALESCE(p_points_per_verified, 50));
  v_daily_pts_cap INT := GREATEST(1, COALESCE(p_daily_max_points, 150));
  v_daily_cnt_cap INT := GREATEST(1, COALESCE(p_daily_max_awards, 3));
  v_weekly_pts_cap INT := GREATEST(1, COALESCE(p_weekly_max_points, 500));
  v_weekly_cnt_cap INT := GREATEST(1, COALESCE(p_weekly_max_awards, 10));
  v_tz TEXT := COALESCE(NULLIF(pg_catalog.btrim(p_timezone), ''), 'Asia/Kolkata');

  v_enabled BOOLEAN := FALSE;
  v_first_enabled_at TIMESTAMPTZ := NULL;

  v_comp_found BOOLEAN := FALSE;
  v_citizen_id UUID := NULL;
  v_ward TEXT := NULL;
  v_status public.complaint_status := NULL;

  v_verif_id UUID := NULL;
  v_verif_citizen_id UUID := NULL;
  v_verif_created_at TIMESTAMPTZ := NULL;
  v_latest_decision TEXT := NULL;
  v_is_disputed BOOLEAN := FALSE;

  v_dup_confirmed BOOLEAN := FALSE;
  v_dup_suspected BOOLEAN := FALSE;

  v_sr_status TEXT := NULL;
  v_sr_admin_dec TEXT := NULL;
  v_appeal_outcome TEXT := NULL;
  v_scr_blocked BOOLEAN := FALSE;
  v_scr_held BOOLEAN := FALSE;

  v_complaint_net_points INT := 0;
  v_has_verified_award BOOLEAN := FALSE;

  v_day_start TIMESTAMPTZ := NULL;
  v_week_start TIMESTAMPTZ := NULL;
  v_daily_award_count INT := 0;
  v_daily_points_used INT := 0;
  v_weekly_award_count INT := 0;
  v_weekly_points_used INT := 0;

  v_handle TEXT := NULL;
BEGIN
  IF p_complaint_id IS NULL THEN
    RETURN jsonb_build_object('outcome', 'noop_null_complaint');
  END IF;

  -- Check feature switch + first_enabled_at (Amendments E, K)
  SELECT s.is_enabled, s.first_enabled_at
  INTO v_enabled, v_first_enabled_at
  FROM public.phase10_rewards_settings s
  WHERE s.feature_key = 'citizen_rewards';

  IF COALESCE(v_enabled, FALSE) = FALSE OR v_first_enabled_at IS NULL THEN
    INSERT INTO public.citizen_reward_evaluations (
      complaint_id, verification_id, source_table, outcome, points_delta, detail
    ) VALUES (
      p_complaint_id, p_verification_id, v_source, 'feature_disabled', 0,
      'Rewards feature is disabled.'
    );
    RETURN jsonb_build_object('outcome', 'feature_disabled');
  END IF;

  -- Lock complaint row (share) to read owner, ward snapshot, and current status
  SELECT c.citizen_id, pg_catalog.btrim(COALESCE(c.ward, '')), c.status
  INTO v_citizen_id, v_ward, v_status
  FROM public.complaints c
  WHERE c.id = p_complaint_id
  FOR SHARE;
  v_comp_found := FOUND;

  IF NOT v_comp_found OR v_citizen_id IS NULL THEN
    RETURN jsonb_build_object('outcome', 'complaint_not_found');
  END IF;

  -- Serialize all reward ledger mutations per citizen (cap & double-award safety)
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtext('phase10_rewards_citizen:' || v_citizen_id::text)
  );

  -- Determine net reward already recorded for this complaint
  SELECT
    COALESCE(pg_catalog.sum(l.points_delta), 0)::int,
    EXISTS (
      SELECT 1
      FROM public.citizen_reward_ledger lx
      WHERE lx.complaint_id = p_complaint_id
        AND lx.event_type = 'verified_award'
    )
  INTO v_complaint_net_points, v_has_verified_award
  FROM public.citizen_reward_ledger l
  WHERE l.complaint_id = p_complaint_id
    AND l.citizen_id = v_citizen_id
    AND l.event_type IN ('verified_award', 'duplicate_reversal', 'screening_reversal', 'admin_reversal');

  -- Read Phase 9.4 duplicate status (both directions)
  SELECT
    EXISTS (
      SELECT 1 FROM public.complaint_duplicate_links dl
      WHERE (dl.complaint_id = p_complaint_id OR dl.candidate_complaint_id = p_complaint_id)
        AND dl.status = 'confirmed_duplicate'
    ),
    EXISTS (
      SELECT 1 FROM public.complaint_duplicate_links dl
      WHERE (dl.complaint_id = p_complaint_id OR dl.candidate_complaint_id = p_complaint_id)
        AND dl.status = 'suspected'
    )
  INTO v_dup_confirmed, v_dup_suspected;

  -- Read Phase 9.5 screening + Phase 9.6 latest appeal outcome
  SELECT sr.review_status, sr.admin_decision
  INTO v_sr_status, v_sr_admin_dec
  FROM public.complaint_screening_reviews sr
  WHERE sr.complaint_id = p_complaint_id
  ORDER BY sr.updated_at DESC, sr.id DESC
  LIMIT 1;

  SELECT ad.outcome
  INTO v_appeal_outcome
  FROM public.complaint_review_appeal_decisions ad
  WHERE ad.complaint_id = p_complaint_id
  ORDER BY ad.decided_at DESC, ad.id DESC
  LIMIT 1;

  v_scr_blocked := (
    v_status = 'rejected'::public.complaint_status
    OR v_sr_status = 'confirmed_suspicious'
    OR v_sr_admin_dec = 'confirmed_suspicious'
    OR v_appeal_outcome = 'upheld'
  );

  IF v_appeal_outcome = 'released' THEN
    -- Appeal released overrides screening hold unless complaint itself was rejected or confirmed suspicious later
    IF v_status <> 'rejected'::public.complaint_status
       AND COALESCE(v_sr_admin_dec, 'none') <> 'confirmed_suspicious' THEN
      v_scr_blocked := FALSE;
    END IF;
    v_scr_held := FALSE;
  ELSE
    v_scr_held := (
      NOT v_scr_blocked
      AND v_sr_status IN ('needs_review', 'priority_review', 'reverted')
      AND COALESCE(v_sr_admin_dec, 'none') NOT IN ('false_alarm', 'needs_info_resolved')
    );
  END IF;

  -- Check confirmed blocks first -> reverse if net > 0, else log no-op / block (Amendment G)
  IF v_dup_confirmed THEN
    IF v_complaint_net_points > 0 THEN
      INSERT INTO public.citizen_reward_ledger (
        citizen_id, complaint_id, event_type, points_delta, submission_ward, reason_note, created_at
      ) VALUES (
        v_citizen_id, p_complaint_id, 'duplicate_reversal', -v_complaint_net_points,
        NULLIF(v_ward, ''), 'Eligibility adjustment', v_now
      );

      INSERT INTO public.citizen_reward_evaluations (
        complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
      ) VALUES (
        p_complaint_id, v_citizen_id, p_verification_id, v_source, 'reversed', -v_complaint_net_points,
        'Reversed after Phase 9.4 confirmed_duplicate.'
      );

      PERFORM public.sync_citizen_badges_and_challenges(v_citizen_id, p_complaint_id, v_now);
      RETURN jsonb_build_object('outcome', 'reversed', 'points_delta', -v_complaint_net_points);
    ELSE
      INSERT INTO public.citizen_reward_evaluations (
        complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
      ) VALUES (
        p_complaint_id, v_citizen_id, p_verification_id, v_source,
        CASE
          WHEN v_source IN ('complaint_duplicate_links', 'complaint_screening_reviews', 'complaint_review_appeal_decisions')
            THEN 'reversal_noop'
          ELSE 'blocked_duplicate'
        END,
        0,
        'No active award to reverse; blocked by Phase 9.4 confirmed_duplicate.'
      );
      RETURN jsonb_build_object('outcome', 'blocked_duplicate');
    END IF;
  END IF;

  IF v_scr_blocked THEN
    IF v_complaint_net_points > 0 THEN
      INSERT INTO public.citizen_reward_ledger (
        citizen_id, complaint_id, event_type, points_delta, submission_ward, reason_note, created_at
      ) VALUES (
        v_citizen_id, p_complaint_id, 'screening_reversal', -v_complaint_net_points,
        NULLIF(v_ward, ''), 'Eligibility adjustment', v_now
      );

      INSERT INTO public.citizen_reward_evaluations (
        complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
      ) VALUES (
        p_complaint_id, v_citizen_id, p_verification_id, v_source, 'reversed', -v_complaint_net_points,
        'Reversed after Phase 9.5/9.6 confirmed suspicious, upheld appeal, or rejected complaint.'
      );

      PERFORM public.sync_citizen_badges_and_challenges(v_citizen_id, p_complaint_id, v_now);
      RETURN jsonb_build_object('outcome', 'reversed', 'points_delta', -v_complaint_net_points);
    ELSE
      INSERT INTO public.citizen_reward_evaluations (
        complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
      ) VALUES (
        p_complaint_id, v_citizen_id, p_verification_id, v_source,
        CASE
          WHEN v_source IN ('complaint_duplicate_links', 'complaint_screening_reviews', 'complaint_review_appeal_decisions')
            THEN 'reversal_noop'
          ELSE 'blocked_screening'
        END,
        0,
        'No active award to reverse; blocked by Phase 9.5/9.6 screening decision.'
      );
      RETURN jsonb_build_object('outcome', 'blocked_screening');
    END IF;
  END IF;

  -- Hold newly pending awards if Phase 9.4 suspected or Phase 9.5 held
  IF v_dup_suspected OR v_scr_held THEN
    INSERT INTO public.citizen_reward_evaluations (
      complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
    ) VALUES (
      p_complaint_id, v_citizen_id, p_verification_id, v_source, 'pending_flag_hold', 0,
      CASE
        WHEN v_dup_suspected AND v_scr_held THEN 'Held pending Phase 9.4 duplicate and Phase 9.5 screening reviews.'
        WHEN v_dup_suspected THEN 'Held pending Phase 9.4 suspected duplicate review.'
        ELSE 'Held pending Phase 9.5 screening review.'
      END
    );
    RETURN jsonb_build_object('outcome', 'pending_flag_hold');
  END IF;

  -- Already awarded earlier and not blocked -> idempotent noop
  IF v_has_verified_award THEN
    INSERT INTO public.citizen_reward_evaluations (
      complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
    ) VALUES (
      p_complaint_id, v_citizen_id, p_verification_id, v_source, 'already_awarded', 0,
      'Complaint verified_award already granted previously.'
    );
    RETURN jsonb_build_object('outcome', 'already_awarded');
  END IF;

  -- Check active dispute state (Amendment C)
  SELECT v.decision
  INTO v_latest_decision
  FROM public.complaint_resolution_verifications v
  WHERE v.complaint_id = p_complaint_id
  ORDER BY v.created_at DESC, v.id DESC
  LIMIT 1;

  v_is_disputed := (
    v_status <> 'resolved'::public.complaint_status
    OR v_latest_decision = 'disputed'
    OR EXISTS (
      SELECT 1
      FROM public.complaint_dispute_cases dc
      WHERE dc.complaint_id = p_complaint_id
        AND dc.dispute_state IN ('open_dispute', 'reopened', 'escalated_to_admin')
    )
  );

  IF v_is_disputed THEN
    INSERT INTO public.citizen_reward_evaluations (
      complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
    ) VALUES (
      p_complaint_id, v_citizen_id, p_verification_id, v_source, 'ineligible_disputed', 0,
      'Complaint is currently disputed or reopened.'
    );
    RETURN jsonb_build_object('outcome', 'ineligible_disputed');
  END IF;

  -- Locate latest verified verification row (must belong to complaint owner — Amendment C)
  SELECT v.id, v.citizen_id, v.created_at
  INTO v_verif_id, v_verif_citizen_id, v_verif_created_at
  FROM public.complaint_resolution_verifications v
  WHERE v.complaint_id = p_complaint_id
    AND v.decision = 'verified'
  ORDER BY v.created_at DESC, v.id DESC
  LIMIT 1;

  IF v_verif_id IS NULL THEN
    -- No citizen 'verified' row exists yet (e.g., screening cleared before verification)
    RETURN jsonb_build_object('outcome', 'no_verified_event');
  END IF;

  IF v_verif_citizen_id IS DISTINCT FROM v_citizen_id THEN
    INSERT INTO public.citizen_reward_evaluations (
      complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
    ) VALUES (
      p_complaint_id, v_citizen_id, v_verif_id, v_source, 'ineligible_not_owner', 0,
      'Verifier is not the complaint owner.'
    );
    RETURN jsonb_build_object('outcome', 'ineligible_not_owner');
  END IF;

  -- Amendment K: Check verification's created_at timestamp against first_enabled_at (NEVER processing time)
  v_verif_created_at := COALESCE(p_verification_created_at, v_verif_created_at);
  IF v_verif_created_at < v_first_enabled_at THEN
    INSERT INTO public.citizen_reward_evaluations (
      complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
    ) VALUES (
      p_complaint_id, v_citizen_id, v_verif_id, v_source, 'ineligible_pre_enable', 0,
      'Verification occurred before rewards feature was first enabled.'
    );
    RETURN jsonb_build_object('outcome', 'ineligible_pre_enable');
  END IF;

  -- Amendments F & L: Daily & weekly caps in REWARDS_TIMEZONE (positive verified_award entries only; reversals never restore caps)
  v_day_start := ((v_now AT TIME ZONE v_tz)::date)::timestamp AT TIME ZONE v_tz;
  v_week_start := (pg_catalog.date_trunc('week', v_now AT TIME ZONE v_tz))::timestamp AT TIME ZONE v_tz;

  SELECT
    COALESCE(pg_catalog.count(*)::int, 0),
    COALESCE(pg_catalog.sum(l.points_delta), 0)::int
  INTO v_daily_award_count, v_daily_points_used
  FROM public.citizen_reward_ledger l
  WHERE l.citizen_id = v_citizen_id
    AND l.event_type = 'verified_award'
    AND l.points_delta > 0
    AND l.created_at >= v_day_start;

  SELECT
    COALESCE(pg_catalog.count(*)::int, 0),
    COALESCE(pg_catalog.sum(l.points_delta), 0)::int
  INTO v_weekly_award_count, v_weekly_points_used
  FROM public.citizen_reward_ledger l
  WHERE l.citizen_id = v_citizen_id
    AND l.event_type = 'verified_award'
    AND l.points_delta > 0
    AND l.created_at >= v_week_start;

  IF v_daily_award_count >= v_daily_cnt_cap THEN
    INSERT INTO public.citizen_reward_evaluations (
      complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
    ) VALUES (
      p_complaint_id, v_citizen_id, v_verif_id, v_source, 'skipped_daily_count_cap', 0,
      'Daily award count cap reached.'
    );
    RETURN jsonb_build_object('outcome', 'skipped_daily_count_cap');
  END IF;

  IF (v_daily_points_used + v_pts) > v_daily_pts_cap THEN
    INSERT INTO public.citizen_reward_evaluations (
      complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
    ) VALUES (
      p_complaint_id, v_citizen_id, v_verif_id, v_source, 'skipped_daily_points_cap', 0,
      'Daily points cap reached.'
    );
    RETURN jsonb_build_object('outcome', 'skipped_daily_points_cap');
  END IF;

  IF v_weekly_award_count >= v_weekly_cnt_cap THEN
    INSERT INTO public.citizen_reward_evaluations (
      complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
    ) VALUES (
      p_complaint_id, v_citizen_id, v_verif_id, v_source, 'skipped_weekly_count_cap', 0,
      'Weekly award count cap reached.'
    );
    RETURN jsonb_build_object('outcome', 'skipped_weekly_count_cap');
  END IF;

  IF (v_weekly_points_used + v_pts) > v_weekly_pts_cap THEN
    INSERT INTO public.citizen_reward_evaluations (
      complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
    ) VALUES (
      p_complaint_id, v_citizen_id, v_verif_id, v_source, 'skipped_weekly_points_cap', 0,
      'Weekly points cap reached.'
    );
    RETURN jsonb_build_object('outcome', 'skipped_weekly_points_cap');
  END IF;

  -- Allocate anonymous handle & record verified_award with snapshotted submission_ward
  v_handle := public.ensure_citizen_reward_handle(v_citizen_id);

  INSERT INTO public.citizen_reward_ledger (
    citizen_id, complaint_id, verification_id, event_type,
    points_delta, submission_ward, reason_note, created_at
  ) VALUES (
    v_citizen_id, p_complaint_id, v_verif_id, 'verified_award',
    v_pts, NULLIF(v_ward, ''), 'Verified complaint resolution reward', v_now
  );

  INSERT INTO public.citizen_reward_evaluations (
    complaint_id, citizen_id, verification_id, source_table, outcome, points_delta, detail
  ) VALUES (
    p_complaint_id, v_citizen_id, v_verif_id, v_source, 'awarded', v_pts,
    'Awarded points for verified complaint resolution.'
  );

  PERFORM public.sync_citizen_badges_and_challenges(v_citizen_id, p_complaint_id, v_now);

  RETURN jsonb_build_object(
    'outcome', 'awarded',
    'points_delta', v_pts,
    'anonymous_handle', v_handle
  );
END;
$$;

ALTER FUNCTION public.process_complaint_reward_lifecycle(
  UUID, TEXT, UUID, TIMESTAMPTZ, INT, INT, INT, INT, INT, TEXT
) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.process_complaint_reward_lifecycle(
  UUID, TEXT, UUID, TIMESTAMPTZ, INT, INT, INT, INT, INT, TEXT
) FROM PUBLIC, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 11. Exception-Isolated Trigger Wrapper & Phase 8/9 Additive Triggers (Amendments A, B, I)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.safe_run_reward_trigger(
  p_complaint_id UUID,
  p_source_table TEXT,
  p_verification_id UUID DEFAULT NULL,
  p_verification_created_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_complaint_id IS NULL THEN
    RETURN;
  END IF;

  BEGIN
    PERFORM public.process_complaint_reward_lifecycle(
      p_complaint_id,
      p_source_table,
      p_verification_id,
      p_verification_created_at
    );
  EXCEPTION
    WHEN OTHERS THEN
      -- Amendment I: nested handler so even evaluation logging failure never blocks original action
      BEGIN
        INSERT INTO public.citizen_reward_evaluations (
          complaint_id, verification_id, source_table, outcome, points_delta, detail
        ) VALUES (
          p_complaint_id,
          p_verification_id,
          COALESCE(NULLIF(pg_catalog.btrim(p_source_table), ''), 'trigger'),
          'award_failed',
          0,
          pg_catalog.left(SQLSTATE || ': ' || SQLERRM, 500)
        );
      EXCEPTION
        WHEN OTHERS THEN
          NULL;
      END;
  END;
END;
$$;

ALTER FUNCTION public.safe_run_reward_trigger(UUID, TEXT, UUID, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.safe_run_reward_trigger(UUID, TEXT, UUID, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated, service_role;

-- Trigger 1: AFTER INSERT on complaint_resolution_verifications
CREATE OR REPLACE FUNCTION public.handle_phase10_verification_trigger()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM public.safe_run_reward_trigger(
    NEW.complaint_id,
    'complaint_resolution_verifications',
    NEW.id,
    NEW.created_at
  );
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.handle_phase10_verification_trigger() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.handle_phase10_verification_trigger() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_phase10_rewards_on_verification ON public.complaint_resolution_verifications;
CREATE TRIGGER trg_phase10_rewards_on_verification
  AFTER INSERT ON public.complaint_resolution_verifications
  FOR EACH ROW EXECUTE FUNCTION public.handle_phase10_verification_trigger();

-- Trigger 2: AFTER INSERT OR UPDATE OF status on complaint_duplicate_links
CREATE OR REPLACE FUNCTION public.handle_phase10_duplicate_link_trigger()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM public.safe_run_reward_trigger(NEW.complaint_id, 'complaint_duplicate_links', NULL, NULL);
  IF NEW.candidate_complaint_id IS DISTINCT FROM NEW.complaint_id THEN
    PERFORM public.safe_run_reward_trigger(NEW.candidate_complaint_id, 'complaint_duplicate_links', NULL, NULL);
  END IF;
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.handle_phase10_duplicate_link_trigger() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.handle_phase10_duplicate_link_trigger() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_phase10_rewards_on_duplicate_link ON public.complaint_duplicate_links;
CREATE TRIGGER trg_phase10_rewards_on_duplicate_link
  AFTER INSERT OR UPDATE OF status ON public.complaint_duplicate_links
  FOR EACH ROW EXECUTE FUNCTION public.handle_phase10_duplicate_link_trigger();

-- Trigger 3: AFTER INSERT OR UPDATE OF review_status, admin_decision on complaint_screening_reviews
CREATE OR REPLACE FUNCTION public.handle_phase10_screening_review_trigger()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM public.safe_run_reward_trigger(NEW.complaint_id, 'complaint_screening_reviews', NULL, NULL);
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.handle_phase10_screening_review_trigger() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.handle_phase10_screening_review_trigger() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_phase10_rewards_on_screening_review ON public.complaint_screening_reviews;
CREATE TRIGGER trg_phase10_rewards_on_screening_review
  AFTER INSERT OR UPDATE OF review_status, admin_decision ON public.complaint_screening_reviews
  FOR EACH ROW EXECUTE FUNCTION public.handle_phase10_screening_review_trigger();

-- Trigger 4: AFTER INSERT on complaint_review_appeal_decisions
CREATE OR REPLACE FUNCTION public.handle_phase10_appeal_decision_trigger()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM public.safe_run_reward_trigger(NEW.complaint_id, 'complaint_review_appeal_decisions', NULL, NULL);
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.handle_phase10_appeal_decision_trigger() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.handle_phase10_appeal_decision_trigger() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_phase10_rewards_on_appeal_decision ON public.complaint_review_appeal_decisions;
CREATE TRIGGER trg_phase10_rewards_on_appeal_decision
  AFTER INSERT ON public.complaint_review_appeal_decisions
  FOR EACH ROW EXECUTE FUNCTION public.handle_phase10_appeal_decision_trigger();

-- -----------------------------------------------------------------------------
-- 12. Citizen Summary & Leaderboard RPCs (Privacy + Neutrality + Suppression)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_citizen_rewards_summary(
  p_daily_max_points INT DEFAULT 150,
  p_daily_max_awards INT DEFAULT 3,
  p_weekly_max_points INT DEFAULT 500,
  p_weekly_max_awards INT DEFAULT 10,
  p_timezone TEXT DEFAULT 'Asia/Kolkata'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_tz TEXT := COALESCE(NULLIF(pg_catalog.btrim(p_timezone), ''), 'Asia/Kolkata');
  v_daily_pts_cap INT := GREATEST(1, COALESCE(p_daily_max_points, 150));
  v_daily_cnt_cap INT := GREATEST(1, COALESCE(p_daily_max_awards, 3));
  v_weekly_pts_cap INT := GREATEST(1, COALESCE(p_weekly_max_points, 500));
  v_weekly_cnt_cap INT := GREATEST(1, COALESCE(p_weekly_max_awards, 10));

  v_enabled BOOLEAN := FALSE;
  v_first_enabled_at TIMESTAMPTZ := NULL;
  v_handle TEXT := NULL;

  v_total_points INT := 0;
  v_verified_count INT := 0;
  v_day_start TIMESTAMPTZ := NULL;
  v_week_start TIMESTAMPTZ := NULL;
  v_daily_pts_used INT := 0;
  v_daily_cnt_used INT := 0;
  v_weekly_pts_used INT := 0;
  v_weekly_cnt_used INT := 0;

  v_badges JSONB := '[]'::jsonb;
  v_ledger JSONB := '[]'::jsonb;
  v_challenges JSONB := '[]'::jsonb;
BEGIN
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Authentication required.' USING ERRCODE = '42501';
  END IF;

  SELECT s.is_enabled, s.first_enabled_at
  INTO v_enabled, v_first_enabled_at
  FROM public.phase10_rewards_settings s
  WHERE s.feature_key = 'citizen_rewards';

  IF COALESCE(v_enabled, FALSE) = FALSE THEN
    RETURN jsonb_build_object(
      'feature_enabled', FALSE,
      'anonymous_handle', NULL,
      'total_points', 0,
      'verified_reports_count', 0,
      'daily_points_used', 0,
      'daily_points_limit', v_daily_pts_cap,
      'daily_awards_used', 0,
      'daily_awards_limit', v_daily_cnt_cap,
      'weekly_points_used', 0,
      'weekly_points_limit', v_weekly_pts_cap,
      'weekly_awards_used', 0,
      'weekly_awards_limit', v_weekly_cnt_cap,
      'badges', '[]'::jsonb,
      'recent_ledger', '[]'::jsonb,
      'active_challenges', '[]'::jsonb
    );
  END IF;

  v_handle := public.ensure_citizen_reward_handle(v_caller_id);

  SELECT GREATEST(0, COALESCE(pg_catalog.sum(l.points_delta), 0)::int)
  INTO v_total_points
  FROM public.citizen_reward_ledger l
  WHERE l.citizen_id = v_caller_id;

  SELECT COALESCE(pg_catalog.count(*)::int, 0)
  INTO v_verified_count
  FROM (
    SELECT l.complaint_id
    FROM public.citizen_reward_ledger l
    WHERE l.citizen_id = v_caller_id
      AND l.complaint_id IS NOT NULL
      AND l.event_type IN ('verified_award', 'duplicate_reversal', 'screening_reversal')
    GROUP BY l.complaint_id
    HAVING COALESCE(pg_catalog.sum(l.points_delta), 0) > 0
  ) active_verified;

  v_day_start := ((v_now AT TIME ZONE v_tz)::date)::timestamp AT TIME ZONE v_tz;
  v_week_start := (pg_catalog.date_trunc('week', v_now AT TIME ZONE v_tz))::timestamp AT TIME ZONE v_tz;

  SELECT
    COALESCE(pg_catalog.count(*)::int, 0),
    COALESCE(pg_catalog.sum(l.points_delta), 0)::int
  INTO v_daily_cnt_used, v_daily_pts_used
  FROM public.citizen_reward_ledger l
  WHERE l.citizen_id = v_caller_id
    AND l.event_type = 'verified_award'
    AND l.points_delta > 0
    AND l.created_at >= v_day_start;

  SELECT
    COALESCE(pg_catalog.count(*)::int, 0),
    COALESCE(pg_catalog.sum(l.points_delta), 0)::int
  INTO v_weekly_cnt_used, v_weekly_pts_used
  FROM public.citizen_reward_ledger l
  WHERE l.citizen_id = v_caller_id
    AND l.event_type = 'verified_award'
    AND l.points_delta > 0
    AND l.created_at >= v_week_start;

  -- Earned active badges (latest event = 'granted')
  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      jsonb_build_object(
        'badge_code', b.badge_code,
        'title', b.title,
        'description', b.description,
        'badge_kind', b.badge_kind,
        'earned_at', b.earned_at
      )
      ORDER BY b.earned_at DESC, b.badge_code ASC
    ),
    '[]'::jsonb
  )
  INTO v_badges
  FROM (
    SELECT DISTINCT ON (e.badge_code)
      e.badge_code,
      d.title,
      d.description,
      d.badge_kind,
      e.event_type,
      e.created_at AS earned_at
    FROM public.citizen_badge_events e
    JOIN public.reward_badge_definitions d ON d.badge_code = e.badge_code
    WHERE e.citizen_id = v_caller_id
    ORDER BY e.badge_code, e.created_at DESC, e.id DESC
  ) b
  WHERE b.event_type = 'granted';

  -- Neutralized recent ledger (Amendment P: zero screening/duplicate/hold reasons exposed)
  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      jsonb_build_object(
        'id', r.id,
        'complaint_number', r.complaint_number,
        'points_delta', r.points_delta,
        'summary_label', r.summary_label,
        'created_at', r.created_at
      )
      ORDER BY r.created_at DESC, r.id DESC
    ),
    '[]'::jsonb
  )
  INTO v_ledger
  FROM (
    SELECT
      l.id,
      c.complaint_number,
      l.points_delta,
      CASE
        WHEN l.event_type = 'verified_award' THEN 'Verified complaint reward'
        WHEN l.event_type = 'challenge_bonus' THEN 'Community challenge bonus'
        WHEN l.event_type = 'admin_bonus' THEN 'Administrative bonus'
        ELSE 'Eligibility adjustment'
      END AS summary_label,
      l.created_at
    FROM public.citizen_reward_ledger l
    LEFT JOIN public.complaints c ON c.id = l.complaint_id
    WHERE l.citizen_id = v_caller_id
    ORDER BY l.created_at DESC, l.id DESC
    LIMIT 20
  ) r;

  -- Active community challenges with citizen's progress
  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      jsonb_build_object(
        'id', ch.id,
        'title', ch.title,
        'description', ch.description,
        'target_ward', ch.target_ward,
        'target_category', ch.target_category,
        'required_verified_reports', ch.required_verified_reports,
        'bonus_points', ch.bonus_points,
        'badge_code', ch.badge_code,
        'starts_at', ch.starts_at,
        'ends_at', ch.ends_at,
        'progress_count', ch.progress_count,
        'completed', ch.completed
      )
      ORDER BY ch.ends_at ASC, ch.id ASC
    ),
    '[]'::jsonb
  )
  INTO v_challenges
  FROM (
    SELECT
      ch.id,
      ch.title,
      ch.description,
      ch.target_ward,
      ch.target_category,
      ch.required_verified_reports,
      ch.bonus_points,
      ch.badge_code,
      ch.starts_at,
      ch.ends_at,
      (
        SELECT COALESCE(pg_catalog.count(*)::int, 0)
        FROM (
          SELECT l.complaint_id
          FROM public.citizen_reward_ledger l
          JOIN public.complaints c ON c.id = l.complaint_id
          WHERE l.citizen_id = v_caller_id
            AND l.complaint_id IS NOT NULL
            AND l.event_type IN ('verified_award', 'duplicate_reversal', 'screening_reversal')
            AND c.created_at >= ch.starts_at
            AND c.created_at <= ch.ends_at
            AND (
              ch.target_ward IS NULL
              OR pg_catalog.lower(pg_catalog.btrim(COALESCE(l.submission_ward, c.ward))) = pg_catalog.lower(pg_catalog.btrim(ch.target_ward))
            )
            AND (ch.target_category IS NULL OR c.category = ch.target_category)
          GROUP BY l.complaint_id
          HAVING COALESCE(pg_catalog.sum(l.points_delta), 0) > 0
        ) q
      ) AS progress_count,
      EXISTS (
        SELECT 1
        FROM public.citizen_reward_ledger lb
        WHERE lb.citizen_id = v_caller_id
          AND lb.challenge_id = ch.id
          AND lb.event_type = 'challenge_bonus'
      ) AS completed
    FROM public.community_challenges ch
    WHERE ch.is_active = TRUE
      AND ch.starts_at <= v_now
      AND ch.ends_at >= v_now
  ) ch;

  RETURN jsonb_build_object(
    'feature_enabled', TRUE,
    'anonymous_handle', v_handle,
    'total_points', v_total_points,
    'verified_reports_count', v_verified_count,
    'daily_points_used', v_daily_pts_used,
    'daily_points_limit', v_daily_pts_cap,
    'daily_awards_used', v_daily_cnt_used,
    'daily_awards_limit', v_daily_cnt_cap,
    'weekly_points_used', v_weekly_pts_used,
    'weekly_points_limit', v_weekly_pts_cap,
    'weekly_awards_used', v_weekly_cnt_used,
    'weekly_awards_limit', v_weekly_cnt_cap,
    'badges', v_badges,
    'recent_ledger', v_ledger,
    'active_challenges', v_challenges
  );
END;
$$;

ALTER FUNCTION public.get_citizen_rewards_summary(INT, INT, INT, INT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_citizen_rewards_summary(INT, INT, INT, INT, TEXT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_citizen_rewards_summary(INT, INT, INT, INT, TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_citizen_rewards_leaderboard(
  p_ward TEXT DEFAULT NULL,
  p_min_group_size INT DEFAULT 20,
  p_limit INT DEFAULT 25
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_enabled BOOLEAN := FALSE;
  v_clean_ward TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_ward, '')), '');
  -- Decision 3 & Amendment N: enforce hard floor 5 in SQL, default 20, one fixed window all_time
  v_min_group INT := GREATEST(5, COALESCE(p_min_group_size, 20));
  v_limit INT := LEAST(50, GREATEST(5, COALESCE(p_limit, 25)));

  v_eligible_count INT := 0;
  v_entries JSONB := '[]'::jsonb;
  v_available_wards JSONB := '[]'::jsonb;
BEGIN
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Authentication required.' USING ERRCODE = '42501';
  END IF;

  SELECT s.is_enabled
  INTO v_enabled
  FROM public.phase10_rewards_settings s
  WHERE s.feature_key = 'citizen_rewards';

  IF COALESCE(v_enabled, FALSE) = FALSE THEN
    RETURN jsonb_build_object(
      'feature_enabled', FALSE,
      'window', 'all_time',
      'scope', CASE WHEN v_clean_ward IS NULL THEN 'citywide' ELSE 'ward' END,
      'ward', v_clean_ward,
      'min_group_size', v_min_group,
      'enough_data', FALSE,
      'entries', '[]'::jsonb,
      'available_wards', '[]'::jsonb
    );
  END IF;

  -- Available wards list: ONLY wards individually meeting min_group_size (no hidden counts, no Other bucket)
  SELECT COALESCE(
    pg_catalog.jsonb_agg(w.ward_label ORDER BY w.ward_label ASC),
    '[]'::jsonb
  )
  INTO v_available_wards
  FROM (
    SELECT pg_catalog.min(wc.ward_raw) AS ward_label
    FROM (
      SELECT
        pg_catalog.lower(pg_catalog.btrim(l.submission_ward)) AS ward_key,
        pg_catalog.min(pg_catalog.btrim(l.submission_ward)) AS ward_raw,
        l.citizen_id,
        pg_catalog.sum(l.points_delta) AS ward_points
      FROM public.citizen_reward_ledger l
      WHERE NULLIF(pg_catalog.btrim(COALESCE(l.submission_ward, '')), '') IS NOT NULL
      GROUP BY pg_catalog.lower(pg_catalog.btrim(l.submission_ward)), l.citizen_id
      HAVING pg_catalog.sum(l.points_delta) > 0
    ) wc
    GROUP BY wc.ward_key
    HAVING pg_catalog.count(DISTINCT wc.citizen_id) >= v_min_group
  ) w;

  -- Compute eligible citizens for selected scope (citywide vs single ward)
  IF v_clean_ward IS NULL THEN
    SELECT COALESCE(pg_catalog.count(*)::int, 0)
    INTO v_eligible_count
    FROM (
      SELECT l.citizen_id
      FROM public.citizen_reward_ledger l
      JOIN public.citizen_reward_accounts a ON a.citizen_id = l.citizen_id
      GROUP BY l.citizen_id
      HAVING COALESCE(pg_catalog.sum(l.points_delta), 0) > 0
    ) ct;
  ELSE
    SELECT COALESCE(pg_catalog.count(*)::int, 0)
    INTO v_eligible_count
    FROM (
      SELECT l.citizen_id
      FROM public.citizen_reward_ledger l
      JOIN public.citizen_reward_accounts a ON a.citizen_id = l.citizen_id
      WHERE pg_catalog.lower(pg_catalog.btrim(COALESCE(l.submission_ward, ''))) = pg_catalog.lower(v_clean_ward)
      GROUP BY l.citizen_id
      HAVING COALESCE(pg_catalog.sum(l.points_delta), 0) > 0
    ) wt;
  END IF;

  -- Suppress leaderboard if group has fewer than v_min_group citizens (omit counts, residual, totals)
  IF v_eligible_count < v_min_group THEN
    RETURN jsonb_build_object(
      'feature_enabled', TRUE,
      'window', 'all_time',
      'scope', CASE WHEN v_clean_ward IS NULL THEN 'citywide' ELSE 'ward' END,
      'ward', v_clean_ward,
      'min_group_size', v_min_group,
      'enough_data', FALSE,
      'entries', '[]'::jsonb,
      'available_wards', v_available_wards
    );
  END IF;

  IF v_clean_ward IS NULL THEN
    SELECT COALESCE(
      pg_catalog.jsonb_agg(
        jsonb_build_object(
          'rank', r.rn,
          'anonymous_handle', r.anonymous_handle,
          'points', r.points,
          'verified_reports_count', r.verified_reports_count,
          'is_self', r.is_self
        )
        ORDER BY r.rn ASC
      ),
      '[]'::jsonb
    )
    INTO v_entries
    FROM (
      SELECT
        pg_catalog.row_number() OVER (
          ORDER BY pg_catalog.sum(l.points_delta) DESC, pg_catalog.min(l.created_at) ASC, a.anonymous_handle ASC
        )::int AS rn,
        a.anonymous_handle,
        pg_catalog.sum(l.points_delta)::int AS points,
        COALESCE(
          (
            SELECT pg_catalog.count(*)::int
            FROM (
              SELECT lx.complaint_id
              FROM public.citizen_reward_ledger lx
              WHERE lx.citizen_id = l.citizen_id
                AND lx.complaint_id IS NOT NULL
                AND lx.event_type IN ('verified_award', 'duplicate_reversal', 'screening_reversal')
              GROUP BY lx.complaint_id
              HAVING COALESCE(pg_catalog.sum(lx.points_delta), 0) > 0
            ) vc
          ),
          0
        ) AS verified_reports_count,
        (l.citizen_id = v_caller_id) AS is_self
      FROM public.citizen_reward_ledger l
      JOIN public.citizen_reward_accounts a ON a.citizen_id = l.citizen_id
      GROUP BY l.citizen_id, a.anonymous_handle
      HAVING COALESCE(pg_catalog.sum(l.points_delta), 0) > 0
      ORDER BY pg_catalog.sum(l.points_delta) DESC, pg_catalog.min(l.created_at) ASC, a.anonymous_handle ASC
      LIMIT v_limit
    ) r;
  ELSE
    SELECT COALESCE(
      pg_catalog.jsonb_agg(
        jsonb_build_object(
          'rank', r.rn,
          'anonymous_handle', r.anonymous_handle,
          'points', r.points,
          'verified_reports_count', r.verified_reports_count,
          'is_self', r.is_self
        )
        ORDER BY r.rn ASC
      ),
      '[]'::jsonb
    )
    INTO v_entries
    FROM (
      SELECT
        pg_catalog.row_number() OVER (
          ORDER BY pg_catalog.sum(l.points_delta) DESC, pg_catalog.min(l.created_at) ASC, a.anonymous_handle ASC
        )::int AS rn,
        a.anonymous_handle,
        pg_catalog.sum(l.points_delta)::int AS points,
        COALESCE(
          (
            SELECT pg_catalog.count(*)::int
            FROM (
              SELECT lx.complaint_id
              FROM public.citizen_reward_ledger lx
              WHERE lx.citizen_id = l.citizen_id
                AND lx.complaint_id IS NOT NULL
                AND lx.event_type IN ('verified_award', 'duplicate_reversal', 'screening_reversal')
                AND pg_catalog.lower(pg_catalog.btrim(COALESCE(lx.submission_ward, ''))) = pg_catalog.lower(v_clean_ward)
              GROUP BY lx.complaint_id
              HAVING COALESCE(pg_catalog.sum(lx.points_delta), 0) > 0
            ) vc
          ),
          0
        ) AS verified_reports_count,
        (l.citizen_id = v_caller_id) AS is_self
      FROM public.citizen_reward_ledger l
      JOIN public.citizen_reward_accounts a ON a.citizen_id = l.citizen_id
      WHERE pg_catalog.lower(pg_catalog.btrim(COALESCE(l.submission_ward, ''))) = pg_catalog.lower(v_clean_ward)
      GROUP BY l.citizen_id, a.anonymous_handle
      HAVING COALESCE(pg_catalog.sum(l.points_delta), 0) > 0
      ORDER BY pg_catalog.sum(l.points_delta) DESC, pg_catalog.min(l.created_at) ASC, a.anonymous_handle ASC
      LIMIT v_limit
    ) r;
  END IF;

  RETURN jsonb_build_object(
    'feature_enabled', TRUE,
    'window', 'all_time',
    'scope', CASE WHEN v_clean_ward IS NULL THEN 'citywide' ELSE 'ward' END,
    'ward', v_clean_ward,
    'min_group_size', v_min_group,
    'enough_data', TRUE,
    'entries', v_entries,
    'available_wards', v_available_wards
  );
END;
$$;

ALTER FUNCTION public.get_citizen_rewards_leaderboard(TEXT, INT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_citizen_rewards_leaderboard(TEXT, INT, INT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_citizen_rewards_leaderboard(TEXT, INT, INT) TO authenticated;

-- -----------------------------------------------------------------------------
-- 13. Admin RPCs: Feature Toggle (first_enabled_at once), Challenge Creation (atomic),
--     Manual Adjustment, and Admin Audit Feed
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_set_rewards_feature_enabled(
  p_is_enabled BOOLEAN
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID := auth.uid();
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_target BOOLEAN := COALESCE(p_is_enabled, FALSE);
  v_enabled BOOLEAN := FALSE;
  v_first_enabled_at TIMESTAMPTZ := NULL;
BEGIN
  IF v_actor_id IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;

  -- Amendment E: first_enabled_at is set ONCE on first enable and NEVER overwritten
  INSERT INTO public.phase10_rewards_settings (
    feature_key, is_enabled, first_enabled_at, updated_by, updated_at
  ) VALUES (
    'citizen_rewards',
    v_target,
    CASE WHEN v_target THEN v_now ELSE NULL END,
    v_actor_id,
    v_now
  )
  ON CONFLICT (feature_key) DO UPDATE
  SET is_enabled = EXCLUDED.is_enabled,
      first_enabled_at = CASE
        WHEN public.phase10_rewards_settings.first_enabled_at IS NOT NULL
          THEN public.phase10_rewards_settings.first_enabled_at
        WHEN EXCLUDED.is_enabled = TRUE
          THEN v_now
        ELSE NULL
      END,
      updated_by = v_actor_id,
      updated_at = v_now
  RETURNING is_enabled, first_enabled_at
  INTO v_enabled, v_first_enabled_at;

  RETURN jsonb_build_object(
    'feature_enabled', v_enabled,
    'first_enabled_at', v_first_enabled_at,
    'updated_at', v_now
  );
END;
$$;

ALTER FUNCTION public.admin_set_rewards_feature_enabled(BOOLEAN) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.admin_set_rewards_feature_enabled(BOOLEAN) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.admin_set_rewards_feature_enabled(BOOLEAN) TO authenticated;

-- Amendments D & M: Create challenge badge definition + challenge row atomically
CREATE OR REPLACE FUNCTION public.create_admin_community_challenge(
  p_title TEXT,
  p_description TEXT,
  p_badge_code TEXT,
  p_badge_title TEXT,
  p_badge_description TEXT,
  p_required_verified_reports INT,
  p_bonus_points INT,
  p_starts_at TIMESTAMPTZ,
  p_ends_at TIMESTAMPTZ,
  p_target_ward TEXT DEFAULT NULL,
  p_target_category TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID := auth.uid();
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_title TEXT := pg_catalog.btrim(COALESCE(p_title, ''));
  v_desc TEXT := pg_catalog.btrim(COALESCE(p_description, ''));
  v_badge_code TEXT := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_badge_code, '')));
  v_badge_title TEXT := pg_catalog.btrim(COALESCE(p_badge_title, ''));
  v_badge_desc TEXT := pg_catalog.btrim(COALESCE(p_badge_description, ''));
  v_ward TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_target_ward, '')), '');
  v_cat VARCHAR(50) := NULL;
  v_challenge_id UUID := NULL;
BEGIN
  IF v_actor_id IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;

  IF p_starts_at IS NULL OR p_ends_at IS NULL OR p_ends_at <= p_starts_at THEN
    RAISE EXCEPTION 'Invalid Parameter: ends_at must be strictly after starts_at.' USING ERRCODE = '22023';
  END IF;

  IF NULLIF(pg_catalog.btrim(COALESCE(p_target_category, '')), '') IS NOT NULL THEN
    v_cat := pg_catalog.lower(pg_catalog.btrim(p_target_category));
    IF v_cat NOT IN (
      'potholes',
      'garbage',
      'streetlights',
      'water_leakage',
      'drainage',
      'public_infrastructure'
    ) THEN
      RAISE EXCEPTION 'Invalid Parameter: unsupported complaint category "%".', v_cat
        USING ERRCODE = '22023';
    END IF;
  END IF;

  -- Step 1: Create challenge-scoped badge definition inside the same transaction
  INSERT INTO public.reward_badge_definitions (
    badge_code, title, description, badge_kind,
    required_verified_reports, required_points, is_active, created_at
  ) VALUES (
    v_badge_code, v_badge_title, v_badge_desc, 'challenge',
    p_required_verified_reports, NULL, TRUE, v_now
  );

  -- Step 2: Create challenge row referencing that badge_code atomically
  INSERT INTO public.community_challenges (
    title, description, target_ward, target_category,
    required_verified_reports, bonus_points, badge_code,
    starts_at, ends_at, is_active, created_by, created_at
  ) VALUES (
    v_title, v_desc, v_ward, v_cat,
    p_required_verified_reports, p_bonus_points, v_badge_code,
    p_starts_at, p_ends_at, TRUE, v_actor_id, v_now
  )
  RETURNING id INTO v_challenge_id;

  RETURN jsonb_build_object(
    'id', v_challenge_id,
    'title', v_title,
    'badge_code', v_badge_code,
    'required_verified_reports', p_required_verified_reports,
    'bonus_points', p_bonus_points,
    'target_ward', v_ward,
    'target_category', v_cat,
    'starts_at', p_starts_at,
    'ends_at', p_ends_at,
    'is_active', TRUE
  );
END;
$$;

ALTER FUNCTION public.create_admin_community_challenge(
  TEXT, TEXT, TEXT, TEXT, TEXT, INT, INT, TIMESTAMPTZ, TIMESTAMPTZ, TEXT, TEXT
) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.create_admin_community_challenge(
  TEXT, TEXT, TEXT, TEXT, TEXT, INT, INT, TIMESTAMPTZ, TIMESTAMPTZ, TEXT, TEXT
) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.create_admin_community_challenge(
  TEXT, TEXT, TEXT, TEXT, TEXT, INT, INT, TIMESTAMPTZ, TIMESTAMPTZ, TEXT, TEXT
) TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_adjust_citizen_rewards(
  p_citizen_id UUID,
  p_points_delta INT,
  p_reason TEXT,
  p_complaint_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID := auth.uid();
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_reason TEXT := pg_catalog.btrim(COALESCE(p_reason, ''));
  v_citizen_exists BOOLEAN := FALSE;
  v_handle TEXT := NULL;
  v_ward TEXT := NULL;
  v_event_type TEXT := NULL;
  v_ledger_id UUID := NULL;
  v_new_total INT := 0;
BEGIN
  IF v_actor_id IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;

  IF p_citizen_id IS NULL THEN
    RAISE EXCEPTION 'Invalid Parameter: citizen_id is required.' USING ERRCODE = '22023';
  END IF;

  IF p_points_delta IS NULL OR p_points_delta = 0 OR pg_catalog.abs(p_points_delta) > 500 THEN
    RAISE EXCEPTION 'Invalid Parameter: points_delta must be non-zero and between -500 and 500.' USING ERRCODE = '22023';
  END IF;

  IF pg_catalog.char_length(v_reason) < 5 OR pg_catalog.char_length(v_reason) > 300 THEN
    RAISE EXCEPTION 'Invalid Parameter: reason must be between 5 and 300 characters.' USING ERRCODE = '22023';
  END IF;

  SELECT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = p_citizen_id)
  INTO v_citizen_exists;

  IF NOT v_citizen_exists THEN
    RAISE EXCEPTION 'Not Found: Citizen profile does not exist.' USING ERRCODE = 'P0002';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtext('phase10_rewards_citizen:' || p_citizen_id::text)
  );

  IF p_complaint_id IS NOT NULL THEN
    SELECT NULLIF(pg_catalog.btrim(COALESCE(c.ward, '')), '')
    INTO v_ward
    FROM public.complaints c
    WHERE c.id = p_complaint_id;
  END IF;

  v_handle := public.ensure_citizen_reward_handle(p_citizen_id);
  v_event_type := CASE WHEN p_points_delta > 0 THEN 'admin_bonus' ELSE 'admin_reversal' END;

  INSERT INTO public.citizen_reward_ledger (
    citizen_id, complaint_id, event_type, points_delta,
    submission_ward, reason_note, created_by, created_at
  ) VALUES (
    p_citizen_id, p_complaint_id, v_event_type, p_points_delta,
    v_ward, 'Administrative adjustment', v_actor_id, v_now
  )
  RETURNING id INTO v_ledger_id;

  INSERT INTO public.citizen_reward_evaluations (
    complaint_id, citizen_id, source_table, outcome, points_delta, detail
  ) VALUES (
    p_complaint_id,
    p_citizen_id,
    'admin_manual',
    CASE WHEN p_points_delta > 0 THEN 'awarded' ELSE 'reversed' END,
    p_points_delta,
    v_reason
  );

  PERFORM public.sync_citizen_badges_and_challenges(p_citizen_id, p_complaint_id, v_now);

  SELECT GREATEST(0, COALESCE(pg_catalog.sum(l.points_delta), 0)::int)
  INTO v_new_total
  FROM public.citizen_reward_ledger l
  WHERE l.citizen_id = p_citizen_id;

  RETURN jsonb_build_object(
    'ledger_id', v_ledger_id,
    'citizen_id', p_citizen_id,
    'anonymous_handle', v_handle,
    'points_delta', p_points_delta,
    'new_total_points', v_new_total
  );
END;
$$;

ALTER FUNCTION public.admin_adjust_citizen_rewards(UUID, INT, TEXT, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.admin_adjust_citizen_rewards(UUID, INT, TEXT, UUID) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.admin_adjust_citizen_rewards(UUID, INT, TEXT, UUID) TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_get_citizen_rewards_audit(
  p_outcome TEXT DEFAULT NULL,
  p_limit INT DEFAULT 50,
  p_offset INT DEFAULT 0
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id UUID := auth.uid();
  v_outcome TEXT := NULLIF(pg_catalog.lower(pg_catalog.btrim(COALESCE(p_outcome, ''))), '');
  v_limit INT := LEAST(100, GREATEST(1, COALESCE(p_limit, 50)));
  v_offset INT := GREATEST(0, COALESCE(p_offset, 0));

  v_enabled BOOLEAN := FALSE;
  v_first_enabled_at TIMESTAMPTZ := NULL;
  v_updated_at TIMESTAMPTZ := NULL;

  v_total_awarded INT := 0;
  v_total_reversed INT := 0;
  v_holds_count INT := 0;
  v_cap_skips_count INT := 0;
  v_failed_count INT := 0;

  v_evaluations JSONB := '[]'::jsonb;
  v_challenges JSONB := '[]'::jsonb;
BEGIN
  IF v_actor_id IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Unauthorized: Administrator privileges required.' USING ERRCODE = '42501';
  END IF;

  SELECT s.is_enabled, s.first_enabled_at, s.updated_at
  INTO v_enabled, v_first_enabled_at, v_updated_at
  FROM public.phase10_rewards_settings s
  WHERE s.feature_key = 'citizen_rewards';

  SELECT
    COALESCE(pg_catalog.sum(l.points_delta) FILTER (WHERE l.points_delta > 0), 0)::int,
    COALESCE(pg_catalog.abs(pg_catalog.sum(l.points_delta) FILTER (WHERE l.points_delta < 0)), 0)::int
  INTO v_total_awarded, v_total_reversed
  FROM public.citizen_reward_ledger l;

  SELECT
    COALESCE(pg_catalog.count(*) FILTER (WHERE e.outcome = 'pending_flag_hold')::int, 0),
    COALESCE(pg_catalog.count(*) FILTER (WHERE e.outcome LIKE 'skipped_%_cap')::int, 0),
    COALESCE(pg_catalog.count(*) FILTER (WHERE e.outcome = 'award_failed')::int, 0)
  INTO v_holds_count, v_cap_skips_count, v_failed_count
  FROM public.citizen_reward_evaluations e;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      jsonb_build_object(
        'id', r.id,
        'complaint_id', r.complaint_id,
        'complaint_number', r.complaint_number,
        'citizen_id', r.citizen_id,
        'source_table', r.source_table,
        'outcome', r.outcome,
        'points_delta', r.points_delta,
        'detail', r.detail,
        'created_at', r.created_at
      )
      ORDER BY r.created_at DESC, r.id DESC
    ),
    '[]'::jsonb
  )
  INTO v_evaluations
  FROM (
    SELECT
      e.id, e.complaint_id, c.complaint_number, e.citizen_id,
      e.source_table, e.outcome, e.points_delta, e.detail, e.created_at
    FROM public.citizen_reward_evaluations e
    LEFT JOIN public.complaints c ON c.id = e.complaint_id
    WHERE (v_outcome IS NULL OR e.outcome = v_outcome)
    ORDER BY e.created_at DESC, e.id DESC
    LIMIT v_limit OFFSET v_offset
  ) r;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      jsonb_build_object(
        'id', ch.id,
        'title', ch.title,
        'description', ch.description,
        'target_ward', ch.target_ward,
        'target_category', ch.target_category,
        'required_verified_reports', ch.required_verified_reports,
        'bonus_points', ch.bonus_points,
        'badge_code', ch.badge_code,
        'starts_at', ch.starts_at,
        'ends_at', ch.ends_at,
        'is_active', ch.is_active,
        'created_at', ch.created_at
      )
      ORDER BY ch.created_at DESC, ch.id DESC
    ),
    '[]'::jsonb
  )
  INTO v_challenges
  FROM public.community_challenges ch;

  RETURN jsonb_build_object(
    'feature_enabled', COALESCE(v_enabled, FALSE),
    'first_enabled_at', v_first_enabled_at,
    'settings_updated_at', v_updated_at,
    'summary', jsonb_build_object(
      'total_points_awarded', v_total_awarded,
      'total_points_reversed', v_total_reversed,
      'pending_holds_logged', v_holds_count,
      'cap_skips_logged', v_cap_skips_count,
      'trigger_failures_logged', v_failed_count
    ),
    'evaluations', v_evaluations,
    'challenges', v_challenges
  );
END;
$$;

ALTER FUNCTION public.admin_get_citizen_rewards_audit(TEXT, INT, INT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.admin_get_citizen_rewards_audit(TEXT, INT, INT) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.admin_get_citizen_rewards_audit(TEXT, INT, INT) TO authenticated;
$install$;
END;
$stage$;

-- India location bounds
DO $stage$
BEGIN
  IF to_regprocedure('public.guard_complaints_india_bounds()') IS NOT NULL THEN
    RETURN;
  END IF;
  EXECUTE $install$
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM information_schema.tables
    WHERE table_schema = 'public'
      AND table_name = 'complaints'
  ) THEN
    RAISE EXCEPTION 'Precondition Failed: Table public.complaints does not exist.';
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.guard_complaints_india_bounds()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.latitude IS NOT DISTINCT FROM OLD.latitude
       AND NEW.longitude IS NOT DISTINCT FROM OLD.longitude THEN
      RETURN NEW;
    END IF;
  END IF;

  IF NEW.latitude IS NULL AND NEW.longitude IS NULL THEN
    RETURN NEW;
  END IF;

  IF NEW.latitude IS NULL OR NEW.longitude IS NULL THEN
    RAISE EXCEPTION
      'INDIA_BOUNDS_VIOLATION: Both latitude and longitude must be provided together (received lat=%, lng=%).',
      NEW.latitude,
      NEW.longitude
      USING ERRCODE = '22023';
  END IF;

  IF NEW.latitude < 6.0
     OR NEW.latitude > 37.6
     OR NEW.longitude < 68.0
     OR NEW.longitude > 97.6 THEN
    RAISE EXCEPTION
      'INDIA_BOUNDS_VIOLATION: Coordinates (lat=%, lng=%) must lie within India (latitude 6.0..37.6, longitude 68.0..97.6).',
      NEW.latitude,
      NEW.longitude
      USING ERRCODE = '22023';
  END IF;

  RETURN NEW;
END;
$$;

ALTER FUNCTION public.guard_complaints_india_bounds() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_complaints_india_bounds() FROM PUBLIC, anon, authenticated;

COMMENT ON FUNCTION public.guard_complaints_india_bounds() IS
  'Rejects new or modified complaint coordinates outside the India bounding box (lat 6.0..37.6, lng 68.0..97.6) while allowing both-NULL coordinates and leaving untouched legacy rows intact.';

DROP TRIGGER IF EXISTS trg_guard_complaints_india_bounds ON public.complaints;
CREATE TRIGGER trg_guard_complaints_india_bounds
  BEFORE INSERT OR UPDATE OF latitude, longitude ON public.complaints
  FOR EACH ROW EXECUTE FUNCTION public.guard_complaints_india_bounds();

-- Post-Migration Verification Assertions
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_trigger t
    JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relname = 'complaints'
      AND t.tgname = 'trg_guard_complaints_india_bounds'
      AND NOT t.tgisinternal
  ) THEN
    RAISE EXCEPTION 'Verification Failed: Trigger trg_guard_complaints_india_bounds was not created on public.complaints.';
  END IF;
END $$;
$install$;
END;
$stage$;

-- Optimized complaint reads and closure counts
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
