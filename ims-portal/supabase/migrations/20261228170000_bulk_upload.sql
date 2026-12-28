-- Bulk upload. Safe to run again.
-- Every row goes through the same checks as the screens. If any row fails, or save is false, nothing is kept.
create or replace function public.ims_bulk(jobs jsonb, save boolean default false) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare x jsonb; r jsonb; n int := 0; errs jsonb := '[]';
begin
  perform ims.need(ims.who() is not null, 'Your access is not set up or was switched off. Ask the admin.');
  perform ims.need(jsonb_typeof(jobs) = 'array' and jsonb_array_length(jobs) between 1 and 500, 'Upload 1 to 500 entries at a time.');
  begin
    for x in select value from jsonb_array_elements(jobs) loop
      begin
        perform ims.need(x ->> 'a' in ('request', 'master', 'adjust', 'user', 'send', 'assign', 'counted'), 'This cannot be uploaded in bulk.');
        r := public.ims_do(x ->> 'a', x -> 'p');
      exception when others then
        errs := errs || jsonb_build_object('i', n, 'msg', sqlerrm);
      end;
      n := n + 1;
    end loop;
    if save is not true or jsonb_array_length(errs) > 0 then raise exception 'undo' using errcode = 'IM001'; end if;
  exception when sqlstate 'IM001' then null;
  end;
  return jsonb_build_object('count', n, 'errors', errs, 'saved', save is true and jsonb_array_length(errs) = 0);
end $$;
revoke all on function public.ims_bulk(jsonb, boolean) from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then revoke all on function public.ims_bulk(jsonb, boolean) from anon; end if;
end $$;
grant execute on function public.ims_bulk(jsonb, boolean) to authenticated;
notify pgrst, 'reload schema';
