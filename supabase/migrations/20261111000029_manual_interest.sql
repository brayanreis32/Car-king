-- =============================================================================
-- CARKING — 29 · Juros manual (%) na venda parcelada
-- =============================================================================
-- * Novo campo sales.interest_pct: porcentagem de juros que o dono escolhe,
--   aplicada uma vez sobre o valor financiado (preço − entrada).
--   Ex.: financiado $1,500 com 10% → total das parcelas $1,650.
-- * As parcelas ficam iguais (a última ajusta os centavos).
-- * Nova função set_sale_interest: muda os juros de uma venda já registrada
--   e recalcula as parcelas — só enquanto nenhuma parcela foi paga
--   (a entrada já paga não atrapalha).
-- =============================================================================

alter table public.sales
  add column if not exists interest_pct numeric(7,4) not null default 0
  check (interest_pct >= 0 and interest_pct <= 200);

-- Plano de parcelas: juros manual (%) tem prioridade; senão tabela Price (APR)
create or replace function app.sale_plan(
  p_financed numeric, p_installments integer, p_apr numeric, p_pct numeric, p_frequency text)
returns table (installment_amount numeric, total_with_interest numeric, last_installment numeric)
language plpgsql immutable
as $$
declare v_total numeric; v_pmt numeric;
begin
  if coalesce(p_pct, 0) > 0 then
    if p_installments is null or p_installments < 1 then raise exception 'Número de parcelas inválido.'; end if;
    v_total := round(p_financed * (1 + p_pct / 100), 2);
    v_pmt := round(v_total / p_installments, 2);
    installment_amount := v_pmt;
    total_with_interest := v_total;
    last_installment := round(v_total - v_pmt * (p_installments - 1), 2);
    return next;
  else
    return query select * from public.installment_plan(p_financed, p_installments, p_apr, p_frequency);
  end if;
end $$;

create or replace function app.sale_before_write()
returns trigger language plpgsql as $$
declare p record;
begin
  if tg_op = 'UPDATE' and old.status = 'cancelled' and new.status <> 'cancelled' then
    raise exception 'Venda cancelada não pode ser reativada; registre uma nova venda.';
  end if;
  if tg_op = 'UPDATE' and old.status = 'completed' and new.status = 'completed'
     and coalesce(current_setting('app.sale_reschedule', true), '') <> 'on'
     and (new.final_price, new.vehicle_id, new.installments, new.down_payment, new.interest_rate_apr, new.interest_pct)
         is distinct from (old.final_price, old.vehicle_id, old.installments, old.down_payment, old.interest_rate_apr, old.interest_pct)
     and exists (select 1 from public.sale_payments where sale_id = new.id and status = 'confirmed') then
    raise exception 'Condições de uma venda com pagamentos não podem ser alteradas.';
  end if;
  if new.installments > 1 then
    if new.installments > 120 then raise exception 'Máximo de 120 parcelas.'; end if;
    new.financed_amount := new.final_price - new.down_payment;
    if new.financed_amount <= 0 then raise exception 'Com entrada igual ao preço não há parcelas.'; end if;
    select * into p from app.sale_plan(new.financed_amount, new.installments, new.interest_rate_apr, new.interest_pct, new.installment_frequency);
    new.installment_amount := p.installment_amount;
    new.total_with_interest := p.total_with_interest + new.down_payment;
    new.first_due_date := coalesce(new.first_due_date,
      case new.installment_frequency when 'weekly' then new.sale_date + 7 when 'biweekly' then new.sale_date + 14
           else (new.sale_date + interval '1 month')::date end);
  else
    new.financed_amount := null; new.installment_amount := null; new.total_with_interest := new.final_price;
  end if;
  return new;
end $$;


create or replace function app.sale_after_write()
returns trigger language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_label text;
  v_recv uuid;
  p record;
  k integer;
  v_due date;
