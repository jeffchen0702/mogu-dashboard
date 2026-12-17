-- 新增三種優惠（2026-12-17）：帽子＋領巾95折、市集飛行帽加購圍巾折100、線上飛行帽＋魔法圍巾同花色95折
alter table public.orders add column if not exists promo_detail jsonb not null default '[]'::jsonb;

-- ---------- 優惠（自動配對，只折配對商品，退貨重算） ----------
-- 1. 親子裝95折：選物 MIMIRO親子裝、MIMIRO披風+圍巾親子裝，寵物＋主人各一件，不同色也算，兩組分開配
-- 2. 帽子＋領巾95折：漁夫帽/棒球帽 ＋ 小花領圍兜/翻翻三角巾，各一件不限花色（市集、IG 都適用）
-- 3. 飛行帽加購圍巾折100：通路市集，飛行帽＋魔法圍巾各一件不限花色，每組折 100（折在圍巾上）
-- 4. 飛行帽＋魔法圍巾95折：通路 IG私訊訂購，同花色各一件
-- 配對數 = 兩邊件數較少者，價格高者先配；95 折折後金額四捨五入到元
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
    disc := sub - round(sub * 0.95);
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
  disc := sub - round(sub * 0.95);
  if disc > 0 then
    part := public.promo_allocate(prices, paired, disc);
    for i in 1 .. n loop alloc[i] := alloc[i] + part[i]; end loop;
    d_hatbib := disc;
  end if;

  if coalesce(p_channel, '市集') = '市集' then
    -- 3. 飛行帽加購圍巾折100（折在圍巾列）
    select array_agg(cats[k] = '飛行帽' order by k),
           array_agg(cats[k] = '魔法圍巾' order by k)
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
             array_agg(coalesce(cats[k] = '魔法圍巾' and pats[k] = pat, false) order by k)
        into is_a, is_b from generate_series(1, n) k;
      paired := public.promo_paired(prices, qtys, is_a, is_b);
      sub := 0; for i in 1 .. n loop sub := sub + prices[i] * paired[i]; end loop;
      disc := sub - round(sub * 0.95);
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

