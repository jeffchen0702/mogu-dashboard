-- 斗篷不參加優惠（2026-12-24 Chen 決定）：魔法圍巾品項下花色「斗篷」排除飛行帽折100與95折
-- 95 折折後金額改無條件捨去（不進位，2026-12-17）
-- ---------- 優惠（自動配對，只折配對商品，退貨重算） ----------
-- 1. 親子裝95折：選物 MIMIRO親子裝、MIMIRO披風+圍巾親子裝，寵物＋主人各一件，不同色也算，兩組分開配
-- 2. 帽子＋領巾95折：漁夫帽/棒球帽 ＋ 小花領圍兜/翻翻三角巾，各一件不限花色（市集、IG 都適用）
-- 3. 飛行帽加購圍巾折100：通路市集，飛行帽＋魔法圍巾各一件不限花色，每組折 100（折在圍巾上）
-- 4. 飛行帽＋魔法圍巾95折：通路 IG私訊訂購，同花色各一件
-- 配對數 = 兩邊件數較少者，價格高者先配；95 折折後金額無條件捨去到元（不進位）
create or replace function public.parent_child_side(p_category text, p_pattern text, p_size text)
returns text language sql immutable as $$
  select case
    when p_category <> '選物' then null
    when p_pattern = 'MIMIRO親子裝' and p_size like '主人%' then 'owner'
    when p_pattern = 'MIMIRO親子裝' and p_size like '寵物%' then 'pet'
    when p_pattern = 'MIMIRO披風+圍巾親子裝' and p_size like '%披風%' then 'pet'
    when p_pattern = 'MIMIRO披風+圍巾親子裝' and p_size like '%圍巾%' then 'owner'
    else null end
$$;

-- 依兩邊旗標配對，回傳每列配對件數（價格高者先配）
create or replace function public.promo_paired(p_prices numeric[], p_qtys integer[],
                                                p_is_a boolean[], p_is_b boolean[])
returns integer[] language plpgsql immutable as $$
declare
  n integer := coalesce(array_length(p_qtys, 1), 0);
  paired integer[] := array_fill(0, array[greatest(coalesce(array_length(p_qtys, 1), 0), 1)]);
  pairs integer; remaining integer; side integer; idx integer; take integer;
begin
  if n = 0 then return '{}'::integer[]; end if;
  pairs := least(
    coalesce((select sum(p_qtys[k]) from generate_series(1, n) k where p_is_a[k]), 0),
    coalesce((select sum(p_qtys[k]) from generate_series(1, n) k where p_is_b[k]), 0));
  if pairs = 0 then return paired; end if;
  for side in 1 .. 2 loop
    remaining := pairs;
    for idx in
      select k from generate_series(1, n) k
       where (side = 1 and p_is_a[k]) or (side = 2 and p_is_b[k])
       order by p_prices[k] desc, k
    loop
      take := least(p_qtys[idx], remaining);
      paired[idx] := take;
      remaining := remaining - take;
      exit when remaining = 0;
    end loop;
  end loop;
  return paired;
end $$;

-- 把折扣依配對金額比例分攤到各列（最大餘數法，合計精確）
create or replace function public.promo_allocate(p_prices numeric[], p_paired integer[],
                                                  p_discount numeric)
returns numeric[] language plpgsql immutable as $$
declare
  n integer := coalesce(array_length(p_paired, 1), 0);
  alloc numeric[] := array_fill(0::numeric, array[greatest(coalesce(array_length(p_paired, 1), 0), 1)]);
  frac numeric[] := array_fill(0::numeric, array[greatest(coalesce(array_length(p_paired, 1), 0), 1)]);
  paired_subtotal numeric := 0; remain integer; i integer; idx integer; raw numeric;
begin
  if n = 0 then return '{}'::numeric[]; end if;
  for i in 1 .. n loop paired_subtotal := paired_subtotal + p_prices[i] * p_paired[i]; end loop;
  if p_discount <= 0 or paired_subtotal <= 0 then return alloc; end if;
  remain := p_discount::integer;
  for i in 1 .. n loop
    if p_paired[i] > 0 then
      raw := p_discount * p_prices[i] * p_paired[i] / paired_subtotal;
      alloc[i] := floor(raw);
      frac[i] := raw - floor(raw);
      remain := remain - alloc[i]::integer;
    end if;
  end loop;
  for idx in
    select k from generate_series(1, n) k
     where p_paired[k] > 0
     order by frac[k] desc, k
     limit greatest(remain, 0)
  loop
    alloc[idx] := alloc[idx] + 1;
  end loop;
  return alloc;
end $$;

-- p_items: [{category,pattern,size,price,qty}, ...]
-- 回傳 {discount, alloc:[每列分攤], detail:[{name,discount}]}
create or replace function public.promo_calc(p_items jsonb, p_channel text)
returns jsonb language plpgsql immutable as $$
declare
  n integer := jsonb_array_length(coalesce(p_items, '[]'::jsonb));
  cats text[]; pats text[]; sizes text[]; prices numeric[]; qtys integer[];
  is_a boolean[]; is_b boolean[]; paired integer[]; part numeric[];
  alloc numeric[]; detail jsonb := '[]'::jsonb;
  d_parent numeric := 0; d_hatbib numeric := 0; d_flight100 numeric := 0; d_flight95 numeric := 0;
  pat text; sub numeric; disc numeric; i integer; pairs integer;
