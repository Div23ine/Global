-- 0025_harden_admin_email_reservations.sql
-- Preserve permanent ownership when an admin returns to a historical address,
-- and prevent direct RPC execution of trigger-only SECURITY DEFINER functions.
BEGIN;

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
  ) OR EXISTS (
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
  VALUES (v_email, p_user_id, 'pending', now() + interval '24 hours')
  ON CONFLICT (email_normalized) DO UPDATE
    SET owner_user_id = EXCLUDED.owner_user_id,
        status = CASE
          WHEN public.auth_email_reservations.status = 'active' THEN 'active'
          ELSE 'pending'
        END,
        expires_at = CASE
          WHEN public.auth_email_reservations.status = 'active' THEN NULL
          ELSE EXCLUDED.expires_at
        END,
        activated_at = CASE
          WHEN public.auth_email_reservations.status = 'active'
            THEN COALESCE(public.auth_email_reservations.activated_at, now())
          ELSE NULL
        END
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

REVOKE ALL ON FUNCTION public.guard_and_reserve_auth_email() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_profile_email_after_auth_change() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.reserve_admin_email_change(uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.update_admin_own_profile(uuid, text, text) FROM PUBLIC, anon, authenticated;

COMMIT;
