-- 0025_restrict_admin_identity_trigger_functions.sql
-- Trigger functions are invoked by PostgreSQL triggers, never by Data API RPC.
REVOKE ALL ON FUNCTION public.guard_and_reserve_auth_email() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_profile_email_after_auth_change() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.guard_and_reserve_auth_email() TO service_role;
GRANT EXECUTE ON FUNCTION public.sync_profile_email_after_auth_change() TO service_role;