begin
  select concat_ws(' ', year, make, model) into v_label from public.vehicles where id = new.vehicle_id;

  if new.status = 'completed' then
    update public.vehicles set status = 'sold', sold_at = coalesce(sold_at, new.sale_date::timestamptz)
    where id = new.vehicle_id;

    if tg_op = 'INSERT' or old.status <> 'completed' then
      if new.installments <= 1 then
        insert into public.accounts_receivable (company_id, customer_id, vehicle_id, sale_id, description, amount, due_date)
        values (new.company_id, new.customer_id, new.vehicle_id, new.id, 'Venda — ' || coalesce(v_label, ''),
                new.final_price, coalesce(new.first_due_date, new.sale_date))
        returning id into v_recv;
        perform app.refresh_receivable(v_recv);
      else
        select * into p from app.sale_plan(new.financed_amount, new.installments, new.interest_rate_apr, new.interest_pct, new.installment_frequency);
        if new.down_payment > 0 then
          insert into public.accounts_receivable (company_id, customer_id, vehicle_id, sale_id, installment_number, description, amount, due_date)
          values (new.company_id, new.customer_id, new.vehicle_id, new.id, 0, 'Entrada — ' || coalesce(v_label, ''), new.down_payment, new.sale_date);
        end if;
        for k in 1 .. new.installments loop
          v_due := case new.installment_frequency
                     when 'weekly' then new.first_due_date + 7 * (k - 1)
                     when 'biweekly' then new.first_due_date + 14 * (k - 1)
                     else (new.first_due_date + make_interval(months => k - 1))::date end;
          insert into public.accounts_receivable (company_id, customer_id, vehicle_id, sale_id, installment_number, description, amount, due_date)
          values (new.company_id, new.customer_id, new.vehicle_id, new.id, k,
                  format('Parcela %s/%s — %s', k, new.installments, coalesce(v_label, '')),
                  case when k = new.installments then p.last_installment else p.installment_amount end, v_due);
        end loop;
      end if;
    end if;

    update public.vehicle_offers set status = 'accepted'
    where vehicle_id = new.vehicle_id and customer_id = new.customer_id and status in ('open', 'countered');

  elsif new.status = 'cancelled' and tg_op = 'UPDATE' and old.status <> 'cancelled' then
    if exists (select 1 from public.sale_payments where sale_id = new.id and status = 'confirmed')
       or exists (select 1 from public.financial_transactions t join public.accounts_receivable ar on ar.id = t.receivable_id
                  where ar.sale_id = new.id and t.status = 'confirmed') then
      raise exception 'A venda possui pagamentos confirmados. Estorne os pagamentos antes de cancelar a venda.';
    end if;
    if coalesce(trim(new.cancel_reason), '') = '' then
      raise exception 'Informe o motivo do cancelamento da venda.';
    end if;
    update public.accounts_receivable set status = 'cancelled' where sale_id = new.id;
    update public.vehicles set status = 'ready_for_sale', sold_at = null where id = new.vehicle_id;
  end if;
  return new;
end $$;


drop function if exists public.register_sale(uuid, uuid, numeric, date, text, numeric, numeric, numeric, uuid, integer, date, text, text, numeric);
create or replace function public.register_sale(
  p_vehicle_id               uuid,
  p_customer_id              uuid,
  p_final_price              numeric,
  p_sale_date                date    default current_date,
  p_payment_method           text    default null,
  p_discount                 numeric default 0,
  p_offer_amount             numeric default null,
  p_down_payment             numeric default 0,
  p_down_payment_account_id  uuid    default null,
  p_installments             integer default 1,
  p_first_due_date           date    default null,
  p_notes                    text    default null,
  p_installment_frequency    text    default 'monthly',
  p_interest_rate_apr        numeric default 0,
  p_interest_pct             numeric default 0
)
returns uuid
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v public.vehicles;
  v_sale uuid;
