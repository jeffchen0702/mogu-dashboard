-- 分帳小數併入下次：本次只付整數，小數存 carry_out，下次結算自動併入
alter table public.settlements add column if not exists carry_in numeric(12,2) not null default 0;
alter table public.settlements add column if not exists carry_out numeric(12,2) not null default 0;

CREATE OR REPLACE FUNCTION public.settlement_calc(p_start date, p_end date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  hat_fee_v numeric := public.setting_num('hat_fee', 180);
  revenue numeric; ship_rev numeric; cash_rev numeric; transfer_rev numeric; hat_count integer;
  j_exp numeric; e_exp numeric; carry_in numeric := 0; raw_due numeric; due numeric; order_ids bigint[]; expense_ids bigint[];
begin
  select coalesce(sum(total),0), coalesce(sum(shipping_fee),0),
         coalesce(sum(total) filter (where payment = '現金'),0),
         coalesce(sum(total) filter (where payment = '轉帳'),0),
         coalesce(array_agg(id), '{}')
    into revenue, ship_rev, cash_rev, transfer_rev, order_ids
    from public.orders
   where status = 'active' and paid and settlement_id is null
     and (p_start is null or (created_at at time zone 'Asia/Taipei')::date >= p_start)
     and (p_end   is null or (created_at at time zone 'Asia/Taipei')::date <= p_end);

  select coalesce(sum(qty),0) into hat_count
    from public.order_items
   where status = 'active' and order_id = any(order_ids)
     and category in ('漁夫帽','棒球帽','飛行帽');

  select coalesce(sum(amount) filter (where payer = 'Jessie'),0),
         coalesce(sum(amount) filter (where payer = 'Emily'),0),
         coalesce(array_agg(id), '{}')
    into j_exp, e_exp, expense_ids
    from public.expenses
   where settlement_id is null
     and (p_start is null or date >= p_start)
     and (p_end   is null or date <= p_end);

  select coalesce(carry_out,0) into carry_in from public.settlements
   where status = 'active' order by id desc limit 1;
  carry_in := coalesce(carry_in, 0);
  raw_due := hat_count * hat_fee_v + (revenue - hat_count * hat_fee_v) / 2 + (j_exp - e_exp) / 2;
  due := trunc(raw_due + carry_in);

  return jsonb_build_object(
    'revenue', revenue,
    'cashRevenue', cash_rev,
    'transferRevenue', transfer_rev,
    'goodsRevenue', revenue - ship_rev,
    'shippingRevenue', ship_rev,
    'hatCount', hat_count,
    'hatFee', hat_count * hat_fee_v,
    'restRevenue', revenue - hat_count * hat_fee_v,
    'expenseTotal', j_exp + e_exp,
    'jessieExpenses', j_exp,
    'emilyExpenses', e_exp,
    'amountDue', due,
    'amountDueRaw', raw_due,
    'carryIn', carry_in,
    'carryOut', raw_due + carry_in - due,
    'orderCount', coalesce(array_length(order_ids,1),0),
    'expenseCount', coalesce(array_length(expense_ids,1),0),
    'orderIds', to_jsonb(order_ids),
    'expenseIds', to_jsonb(expense_ids),
    'orders', coalesce((select jsonb_agg(to_jsonb(o) order by o.id)
                           from public.orders o where o.id = any(order_ids)), '[]'::jsonb),
    'expenses', coalesce((select jsonb_agg(to_jsonb(e) order by e.id)
                             from public.expenses e where e.id = any(expense_ids)), '[]'::jsonb)
  );
end $function$
;

create or replace function public.create_settlement(p_start text, p_end text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  me public.staff := public.require_owner();
  c jsonb := public.settlement_calc(nullif(p_start,'')::date, nullif(p_end,'')::date);
  new_id bigint;
begin
  if (c ->> 'orderCount')::integer = 0 and (c ->> 'expenseCount')::integer = 0 then
    raise exception '這個期間沒有可結算的訂單或支出';
  end if;
  insert into public.settlements (period_start, period_end, revenue, goods_revenue,
      shipping_revenue, hat_count, hat_fee, rest_revenue, expense_total,
      jessie_expenses, emily_expenses, amount_due, carry_in, carry_out, status, created_by)
  values (nullif(p_start,'')::date, nullif(p_end,'')::date,
      (c ->> 'revenue')::numeric, (c ->> 'goodsRevenue')::numeric,
      (c ->> 'shippingRevenue')::numeric, (c ->> 'hatCount')::integer,
      (c ->> 'hatFee')::numeric, (c ->> 'restRevenue')::numeric,
      (c ->> 'expenseTotal')::numeric, (c ->> 'jessieExpenses')::numeric,
      (c ->> 'emilyExpenses')::numeric, (c ->> 'amountDue')::numeric,
      (c ->> 'carryIn')::numeric, (c ->> 'carryOut')::numeric,
      'active', me.name)
  returning id into new_id;
  update public.orders set settlement_id = new_id
   where id in (select (jsonb_array_elements_text(c -> 'orderIds'))::bigint);
  update public.expenses set settlement_id = new_id
   where id in (select (jsonb_array_elements_text(c -> 'expenseIds'))::bigint);
  return jsonb_build_object('ok', true, 'id', new_id,
                            'amountDue', (c ->> 'amountDue')::numeric,
                            'carryOut', (c ->> 'carryOut')::numeric);
end $$;

create or replace function public.cancel_settlement(p_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.require_owner();
  if exists (select 1 from public.settlements where status='active' and id > p_id) then
    raise exception '後面已有新的結算（含小數併入），請先取消最新一筆';
  end if;
  update public.settlements set status = 'cancelled' where id = p_id;
  if not found then raise exception '找不到結算紀錄'; end if;
  update public.orders   set settlement_id = null where settlement_id = p_id;
  update public.expenses set settlement_id = null where settlement_id = p_id;
  return jsonb_build_object('ok', true);
end $$;
