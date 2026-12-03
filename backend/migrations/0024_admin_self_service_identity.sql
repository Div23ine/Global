-- 0024_admin_self_service_identity.sql
-- Admin self-service name and email changes with permanent email reservations.
BEGIN;

CREATE TABLE IF NOT EXISTS public.auth_email_reservations (
  email_normalized text PRIMARY KEY,
  owner_user_id uuid NOT NULL,
  status text NOT NULL CHECK (status IN ('active', 'pending')),
  expires_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  activated_at timestamptz,
  CONSTRAINT auth_email_reservations_normalized_check
    CHECK (email_normalized = lower(trim(email_normalized)) AND email_normalized <> '')
);

-- Every existing Auth address is reserved for its current identity. Historical
-- addresses are added by the trigger whenever an email change is confirmed.
INSERT INTO public.auth_email_reservations
  (email_normalized, owner_user_id, status, expires_at, activated_at)
SELECT lower(trim(u.email)), u.id, 'active', NULL, now()
  FROM auth.users AS u
 WHERE u.email IS NOT NULL AND trim(u.email) <> '' AND u.email_confirmed_at IS NOT NULL
ON CONFLICT (email_normalized) DO NOTHING;

ALTER TABLE public.auth_email_reservations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.auth_email_reservations FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.auth_email_reservations TO service_role;

CREATE OR REPLACE FUNCTION public.guard_and_reserve_auth_email()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_email text;
  v_old_email text;
  v_owner uuid;
  v_status text;
  v_expiry timestamptz;
BEGIN
  v_email := lower(trim(COALESCE(NEW.email, '')));
  IF v_email = '' THEN
    RAISE EXCEPTION 'AUTH_EMAIL_REQUIRED';
  END IF;

  IF TG_OP = 'UPDATE' THEN
    v_old_email := lower(trim(COALESCE(OLD.email, '')));
    IF v_old_email = v_email THEN
      -- A newly verified signup needs its email reserved now, not while it
      -- is still unverified. This also repairs any missing current reservation.
      IF NEW.email_confirmed_at IS NOT NULL THEN
        SELECT owner_user_id, status, expires_at
          INTO v_owner, v_status, v_expiry
          FROM public.auth_email_reservations
         WHERE email_normalized = v_email
         FOR UPDATE;
        IF FOUND AND v_owner <> NEW.id
           AND (v_status = 'active' OR (v_status = 'pending' AND v_expiry > now())) THEN
          RAISE EXCEPTION 'AUTH_EMAIL_RESERVED';
        END IF;
        INSERT INTO public.auth_email_reservations
          (email_normalized, owner_user_id, status, expires_at, activated_at)
        VALUES (v_email, NEW.id, 'active', NULL, now())
        ON CONFLICT (email_normalized) DO UPDATE
          SET owner_user_id = EXCLUDED.owner_user_id,
              status = 'active',
              expires_at = NULL,
              activated_at = now()
          WHERE public.auth_email_reservations.owner_user_id = EXCLUDED.owner_user_id
             OR (public.auth_email_reservations.status = 'pending'
                 AND public.auth_email_reservations.expires_at <= now());
        SELECT owner_user_id INTO v_owner
          FROM public.auth_email_reservations
         WHERE email_normalized = v_email;
        IF v_owner IS DISTINCT FROM NEW.id THEN
          RAISE EXCEPTION 'AUTH_EMAIL_RESERVED';
        END IF;
      END IF;
      RETURN NEW;
    END IF;

    -- The previous verified address remains permanently owned by this identity.
    IF OLD.email_confirmed_at IS NOT NULL AND v_old_email <> '' THEN
      INSERT INTO public.auth_email_reservations
        (email_normalized, owner_user_id, status, expires_at, activated_at)
      VALUES (v_old_email, OLD.id, 'active', NULL, now())
      ON CONFLICT (email_normalized) DO NOTHING;
      SELECT owner_user_id INTO v_owner
        FROM public.auth_email_reservations
       WHERE email_normalized = v_old_email;
      IF v_owner IS DISTINCT FROM OLD.id THEN
        RAISE EXCEPTION 'AUTH_OLD_EMAIL_RESERVATION_CONFLICT';
      END IF;
    END IF;
  END IF;

  SELECT owner_user_id, status, expires_at
    INTO v_owner, v_status, v_expiry
    FROM public.auth_email_reservations
   WHERE email_normalized = v_email
   FOR UPDATE;

  IF FOUND AND v_owner <> NEW.id
     AND (v_status = 'active' OR (v_status = 'pending' AND v_expiry > now())) THEN
    RAISE EXCEPTION 'AUTH_EMAIL_RESERVED';
  END IF;

  -- Do not permanently reserve an address merely because somebody started
  -- an unverified signup. A live reservation by another identity is still
  -- rejected above, including a pending administrator email change.
  IF NEW.email_confirmed_at IS NULL THEN
    RETURN NEW;
  END IF;

  INSERT INTO public.auth_email_reservations
    (email_normalized, owner_user_id, status, expires_at, activated_at)
  VALUES (v_email, NEW.id, 'active', NULL, now())
  ON CONFLICT (email_normalized) DO UPDATE
    SET owner_user_id = EXCLUDED.owner_user_id,
        status = 'active',
        expires_at = NULL,
        activated_at = now()
    WHERE public.auth_email_reservations.owner_user_id = EXCLUDED.owner_user_id
       OR (public.auth_email_reservations.status = 'pending'
           AND public.auth_email_reservations.expires_at <= now());

  SELECT owner_user_id INTO v_owner
    FROM public.auth_email_reservations
   WHERE email_normalized = v_email;
  IF v_owner IS DISTINCT FROM NEW.id THEN
    RAISE EXCEPTION 'AUTH_EMAIL_RESERVED';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS auth_users_email_reservation_guard ON auth.users;
