-- 預購上限（2026-12-18）：照花色總量＋可預購尺寸（布料快沒時只開放小尺寸）
-- ---------- 預購上限（布料有限，照花色總量＋可預購尺寸） ----------
create table if not exists public.preorder_limits (
  category      text not null,
  pattern       text not null,
  limit_qty     integer check (limit_qty is null or limit_qty >= 0),
  allowed_sizes text[],
  updated_at    timestamptz not null default now(),
  primary key (category, pattern)
);


alter table public.preorder_limits enable row level security;
drop policy if exists preorder_limits_select on public.preorder_limits;
create policy preorder_limits_select on public.preorder_limits for select to authenticated using (public.is_staff());
grant select on public.preorder_limits to authenticated;

-- 檢查某花色預購額度（need=本次要加的件數；exclude_order=編輯訂單時排除該單既有預購）
create or replace function public.check_preorder_quota(p_category text, p_pattern text,
                                                       p_need integer, p_exclude_order bigint)
returns void language plpgsql stable security definer set search_path = public as $$
declare lim integer; used integer;
begin
  select limit_qty into lim from public.preorder_limits
   where category = p_category and pattern = p_pattern;
  if lim is null then return; end if;
  select coalesce(sum(qty), 0) into used
    from public.order_items
   where category = p_category and pattern = p_pattern
     and fulfillment = '預購' and status = 'active'
     and (p_exclude_order is null or order_id <> p_exclude_order);
  if used + p_need > lim then
    raise exception '預購額滿：% % 上限 % 件，已預購 % 件，只剩 % 件',
      p_category, p_pattern, lim, used, greatest(lim - used, 0);
  end if;
end $$;

create or replace function public.check_preorder_size(p_category text, p_pattern text, p_size text)
returns void language plpgsql stable security definer set search_path = public as $$
declare allowed text[];
begin
  select allowed_sizes into allowed from public.preorder_limits
   where category = p_category and pattern = p_pattern;
  if allowed is not null and not (p_size = any(allowed)) then
    raise exception '此尺寸已不開放預購：% % %（布料不足，只剩小尺寸）',
      p_category, p_pattern, p_size;
  end if;
end $$;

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
  insert into public.preorder_limits (category, pattern, limit_qty, allowed_sizes, updated_at)
  values (payload ->> 'category', payload ->> 'pattern',
          nullif(payload ->> 'limitQty', '')::integer, sizes, now())
  on conflict (category, pattern) do update
    set limit_qty = excluded.limit_qty, allowed_sizes = excluded.allowed_sizes,
        updated_at = now();
  return jsonb_build_object('ok', true);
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
  q record;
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

  -- 預購上限檢查（照花色總量＋可預購尺寸）
  for q in
    select p.category as cat, p.pattern as pat, sum((l ->> 'qty')::integer) as need
      from jsonb_array_elements(lines) l
      join public.products p on p.id = (l ->> 'productId')::bigint
     where l ->> 'fulfillment' = '預購'
     group by 1, 2
  loop
    perform public.check_preorder_quota(q.cat, q.pat, q.need::integer, null);
  end loop;
  for line in select * from jsonb_array_elements(lines) loop
    if line ->> 'fulfillment' = '預購' then
      select * into prod from public.products where id = (line ->> 'productId')::bigint;
      perform public.check_preorder_size(prod.category, prod.pattern, prod.size);
    end if;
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
      if (coalesce(payload ->> 'channel', '市集') = 'IG私訊訂購'
          and delivery in ('寄送','自取'))
         or not coalesce((payload ->> 'paid')::boolean, true) then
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

