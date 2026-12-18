-- 花色顯示順序（2026-12-18）
create table if not exists public.pattern_order (
  category   text not null,
  pattern    text not null,
  sort_order integer not null default 0,
  primary key (category, pattern)
);

alter table public.pattern_order enable row level security;
drop policy if exists pattern_order_select on public.pattern_order;
create policy pattern_order_select on public.pattern_order for select to authenticated using (public.is_staff());
grant select on public.pattern_order to authenticated;

create or replace function public.set_pattern_order(payload jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare i integer := 0; pat text;
begin
  perform public.require_staff();
  for pat in select * from jsonb_array_elements_text(payload -> 'patterns') loop
    i := i + 1;
    insert into public.pattern_order (category, pattern, sort_order)
    values (payload ->> 'category', pat, i)
    on conflict (category, pattern) do update set sort_order = excluded.sort_order;
  end loop;
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.set_pattern_order(jsonb) from public, anon;
grant execute on function public.set_pattern_order(jsonb) to authenticated;