begin
  select * into v from public.vehicles where id = p_vehicle_id for update;
  if not found then raise exception 'Veículo não encontrado.'; end if;
  if v.status = 'sold' or exists (select 1 from public.sales where vehicle_id = v.id and status <> 'cancelled') then
    raise exception 'Este veículo já possui uma venda registrada.';
  end if;
  if coalesce(p_down_payment, 0) > 0 and p_down_payment_account_id is null then
    raise exception 'Informe a conta financeira que recebeu a entrada.';
  end if;

  insert into public.sales (company_id, vehicle_id, customer_id, seller_id, sale_date, listed_price, offer_amount,
    discount, final_price, payment_method, down_payment, installments, first_due_date, status, notes,
    installment_frequency, interest_rate_apr, interest_pct)
  values (v.company_id, v.id, p_customer_id, auth.uid(), p_sale_date, v.listed_price, p_offer_amount,
    coalesce(p_discount, 0), p_final_price,
    case when coalesce(p_installments, 1) > 1 then 'installments' else p_payment_method end,
    coalesce(p_down_payment, 0), coalesce(p_installments, 1), p_first_due_date, 'completed', p_notes,
    coalesce(p_installment_frequency, 'monthly'), coalesce(p_interest_rate_apr, 0), coalesce(p_interest_pct, 0))
  returning id into v_sale;

  if coalesce(p_down_payment, 0) > 0 then
    insert into public.sale_payments (company_id, sale_id, financial_account_id, paid_at, amount, method)
    values (v.company_id, v_sale, p_down_payment_account_id, p_sale_date, p_down_payment, p_payment_method);
  end if;

  update public.listings set status = 'ended', ended_at = p_sale_date
  where vehicle_id = v.id and status in ('draft', 'active', 'paused');
  return v_sale;
end $$;


grant execute on function public.register_sale(uuid, uuid, numeric, date, text, numeric, numeric, numeric, uuid, integer, date, text, text, numeric, numeric) to authenticated;
revoke execute on function public.register_sale(uuid, uuid, numeric, date, text, numeric, numeric, numeric, uuid, integer, date, text, text, numeric, numeric) from anon, public;

-- Muda os juros (%) de uma venda parcelada e recalcula as parcelas em aberto
create or replace function public.set_sale_interest(p_sale_id uuid, p_pct numeric)
returns void language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  s public.sales;
  p record;
begin
  if not app.has_permission('sales', 'edit') then
    raise exception 'Sem permissão para alterar vendas.';
  end if;
  select * into s from public.sales where id = p_sale_id and company_id = app.current_company_id() for update;
  if not found then raise exception 'Venda não encontrada.'; end if;
  if s.status <> 'completed' or s.installments <= 1 then
    raise exception 'Só vendas parceladas têm juros.';
  end if;
  if coalesce(p_pct, -1) < 0 or p_pct > 200 then raise exception 'Porcentagem de juros inválida.'; end if;
  if exists (select 1 from public.accounts_receivable
             where sale_id = s.id and coalesce(installment_number, 0) >= 1 and received_amount > 0) then
    raise exception 'Já existe parcela paga nesta venda; os juros não podem mais ser alterados.';
  end if;

  perform set_config('app.sale_reschedule', 'on', true);
  update public.sales set interest_pct = p_pct, interest_rate_apr = 0 where id = s.id
  returning * into s;
  perform set_config('app.sale_reschedule', '', true);

  select * into p from app.sale_plan(s.financed_amount, s.installments, s.interest_rate_apr, s.interest_pct, s.installment_frequency);
  update public.accounts_receivable
     set amount = case when installment_number = s.installments then p.last_installment else p.installment_amount end
   where sale_id = s.id and installment_number >= 1 and status <> 'cancelled';
  perform app.refresh_receivable(id) from public.accounts_receivable where sale_id = s.id and installment_number >= 1;
end $$;

revoke execute on function public.set_sale_interest(uuid, numeric) from public, anon;
grant execute on function public.set_sale_interest(uuid, numeric) to authenticated;
