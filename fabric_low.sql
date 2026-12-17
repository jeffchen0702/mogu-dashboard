-- 布料不足需確認小字提醒（2026-12-18）
alter table public.preorder_limits
  add column if not exists fabric_low boolean not null default false;

create or replace function public.set_preorder_limit(payload jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare sizes text[];
begin
  perform public.require_staff();
  if payload -> 'allowedSizes' is not null
     and jsonb_typeof(payload -> 'allowedSizes') = 'array' then
    select array_agg(x) into sizes
      from jsonb_array_elements_text(payload -> 'allowedSizes') x;
  end if;
  insert into public.preorder_limits (category, pattern, limit_qty, allowed_sizes, fabric_low, updated_at)
  values (payload ->> 'category', payload ->> 'pattern',
          nullif(payload ->> 'limitQty', '')::integer, sizes,
          coalesce((payload ->> 'fabricLow')::boolean, false), now())
  on conflict (category, pattern) do update
    set limit_qty = excluded.limit_qty, allowed_sizes = excluded.allowed_sizes,
        fabric_low = excluded.fabric_low, updated_at = now();
  return jsonb_build_object('ok', true);
end $$;