CREATE TRIGGER auth_users_email_reservation_guard
BEFORE INSERT OR UPDATE ON auth.users
FOR EACH ROW EXECUTE FUNCTION public.guard_and_reserve_auth_email();

CREATE OR REPLACE FUNCTION public.sync_profile_email_after_auth_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $
DECLARE
  v_profile_id text;
BEGIN
  IF lower(COALESCE(OLD.email, '')) IS DISTINCT FROM lower(COALESCE(NEW.email, '')) THEN
    UPDATE public.profiles
       SET email = lower(trim(NEW.email)),
           updated_at = now()
     WHERE supabase_user_id = NEW.id
     RETURNING id INTO v_profile_id;

    -- Only administrator email changes are added to the admin audit trail.
    IF v_profile_id IS NOT NULL
       AND EXISTS (SELECT 1 FROM public.admin_users WHERE profile_id = v_profile_id) THEN
      INSERT INTO public.audit_logs
        (actor_id, actor_role, action, target_type, target_id, detail, result)
      VALUES
        (v_profile_id, 'administrator', 'admin.own_email_change_completed',
         'admin_profile', v_profile_id,
         jsonb_build_object('previousEmail', lower(OLD.email), 'newEmail', lower(NEW.email)),
         'allowed');
    END IF;
  END IF;
  RETURN NEW;
END;
$;

DROP TRIGGER IF EXISTS auth_users_sync_profile_email ON auth.users;
CREATE TRIGGER auth_users_sync_profile_email
AFTER UPDATE OF email ON auth.users
FOR EACH ROW EXECUTE FUNCTION public.sync_profile_email_after_auth_change();

CREATE OR REPLACE FUNCTION public.reserve_admin_email_change(
  p_user_id uuid,
  p_email text
) RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_email text := lower(trim(COALESCE(p_email, '')));
  v_current_email text;
  v_owner uuid;
  v_status text;
  v_expiry timestamptz;