begin
  if n = 0 then
    return jsonb_build_object('discount', 0, 'alloc', '[]'::jsonb, 'detail', '[]'::jsonb);
  end if;
  select array_agg(x ->> 'category' order by ord),
         array_agg(x ->> 'pattern' order by ord),
         array_agg(x ->> 'size' order by ord),
         array_agg((x ->> 'price')::numeric order by ord),
         array_agg((x ->> 'qty')::integer order by ord)
    into cats, pats, sizes, prices, qtys
    from jsonb_array_elements(p_items) with ordinality as u(x, ord);
  alloc := array_fill(0::numeric, array[n]);

  -- 1. 親子裝95折（兩組分開配）
  foreach pat in array array['MIMIRO親子裝', 'MIMIRO披風+圍巾親子裝'] loop
    select array_agg(coalesce(pats[k] = pat and public.parent_child_side(cats[k], pats[k], sizes[k]) = 'pet', false) order by k),
           array_agg(coalesce(pats[k] = pat and public.parent_child_side(cats[k], pats[k], sizes[k]) = 'owner', false) order by k)
      into is_a, is_b from generate_series(1, n) k;
    paired := public.promo_paired(prices, qtys, is_a, is_b);
    sub := 0; for i in 1 .. n loop sub := sub + prices[i] * paired[i]; end loop;
    disc := sub - floor(sub * 0.95);
    if disc > 0 then
      part := public.promo_allocate(prices, paired, disc);
      for i in 1 .. n loop alloc[i] := alloc[i] + part[i]; end loop;
      d_parent := d_parent + disc;
    end if;
  end loop;

  -- 2. 帽子＋領巾95折
  select array_agg(cats[k] in ('漁夫帽', '棒球帽') order by k),
         array_agg(cats[k] in ('小花領圍兜', '翻翻三角巾') order by k)
    into is_a, is_b from generate_series(1, n) k;
  paired := public.promo_paired(prices, qtys, is_a, is_b);
  sub := 0; for i in 1 .. n loop sub := sub + prices[i] * paired[i]; end loop;
  disc := sub - floor(sub * 0.95);
  if disc > 0 then
    part := public.promo_allocate(prices, paired, disc);
    for i in 1 .. n loop alloc[i] := alloc[i] + part[i]; end loop;
    d_hatbib := disc;
  end if;

  if coalesce(p_channel, '市集') = '市集' then
    -- 3. 飛行帽加購圍巾折100（折在圍巾列）
    select array_agg(cats[k] = '飛行帽' order by k),
           array_agg(cats[k] = '魔法圍巾' and pats[k] <> '斗篷' order by k)
      into is_a, is_b from generate_series(1, n) k;
    paired := public.promo_paired(prices, qtys, is_a, is_b);
    pairs := 0; for i in 1 .. n loop if is_a[i] then pairs := pairs + paired[i]; end if; end loop;
    disc := 100 * pairs;
    if disc > 0 then
      for i in 1 .. n loop if is_a[i] then paired[i] := 0; end if; end loop;
      part := public.promo_allocate(prices, paired, disc);
      for i in 1 .. n loop alloc[i] := alloc[i] + part[i]; end loop;
      d_flight100 := disc;
    end if;
  else
    -- 4. 線上飛行帽＋魔法圍巾95折（同花色分開配）
    for pat in
      select distinct pats[k] from generate_series(1, n) k
       where cats[k] in ('飛行帽', '魔法圍巾')
    loop
      select array_agg(coalesce(cats[k] = '飛行帽' and pats[k] = pat, false) order by k),
             array_agg(coalesce(cats[k] = '魔法圍巾' and pats[k] = pat and pats[k] <> '斗篷', false) order by k)
        into is_a, is_b from generate_series(1, n) k;
      paired := public.promo_paired(prices, qtys, is_a, is_b);
      sub := 0; for i in 1 .. n loop sub := sub + prices[i] * paired[i]; end loop;
      disc := sub - floor(sub * 0.95);
      if disc > 0 then
        part := public.promo_allocate(prices, paired, disc);
        for i in 1 .. n loop alloc[i] := alloc[i] + part[i]; end loop;
        d_flight95 := d_flight95 + disc;
      end if;
    end loop;
  end if;

  if d_parent > 0 then
    detail := detail || jsonb_build_object('name', '親子裝95折', 'discount', d_parent); end if;
  if d_hatbib > 0 then
    detail := detail || jsonb_build_object('name', '帽子＋領巾95折', 'discount', d_hatbib); end if;
  if d_flight100 > 0 then
    detail := detail || jsonb_build_object('name', '飛行帽加購圍巾折100', 'discount', d_flight100); end if;
  if d_flight95 > 0 then
    detail := detail || jsonb_build_object('name', '飛行帽＋魔法圍巾95折', 'discount', d_flight95); end if;

  return jsonb_build_object(
    'discount', d_parent + d_hatbib + d_flight100 + d_flight95,
    'alloc', to_jsonb(alloc), 'detail', detail);
end $$;

