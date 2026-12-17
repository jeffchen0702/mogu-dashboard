-- 編輯訂單（2026-12-17）：訂單與排單連動編輯，改尺寸/花色維持原價，總金額可手動調整
alter table public.orders add column if not exists manual_adjustment numeric(12,2) not null default 0;

-- ---------- 退貨 / 作廢（重算含手動調整） ----------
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
         total = goods + ship + coalesce(o.manual_adjustment, 0),
         status = case when cnt > 0 then 'active' else 'void' end
   where id = p_order_id;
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
  changed boolean;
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
      or (new_channel = 'IG私訊訂購' and new_delivery in ('寄送','自取'));
    new_kind := case when line ->> 'fulfillment' = '預購' then '預購製作'
                     when new_delivery = '自取' then '現貨自取'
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


revoke all on function public.update_order(jsonb) from public, anon;
grant execute on function public.update_order(jsonb) to authenticated;
