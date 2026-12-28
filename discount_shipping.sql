-- 其他折扣可扣運費：免運門檻看手動折扣前商品金額，折扣上限=商品+運費
CREATE OR REPLACE FUNCTION public.checkout(payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  me        public.staff := public.require_staff();
  lines     jsonb := coalesce(payload -> 'lines', '[]'::jsonb);
  line      jsonb;
  prod      public.products;
  subtotal  numeric := 0;
  discount  numeric;
  promo     numeric := 0;
  manual_discount numeric := 0;
  alloc_manual numeric := 0;
  excess numeric := 0;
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
  goods := subtotal - promo;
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

  -- 其他折扣在運費算出後才扣，可扣到運費；免運門檻看折扣前商品金額
  manual_discount := least(greatest(coalesce((payload ->> 'discount')::numeric, 0), 0),
                           greatest(goods + shipping, 0));
  discount := promo + manual_discount;
  alloc_manual := least(manual_discount, greatest(goods, 0));
  excess := manual_discount - alloc_manual;

  -- 手動折扣依各列金額比例分攤（最大餘數法，合計精確）；超過商品金額的部分（扣運費）存 manual_adjustment
  alloc := array_fill(0::numeric, array[array_length(amounts, 1)]);
  if alloc_manual > 0 and subtotal > 0 then
    remain := alloc_manual::integer;
    for i in 1 .. array_length(amounts, 1) loop
      alloc[i] := floor(alloc_manual * amounts[i] / subtotal);
      remain := remain - alloc[i]::integer;
    end loop;
    for idx in
      select ord from unnest(amounts) with ordinality as u(amt, ord)
       order by (alloc_manual * amt / subtotal) - floor(alloc_manual * amt / subtotal) desc, ord
       limit greatest(remain, 0)
    loop
      alloc[idx] := alloc[idx] + 1;
    end loop;
  end if;
  for i in 1 .. array_length(amounts, 1) loop
    alloc[i] := alloc[i] + coalesce(promo_alloc[i], 0);
  end loop;

  insert into public.orders (channel, payment, delivery_method, subtotal, discount,
      promo_discount, promo_detail, shipping_fee, total, manual_adjustment, status, operator_email, operator_name,
      customer_name, customer_phone, customer_address, customer_note, note, paid, paid_at)
  values (coalesce(payload ->> 'channel', '市集'), coalesce(payload ->> 'payment', '現金'),
      delivery, subtotal, discount, promo, promo_result -> 'detail', shipping, goods + shipping - manual_discount, -excess, 'active',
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
end $function$
;

CREATE OR REPLACE FUNCTION public.recalc_order(p_order_id bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  o public.orders;
  goods numeric; sub numeric; base numeric; disc numeric; ship numeric; cnt integer;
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
  base := sub - promo;
  ship := case when o.channel = 'IG私訊訂購' and o.delivery_method = '自取' then 0
               when exists (select 1 from public.order_items
                             where order_id = p_order_id and status = 'active'
                               and fulfillment = '預購')
                    and base < public.setting_num('free_shipping_threshold', 1500)
               then public.setting_num('shipping_fee', 45)
               else public.shipping_for(o.delivery_method, base) end;
  update public.orders
     set subtotal = sub, discount = disc, promo_discount = promo,
         promo_detail = promo_result -> 'detail', shipping_fee = ship,
         total = goods + ship + coalesce(o.manual_adjustment, 0),
         status = case when cnt > 0 then 'active' else 'void' end
   where id = p_order_id;
end $function$
;
