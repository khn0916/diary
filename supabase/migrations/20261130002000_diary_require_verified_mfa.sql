begin;

create or replace function yeobaek_private.require_session()
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  actor uuid := auth.uid();
  session_claim text := auth.jwt() ->> 'session_id';
begin
  if actor is null or session_claim is null or
     session_claim !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
    raise sqlstate 'PT401' using message = 'Valid session required';
  end if;
  if not exists (
    select 1 from auth.sessions s
    left join yeobaek_private.password_changes p on p.owner_id = s.user_id
    where s.id = session_claim::uuid and s.user_id = actor
      and s.created_at + interval '24 hours' > clock_timestamp()
      and (s.not_after is null or s.not_after > clock_timestamp())
      and (p.changed_at is null or s.created_at > p.changed_at)
  ) then
    raise sqlstate 'PT401' using message = 'Valid session required';
  end if;
  if (auth.jwt() ->> 'aal') is distinct from 'aal2' and exists (
    select 1 from auth.mfa_factors f
    where f.user_id = actor and f.status = 'verified' and f.factor_type = 'totp'
  ) then
    raise sqlstate 'PT403' using message = 'Second factor required', detail = 'diary_mfa_required';
  end if;
  return actor;
end
$$;
revoke all on function yeobaek_private.require_session() from public, anon, authenticated;
commit;
