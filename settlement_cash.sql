-- 分帳：現金與轉帳皆 Emily 先收款，結算時 Emily 給 Jessie 應得金額
CREATE OR REPLACE FUNCTION public.settlement_calc(p_start date, p_end date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  hat_fee_v numeric := public.setting_num('hat_fee', 180);
  revenue numeric; ship_rev numeric; cash_rev numeric; transfer_rev numeric; hat_count integer;
  j_exp numeric; e_exp numeric; order_ids bigint[]; expense_ids bigint[];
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
    'amountDue', hat_count * hat_fee_v
                 + (revenue - hat_count * hat_fee_v) / 2
                 + (j_exp - e_exp) / 2,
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