BEGIN
  IF v_email = '' OR v_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' THEN
    RAISE EXCEPTION 'INVALID_EMAIL';
  END IF;

  SELECT lower(trim(email)) INTO v_current_email
    FROM auth.users WHERE id = p_user_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'AUTH_USER_NOT_FOUND'; END IF;
  IF v_current_email = v_email THEN RAISE EXCEPTION 'EMAIL_UNCHANGED'; END IF;

  IF EXISTS (
    SELECT 1 FROM auth.users
     WHERE lower(trim(email)) = v_email AND id <> p_user_id
  ) THEN
    RAISE EXCEPTION 'EMAIL_ALREADY_IN_USE';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.profiles
     WHERE lower(trim(email)) = v_email
       AND supabase_user_id IS DISTINCT FROM p_user_id
  ) THEN
    RAISE EXCEPTION 'EMAIL_ALREADY_IN_USE';
  END IF;

  SELECT owner_user_id, status, expires_at
    INTO v_owner, v_status, v_expiry
    FROM public.auth_email_reservations
   WHERE email_normalized = v_email
   FOR UPDATE;

  IF FOUND AND v_owner <> p_user_id
     AND (v_status = 'active' OR (v_status = 'pending' AND v_expiry > now())) THEN
    RAISE EXCEPTION 'EMAIL_RESERVED';
  END IF;

  INSERT INTO public.auth_email_reservations
    (email_normalized, owner_user_id, status, expires_at)
  VALUES (v_email, p_user_id, 'pending', now() + interval '30 minutes')
  ON CONFLICT (email_normalized) DO UPDATE
    SET owner_user_id = EXCLUDED.owner_user_id,
        status = 'pending',
        expires_at = EXCLUDED.expires_at,
        activated_at = NULL
    WHERE public.auth_email_reservations.owner_user_id = EXCLUDED.owner_user_id
       OR (public.auth_email_reservations.status = 'pending'
           AND public.auth_email_reservations.expires_at <= now());

  SELECT owner_user_id INTO v_owner
    FROM public.auth_email_reservations
   WHERE email_normalized = v_email;
  IF v_owner IS DISTINCT FROM p_user_id THEN
    RAISE EXCEPTION 'EMAIL_RESERVED';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.reserve_admin_email_change(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_admin_email_change(uuid, text) TO service_role;

CREATE OR REPLACE FUNCTION public.update_admin_own_profile(
  p_user_id uuid,
  p_first_name text,
  p_last_name text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_profile_id text;
  v_full_name text;
  v_profile public.profiles%ROWTYPE;
BEGIN
  IF length(trim(COALESCE(p_first_name, ''))) < 1 OR length(trim(p_first_name)) > 80
     OR length(trim(COALESCE(p_last_name, ''))) < 1 OR length(trim(p_last_name)) > 80 THEN
    RAISE EXCEPTION 'INVALID_NAME';
  END IF;

  SELECT id INTO v_profile_id
    FROM public.profiles WHERE supabase_user_id = p_user_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'PROFILE_NOT_FOUND'; END IF;

  IF NOT EXISTS (SELECT 1 FROM public.admin_users WHERE profile_id = v_profile_id) THEN
    RAISE EXCEPTION 'ADMIN_REQUIRED';
  END IF;

  v_full_name := trim(trim(p_first_name) || ' ' || trim(p_last_name));

  UPDATE public.profiles
     SET first_name = trim(p_first_name),
         last_name = trim(p_last_name),
         full_name = v_full_name,
         updated_at = now()
   WHERE id = v_profile_id
   RETURNING * INTO v_profile;

  UPDATE public.admin_users
     SET display_name = v_full_name
   WHERE profile_id = v_profile_id;

  UPDATE auth.users
     SET raw_user_meta_data = COALESCE(raw_user_meta_data, '{}'::jsonb)
       || jsonb_build_object(
            'first_name', trim(p_first_name),
            'last_name', trim(p_last_name),
            'full_name', v_full_name
          ),
         updated_at = now()
   WHERE id = p_user_id;

  RETURN jsonb_build_object(
    'firstName', v_profile.first_name,
    'lastName', v_profile.last_name,
    'fullName', v_profile.full_name,
    'email', v_profile.email
  );
END;
$$;

REVOKE ALL ON FUNCTION public.update_admin_own_profile(uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.update_admin_own_profile(uuid, text, text) TO service_role;

COMMIT;