-- ---------- 編輯訂單（訂單頁與排單共用，改一邊兩邊連動） ----------
-- 改尺寸/花色預設維持原單價（不補不退）；加新品項照售價；總金額可手動調整（差額存 manual_adjustment）
create or replace function public.update_order(payload jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  me public.staff := public.require_staff();
  oid bigint := (payload ->> 'orderId')::bigint;
  o public.orders; line jsonb; item public.order_items;
  prod public.products; pre public.preorders;
  keep_ids bigint[] := '{}';
  new_channel text; new_delivery text;
  needs_queue boolean; new_kind text; new_status text;
  after_stock integer; item_id bigint; computed numeric; adj numeric;
  changed boolean; q record;
begin
  select * into o from public.orders where id = oid for update;
  if not found then raise exception '找不到訂單'; end if;
  if o.status <> 'active' then raise exception '已作廢的訂單不能編輯'; end if;
  if o.settlement_id is not null then
    raise exception '這筆訂單已結算，請先取消結算再編輯';
  end if;
  if jsonb_array_length(coalesce(payload -> 'lines', '[]'::jsonb)) = 0 then
    raise exception '訂單至少要有一件商品';
  end if;
  if payload ->> 'totalOverride' is not null
     and (payload ->> 'totalOverride')::numeric < 0 then
    raise exception '總金額不能小於 0';
  end if;

  new_channel := coalesce(nullif(payload ->> 'channel', ''), o.channel);
  new_delivery := coalesce(nullif(payload ->> 'deliveryMethod', ''), o.delivery_method);
  update public.orders set
    channel = new_channel,
    payment = coalesce(nullif(payload ->> 'payment', ''), payment),
    delivery_method = new_delivery,
    customer_note = coalesce(payload ->> 'customerNote', customer_note)
  where id = oid;

  -- 驗證既有品項與已完成品項鎖定
  for line in select * from jsonb_array_elements(payload -> 'lines') loop
    if coalesce((line ->> 'qty')::integer, 0) <= 0 then
      raise exception '數量要大於 0';
    end if;
    if line ->> 'itemId' is not null then
      keep_ids := keep_ids || (line ->> 'itemId')::bigint;
      select * into item from public.order_items
       where id = (line ->> 'itemId')::bigint and order_id = oid and status = 'active';
      if not found then raise exception '找不到要編輯的品項'; end if;
      if exists (select 1 from public.preorders
                  where order_item_id = item.id and status in ('shipped','picked'))
         and (item.product_id is distinct from (line ->> 'productId')::bigint
              or item.qty <> (line ->> 'qty')::integer
              or item.fulfillment <> line ->> 'fulfillment') then
        raise exception '已寄出/已自取的品項不能更改：% % %',
          item.category, item.pattern, item.size;
      end if;
    end if;
  end loop;

  -- 預購上限檢查（編輯後該花色預購總量；尺寸只檢查新增/變更的列）
  for q in
    select p.category as cat, p.pattern as pat, sum((l ->> 'qty')::integer) as need
      from jsonb_array_elements(payload -> 'lines') l
      join public.products p on p.id = (l ->> 'productId')::bigint
     where l ->> 'fulfillment' = '預購'
     group by 1, 2
  loop
    perform public.check_preorder_quota(q.cat, q.pat, q.need::integer, oid);
  end loop;
  for line in select * from jsonb_array_elements(payload -> 'lines') loop
    if line ->> 'fulfillment' = '預購' then
      changed := true;
      if line ->> 'itemId' is not null then
        select * into item from public.order_items where id = (line ->> 'itemId')::bigint;
        changed := item.product_id is distinct from (line ->> 'productId')::bigint
          or item.fulfillment <> '預購';
      end if;
      if changed then
        select * into prod from public.products where id = (line ->> 'productId')::bigint;
        perform public.check_preorder_size(prod.category, prod.pattern, prod.size);
      end if;
    end if;
  end loop;

  -- 被刪掉的品項：等同退貨（還原庫存、取消排單）
  for item in
    select * from public.order_items
     where order_id = oid and status = 'active' and not (id = any(keep_ids))
  loop
    if exists (select 1 from public.preorders
                where order_item_id = item.id and status in ('shipped','picked')) then
      raise exception '已寄出/已自取的品項不能刪除：% % %',
        item.category, item.pattern, item.size;
    end if;
    perform public.void_item_internal(item.id, me.name);
  end loop;

  -- 新增 / 修改品項
  for line in select * from jsonb_array_elements(payload -> 'lines') loop
    select * into prod from public.products where id = (line ->> 'productId')::bigint;
    if not found then raise exception '找不到商品'; end if;
    needs_queue := line ->> 'fulfillment' = '預購'
      or (new_channel = 'IG私訊訂購' and new_delivery in ('寄送','自取'))
      or not o.paid;
    new_kind := case when line ->> 'fulfillment' = '預購' then '預購製作'
                     when new_delivery in ('自取','現場帶走') then '現貨自取'
                     else '現貨寄送' end;
    new_status := case when line ->> 'fulfillment' = '預購' then 'pending'
                       else 'waiting' end;

    if line ->> 'itemId' is not null then
      select * into item from public.order_items
       where id = (line ->> 'itemId')::bigint for update;
      item_id := item.id;
      changed := item.product_id is distinct from prod.id
        or item.qty <> (line ->> 'qty')::integer
        or item.fulfillment <> line ->> 'fulfillment';
      if changed and item.fulfillment = '現貨' then
        update public.products set stock = stock + item.qty, updated_at = now()
         where id = item.product_id returning stock into after_stock;
        if found then
          insert into public.movements (product_id, category, pattern, size, type,
              delta, stock_after, operator, note)
          values (item.product_id, item.category, item.pattern, item.size, 'return',
              item.qty, after_stock, me.name, '訂單 #' || oid || ' 編輯退回');
        end if;
      end if;
      if changed and line ->> 'fulfillment' = '現貨' then
        select * into prod from public.products where id = prod.id for update;
        if prod.stock < (line ->> 'qty')::integer then
          raise exception '庫存不足：% % % 只剩 % 件，請改預購或減少數量',
            prod.category, prod.pattern, prod.size, prod.stock;
        end if;
        update public.products
           set stock = stock - (line ->> 'qty')::integer, updated_at = now()
         where id = prod.id returning stock into after_stock;
        insert into public.movements (product_id, category, pattern, size, type,
            delta, stock_after, operator, note)
        values (prod.id, prod.category, prod.pattern, prod.size, 'sale',
            -(line ->> 'qty')::integer, after_stock, me.name,
            '訂單 #' || oid || ' 編輯換貨');
      end if;
      -- 單價維持原價（改尺寸/花色不補不退）
      update public.order_items set
        product_id = prod.id, category = prod.category, pattern = prod.pattern,
        size = prod.size, fulfillment = line ->> 'fulfillment',
        qty = (line ->> 'qty')::integer, unit_cost = prod.cost
      where id = item_id;
    else
      if line ->> 'fulfillment' = '現貨' then
        select * into prod from public.products where id = prod.id for update;
        if prod.stock < (line ->> 'qty')::integer then
          raise exception '庫存不足：% % % 只剩 % 件，請改預購或減少數量',
            prod.category, prod.pattern, prod.size, prod.stock;
        end if;
        update public.products
           set stock = stock - (line ->> 'qty')::integer, updated_at = now()
         where id = prod.id returning stock into after_stock;
        insert into public.movements (product_id, category, pattern, size, type,
            delta, stock_after, operator, note)
        values (prod.id, prod.category, prod.pattern, prod.size, 'sale',
            -(line ->> 'qty')::integer, after_stock, me.name,
            '訂單 #' || oid || ' 編輯加品項');
      end if;
      insert into public.order_items (order_id, product_id, category, pattern, size,
          fulfillment, qty, unit_price, discount, promo_discount, total, unit_cost, status)
      values (oid, prod.id, prod.category, prod.pattern, prod.size,
          line ->> 'fulfillment', (line ->> 'qty')::integer, prod.price, 0, 0,
          prod.price * (line ->> 'qty')::integer, prod.cost, 'active')
      returning id into item_id;
    end if;

    -- 排單連動
    select * into pre from public.preorders
     where order_item_id = item_id and status <> 'cancelled'
     order by id desc limit 1 for update;
    if needs_queue then
      if found then
        update public.preorders set
          product_id = prod.id, category = prod.category, pattern = prod.pattern,
          size = prod.size, qty = (line ->> 'qty')::integer, kind = new_kind,
          status = case when status in ('shipped','picked') then status
                        when kind <> new_kind then new_status
                        else status end,
          updated_at = now()
        where id = pre.id;
      else
        insert into public.preorders (order_id, order_item_id, product_id, category,
            pattern, size, qty, total, kind, status)
        values (oid, item_id, prod.id, prod.category, prod.pattern, prod.size,
            (line ->> 'qty')::integer, 0, new_kind, new_status);
      end if;
    elsif found and pre.status not in ('shipped','picked') then
      update public.preorders set status = 'cancelled', updated_at = now()
       where id = pre.id;
    end if;
  end loop;

  -- 重算優惠/運費/總額（recalc 會帶入既有 manual_adjustment）
  perform public.recalc_order(oid);

  if payload ->> 'totalOverride' is not null then
    select total - manual_adjustment into computed
      from public.orders where id = oid;
    adj := (payload ->> 'totalOverride')::numeric - computed;
    update public.orders
       set manual_adjustment = adj, total = (payload ->> 'totalOverride')::numeric
     where id = oid;
  end if;

  return jsonb_build_object('ok', true,
    'total', (select total from public.orders where id = oid),
    'adjustment', (select manual_adjustment from public.orders where id = oid));
end $$;


revoke all on function public.set_preorder_limit(jsonb) from public, anon;
grant execute on function public.set_preorder_limit(jsonb) to authenticated;