-- ---------- 結帳 ----------
-- payload: {lines:[{productId,fulfillment,qty}], channel, payment, deliveryMethod,
--           discount, customerName, customerPhone, customerAddress, customerNote, note}
create or replace function public.checkout(payload jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  me        public.staff := public.require_staff();
  lines     jsonb := coalesce(payload -> 'lines', '[]'::jsonb);
  line      jsonb;
  prod      public.products;
  subtotal  numeric := 0;
  discount  numeric;
  promo     numeric := 0;
  manual_discount numeric := 0;
  promo_items jsonb := '[]'::jsonb;
  promo_result jsonb;
  promo_alloc numeric[] := '{}';
  goods     numeric;
  delivery  text;
  shipping  numeric;
  new_order bigint;
  amounts   numeric[] := '{}';
  alloc     numeric[] := '{}';
  raw       numeric;
  remain    integer;
  idx       integer;
  i         integer;
  after_stock integer;
  qno       integer;
  queue_nos integer[] := '{}';
  new_item  bigint;
begin
  if jsonb_array_length(lines) = 0 then raise exception '購物車是空的'; end if;

  -- 鎖住所有涉及商品（依 id 排序避免死結），同時驗證現貨庫存：任一不足整筆拒絕
  perform 1 from public.products
   where id in (select (l ->> 'productId')::bigint from jsonb_array_elements(lines) l)
   order by id for update;

  for line in select * from jsonb_array_elements(lines) loop
    select * into prod from public.products where id = (line ->> 'productId')::bigint;
    if not found then raise exception '商品不存在：%', line ->> 'productId'; end if;
    subtotal := subtotal + prod.price * (line ->> 'qty')::integer;
    amounts := amounts || (prod.price * (line ->> 'qty')::integer);
    promo_items := promo_items || jsonb_build_object(
      'category', prod.category, 'pattern', prod.pattern, 'size', prod.size,
      'price', prod.price, 'qty', (line ->> 'qty')::integer);
  end loop;

  for prod in
    select p.* from public.products p
    join (select (l ->> 'productId')::bigint as pid, sum((l ->> 'qty')::integer) as need
            from jsonb_array_elements(lines) l
           where l ->> 'fulfillment' = '現貨' group by 1) n on n.pid = p.id
   where p.stock < n.need
  loop
    raise exception '庫存不足：% % % 只剩 % 件，請改預購或減少數量',
      prod.category, prod.pattern, prod.size, prod.stock;
  end loop;

  promo_result := public.promo_calc(promo_items, coalesce(payload ->> 'channel', '市集'));
  promo := (promo_result ->> 'discount')::numeric;
  select array_agg(x::numeric order by ord) into promo_alloc
    from jsonb_array_elements_text(promo_result -> 'alloc') with ordinality as u(x, ord);
  manual_discount := least(greatest(coalesce((payload ->> 'discount')::numeric, 0), 0),
                           greatest(subtotal - promo, 0));
  discount := promo + manual_discount;
  goods := subtotal - discount;
  delivery := coalesce(nullif(payload ->> 'deliveryMethod', ''),
    case when coalesce(payload ->> 'channel', '市集') = '市集'
          and not exists (select 1 from jsonb_array_elements(lines) l
                           where l ->> 'fulfillment' = '預購')
         then '現場帶走' else '寄送' end);
  shipping := case
    when coalesce(payload ->> 'channel', '市集') = 'IG私訊訂購' and delivery = '自取'
      then 0
    when exists (select 1 from jsonb_array_elements(lines) l
                  where l ->> 'fulfillment' = '預購')
         and goods < public.setting_num('free_shipping_threshold', 1500)
      then public.setting_num('shipping_fee', 45)
    else public.shipping_for(delivery, goods) end;

  -- 手動折扣依各列金額比例分攤（最大餘數法，合計精確）；優惠折扣只分攤到配對列
  alloc := array_fill(0::numeric, array[array_length(amounts, 1)]);
  if manual_discount > 0 and subtotal > 0 then
    remain := manual_discount::integer;
    for i in 1 .. array_length(amounts, 1) loop
      alloc[i] := floor(manual_discount * amounts[i] / subtotal);
      remain := remain - alloc[i]::integer;
    end loop;
    for idx in
      select ord from unnest(amounts) with ordinality as u(amt, ord)
       order by (manual_discount * amt / subtotal) - floor(manual_discount * amt / subtotal) desc, ord
       limit greatest(remain, 0)
    loop
      alloc[idx] := alloc[idx] + 1;
    end loop;
  end if;
  for i in 1 .. array_length(amounts, 1) loop
    alloc[i] := alloc[i] + coalesce(promo_alloc[i], 0);
  end loop;

  insert into public.orders (channel, payment, delivery_method, subtotal, discount,
      promo_discount, promo_detail, shipping_fee, total, status, operator_email, operator_name,
      customer_name, customer_phone, customer_address, customer_note, note, paid, paid_at)
  values (coalesce(payload ->> 'channel', '市集'), coalesce(payload ->> 'payment', '現金'),
      delivery, subtotal, discount, promo, promo_result -> 'detail', shipping, goods + shipping, 'active',
      me.email, me.name,
      coalesce(payload ->> 'customerName', ''), coalesce(payload ->> 'customerPhone', ''),
      coalesce(payload ->> 'customerAddress', ''), coalesce(payload ->> 'customerNote', ''),
      coalesce(payload ->> 'note', ''),
      coalesce((payload ->> 'paid')::boolean, true),
      case when coalesce((payload ->> 'paid')::boolean, true) then now() end)
  returning id into new_order;

  i := 0;
  for line in select * from jsonb_array_elements(lines) loop
    i := i + 1;
    select * into prod from public.products where id = (line ->> 'productId')::bigint;
    insert into public.order_items (order_id, product_id, category, pattern, size,
        fulfillment, qty, unit_price, discount, promo_discount, total, unit_cost, status)
    values (new_order, prod.id, prod.category, prod.pattern, prod.size,
        line ->> 'fulfillment', (line ->> 'qty')::integer, prod.price, alloc[i],
        coalesce(promo_alloc[i], 0), amounts[i] - alloc[i], prod.cost, 'active')
    returning id into new_item;

    if line ->> 'fulfillment' = '現貨' then
      if coalesce(payload ->> 'channel', '市集') = 'IG私訊訂購'
         and delivery in ('寄送','自取') then
        insert into public.preorders (order_id, order_item_id, product_id, category,
            pattern, size, qty, total, kind, status)
        values (new_order, new_item, prod.id, prod.category, prod.pattern, prod.size,
            (line ->> 'qty')::integer, amounts[i] - alloc[i],
            case when delivery = '寄送' then '現貨寄送' else '現貨自取' end, 'waiting')
        returning queue_no into qno;
        queue_nos := queue_nos || qno;
      end if;
      update public.products
         set stock = stock - (line ->> 'qty')::integer, updated_at = now()
       where id = prod.id returning stock into after_stock;
      insert into public.movements (product_id, category, pattern, size, type, delta,
          stock_after, operator, note)
      values (prod.id, prod.category, prod.pattern, prod.size, 'sale',
          -(line ->> 'qty')::integer, after_stock, me.name,
          '訂單 #' || new_order || '・' || coalesce(payload ->> 'channel', '市集')
            || '・' || coalesce(payload ->> 'payment', '現金'));
    else
      insert into public.preorders (order_id, order_item_id, product_id, category,
          pattern, size, qty, total, status)
      values (new_order, new_item, prod.id, prod.category, prod.pattern, prod.size,
          (line ->> 'qty')::integer, amounts[i] - alloc[i], 'pending')
      returning queue_no into qno;
      queue_nos := queue_nos || qno;
    end if;
  end loop;

  return jsonb_build_object('orderId', new_order, 'total', goods + shipping,
                            'shippingFee', shipping, 'promoDiscount', promo,
                            'queueNos', to_jsonb(queue_nos));
end $$;

-- ---------- 退貨 / 作廢（重算優惠） ----------
create or replace function public.recalc_order(p_order_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare
  o public.orders;
  goods numeric; sub numeric; disc numeric; ship numeric; cnt integer;
  promo_items jsonb; promo_result jsonb; promo numeric := 0;
  promo_alloc numeric[] := '{}'; item_ids bigint[] := '{}';
  manual_allocs numeric[] := '{}'; i integer;
begin
  select * into o from public.orders where id = p_order_id for update;
  -- 退貨後依剩餘商品與原通路重算優惠（配對被拆掉就取消）；手動折扣分攤保留
  select coalesce(jsonb_agg(jsonb_build_object(
           'category', category, 'pattern', pattern, 'size', size,
           'price', unit_price, 'qty', qty) order by id), '[]'::jsonb),
         coalesce(array_agg(id order by id), '{}'),
         coalesce(array_agg(discount - promo_discount order by id), '{}')
    into promo_items, item_ids, manual_allocs
    from public.order_items where order_id = p_order_id and status = 'active';
  promo_result := public.promo_calc(promo_items, o.channel);
  promo := (promo_result ->> 'discount')::numeric;
  select array_agg(x::numeric order by ord) into promo_alloc
    from jsonb_array_elements_text(promo_result -> 'alloc') with ordinality as u(x, ord);
  for i in 1 .. coalesce(array_length(item_ids, 1), 0) loop
    update public.order_items
       set promo_discount = coalesce(promo_alloc[i], 0),
           discount = manual_allocs[i] + coalesce(promo_alloc[i], 0),
           total = unit_price * qty - manual_allocs[i] - coalesce(promo_alloc[i], 0)
     where id = item_ids[i];
    update public.preorders
       set total = (select total from public.order_items where id = item_ids[i])
     where order_item_id = item_ids[i];
  end loop;
  select coalesce(sum(total),0), coalesce(sum(unit_price * qty),0),
         coalesce(sum(discount),0), count(*)
    into goods, sub, disc, cnt
    from public.order_items where order_id = p_order_id and status = 'active';
  ship := case when o.channel = 'IG私訊訂購' and o.delivery_method = '自取' then 0
               when exists (select 1 from public.order_items
                             where order_id = p_order_id and status = 'active'
                               and fulfillment = '預購')
                    and goods < public.setting_num('free_shipping_threshold', 1500)
               then public.setting_num('shipping_fee', 45)
               else public.shipping_for(o.delivery_method, goods) end;
  update public.orders
     set subtotal = sub, discount = disc, promo_discount = promo,
         promo_detail = promo_result -> 'detail', shipping_fee = ship,
         total = goods + ship, status = case when cnt > 0 then 'active' else 'void' end
   where id = p_order_id;
end $$;

