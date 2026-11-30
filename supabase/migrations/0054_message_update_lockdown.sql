-- ============================================================
-- 0054_message_update_lockdown.sql
-- SECURITY FIX — close the messages direct-UPDATE hole documented as a
-- "known, accepted gap" in 0042_message_edit.sql.
--
-- messages_owner_update is USING (sender_id = auth.uid()) with no column
-- restriction, so a sender could rewrite their OWN message through the raw
-- REST API at any time:
--   * body      -> bypasses edit_message's 30-minute window, and bypasses the
--                  off-platform contact-info guard (0022/0026), which only ran
--                  on INSERT. A broker could send "hi", then PATCH the body to
--                  a phone number / email.
--   * edited_at / read_at / delivered_at / pinned_at / created_at / attachment
--     and reply columns -> forge receipts, hide the "edited" marker, re-date
--     or re-point a message.
--
-- The app itself only ever does ONE direct UPDATE on messages: the soft-delete
-- (`update({ deleted_at })`, k-messages deleteMessage). Everything else goes
-- through SECURITY DEFINER RPCs (edit_message, set_message_pin,
-- mark_conversation_seen, mark_conversation_delivered).
--
-- FIX (two parts, which 0042 notes only make sense together):
--   1. BEFORE UPDATE trigger: for a DIRECT client update (current_user is
--      authenticated/anon, i.e. not inside a SECURITY DEFINER RPC and not the
--      service role) by a non-admin, freeze every column except a one-way
--      soft-delete (deleted_at null -> timestamp). Mirrors the silent-freeze
--      style of guard_conversation_participants (0053). The function is
--      SECURITY INVOKER on purpose: current_user must reflect the caller's
--      context so the definer RPCs (which run as the function owner) pass.
--   2. Run the contact-info guard on UPDATE OF body as well as INSERT, so the
--      edit_message RPC path is vetted server-side too.
--
-- Idempotent. Apply one statement per call via the Management API.
-- ============================================================

create or replace function public.guard_message_direct_update()
returns trigger
language plpgsql
set search_path to 'public'
as $$
declare
  v_deleted timestamptz;
begin
  -- Trusted paths: SECURITY DEFINER RPCs / service role / SQL editor run as a
  -- role other than the API roles; admins may administer messages.
  if current_user not in ('authenticated', 'anon') or public.is_admin() then
    return new;
  end if;

  -- Direct client update: only a one-way soft-delete survives. Everything else
  -- is pinned to its prior value; an already-deleted message stays deleted.
  v_deleted := coalesce(old.deleted_at, new.deleted_at);
  new := old;
  new.deleted_at := v_deleted;
  return new;
end $$;

revoke all on function public.guard_message_direct_update() from public, anon;

drop trigger if exists messages_guard_direct_update on public.messages;

create trigger messages_guard_direct_update
  before update on public.messages
  for each row execute function public.guard_message_direct_update();

drop trigger if exists messages_block_contact_info on public.messages;

create trigger messages_block_contact_info
  before insert or update of body on public.messages
  for each row execute function public.guard_message_contact_info();
