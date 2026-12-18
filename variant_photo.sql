-- 每個尺寸/款式可有專屬照片（2026-12-18，斗篷三種花色切換照片）
alter table public.photos add column if not exists size text not null default '';
alter table public.photos drop constraint if exists photos_pkey;
alter table public.photos add primary key (category, pattern, size);
drop function if exists public.upload_photo(text, text, text);
create or replace function public.upload_photo(p_category text, p_pattern text, p_data text, p_size text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.require_owner();
  if p_data is null or p_data not like 'data:image/%' then
    raise exception '照片格式不正確';
  end if;
  if length(p_data) > 49000 then
    raise exception '照片太大，請換一張或裁切後再上傳';
  end if;
  insert into public.photos (category, pattern, size, data)
  values (p_category, p_pattern, coalesce(p_size, ''), p_data)
  on conflict (category, pattern, size) do update set data = excluded.data;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.upload_photo(text, text, text, text) from public, anon;
grant execute on function public.upload_photo(text, text, text, text) to authenticated;
