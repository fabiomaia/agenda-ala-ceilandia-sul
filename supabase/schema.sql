-- =====================================================================
--  Calendário de Atividades Ala Ceilândia Sul 2027 — banco de dados
--  Cole TUDO no Supabase → SQL Editor → New query → Run (uma vez só).
-- =====================================================================

-- ---------- Tabelas ----------------------------------------------------

-- Cadastro do líder (nome, organização e WhatsApp)
create table if not exists public.perfis (
  id        uuid primary key references auth.users (id) on delete cascade,
  nome      text not null check (char_length(nome) between 3 and 80),
  org       text not null check (org in ('primaria','socorro','elderes','rapazes','mocas','escola')),
  whats     text not null check (whats ~ '^[0-9]{11,15}$'),
  email     text,
  criado    timestamptz not null default now(),
  atualizado timestamptz
);

-- Decisão do dono sobre cada cadastro
create table if not exists public.aprovacoes (
  user_id uuid primary key references auth.users (id) on delete cascade,
  status  text not null check (status in ('aprovado','recusado')),
  org     text check (org in ('primaria','socorro','elderes','rapazes','mocas','escola')),
  por     uuid references auth.users (id) on delete set null,
  em      timestamptz not null default now(),
  check (status = 'recusado' or org is not null)
);

-- Administradores (o dono é marcado com dono = true)
create table if not exists public.admins (
  user_id uuid primary key references auth.users (id) on delete cascade,
  dono    boolean not null default false,
  criado  timestamptz not null default now()
);

-- Atividades do ano (mes: 0 = janeiro … 11 = dezembro; dia vazio = "a definir")
create table if not exists public.atividades (
  id         uuid primary key default gen_random_uuid(),
  mes        smallint not null check (mes between 0 and 11),
  nome       text not null check (char_length(btrim(nome)) between 1 and 140),
  org        text not null check (org in ('primaria','socorro','elderes','rapazes','mocas','escola')),
  detalhes   text not null default '' check (char_length(detalhes) <= 400),
  dia        smallint check (dia between 1 and 31),
  autor      uuid references auth.users (id) on delete set null,
  autor_nome text not null default '',
  criado     timestamptz not null default now(),
  atualizado timestamptz
);
create index if not exists atividades_mes_idx on public.atividades (mes, dia);

-- ---------- Funções de apoio ------------------------------------------

create or replace function public.eh_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from admins where user_id = auth.uid());
$$;

create or replace function public.eh_dono() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from admins where user_id = auth.uid() and dono);
$$;

-- Organização aprovada do usuário logado (null se não aprovado)
create or replace function public.minha_org() returns text
language sql stable security definer set search_path = public as $$
  select org from aprovacoes where user_id = auth.uid() and status = 'aprovado';
$$;

-- ---------- Regras automáticas (gatilhos) -----------------------------

-- Atividades: autor e datas são preenchidos pelo banco;
-- só administradores definem o dia; o dia precisa existir em 2027.
create or replace function public.atividades_antes() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  fim  date;
begin
  if auth.uid() is not null and not eh_admin() and (tg_op = 'INSERT' or new.mes <> old.mes) then
    fim := (make_date(2027, new.mes + 1, 1) + interval '1 month - 1 day')::date;
    if hoje > fim then
      raise exception 'Este mês já passou. Escolha outro mês.' using errcode = 'P0001', hint = 'prazo_encerrado';
    elsif fim - hoje <= 5 then
      raise exception 'Prazo muito curto: faltam % dia(s) para o fim do mês. Escolha um mês seguinte.', fim - hoje using errcode = 'P0001', hint = 'prazo_curto';
    end if;
  end if;
  if tg_op = 'INSERT' then
    new.autor      := coalesce(auth.uid(), new.autor);
    new.autor_nome := coalesce((select nome from perfis where id = new.autor), new.autor_nome, '');
    new.criado     := now();
    if auth.uid() is not null and not eh_admin() then
      new.dia := null;
    end if;
  else
    new.autor      := old.autor;
    new.autor_nome := old.autor_nome;
    new.criado     := old.criado;
    new.atualizado := now();
    if auth.uid() is not null and not eh_admin() then
      -- líder não mexe no dia; se trocar o mês, o dia volta a ficar "a definir"
      new.dia := case when new.mes = old.mes then old.dia else null end;
    end if;
  end if;
  new.nome := btrim(new.nome);
  if new.dia is not null and new.dia > extract(day from (make_date(2027, new.mes + 1, 1) + interval '1 month - 1 day')) then
    raise exception 'O dia % não existe nesse mês.', new.dia using errcode = '22008';
  end if;
  return new;
end $$;

drop trigger if exists atividades_antes on public.atividades;
create trigger atividades_antes before insert or update on public.atividades
for each row execute function public.atividades_antes();

-- Perfis: e-mail vem da conta de login; datas automáticas
create or replace function public.perfis_antes() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.email := coalesce(auth.jwt() ->> 'email', new.email);
  if tg_op = 'INSERT' then
    new.criado := now();
  else
    new.criado := old.criado;
    new.atualizado := now();
  end if;
  return new;
end $$;

drop trigger if exists perfis_antes on public.perfis;
create trigger perfis_antes before insert or update on public.perfis
for each row execute function public.perfis_antes();

-- Ao mudar o nome no cadastro, atualiza o "marcada por" das atividades
create or replace function public.perfis_depois() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.nome is distinct from old.nome then
    update atividades set autor_nome = new.nome where autor = new.id;
  end if;
  return new;
end $$;

drop trigger if exists perfis_depois on public.perfis;
create trigger perfis_depois after update on public.perfis
for each row execute function public.perfis_depois();

-- ---------- Segurança: quem pode ver e mudar o quê (RLS) -------------

alter table public.perfis     enable row level security;
alter table public.aprovacoes enable row level security;
alter table public.admins     enable row level security;
alter table public.atividades enable row level security;

-- Atividades: qualquer pessoa logada vê; administrador faz tudo;
-- líder aprovado cria/edita/exclui só as próprias, da própria organização.
drop policy if exists "atividades_ver"     on public.atividades;
drop policy if exists "atividades_criar"   on public.atividades;
drop policy if exists "atividades_editar"  on public.atividades;
drop policy if exists "atividades_excluir" on public.atividades;
create policy "atividades_ver" on public.atividades for select to authenticated using (true);
create policy "atividades_criar" on public.atividades for insert to authenticated
  with check (eh_admin() or (org = minha_org() and autor = auth.uid()));
create policy "atividades_editar" on public.atividades for update to authenticated
  using      (eh_admin() or (autor = auth.uid() and org = minha_org()))
  with check (eh_admin() or (autor = auth.uid() and org = minha_org()));
create policy "atividades_excluir" on public.atividades for delete to authenticated
  using (eh_admin() or (autor = auth.uid() and org = minha_org()));

-- Perfis: cada um vê e mexe no seu; só o dono vê todos (WhatsApps).
drop policy if exists "perfis_ver"     on public.perfis;
drop policy if exists "perfis_criar"   on public.perfis;
drop policy if exists "perfis_editar"  on public.perfis;
drop policy if exists "perfis_excluir" on public.perfis;
create policy "perfis_ver" on public.perfis for select to authenticated using (id = auth.uid() or eh_dono());
create policy "perfis_criar" on public.perfis for insert to authenticated with check (id = auth.uid());
create policy "perfis_editar" on public.perfis for update to authenticated using (id = auth.uid()) with check (id = auth.uid());
create policy "perfis_excluir" on public.perfis for delete to authenticated using (id = auth.uid() or eh_dono());

-- Aprovações: cada um vê a sua; só o dono aprova, recusa ou remove.
drop policy if exists "aprovacoes_ver"   on public.aprovacoes;
drop policy if exists "aprovacoes_dono"  on public.aprovacoes;
create policy "aprovacoes_ver" on public.aprovacoes for select to authenticated using (user_id = auth.uid() or eh_dono());
create policy "aprovacoes_dono" on public.aprovacoes for all to authenticated using (eh_dono()) with check (eh_dono());

-- Administradores: todos logados veem quem é admin; só o dono promove/remove
-- (o próprio dono não pode ser removido pelo app).
drop policy if exists "admins_ver"      on public.admins;
drop policy if exists "admins_criar"    on public.admins;
drop policy if exists "admins_excluir"  on public.admins;
create policy "admins_ver" on public.admins for select to authenticated using (true);
create policy "admins_criar" on public.admins for insert to authenticated with check (eh_dono() and dono = false);
create policy "admins_excluir" on public.admins for delete to authenticated using (eh_dono() and dono = false);

-- ---------- Permissões para o site (projetos novos exigem) ---------
grant usage on schema public to authenticated;
grant select, insert, update, delete on table
  public.atividades, public.perfis, public.aprovacoes, public.admins
  to authenticated;
grant execute on function public.eh_admin(), public.eh_dono(), public.minha_org() to authenticated;

-- Calendário público: qualquer pessoa (sem login) consulta SÓ as atividades
-- que já têm dia definido. Não expõe quem marcou nem dados de cadastro.
create or replace function public.calendario_publico()
returns table (id uuid, mes smallint, dia smallint, nome text, org text, detalhes text)
language sql stable security definer set search_path = public as $$
  select id, mes, dia, nome, org, detalhes
  from atividades
  where dia is not null
  order by mes, dia, criado;
$$;

revoke all on function public.calendario_publico() from public;
grant execute on function public.calendario_publico() to anon, authenticated;

-- ---------- Atualização em tempo real ---------------------------------
do $$
begin
  alter publication supabase_realtime add table public.atividades, public.admins, public.aprovacoes, public.perfis;
exception when others then
  raise notice 'Tempo real: tabelas já estavam ativadas (ou publicação inexistente).';
end $$;


-- =====================================================================
--  Horários + solicitações de alteração/cancelamento dos líderes
--  Rode uma vez no Supabase → SQL Editor → New query → Run.
-- =====================================================================

-- 1) Horário da atividade (24 horas, HH:MM). Vazio = a definir.
alter table public.atividades add column if not exists horario text;
alter table public.atividades drop constraint if exists atividades_horario_check;
alter table public.atividades add constraint atividades_horario_check
  check (horario is null or horario ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$');

-- 2) Regras da atividade: prazo do mês e bloqueio de edição direta
--    de atividade já agendada (o líder precisa enviar solicitação).
create or replace function public.atividades_antes() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  hoje  date := (now() at time zone 'America/Sao_Paulo')::date;
  fim   date;
  lider boolean := auth.uid() is not null and not eh_admin();
begin
  if lider and tg_op = 'UPDATE' and old.dia is not null then
    raise exception 'Esta atividade já está agendada. Para alterar ou cancelar, envie uma solicitação ao administrador.' using errcode = 'P0001', hint = 'agendada';
  end if;
  if lider and (tg_op = 'INSERT' or new.mes <> old.mes) then
    fim := (make_date(2027, new.mes + 1, 1) + interval '1 month - 1 day')::date;
    if hoje > fim then
      raise exception 'Este mês já passou. Escolha outro mês.' using errcode = 'P0001', hint = 'prazo_encerrado';
    elsif fim - hoje <= 5 then
      raise exception 'Prazo muito curto: faltam % dia(s) para o fim do mês. Escolha um mês seguinte.', fim - hoje using errcode = 'P0001', hint = 'prazo_curto';
    end if;
  end if;
  if tg_op = 'INSERT' then
    new.autor      := coalesce(auth.uid(), new.autor);
    new.autor_nome := coalesce((select nome from perfis where id = new.autor), new.autor_nome, '');
    new.criado     := now();
  else
    new.autor      := old.autor;
    new.autor_nome := old.autor_nome;
    new.criado     := old.criado;
    new.atualizado := now();
  end if;
  if lider then new.dia := null; end if;
  new.nome := btrim(new.nome);
  if new.horario = '' then new.horario := null; end if;
  if new.dia is not null and new.dia > extract(day from (make_date(2027, new.mes + 1, 1) + interval '1 month - 1 day')) then
    raise exception 'O dia % não existe nesse mês.', new.dia using errcode = '22008';
  end if;
  return new;
end $$;

-- Líder só exclui direto atividade ainda sem dia; agendada precisa de solicitação.
drop policy if exists "atividades_excluir" on public.atividades;
create policy "atividades_excluir" on public.atividades for delete to authenticated
  using (eh_admin() or (autor = auth.uid() and org = minha_org() and dia is null));

-- 3) Solicitações dos líderes
create table if not exists public.solicitacoes (
  id            uuid primary key default gen_random_uuid(),
  atividade     uuid references public.atividades (id) on delete set null,
  tipo          text not null check (tipo in ('alterar','cancelar')),
  autor         uuid references auth.users (id) on delete cascade,
  autor_nome    text not null default '',
  antes         jsonb not null default '{}'::jsonb,
  depois        jsonb,
  motivo        text not null default '' check (char_length(motivo) <= 300),
  status        text not null default 'pendente' check (status in ('pendente','aprovado','recusado')),
  resposta      text not null default '' check (char_length(resposta) <= 300),
  final         jsonb,
  criado        timestamptz not null default now(),
  resolvido     timestamptz,
  resolvido_por uuid references auth.users (id) on delete set null,
  visto         boolean not null default false
);
create unique index if not exists solicitacoes_uma_pendente on public.solicitacoes (atividade) where status = 'pendente';

create or replace function public.solicitacoes_antes() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  a atividades;
  v boolean;
begin
  if tg_op = 'INSERT' then
    select * into a from atividades where id = new.atividade;
    if not found then raise exception 'Atividade não encontrada.'; end if;
    if not eh_admin() and (a.autor is distinct from auth.uid() or a.org is distinct from minha_org()) then
      raise exception 'Você só pode pedir mudanças nas suas atividades.' using errcode = '42501';
    end if;
    new.autor := auth.uid();
    new.autor_nome := coalesce((select nome from perfis where id = auth.uid()), '');
    new.antes := jsonb_build_object('nome', a.nome, 'mes', a.mes, 'dia', a.dia, 'horario', a.horario, 'org', a.org, 'detalhes', a.detalhes);
    new.status := 'pendente'; new.resposta := ''; new.final := null;
    new.resolvido := null; new.resolvido_por := null; new.visto := false; new.criado := now();
    if new.tipo = 'cancelar' then
      new.depois := null;
    else
      if new.depois is null
         or coalesce((new.depois->>'mes')::int, -1) not between 0 and 11
         or char_length(btrim(coalesce(new.depois->>'nome',''))) not between 1 and 140
         or char_length(coalesce(new.depois->>'detalhes','')) > 400
         or (coalesce(new.depois->>'horario','') <> '' and (new.depois->>'horario') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$') then
        raise exception 'Dados da alteração inválidos.' using errcode = '22023';
      end if;
      new.depois := jsonb_build_object('nome', btrim(new.depois->>'nome'), 'mes', (new.depois->>'mes')::int,
        'horario', nullif(new.depois->>'horario',''), 'detalhes', coalesce(new.depois->>'detalhes',''));
    end if;
    return new;
  end if;
  -- UPDATE: o líder só pode marcar a resposta como vista
  if not eh_admin() then
    if old.autor is distinct from auth.uid() then raise exception 'Sem permissão.' using errcode = '42501'; end if;
    v := new.visto;
    new := old;
    new.visto := coalesce(v, old.visto);
  end if;
  return new;
end $$;

drop trigger if exists solicitacoes_antes on public.solicitacoes;
create trigger solicitacoes_antes before insert or update on public.solicitacoes
for each row execute function public.solicitacoes_antes();

alter table public.solicitacoes enable row level security;
drop policy if exists "solic_ver" on public.solicitacoes;
drop policy if exists "solic_criar" on public.solicitacoes;
drop policy if exists "solic_editar" on public.solicitacoes;
drop policy if exists "solic_excluir" on public.solicitacoes;
create policy "solic_ver" on public.solicitacoes for select to authenticated using (autor = auth.uid() or eh_admin());
create policy "solic_criar" on public.solicitacoes for insert to authenticated with check (eh_admin() or minha_org() is not null);
create policy "solic_editar" on public.solicitacoes for update to authenticated using (autor = auth.uid() or eh_admin()) with check (autor = auth.uid() or eh_admin());
-- líder pode desistir de um pedido ainda pendente; admin pode apagar qualquer um
create policy "solic_excluir" on public.solicitacoes for delete to authenticated using (eh_admin() or (autor = auth.uid() and status = 'pendente'));

-- 4) Resposta do administrador (tudo de uma vez, com segurança)
create or replace function public.resolver_solicitacao(p_id uuid, p_aprovar boolean, p_dia int default null, p_horario text default null, p_resposta text default '')
returns void language plpgsql security definer set search_path = public as $$
declare s solicitacoes; a atividades;
begin
  if not eh_admin() then raise exception 'Só o administrador pode responder solicitações.' using errcode = '42501'; end if;
  select * into s from solicitacoes where id = p_id for update;
  if not found or s.status <> 'pendente' then raise exception 'Solicitação não encontrada ou já respondida.'; end if;
  if p_aprovar then
    if s.tipo = 'cancelar' then
      delete from atividades where id = s.atividade;
    else
      update atividades set
        nome = coalesce(s.depois->>'nome', nome),
        mes = coalesce((s.depois->>'mes')::smallint, mes),
        detalhes = coalesce(s.depois->>'detalhes', detalhes),
        horario = nullif(coalesce(p_horario, s.depois->>'horario', ''), ''),
        dia = p_dia
      where id = s.atividade
      returning * into a;
    end if;
  end if;
  update solicitacoes set
    status = case when p_aprovar then 'aprovado' else 'recusado' end,
    resposta = left(coalesce(p_resposta, ''), 300),
    final = case when p_aprovar and s.tipo = 'alterar' then jsonb_build_object('nome', a.nome, 'mes', a.mes, 'dia', a.dia, 'horario', a.horario) end,
    resolvido = now(), resolvido_por = auth.uid(), visto = false
  where id = p_id;
end $$;

-- 5) Calendário público com horário
drop function if exists public.calendario_publico();
create function public.calendario_publico()
returns table (id uuid, mes smallint, dia smallint, horario text, nome text, org text, detalhes text)
language sql stable security definer set search_path = public as $$
  select id, mes, dia, horario, nome, org, detalhes
  from atividades
  where dia is not null
  order by mes, dia, horario nulls last, criado;
$$;

-- 6) Permissões e tempo real
grant select, insert, update, delete on table public.solicitacoes to authenticated;
revoke all on function public.resolver_solicitacao(uuid, boolean, int, text, text) from public;
grant execute on function public.resolver_solicitacao(uuid, boolean, int, text, text) to authenticated;
revoke all on function public.calendario_publico() from public;
grant execute on function public.calendario_publico() to anon, authenticated;
do $$
begin
  alter publication supabase_realtime add table public.solicitacoes;
exception when others then
  raise notice 'Tempo real: solicitacoes já estava ativada.';
end $$;

-- =====================================================================
--  Avisos ao líder: atividade agendada (ou remarcada) pelo administrador
--  Rode uma vez no Supabase → SQL Editor → New query → Run.
--  (Depende de horarios-solicitacoes.sql já ter sido rodado.)
-- =====================================================================

create table if not exists public.avisos (
  id        uuid primary key default gen_random_uuid(),
  usuario   uuid not null references auth.users (id) on delete cascade,
  atividade uuid references public.atividades (id) on delete cascade,
  tipo      text not null check (tipo in ('agendada','remarcada')),
  dados     jsonb not null default '{}'::jsonb,
  criado    timestamptz not null default now(),
  visto     boolean not null default false
);
create index if not exists avisos_usuario on public.avisos (usuario) where not visto;

-- Quando o admin define/muda o dia (ou o horário) de uma atividade de outra
-- pessoa, o autor recebe um aviso. Um só aviso não lido por atividade.
create or replace function public.atividades_aviso() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  av avisos;
  t  text;
  d  jsonb;
begin
  if new.autor is null or new.autor is not distinct from auth.uid() then
    return new;
  end if;
  if coalesce(current_setting('app.sem_aviso', true), '') = '1' then
    -- mudança vinda da aprovação de um pedido: a resposta do pedido já avisa
    delete from avisos where usuario = new.autor and atividade = new.id and not visto;
    return new;
  end if;
  select * into av from avisos where usuario = new.autor and atividade = new.id and not visto limit 1;
  if new.dia is null then
    -- voltou para "a definir": o aviso não lido deixa de valer
    delete from avisos where usuario = new.autor and atividade = new.id and not visto;
    return new;
  end if;
  if old.dia is not distinct from new.dia and old.mes is not distinct from new.mes
     and old.horario is not distinct from new.horario then
    return new;
  end if;
  if found then
    t := av.tipo;
    d := av.dados;
    delete from avisos where id = av.id;
  else
    t := case when old.dia is null then 'agendada' else 'remarcada' end;
    d := jsonb_build_object('antes_mes', old.mes, 'antes_dia', old.dia, 'antes_horario', old.horario);
  end if;
  insert into avisos (usuario, atividade, tipo, dados)
  values (new.autor, new.id, t, d || jsonb_build_object('nome', new.nome, 'mes', new.mes, 'dia', new.dia, 'horario', new.horario));
  return new;
end $$;

drop trigger if exists atividades_aviso on public.atividades;
create trigger atividades_aviso after update on public.atividades
for each row execute function public.atividades_aviso();

alter table public.avisos enable row level security;
drop policy if exists "avisos_ver" on public.avisos;
drop policy if exists "avisos_editar" on public.avisos;
drop policy if exists "avisos_excluir" on public.avisos;
create policy "avisos_ver" on public.avisos for select to authenticated using (usuario = auth.uid());
create policy "avisos_editar" on public.avisos for update to authenticated using (usuario = auth.uid()) with check (usuario = auth.uid());
create policy "avisos_excluir" on public.avisos for delete to authenticated using (usuario = auth.uid());

-- O líder só lê, marca como visto ou apaga os próprios avisos (quem cria é o gatilho).
revoke all on table public.avisos from anon, authenticated;
grant select, delete on table public.avisos to authenticated;
grant update (visto) on table public.avisos to authenticated;

-- A aprovação de um pedido já gera a resposta do pedido; não duplica com aviso.
create or replace function public.resolver_solicitacao(p_id uuid, p_aprovar boolean, p_dia int default null, p_horario text default null, p_resposta text default '')
returns void language plpgsql security definer set search_path = public as $$
declare s solicitacoes; a atividades;
begin
  if not eh_admin() then raise exception 'Só o administrador pode responder solicitações.' using errcode = '42501'; end if;
  select * into s from solicitacoes where id = p_id for update;
  if not found or s.status <> 'pendente' then raise exception 'Solicitação não encontrada ou já respondida.'; end if;
  perform set_config('app.sem_aviso', '1', true);
  if p_aprovar then
    if s.tipo = 'cancelar' then
      delete from atividades where id = s.atividade;
    else
      update atividades set
        nome = coalesce(s.depois->>'nome', nome),
        mes = coalesce((s.depois->>'mes')::smallint, mes),
        detalhes = coalesce(s.depois->>'detalhes', detalhes),
        horario = nullif(coalesce(p_horario, s.depois->>'horario', ''), ''),
        dia = p_dia
      where id = s.atividade
      returning * into a;
    end if;
  end if;
  perform set_config('app.sem_aviso', '', true);
  update solicitacoes set
    status = case when p_aprovar then 'aprovado' else 'recusado' end,
    resposta = left(coalesce(p_resposta, ''), 300),
    final = case when p_aprovar and s.tipo = 'alterar' then jsonb_build_object('nome', a.nome, 'mes', a.mes, 'dia', a.dia, 'horario', a.horario) end,
    resolvido = now(), resolvido_por = auth.uid(), visto = false
  where id = p_id;
end $$;
revoke all on function public.resolver_solicitacao(uuid, boolean, int, text, text) from public;
grant execute on function public.resolver_solicitacao(uuid, boolean, int, text, text) to authenticated;

do $$
begin
  alter publication supabase_realtime add table public.avisos;
exception when others then
  raise notice 'Tempo real: avisos já estava ativada.';
end $$;

-- =====================================================================
--  Reforço de segurança
--  Rode uma vez no Supabase → SQL Editor → New query → Run.
-- =====================================================================

-- 1) Atividades: só líderes aprovados e administradores leem.
--    (Quem entrou com Google mas ainda não foi aprovado não vê nada;
--     o calendário público continua aberto via calendario_publico().)
drop policy if exists "atividades_ver" on public.atividades;
create policy "atividades_ver" on public.atividades for select to authenticated
  using (eh_admin() or minha_org() is not null);

-- 1b) Correção: mudar o nome no cadastro atualiza o "marcada por" mesmo
--     em atividades já agendadas.
create or replace function public.atividades_antes() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  hoje  date := (now() at time zone 'America/Sao_Paulo')::date;
  fim   date;
  lider boolean := auth.uid() is not null and not eh_admin();
  v_nome text;
begin
  -- Atualização interna vinda de outro gatilho (ex.: líder mudou o nome no
  -- cadastro e o "marcada por" acompanha): só o nome do autor muda.
  if tg_op = 'UPDATE' and pg_trigger_depth() > 1 then
    v_nome := new.autor_nome;
    new := old;
    new.autor_nome := v_nome;
    return new;
  end if;
  if lider and tg_op = 'UPDATE' and old.dia is not null then
    raise exception 'Esta atividade já está agendada. Para alterar ou cancelar, envie uma solicitação ao administrador.' using errcode = 'P0001', hint = 'agendada';
  end if;
  if lider and (tg_op = 'INSERT' or new.mes <> old.mes) then
    fim := (make_date(2027, new.mes + 1, 1) + interval '1 month - 1 day')::date;
    if hoje > fim then
      raise exception 'Este mês já passou. Escolha outro mês.' using errcode = 'P0001', hint = 'prazo_encerrado';
    elsif fim - hoje <= 5 then
      raise exception 'Prazo muito curto: faltam % dia(s) para o fim do mês. Escolha um mês seguinte.', fim - hoje using errcode = 'P0001', hint = 'prazo_curto';
    end if;
  end if;
  if tg_op = 'INSERT' then
    new.autor      := coalesce(auth.uid(), new.autor);
    new.autor_nome := coalesce((select nome from perfis where id = new.autor), new.autor_nome, '');
    new.criado     := now();
  else
    new.autor      := old.autor;
    new.autor_nome := old.autor_nome;
    new.criado     := old.criado;
    new.atualizado := now();
  end if;
  if lider then new.dia := null; end if;
  new.nome := btrim(new.nome);
  if new.horario = '' then new.horario := null; end if;
  if new.dia is not null and new.dia > extract(day from (make_date(2027, new.mes + 1, 1) + interval '1 month - 1 day')) then
    raise exception 'O dia % não existe nesse mês.', new.dia using errcode = '22008';
  end if;
  return new;
end $$;

-- 2) Funções de gatilho: ninguém chama direto (os gatilhos continuam funcionando).
revoke execute on function public.atividades_antes()   from public, anon, authenticated;
revoke execute on function public.atividades_aviso()   from public, anon, authenticated;
revoke execute on function public.perfis_antes()       from public, anon, authenticated;
revoke execute on function public.perfis_depois()      from public, anon, authenticated;
revoke execute on function public.solicitacoes_antes() from public, anon, authenticated;

-- 3) Funções de apoio das regras: só usuários logados (as regras precisam delas).
revoke execute on function public.eh_admin()  from public, anon;
revoke execute on function public.eh_dono()   from public, anon;
revoke execute on function public.minha_org() from public, anon;
grant  execute on function public.eh_admin(), public.eh_dono(), public.minha_org() to authenticated;

-- 4) Respostas a pedidos: só logados (a função ainda confere se é admin).
revoke execute on function public.resolver_solicitacao(uuid, boolean, int, text, text) from public, anon;
grant  execute on function public.resolver_solicitacao(uuid, boolean, int, text, text) to authenticated;

-- 5) Calendário público continua aberto a todos (é o link público).
grant execute on function public.calendario_publico() to anon, authenticated;

-- =====================================================================
--  Ano configurável, prazo de planejamento e histórico de mudanças
--  Rode uma vez no Supabase → SQL Editor → New query → Run.
--  (Depende de seguranca.sql já ter sido rodado.)
-- =====================================================================

-- 1) Configurações da agenda (ano e prazo). Todos leem; só o dono muda.
create table if not exists public.config (
  chave      text primary key check (chave in ('ano','prazo')),
  valor      jsonb not null default 'null'::jsonb,
  atualizado timestamptz not null default now(),
  por        uuid
);
insert into public.config (chave, valor) values ('ano', '2027'::jsonb), ('prazo', 'null'::jsonb)
on conflict (chave) do nothing;

create or replace function public.config_antes() returns trigger
language plpgsql security definer set search_path = public as $$
declare a int; p date;
begin
  if new.chave = 'ano' then
    begin a := (new.valor #>> '{}')::int; exception when others then a := null; end;
    if a is null or a < 2026 or a > 2100 then
      raise exception 'Ano inválido.' using errcode = '22023';
    end if;
    new.valor := to_jsonb(a);
  elsif new.chave = 'prazo' then
    if new.valor is null or jsonb_typeof(new.valor) = 'null' or (new.valor #>> '{}') = '' then
      new.valor := 'null'::jsonb;
    else
      begin p := (new.valor #>> '{}')::date; exception when others then p := null; end;
      if p is null then raise exception 'Data do prazo inválida.' using errcode = '22023'; end if;
      new.valor := to_jsonb(to_char(p, 'YYYY-MM-DD'));
    end if;
  end if;
  new.atualizado := now();
  new.por := auth.uid();
  return new;
end $$;
drop trigger if exists config_antes on public.config;
create trigger config_antes before insert or update on public.config
for each row execute function public.config_antes();

alter table public.config enable row level security;
drop policy if exists "config_ver" on public.config;
drop policy if exists "config_editar" on public.config;
create policy "config_ver" on public.config for select to anon, authenticated using (true);
create policy "config_editar" on public.config for update to authenticated using (eh_dono()) with check (eh_dono());
revoke all on table public.config from anon, authenticated;
grant select on table public.config to anon, authenticated;
grant update (valor) on table public.config to authenticated;

create or replace function public.ano_agenda() returns int
language sql stable security definer set search_path = public as $$
  select coalesce((select (valor #>> '{}')::int from config where chave = 'ano'), 2027);
$$;
create or replace function public.prazo_agenda() returns date
language sql stable security definer set search_path = public as $$
  select (select (valor #>> '{}')::date from config where chave = 'prazo' and jsonb_typeof(valor) = 'string');
$$;

-- 2) Cada atividade pertence a um ano (as de anos anteriores ficam guardadas).
alter table public.atividades add column if not exists ano smallint;
update public.atividades set ano = 2027 where ano is null;
alter table public.atividades alter column ano set default public.ano_agenda();
alter table public.atividades alter column ano set not null;

-- 3) Regras da atividade, agora com ano configurável e prazo de planejamento.
create or replace function public.atividades_antes() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  hoje  date := (now() at time zone 'America/Sao_Paulo')::date;
  fim   date;
  v_ano int;
  prazo date := prazo_agenda();
  lider boolean := auth.uid() is not null and not eh_admin();
  v_nome text;
begin
  -- Atualização interna vinda de outro gatilho (ex.: nome do autor no cadastro).
  if tg_op = 'UPDATE' and pg_trigger_depth() > 1 then
    v_nome := new.autor_nome;
    new := old;
    new.autor_nome := v_nome;
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.ano := ano_agenda();
  else
    new.ano := old.ano;
  end if;
  v_ano := new.ano;
  if lider and tg_op = 'UPDATE' and old.ano <> ano_agenda() then
    raise exception 'Esta atividade é de outro ano e não pode mais ser alterada.' using errcode = 'P0001';
  end if;
  if lider and tg_op = 'INSERT' and prazo is not null and hoje > prazo then
    raise exception 'O prazo para propor atividades terminou em %. Fale com o administrador.', to_char(prazo, 'DD/MM/YYYY')
      using errcode = 'P0001', hint = 'prazo_planejamento';
  end if;
  if lider and tg_op = 'UPDATE' and old.dia is not null then
    raise exception 'Esta atividade já está agendada. Para alterar ou cancelar, envie uma solicitação ao administrador.' using errcode = 'P0001', hint = 'agendada';
  end if;
  if lider and (tg_op = 'INSERT' or new.mes <> old.mes) then
    fim := (make_date(v_ano, new.mes + 1, 1) + interval '1 month - 1 day')::date;
    if hoje > fim then
      raise exception 'Este mês já passou. Escolha outro mês.' using errcode = 'P0001', hint = 'prazo_encerrado';
    elsif fim - hoje <= 5 then
      raise exception 'Prazo muito curto: faltam % dia(s) para o fim do mês. Escolha um mês seguinte.', fim - hoje using errcode = 'P0001', hint = 'prazo_curto';
    end if;
  end if;
  if tg_op = 'INSERT' then
    new.autor      := coalesce(auth.uid(), new.autor);
    new.autor_nome := coalesce((select nome from perfis where id = new.autor), new.autor_nome, '');
    new.criado     := now();
  else
    new.autor      := old.autor;
    new.autor_nome := old.autor_nome;
    new.criado     := old.criado;
    new.atualizado := now();
  end if;
  if lider then new.dia := null; end if;
  new.nome := btrim(new.nome);
  if new.horario = '' then new.horario := null; end if;
  if new.dia is not null and new.dia > extract(day from (make_date(v_ano, new.mes + 1, 1) + interval '1 month - 1 day')) then
    raise exception 'O dia % não existe nesse mês.', new.dia using errcode = '22008';
  end if;
  return new;
end $$;

-- 4) Calendário público: só o ano atual da agenda.
drop function if exists public.calendario_publico();
create function public.calendario_publico()
returns table (id uuid, mes smallint, dia smallint, horario text, nome text, org text, detalhes text)
language sql stable security definer set search_path = public as $$
  select id, mes, dia, horario, nome, org, detalhes
  from atividades
  where dia is not null and ano = ano_agenda()
  order by mes, dia, horario nulls last, criado;
$$;

-- 5) Histórico de mudanças (só administradores leem; só os gatilhos escrevem).
create table if not exists public.historico (
  id        bigserial primary key,
  quando    timestamptz not null default now(),
  quem      uuid,
  quem_nome text not null default '',
  acao      text not null,
  origem    text not null default '',
  atividade uuid,
  nome      text not null default '',
  org       text,
  ano       smallint,
  antes     jsonb,
  depois    jsonb,
  detalhe   text not null default ''
);
create index if not exists historico_quando on public.historico (quando desc);

create or replace function public.quem_agora() returns text
language sql stable security definer set search_path = public as $$
  select coalesce(
    nullif((select nome from perfis where id = auth.uid()), ''),
    nullif(auth.jwt() -> 'user_metadata' ->> 'full_name', ''),
    nullif(auth.jwt() ->> 'email', ''),
    'Sistema');
$$;

create or replace function public.atividades_hist() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  a jsonb; d jsonb; ac text; r atividades;
  pedido boolean := coalesce(current_setting('app.sem_aviso', true), '') = '1';
begin
  if tg_op = 'UPDATE' and pg_trigger_depth() > 1 and not pedido then
    return null;  -- sincronização interna (nome do autor)
  end if;
  if tg_op <> 'INSERT' then
    a := jsonb_build_object('nome', old.nome, 'mes', old.mes, 'dia', old.dia, 'horario', old.horario, 'org', old.org, 'detalhes', old.detalhes);
  end if;
  if tg_op <> 'DELETE' then
    d := jsonb_build_object('nome', new.nome, 'mes', new.mes, 'dia', new.dia, 'horario', new.horario, 'org', new.org, 'detalhes', new.detalhes);
  end if;
  if tg_op = 'INSERT' then ac := 'criou'; r := new;
  elsif tg_op = 'DELETE' then ac := 'excluiu'; r := old;
  else
    r := new;
    if a = d then return null; end if;
    if old.dia is null and new.dia is not null then ac := 'agendou';
    elsif old.dia is not null and new.dia is null then ac := 'tirou a data';
    elsif old.dia is distinct from new.dia or old.mes is distinct from new.mes or old.horario is distinct from new.horario then ac := 'remarcou';
    else ac := 'editou';
    end if;
  end if;
  insert into historico (quem, quem_nome, acao, origem, atividade, nome, org, ano, antes, depois)
  values (auth.uid(), quem_agora(), ac, case when pedido then 'pedido aprovado' else '' end,
          r.id, r.nome, r.org, r.ano, a, d);
  return null;
end $$;
drop trigger if exists atividades_hist on public.atividades;
create trigger atividades_hist after insert or update or delete on public.atividades
for each row execute function public.atividades_hist();

create or replace function public.solicitacoes_hist() returns trigger
language plpgsql security definer set search_path = public as $$
declare at atividades;
begin
  select * into at from atividades where id = new.atividade;
  if tg_op = 'INSERT' then
    insert into historico (quem, quem_nome, acao, atividade, nome, org, ano, antes, depois, detalhe)
    values (auth.uid(), quem_agora(), case when new.tipo = 'cancelar' then 'pediu cancelamento' else 'pediu alteração' end,
            new.atividade, coalesce(new.antes ->> 'nome', at.nome, ''), coalesce(new.antes ->> 'org', at.org), at.ano,
            new.antes, new.depois, new.motivo);
  elsif new.status = 'recusado' and old.status = 'pendente' then
    insert into historico (quem, quem_nome, acao, atividade, nome, org, ano, antes, depois, detalhe)
    values (auth.uid(), quem_agora(), case when new.tipo = 'cancelar' then 'recusou o cancelamento' else 'recusou a alteração' end,
            new.atividade, coalesce(new.antes ->> 'nome', at.nome, ''), coalesce(new.antes ->> 'org', at.org), at.ano,
            new.antes, new.depois, new.resposta);
  end if;
  return null;
end $$;
drop trigger if exists solicitacoes_hist on public.solicitacoes;
create trigger solicitacoes_hist after insert or update on public.solicitacoes
for each row execute function public.solicitacoes_hist();

alter table public.historico enable row level security;
drop policy if exists "historico_ver" on public.historico;
create policy "historico_ver" on public.historico for select to authenticated using (eh_admin());
revoke all on table public.historico from anon, authenticated;
grant select on table public.historico to authenticated;
revoke all on sequence public.historico_id_seq from anon, authenticated;

-- 6) Funções internas fechadas; as de consulta ficam para quem está logado.
revoke execute on function public.config_antes()       from public, anon, authenticated;
revoke execute on function public.atividades_antes()   from public, anon, authenticated;
revoke execute on function public.atividades_hist()    from public, anon, authenticated;
revoke execute on function public.solicitacoes_hist()  from public, anon, authenticated;
revoke execute on function public.quem_agora()         from public, anon, authenticated;
revoke execute on function public.ano_agenda()         from public, anon;
revoke execute on function public.prazo_agenda()       from public, anon;
grant  execute on function public.ano_agenda(), public.prazo_agenda() to authenticated;
revoke all on function public.calendario_publico() from public;
grant execute on function public.calendario_publico() to anon, authenticated;

-- 7) Tempo real para as configurações (todos veem o novo ano/prazo na hora).
do $$
begin
  alter publication supabase_realtime add table public.config;
exception when others then
  raise notice 'Tempo real: config já estava ativada.';
end $$;

-- =====================================================================
--  Organizações especiais: Estaca Ceilândia e Igreja Geral
--  (só o administrador marca; reservam o dia no calendário)
--  + eventos mundiais da Igreja em 2027 (Church News, 25/09/2026)
--  Rode uma vez no Supabase → SQL Editor → New query → Run.
-- =====================================================================

-- 1) Atividades aceitam as duas novas organizações.
--    (Cadastro de líderes e aprovações continuam só com as 6 da ala.)
do $$
declare c text;
begin
  for c in select conname from pg_constraint
           where conrelid = 'public.atividades'::regclass and contype = 'c'
             and pg_get_constraintdef(oid) ilike '%org%primaria%'
  loop
    execute format('alter table public.atividades drop constraint %I', c);
  end loop;
end $$;
alter table public.atividades add constraint atividades_org_check
  check (org in ('primaria','socorro','elderes','rapazes','mocas','escola','estaca','geral'));

-- 2) Só administradores criam ou alteram atividades da Estaca e da Igreja Geral.
create or replace function public.atividades_antes() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  hoje  date := (now() at time zone 'America/Sao_Paulo')::date;
  fim   date;
  v_ano int;
  prazo date := prazo_agenda();
  lider boolean := auth.uid() is not null and not eh_admin();
  v_nome text;
begin
  -- Atualização interna vinda de outro gatilho (ex.: nome do autor no cadastro).
  if tg_op = 'UPDATE' and pg_trigger_depth() > 1 then
    v_nome := new.autor_nome;
    new := old;
    new.autor_nome := v_nome;
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.ano := ano_agenda();
  else
    new.ano := old.ano;
  end if;
  v_ano := new.ano;
  if lider and (new.org in ('estaca','geral') or (tg_op = 'UPDATE' and old.org in ('estaca','geral'))) then
    raise exception 'Atividades da Estaca Ceilândia e da Igreja Geral só podem ser marcadas pelo administrador.' using errcode = '42501';
  end if;
  if lider and tg_op = 'UPDATE' and old.ano <> ano_agenda() then
    raise exception 'Esta atividade é de outro ano e não pode mais ser alterada.' using errcode = 'P0001';
  end if;
  if lider and tg_op = 'INSERT' and prazo is not null and hoje > prazo then
    raise exception 'O prazo para propor atividades terminou em %. Fale com o administrador.', to_char(prazo, 'DD/MM/YYYY')
      using errcode = 'P0001', hint = 'prazo_planejamento';
  end if;
  if lider and tg_op = 'UPDATE' and old.dia is not null then
    raise exception 'Esta atividade já está agendada. Para alterar ou cancelar, envie uma solicitação ao administrador.' using errcode = 'P0001', hint = 'agendada';
  end if;
  if lider and (tg_op = 'INSERT' or new.mes <> old.mes) then
    fim := (make_date(v_ano, new.mes + 1, 1) + interval '1 month - 1 day')::date;
    if hoje > fim then
      raise exception 'Este mês já passou. Escolha outro mês.' using errcode = 'P0001', hint = 'prazo_encerrado';
    elsif fim - hoje <= 5 then
      raise exception 'Prazo muito curto: faltam % dia(s) para o fim do mês. Escolha um mês seguinte.', fim - hoje using errcode = 'P0001', hint = 'prazo_curto';
    end if;
  end if;
  if tg_op = 'INSERT' then
    new.autor      := coalesce(auth.uid(), new.autor);
    new.autor_nome := coalesce((select nome from perfis where id = new.autor), new.autor_nome, '');
    new.criado     := now();
  else
    new.autor      := old.autor;
    new.autor_nome := old.autor_nome;
    new.criado     := old.criado;
    new.atualizado := now();
  end if;
  if lider then new.dia := null; end if;
  new.nome := btrim(new.nome);
  if new.horario = '' then new.horario := null; end if;
  if new.dia is not null and new.dia > extract(day from (make_date(v_ano, new.mes + 1, 1) + interval '1 month - 1 day')) then
    raise exception 'O dia % não existe nesse mês.', new.dia using errcode = '22008';
  end if;
  return new;
end $$;
revoke execute on function public.atividades_antes() from public, anon, authenticated;

-- 3) Eventos e transmissões mundiais da Igreja em 2027 (horários de Brasília).
--    Fonte: https://pt.thechurchnews.com/membros/2026/09/25/igreja-anuncia-datas-transmissoes-eventos-2027/
insert into public.atividades (mes, dia, horario, nome, org, detalhes, ano)
select v.mes, v.dia, v.horario, v.nome, 'geral', v.detalhes, 2027
from (values
  (1, 7,  '22:00', 'Devocional Mundial para Jovens Adultos', 'Com o élder Ronald A. Rasband. Transmissão às 18h de Salt Lake City (22h em Brasília).'),
  (2, 6,  '17:30', 'Dia de Descoberta Familiar (RootsTech)', 'Transmissão com mensagem de um apóstolo, às 13h30 de Salt Lake City (17h30 em Brasília). Ao vivo ou sob demanda.'),
  (2, 6,  null,    'Devocional Mundial da Sociedade de Socorro', 'Horário ainda não divulgado.'),
  (2, 28, null,    'Domingo de Páscoa', 'Reunião sacramental especial de Páscoa em toda a Igreja.'),
  (3, 3,  '13:00', 'Conferência Geral (sábado)', 'Transmissão ao vivo. Sessões às 10h e 14h de Salt Lake City (13h e 17h em Brasília).'),
  (3, 4,  '13:00', 'Conferência Geral (domingo)', 'Transmissão ao vivo. Sessões às 10h e 14h de Salt Lake City (13h e 17h em Brasília).'),
  (3, 10, null,    'Abertura da Celebração do Templo de Salt Lake', 'Evento presencial e virtual. A celebração vai até 1º de outubro.'),
  (4, 2,  '21:00', 'Devocional Mundial para Jovens Adultos', 'Com o élder Ronald A. Rasband. Transmissão às 18h de Salt Lake City (21h em Brasília).'),
  (5, 10, null,    'Conferência de Educadores Religiosos', 'Transmissão ao vivo ou sob demanda (10 e 11 de junho).'),
  (5, 11, null,    'Conferência de Educadores Religiosos', 'Transmissão ao vivo ou sob demanda (10 e 11 de junho).'),
  (9, 2,  '13:00', 'Conferência Geral (sábado)', 'Transmissão ao vivo. Sessões às 10h e 14h de Salt Lake City (13h e 17h em Brasília).'),
  (9, 3,  '13:00', 'Conferência Geral (domingo)', 'Transmissão ao vivo. Sessões às 10h e 14h de Salt Lake City (13h e 17h em Brasília).'),
  (10, 7, '22:00', 'Devocional Mundial para Jovens Adultos', 'Com o élder Ronald A. Rasband. Transmissão às 18h de Salt Lake City (22h em Brasília; os EUA já saíram do horário de verão).'),
  (11, 5, null,    'Devocional de Natal da Primeira Presidência', 'Transmissão para toda a Igreja. Horário ainda não divulgado.')
) as v(mes, dia, horario, nome, detalhes)
where not exists (
  select 1 from public.atividades a
  where a.org = 'geral' and a.ano = 2027 and a.mes = v.mes and a.dia = v.dia and a.nome = v.nome
);

-- =====================================================================
--  Lembretes por e-mail + responsáveis da atividade
--  Rode uma vez no Supabase → SQL Editor → New query → Run.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- 1) Responsáveis da atividade (só o líder da organização e os administradores veem)
create table if not exists public.responsaveis (
  atividade  uuid primary key references public.atividades (id) on delete cascade,
  sacerdocio text not null default '' check (char_length(sacerdocio) <= 120),
  capela     text not null default '' check (char_length(capela) <= 120),
  limpeza    text not null default '' check (char_length(limpeza) <= 120),
  atualizado timestamptz not null default now(),
  por        uuid,
  por_nome   text not null default ''
);

create or replace function public.pode_responsaveis(a uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select eh_admin() or exists (
    select 1 from atividades x
    where x.id = a and x.org not in ('estaca','geral')
      and (x.autor = auth.uid() or x.org = minha_org())
  );
$$;

create or replace function public.responsaveis_antes() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.sacerdocio := btrim(coalesce(new.sacerdocio, ''));
  new.capela     := btrim(coalesce(new.capela, ''));
  new.limpeza    := btrim(coalesce(new.limpeza, ''));
  new.atualizado := now();
  new.por        := auth.uid();
  new.por_nome   := quem_agora();
  if tg_op = 'UPDATE' then new.atividade := old.atividade; end if;
  return new;
end $$;
drop trigger if exists responsaveis_antes on public.responsaveis;
create trigger responsaveis_antes before insert or update on public.responsaveis
for each row execute function public.responsaveis_antes();

create or replace function public.responsaveis_hist() returns trigger
language plpgsql security definer set search_path = public as $$
declare at atividades;
begin
  if tg_op = 'UPDATE' and old.sacerdocio = new.sacerdocio and old.capela = new.capela and old.limpeza = new.limpeza then
    return null;
  end if;
  select * into at from atividades where id = new.atividade;
  insert into historico (quem, quem_nome, acao, atividade, nome, org, ano, detalhe)
  values (auth.uid(), quem_agora(), 'definiu responsáveis de', new.atividade, coalesce(at.nome, ''), at.org, at.ano,
          'Sacerdócio: ' || coalesce(nullif(new.sacerdocio, ''), '—') ||
          ' · Capela: ' || coalesce(nullif(new.capela, ''), '—') ||
          ' · Limpeza: ' || coalesce(nullif(new.limpeza, ''), '—'));
  return null;
end $$;
drop trigger if exists responsaveis_hist on public.responsaveis;
create trigger responsaveis_hist after insert or update on public.responsaveis
for each row execute function public.responsaveis_hist();

alter table public.responsaveis enable row level security;
drop policy if exists "resp_ver" on public.responsaveis;
drop policy if exists "resp_criar" on public.responsaveis;
drop policy if exists "resp_editar" on public.responsaveis;
drop policy if exists "resp_excluir" on public.responsaveis;
create policy "resp_ver"     on public.responsaveis for select to authenticated using (pode_responsaveis(atividade));
create policy "resp_criar"   on public.responsaveis for insert to authenticated with check (pode_responsaveis(atividade));
create policy "resp_editar"  on public.responsaveis for update to authenticated using (pode_responsaveis(atividade)) with check (pode_responsaveis(atividade));
create policy "resp_excluir" on public.responsaveis for delete to authenticated using (eh_admin());
revoke all on table public.responsaveis from anon, authenticated;
grant select, insert, update, delete on table public.responsaveis to authenticated;

-- 2) Configuração privada: WhatsApp da liderança para pedidos de ajuda
create table if not exists public.config_priv (
  chave text primary key check (chave in ('whats_ajuda')),
  valor text not null default ''
);
insert into public.config_priv (chave, valor) values ('whats_ajuda', '') on conflict (chave) do nothing;

create or replace function public.config_priv_antes() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.valor := regexp_replace(coalesce(new.valor, ''), '\D', '', 'g');
  if new.valor <> '' and char_length(new.valor) not between 10 and 15 then
    raise exception 'WhatsApp inválido: use DDD e número, por exemplo 61 99999-8888.' using errcode = '22023';
  end if;
  if new.valor <> '' and char_length(new.valor) between 10 and 11 then new.valor := '55' || new.valor; end if;
  return new;
end $$;
drop trigger if exists config_priv_antes on public.config_priv;
create trigger config_priv_antes before insert or update on public.config_priv
for each row execute function public.config_priv_antes();

alter table public.config_priv enable row level security;
drop policy if exists "cfgp_ver" on public.config_priv;
drop policy if exists "cfgp_editar" on public.config_priv;
create policy "cfgp_ver"    on public.config_priv for select to authenticated using (eh_admin() or minha_org() is not null);
create policy "cfgp_editar" on public.config_priv for update to authenticated using (eh_dono()) with check (eh_dono());
revoke all on table public.config_priv from anon, authenticated;
grant select on table public.config_priv to authenticated;
grant update (valor) on table public.config_priv to authenticated;

-- 3) Chave secreta do robô de e-mails (só o resumo criptográfico fica guardado)
create table if not exists public.segredos (
  nome   text primary key,
  hash   text not null,
  criado timestamptz not null default now()
);
alter table public.segredos enable row level security;
revoke all on table public.segredos from anon, authenticated;

create or replace function public.gerar_chave_lembretes() returns text
language plpgsql volatile security definer set search_path = public, extensions as $$
declare t text;
begin
  if not eh_dono() then raise exception 'Só o dono pode gerar a chave.' using errcode = '42501'; end if;
  t := encode(extensions.gen_random_bytes(24), 'hex');
  insert into segredos (nome, hash) values ('lembretes', encode(extensions.digest(t, 'sha256'), 'hex'))
  on conflict (nome) do update set hash = excluded.hash, criado = now();
  return t;
end $$;

create or replace function public.chave_lembretes_ok(p text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from segredos where nome = 'lembretes'
                 and hash = encode(extensions.digest(coalesce(p, ''), 'sha256'), 'hex'));
$$;

create or replace function public.chave_lembretes_criada() returns timestamptz
language sql stable security definer set search_path = public as $$
  select case when eh_dono() then (select criado from segredos where nome = 'lembretes') end;
$$;

-- 4) Registro dos e-mails enviados (evita repetir)
create table if not exists public.lembretes_enviados (
  id        bigserial primary key,
  atividade uuid references public.atividades (id) on delete cascade,
  tipo      text not null check (tipo in ('30d','7d','1d')),
  para      text not null,
  enviado   timestamptz not null default now(),
  unique (atividade, tipo, para)
);
alter table public.lembretes_enviados enable row level security;
drop policy if exists "lemb_ver" on public.lembretes_enviados;
create policy "lemb_ver" on public.lembretes_enviados for select to authenticated using (eh_admin());
revoke all on table public.lembretes_enviados from anon, authenticated;
grant select on table public.lembretes_enviados to authenticated;

-- 5) O que o robô deve enviar hoje (1 mês, 1 semana ou 1 dia antes)
--    Se o dia for marcado em cima da hora, manda só o lembrete que ainda faz sentido.
create or replace function public.lembretes_pendentes(p_chave text)
returns table (atividade uuid, tipo text, dias int, para text, lider text, nome text, org text,
               mes int, dia int, ano int, horario text, detalhes text,
               sacerdocio text, capela text, limpeza text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not chave_lembretes_ok(p_chave) then
    raise exception 'Chave do robô inválida.' using errcode = '42501';
  end if;
  return query
  with base as (
    select a.*, (make_date(a.ano, a.mes + 1, a.dia) - (now() at time zone 'America/Sao_Paulo')::date) as d
    from atividades a
    where a.dia is not null and a.ano = ano_agenda() and a.org not in ('estaca','geral')
  ), t as (
    select b.*, case when b.d = 1 then '1d' when b.d between 2 and 7 then '7d' else '30d' end as tp
    from base b where b.d between 1 and 30
  ), dest as (
    select t.id as aid, p.email as em, p.nome as nm
    from t join aprovacoes ap on ap.org = t.org and ap.status = 'aprovado'
           join perfis p on p.id = ap.user_id
    where coalesce(p.email, '') <> ''
    union
    select t.id, p.email, p.nome
    from t join perfis p on p.id = t.autor
    where coalesce(p.email, '') <> ''
      and not exists (select 1 from aprovacoes ap2 where ap2.org = t.org and ap2.status = 'aprovado')
  )
  select t.id, t.tp, t.d::int, ds.em, ds.nm, t.nome, t.org, t.mes::int, t.dia::int, t.ano::int, t.horario, t.detalhes,
         coalesce(r.sacerdocio, ''), coalesce(r.capela, ''), coalesce(r.limpeza, '')
  from t join dest ds on ds.aid = t.id
  left join responsaveis r on r.atividade = t.id
  where not exists (select 1 from lembretes_enviados e
                    where e.atividade = t.id and e.tipo = t.tp and lower(e.para) = lower(ds.em))
  order by t.d, t.nome;
end $$;

create or replace function public.lembrete_enviado(p_chave text, p_atividade uuid, p_tipo text, p_para text) returns void
language plpgsql volatile security definer set search_path = public as $$
declare at atividades;
begin
  if not chave_lembretes_ok(p_chave) then
    raise exception 'Chave do robô inválida.' using errcode = '42501';
  end if;
  insert into lembretes_enviados (atividade, tipo, para) values (p_atividade, p_tipo, lower(p_para))
  on conflict do nothing;
  if found then
    select * into at from atividades where id = p_atividade;
    insert into historico (quem_nome, acao, atividade, nome, org, ano, detalhe)
    values ('Robô de e-mails', 'enviou lembrete de', p_atividade, coalesce(at.nome, ''), at.org, at.ano,
            case p_tipo when '30d' then '1 mês antes' when '7d' then '1 semana antes' else '1 dia antes' end || ' · para ' || lower(p_para));
  end if;
end $$;

-- 6) Permissões das funções
revoke execute on function public.responsaveis_antes()   from public, anon, authenticated;
revoke execute on function public.responsaveis_hist()    from public, anon, authenticated;
revoke execute on function public.config_priv_antes()    from public, anon, authenticated;
revoke execute on function public.chave_lembretes_ok(text) from public, anon, authenticated;
revoke execute on function public.pode_responsaveis(uuid) from public, anon;
grant  execute on function public.pode_responsaveis(uuid) to authenticated;
revoke execute on function public.gerar_chave_lembretes() from public, anon;
grant  execute on function public.gerar_chave_lembretes() to authenticated;
revoke execute on function public.chave_lembretes_criada() from public, anon;
grant  execute on function public.chave_lembretes_criada() to authenticated;
-- o robô usa a chave pública do site + a chave secreta do robô
revoke execute on function public.lembretes_pendentes(text) from public;
grant  execute on function public.lembretes_pendentes(text) to anon, authenticated;
revoke execute on function public.lembrete_enviado(text, uuid, text, text) from public;
grant  execute on function public.lembrete_enviado(text, uuid, text, text) to anon, authenticated;

-- 7) Tempo real para os responsáveis
do $$
begin
  alter publication supabase_realtime add table public.responsaveis;
exception when others then
  raise notice 'Tempo real: responsaveis já estava ativada.';
end $$;

-- =====================================================================
--  Planejamento, relatório, orçamento, espaços, resumo semanal
--  Rode uma vez no Supabase → SQL Editor → New query → Run.
-- =====================================================================

-- 1) Planejamento da atividade: espaços do prédio, orçamento previsto e checklist
create table if not exists public.planos (
  atividade  uuid primary key references public.atividades (id) on delete cascade,
  espacos    text[] not null default '{}'
             check (espacos <@ array['capela','salao','salas','cozinha','patio','batisterio']::text[]),
  orcamento  numeric(10,2) check (orcamento is null or (orcamento >= 0 and orcamento <= 1000000)),
  modelo     text not null default '' check (char_length(modelo) <= 40),
  checklist  jsonb not null default '[]'::jsonb
             check (jsonb_typeof(checklist) = 'array' and jsonb_array_length(checklist) <= 30),
  atualizado timestamptz not null default now(),
  por        uuid,
  por_nome   text not null default ''
);

create or replace function public.planos_antes() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' then new.atividade := old.atividade; end if;
  new.espacos := coalesce((select array_agg(distinct x order by x) from unnest(new.espacos) x), '{}');
  new.modelo := btrim(coalesce(new.modelo, ''));
  if jsonb_typeof(new.checklist) is distinct from 'array' then new.checklist := '[]'::jsonb; end if;
  select coalesce(jsonb_agg(jsonb_build_object('t', left(btrim(e->>'t'), 120), 'ok', coalesce(e->'ok' = 'true'::jsonb, false)))
           filter (where btrim(coalesce(e->>'t', '')) <> ''), '[]'::jsonb)
    into new.checklist from jsonb_array_elements(new.checklist) e;
  new.atualizado := now();
  new.por        := auth.uid();
  new.por_nome   := quem_agora();
  return new;
end $$;
drop trigger if exists planos_antes on public.planos;
create trigger planos_antes before insert or update on public.planos
for each row execute function public.planos_antes();

create or replace function public.reais(v numeric) returns text
language sql immutable set search_path = public as $$
  select case when v is null then '—'
              else 'R$ ' || replace(replace(replace(to_char(v, 'FM999G999G990D00'), ',', '#'), '.', ','), '#', '.') end;
$$;

create or replace function public.planos_hist() returns trigger
language plpgsql security definer set search_path = public as $$
declare at atividades;
begin
  if tg_op = 'UPDATE' and old.espacos = new.espacos and old.orcamento is not distinct from new.orcamento then
    return null;
  end if;
  select * into at from atividades where id = new.atividade;
  insert into historico (quem, quem_nome, acao, atividade, nome, org, ano, detalhe)
  values (auth.uid(), quem_agora(), 'atualizou o planejamento de', new.atividade, coalesce(at.nome, ''), at.org, at.ano,
          'Espaços: ' || coalesce(nullif(array_to_string(array(
            select case x when 'capela' then 'Capela' when 'salao' then 'Salão cultural' when 'salas' then 'Salas de aula'
                          when 'cozinha' then 'Cozinha' when 'patio' then 'Área externa' when 'batisterio' then 'Batistério' else x end
            from unnest(new.espacos) x), ', '), ''), '—') || ' · Orçamento: ' || reais(new.orcamento));
  return null;
end $$;
drop trigger if exists planos_hist on public.planos;
create trigger planos_hist after insert or update on public.planos
for each row execute function public.planos_hist();

alter table public.planos enable row level security;
drop policy if exists "planos_ver" on public.planos;
drop policy if exists "planos_criar" on public.planos;
drop policy if exists "planos_editar" on public.planos;
drop policy if exists "planos_excluir" on public.planos;
create policy "planos_ver"     on public.planos for select to authenticated using (pode_responsaveis(atividade));
create policy "planos_criar"   on public.planos for insert to authenticated with check (pode_responsaveis(atividade));
create policy "planos_editar"  on public.planos for update to authenticated using (pode_responsaveis(atividade)) with check (pode_responsaveis(atividade));
create policy "planos_excluir" on public.planos for delete to authenticated using (eh_admin());
revoke all on table public.planos from anon, authenticated;
grant select, insert, update, delete on table public.planos to authenticated;

-- 2) Relatório depois da atividade: aconteceu?, presença, gasto real, observações
create table if not exists public.relatorios (
  atividade  uuid primary key references public.atividades (id) on delete cascade,
  realizada  boolean not null default true,
  presenca   int check (presenca is null or presenca between 0 and 5000),
  gasto      numeric(10,2) check (gasto is null or (gasto >= 0 and gasto <= 1000000)),
  obs        text not null default '' check (char_length(obs) <= 1000),
  atualizado timestamptz not null default now(),
  por        uuid,
  por_nome   text not null default ''
);

create or replace function public.relatorios_antes() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' then new.atividade := old.atividade; end if;
  new.obs        := btrim(coalesce(new.obs, ''));
  new.atualizado := now();
  new.por        := auth.uid();
  new.por_nome   := quem_agora();
  return new;
end $$;
drop trigger if exists relatorios_antes on public.relatorios;
create trigger relatorios_antes before insert or update on public.relatorios
for each row execute function public.relatorios_antes();

create or replace function public.relatorios_hist() returns trigger
language plpgsql security definer set search_path = public as $$
declare at atividades;
begin
  select * into at from atividades where id = new.atividade;
  insert into historico (quem, quem_nome, acao, atividade, nome, org, ano, detalhe)
  values (auth.uid(), quem_agora(), case when tg_op = 'INSERT' then 'enviou o relatório de' else 'atualizou o relatório de' end,
          new.atividade, coalesce(at.nome, ''), at.org, at.ano,
          case when new.realizada then 'Presença: ' || coalesce(new.presenca::text, '—') || ' · Gasto: ' || reais(new.gasto)
               else 'Não aconteceu' end);
  return null;
end $$;
drop trigger if exists relatorios_hist on public.relatorios;
create trigger relatorios_hist after insert or update on public.relatorios
for each row execute function public.relatorios_hist();

alter table public.relatorios enable row level security;
drop policy if exists "rel_ver" on public.relatorios;
drop policy if exists "rel_criar" on public.relatorios;
drop policy if exists "rel_editar" on public.relatorios;
drop policy if exists "rel_excluir" on public.relatorios;
create policy "rel_ver"     on public.relatorios for select to authenticated using (pode_responsaveis(atividade));
create policy "rel_criar"   on public.relatorios for insert to authenticated with check (pode_responsaveis(atividade));
create policy "rel_editar"  on public.relatorios for update to authenticated using (pode_responsaveis(atividade)) with check (pode_responsaveis(atividade));
create policy "rel_excluir" on public.relatorios for delete to authenticated using (eh_admin());
revoke all on table public.relatorios from anon, authenticated;
grant select, insert, update, delete on table public.relatorios to authenticated;

-- 3) Verba anual de cada organização (o admin define; o líder vê a da sua organização)
create table if not exists public.orcamento_org (
  org   text not null check (org in ('primaria','socorro','elderes','rapazes','mocas','escola')),
  ano   smallint not null check (ano between 2026 and 2100),
  valor numeric(10,2) not null default 0 check (valor >= 0 and valor <= 10000000),
  primary key (org, ano)
);
alter table public.orcamento_org enable row level security;
drop policy if exists "verba_ver" on public.orcamento_org;
drop policy if exists "verba_admin" on public.orcamento_org;
create policy "verba_ver"   on public.orcamento_org for select to authenticated using (eh_admin() or org = minha_org());
create policy "verba_admin" on public.orcamento_org for all to authenticated using (eh_admin()) with check (eh_admin());
revoke all on table public.orcamento_org from anon, authenticated;
grant select, insert, update, delete on table public.orcamento_org to authenticated;

-- 4) Espaços já pedidos no ano (para avisar conflito; não mostra orçamento nem checklist)
create or replace function public.espacos_reservados()
returns table (atividade uuid, mes smallint, dia smallint, horario text, nome text, org text, espacos text[])
language sql stable security definer set search_path = public as $$
  select a.id, a.mes, a.dia, a.horario, a.nome, a.org, p.espacos
  from atividades a join planos p on p.atividade = a.id
  where a.ano = ano_agenda() and cardinality(p.espacos) > 0
    and (eh_admin() or minha_org() is not null);
$$;

-- 5) Registro do "Preciso de ajuda da liderança" (aparece no histórico e no painel)
create or replace function public.registrar_ajuda(p_atividade uuid, p_faltam text) returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  if not pode_responsaveis(p_atividade) then
    raise exception 'Você não tem permissão para fazer isso.' using errcode = '42501';
  end if;
  insert into historico (quem, quem_nome, acao, atividade, nome, org, ano, detalhe)
  select auth.uid(), quem_agora(), 'pediu ajuda da liderança para', a.id, a.nome, a.org, a.ano, left(coalesce(p_faltam, ''), 300)
  from atividades a where a.id = p_atividade;
end $$;

-- 6) Lembretes: inclui o "Como foi?" no dia seguinte e os dados do planejamento
do $$
declare c record;
begin
  for c in select conname from pg_constraint
           where conrelid = 'public.lembretes_enviados'::regclass and contype = 'c'
             and pg_get_constraintdef(oid) ilike '%tipo%'
  loop
    execute format('alter table public.lembretes_enviados drop constraint %I', c.conname);
  end loop;
end $$;
alter table public.lembretes_enviados add constraint lembretes_enviados_tipo_check
  check (tipo in ('30d','7d','1d','pos'));

drop function if exists public.lembretes_pendentes(text);
create function public.lembretes_pendentes(p_chave text)
returns table (atividade uuid, tipo text, dias int, para text, lider text, nome text, org text,
               mes int, dia int, ano int, horario text, detalhes text,
               sacerdocio text, capela text, limpeza text,
               orcamento numeric, espacos text[], ck_total int, ck_ok int)
language plpgsql stable security definer set search_path = public as $$
begin
  if not chave_lembretes_ok(p_chave) then
    raise exception 'Chave do robô inválida.' using errcode = '42501';
  end if;
  return query
  with base as (
    select a.*, (make_date(a.ano, a.mes + 1, a.dia) - (now() at time zone 'America/Sao_Paulo')::date) as d
    from atividades a
    where a.dia is not null and a.ano = ano_agenda() and a.org not in ('estaca','geral')
  ), t as (
    select b.*, case when b.d < 0 then 'pos' when b.d = 1 then '1d' when b.d between 2 and 7 then '7d' else '30d' end as tp
    from base b
    where b.d between 1 and 30
       or (b.d between -3 and -1 and not exists (select 1 from relatorios r where r.atividade = b.id))
  ), dest as (
    select t.id as aid, p.email as em, p.nome as nm
    from t join aprovacoes ap on ap.org = t.org and ap.status = 'aprovado'
           join perfis p on p.id = ap.user_id
    where coalesce(p.email, '') <> ''
    union
    select t.id, p.email, p.nome
    from t join perfis p on p.id = t.autor
    where coalesce(p.email, '') <> ''
      and not exists (select 1 from aprovacoes ap2 where ap2.org = t.org and ap2.status = 'aprovado')
  )
  select t.id, t.tp, t.d::int, ds.em, ds.nm, t.nome, t.org, t.mes::int, t.dia::int, t.ano::int, t.horario, t.detalhes,
         coalesce(r.sacerdocio, ''), coalesce(r.capela, ''), coalesce(r.limpeza, ''),
         pl.orcamento, coalesce(pl.espacos, '{}'),
         coalesce(jsonb_array_length(pl.checklist), 0),
         coalesce((select count(*)::int from jsonb_array_elements(pl.checklist) e where e->'ok' = 'true'::jsonb), 0)
  from t join dest ds on ds.aid = t.id
  left join responsaveis r on r.atividade = t.id
  left join planos pl on pl.atividade = t.id
  where not exists (select 1 from lembretes_enviados e
                    where e.atividade = t.id and e.tipo = t.tp and lower(e.para) = lower(ds.em))
  order by t.d, t.nome;
end $$;

create or replace function public.lembrete_enviado(p_chave text, p_atividade uuid, p_tipo text, p_para text) returns void
language plpgsql volatile security definer set search_path = public as $$
declare at atividades;
begin
  if not chave_lembretes_ok(p_chave) then
    raise exception 'Chave do robô inválida.' using errcode = '42501';
  end if;
  insert into lembretes_enviados (atividade, tipo, para) values (p_atividade, p_tipo, lower(p_para))
  on conflict do nothing;
  if found then
    select * into at from atividades where id = p_atividade;
    insert into historico (quem_nome, acao, atividade, nome, org, ano, detalhe)
    values ('Robô de e-mails', 'enviou lembrete de', p_atividade, coalesce(at.nome, ''), at.org, at.ano,
            case p_tipo when '30d' then '1 mês antes' when '7d' then '1 semana antes' when '1d' then '1 dia antes'
                        else 'pedido de relatório (“Como foi?”)' end || ' · para ' || lower(p_para));
  end if;
end $$;

-- 7) Resumo semanal para os administradores (bispado)
create or replace function public.resumo_semanal(p_chave text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare hoje date := (now() at time zone 'America/Sao_Paulo')::date; v_ano int := ano_agenda(); res jsonb;
begin
  if not chave_lembretes_ok(p_chave) then
    raise exception 'Chave do robô inválida.' using errcode = '42501';
  end if;
  with ats as (
    select a.*, make_date(a.ano, a.mes + 1, a.dia) as dt
    from atividades a where a.ano = v_ano and a.dia is not null
  )
  select jsonb_build_object(
    'ano', v_ano,
    'hoje', hoje,
    'para', coalesce((select jsonb_agg(distinct u.email) from admins ad join auth.users u on u.id = ad.user_id
                      where coalesce(u.email, '') <> ''), '[]'::jsonb),
    'semana', coalesce((select jsonb_agg(jsonb_build_object(
        'id', x.id, 'nome', x.nome, 'org', x.org, 'mes', x.mes, 'dia', x.dia, 'horario', x.horario, 'dias', x.dt - hoje,
        'sacerdocio', coalesce(r.sacerdocio, ''), 'capela', coalesce(r.capela, ''), 'limpeza', coalesce(r.limpeza, ''),
        'espacos', coalesce(pl.espacos, '{}'), 'orcamento', pl.orcamento,
        'ck_total', coalesce(jsonb_array_length(pl.checklist), 0),
        'ck_ok', coalesce((select count(*) from jsonb_array_elements(pl.checklist) e where e->'ok' = 'true'::jsonb), 0))
        order by x.dt, x.horario nulls last)
      from ats x left join responsaveis r on r.atividade = x.id left join planos pl on pl.atividade = x.id
      where x.dt between hoje and hoje + 7), '[]'::jsonb),
    'pedidos', (select count(*) from solicitacoes s where s.status = 'pendente'),
    'sem_dia', (select count(*) from atividades a where a.ano = v_ano and a.dia is null),
    'cadastros', (select count(*) from perfis p where not exists (select 1 from aprovacoes ap where ap.user_id = p.id)),
    'relatorios', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'nome', x.nome, 'org', x.org, 'mes', x.mes, 'dia', x.dia) order by x.dt)
      from ats x where x.org not in ('estaca','geral') and x.dt between hoje - 30 and hoje - 1
        and not exists (select 1 from relatorios r where r.atividade = x.id)), '[]'::jsonb),
    'conflitos', coalesce((select jsonb_agg(c order by c->>'data') from (
        select jsonb_build_object('data', x.dt, 'mes', x.mes, 'dia', x.dia, 'espaco', e, 'nomes', jsonb_agg(x.nome order by x.horario nulls last)) as c
        from ats x join planos pl on pl.atividade = x.id cross join unnest(pl.espacos) e
        where x.dt between hoje and hoje + 30
        group by x.dt, x.mes, x.dia, e having count(*) > 1) q), '[]'::jsonb)
  ) into res;
  return res;
end $$;

-- 8) Permissões das funções
revoke execute on function public.planos_antes()      from public, anon, authenticated;
revoke execute on function public.planos_hist()       from public, anon, authenticated;
revoke execute on function public.relatorios_antes()  from public, anon, authenticated;
revoke execute on function public.relatorios_hist()   from public, anon, authenticated;
revoke execute on function public.espacos_reservados() from public, anon;
grant  execute on function public.espacos_reservados() to authenticated;
revoke execute on function public.registrar_ajuda(uuid, text) from public, anon;
grant  execute on function public.registrar_ajuda(uuid, text) to authenticated;
revoke execute on function public.lembretes_pendentes(text) from public;
grant  execute on function public.lembretes_pendentes(text) to anon, authenticated;
revoke execute on function public.lembrete_enviado(text, uuid, text, text) from public;
grant  execute on function public.lembrete_enviado(text, uuid, text, text) to anon, authenticated;
revoke execute on function public.resumo_semanal(text) from public;
grant  execute on function public.resumo_semanal(text) to anon, authenticated;

-- 9) Tempo real
do $$
begin
  begin alter publication supabase_realtime add table public.planos; exception when others then null; end;
  begin alter publication supabase_realtime add table public.relatorios; exception when others then null; end;
  begin alter publication supabase_realtime add table public.orcamento_org; exception when others then null; end;
end $$;

-- =====================================================================
--  Cópia de segurança automática (o robô salva toda semana no Google Drive)
--  Rode uma vez no Supabase → SQL Editor → New query → Run.
-- =====================================================================

create table if not exists public.robo_estado (
  chave text primary key,
  em    timestamptz not null default now()
);
alter table public.robo_estado enable row level security;
revoke all on table public.robo_estado from anon, authenticated;

-- Todos os dados da agenda (menos a chave do robô), para o robô guardar no Drive do dono.
create or replace function public.backup_dados(p_chave text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare res jsonb;
begin
  if not chave_lembretes_ok(p_chave) then
    raise exception 'Chave do robô inválida.' using errcode = '42501';
  end if;
  select jsonb_build_object(
    'site', 'Calendário de Atividades Ala Ceilândia Sul',
    'ano', ano_agenda(),
    'gerado', now(),
    'versao', 2,
    'tabelas', jsonb_build_object(
      'atividades',         coalesce((select jsonb_agg(to_jsonb(t) order by t.criado) from atividades t), '[]'),
      'solicitacoes',       coalesce((select jsonb_agg(to_jsonb(t) order by t.criado) from solicitacoes t), '[]'),
      'avisos',             coalesce((select jsonb_agg(to_jsonb(t)) from avisos t), '[]'),
      'perfis',             coalesce((select jsonb_agg(to_jsonb(t)) from perfis t), '[]'),
      'aprovacoes',         coalesce((select jsonb_agg(to_jsonb(t)) from aprovacoes t), '[]'),
      'admins',             coalesce((select jsonb_agg(to_jsonb(t)) from admins t), '[]'),
      'config',             coalesce((select jsonb_agg(to_jsonb(t)) from config t), '[]'),
      'config_priv',        coalesce((select jsonb_agg(to_jsonb(t)) from config_priv t), '[]'),
      'responsaveis',       coalesce((select jsonb_agg(to_jsonb(t)) from responsaveis t), '[]'),
      'planos',             coalesce((select jsonb_agg(to_jsonb(t)) from planos t), '[]'),
      'relatorios',         coalesce((select jsonb_agg(to_jsonb(t)) from relatorios t), '[]'),
      'orcamento_org',      coalesce((select jsonb_agg(to_jsonb(t)) from orcamento_org t), '[]'),
      'lembretes_enviados', coalesce((select jsonb_agg(to_jsonb(t) order by t.id) from lembretes_enviados t), '[]'),
      'historico',          coalesce((select jsonb_agg(to_jsonb(t) order by t.id) from historico t), '[]')
    )
  ) into res;
  insert into robo_estado (chave, em) values ('ultimo_backup', now())
  on conflict (chave) do update set em = excluded.em;
  return res;
end $$;

-- Quando foi a última cópia automática (só o dono vê).
create or replace function public.ultimo_backup() returns timestamptz
language sql stable security definer set search_path = public as $$
  select case when eh_dono() then (select em from robo_estado where chave = 'ultimo_backup') end;
$$;

revoke execute on function public.backup_dados(text) from public;
grant  execute on function public.backup_dados(text) to anon, authenticated;
revoke execute on function public.ultimo_backup() from public, anon;
grant  execute on function public.ultimo_backup() to authenticated;


-- =====================================================================
--  Organizações gerenciadas pelo administrador
--  O administrador cria, renomeia, muda a cor, desativa ou exclui
--  organizações pelo site (tela "Por organização").
--  Rode uma vez no Supabase → SQL Editor → New query → Run.
-- =====================================================================

-- 1) Tabela com as organizações (as 8 atuais entram já cadastradas).
--    artigo: como se fala ("a Primária", "o Quórum", "os Rapazes", "as Moças").
--    Estaca e Igreja Geral são especiais: só o administrador marca atividades
--    delas e elas não podem ser excluídas.
create table if not exists public.organizacoes (
  chave      text primary key check (chave ~ '^[a-z][a-z0-9-]{1,30}$'),
  nome       text not null check (char_length(btrim(nome)) between 2 and 60),
  artigo     text not null default 'a' check (artigo in ('a','o','as','os')),
  cor        text not null check (cor ~ '^#[0-9a-fA-F]{6}$'),
  cor_escura text not null check (cor_escura ~ '^#[0-9a-fA-F]{6}$'),
  ativa      boolean not null default true,
  ordem      integer not null default 50,
  criada     timestamptz not null default now()
);
create unique index if not exists organizacoes_nome_unico on public.organizacoes (lower(btrim(nome)));
alter table public.organizacoes drop constraint if exists organizacoes_nome_seguro;
alter table public.organizacoes add constraint organizacoes_nome_seguro check (nome !~ '[<>&"]');

insert into public.organizacoes (chave, nome, artigo, cor, cor_escura, ordem) values
  ('primaria', 'Primária',             'a',  '#c98f00', '#f0c040', 1),
  ('socorro',  'Sociedade de Socorro', 'a',  '#8a4fa3', '#c79be0', 2),
  ('elderes',  'Quórum de Élderes',    'o',  '#2d62b3', '#7fa8ec', 3),
  ('rapazes',  'Rapazes',              'os', '#2b8452', '#6fcf97', 4),
  ('mocas',    'Moças',                'as', '#c8436f', '#f08bb0', 5),
  ('escola',   'Escola Dominical',     'a',  '#c25a24', '#f19a66', 6),
  ('estaca',   'Estaca Ceilândia',     'a',  '#0e7490', '#5fc8de', 90),
  ('geral',    'Igreja Geral',         'a',  '#475569', '#a9b6c9', 91)
on conflict (chave) do nothing;

-- 2) As outras tabelas passam a aceitar qualquer organização cadastrada
--    (antes a lista era fixa). Excluir uma organização em uso é bloqueado.
do $$
declare r record;
begin
  for r in select conrelid::regclass as t, conname from pg_constraint
           where conrelid in ('public.perfis'::regclass, 'public.aprovacoes'::regclass,
                              'public.atividades'::regclass, 'public.orcamento_org'::regclass)
             and contype = 'c' and pg_get_constraintdef(oid) ilike '%org%primaria%'
  loop
    execute format('alter table %s drop constraint %I', r.t, r.conname);
  end loop;
end $$;
alter table public.perfis        drop constraint if exists perfis_org_fk;
alter table public.aprovacoes    drop constraint if exists aprovacoes_org_fk;
alter table public.atividades    drop constraint if exists atividades_org_fk;
alter table public.orcamento_org drop constraint if exists orcamento_org_org_fk;
alter table public.perfis        add constraint perfis_org_fk        foreign key (org) references public.organizacoes (chave);
alter table public.aprovacoes    add constraint aprovacoes_org_fk    foreign key (org) references public.organizacoes (chave);
alter table public.atividades    add constraint atividades_org_fk    foreign key (org) references public.organizacoes (chave);
alter table public.orcamento_org add constraint orcamento_org_org_fk foreign key (org) references public.organizacoes (chave) on delete cascade;

-- 3) Quem pode o quê: todos leem (a página pública também); só administradores mudam.
alter table public.organizacoes enable row level security;
drop policy if exists "org_ver"   on public.organizacoes;
drop policy if exists "org_admin" on public.organizacoes;
create policy "org_ver"   on public.organizacoes for select to anon, authenticated using (true);
create policy "org_admin" on public.organizacoes for all to authenticated using (eh_admin()) with check (eh_admin());
revoke all on table public.organizacoes from anon, authenticated;
grant select on table public.organizacoes to anon, authenticated;
grant insert, update, delete on table public.organizacoes to authenticated;

-- 4) Regras ao mudar uma organização.
create or replace function public.organizacoes_antes() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    if old.chave in ('estaca','geral') then
      raise exception 'A Estaca e a Igreja Geral não podem ser excluídas. Você pode desativá-las.' using errcode = 'P0001';
    end if;
    return old;
  end if;
  if tg_op = 'UPDATE' then new.chave := old.chave; new.criada := old.criada; end if;
  new.nome := regexp_replace(btrim(new.nome), '\s+', ' ', 'g');
  new.cor := lower(new.cor); new.cor_escura := lower(new.cor_escura);
  return new;
end $$;
revoke execute on function public.organizacoes_antes() from public, anon, authenticated;
drop trigger if exists organizacoes_antes on public.organizacoes;
create trigger organizacoes_antes before insert or update or delete on public.organizacoes
  for each row execute function public.organizacoes_antes();

-- Fica registrado no Histórico.
create or replace function public.organizacoes_hist() returns trigger
language plpgsql security definer set search_path = public as $$
declare ac text; det text := '';
begin
  if auth.uid() is null then return null; end if;
  if tg_op = 'INSERT' then ac := 'criou a organização';
  elsif tg_op = 'DELETE' then ac := 'excluiu a organização';
  elsif new.ativa is distinct from old.ativa then ac := case when new.ativa then 'reativou a organização' else 'desativou a organização' end;
  elsif new.nome is distinct from old.nome or new.artigo is distinct from old.artigo
     or new.cor is distinct from old.cor or new.cor_escura is distinct from old.cor_escura then
    ac := 'editou a organização';
    if new.nome is distinct from old.nome then det := 'antes: ' || old.nome; end if;
  else return null;
  end if;
  insert into historico (quem, quem_nome, acao, nome, org, detalhe)
  values (auth.uid(), quem_agora(), ac, coalesce(new.nome, old.nome),
          case when tg_op = 'DELETE' then null else new.chave end, det);
  return null;
end $$;
revoke execute on function public.organizacoes_hist() from public, anon, authenticated;
drop trigger if exists organizacoes_hist on public.organizacoes;
create trigger organizacoes_hist after insert or update or delete on public.organizacoes
  for each row execute function public.organizacoes_hist();

-- 5) Organização desativada: líderes não marcam atividades novas nela
--    nem se cadastram nela (o administrador ainda pode).
create or replace function public.org_ativa_conferir() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or eh_admin() or new.org is null then return new; end if;
  if tg_op = 'UPDATE' and new.org is not distinct from old.org then return new; end if;
  if not exists (select 1 from organizacoes where chave = new.org and ativa) then
    raise exception 'Esta organização foi desativada pelo administrador.' using errcode = 'P0001';
  end if;
  return new;
end $$;
revoke execute on function public.org_ativa_conferir() from public, anon, authenticated;
drop trigger if exists org_ativa on public.atividades;
create trigger org_ativa before insert or update of org on public.atividades
  for each row execute function public.org_ativa_conferir();
drop trigger if exists org_ativa on public.perfis;
create trigger org_ativa before insert or update of org on public.perfis
  for each row execute function public.org_ativa_conferir();

-- 6) Criar uma organização nova (o site chama esta função).
--    A chave interna sai do nome: "Coro da Ala" → coro-da-ala.
create or replace function public.criar_organizacao(p_nome text, p_artigo text, p_cor text, p_cor_escura text)
returns text
language plpgsql security definer set search_path = public as $$
declare
  base text; k text; n int := 1; v_ordem int;
  v_nome text := regexp_replace(btrim(coalesce(p_nome, '')), '\s+', ' ', 'g');
begin
  if not eh_admin() then
    raise exception 'Só administradores criam organizações.' using errcode = '42501';
  end if;
  if char_length(v_nome) < 2 or char_length(v_nome) > 60 then
    raise exception 'O nome precisa ter entre 2 e 60 letras.' using errcode = '22023';
  end if;
  if exists (select 1 from organizacoes where lower(btrim(nome)) = lower(v_nome)) then
    raise exception 'Já existe uma organização com esse nome.' using errcode = '23505';
  end if;
  base := lower(translate(v_nome,
    'áàâãäéèêëíìîïóòôõöúùûüçñÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇÑ',
    'aaaaaeeeeiiiiooooouuuucnaaaaaeeeeiiiiooooouuuucn'));
  base := btrim(regexp_replace(base, '[^a-z0-9]+', '-', 'g'), '-');
  base := left(base, 24);
  base := btrim(base, '-');
  if base !~ '^[a-z]' then base := 'org-' || base; end if;
  if char_length(base) < 2 then base := 'org'; end if;
  base := btrim(base, '-');
  k := base;
  while exists (select 1 from organizacoes where chave = k) loop
    n := n + 1; k := base || '-' || n;
  end loop;
  select coalesce(max(ordem), 0) + 1 into v_ordem from organizacoes where chave not in ('estaca','geral') and ordem < 90;
  insert into organizacoes (chave, nome, artigo, cor, cor_escura, ordem)
  values (k, v_nome, coalesce(p_artigo, 'a'), p_cor, p_cor_escura, least(v_ordem, 89));
  return k;
end $$;
revoke execute on function public.criar_organizacao(text, text, text, text) from public, anon;
grant  execute on function public.criar_organizacao(text, text, text, text) to authenticated;

-- 7) Avisar o site quando mudar.
do $$ begin
  begin alter publication supabase_realtime add table public.organizacoes; exception when others then null; end;
end $$;

-- 8) A cópia de segurança semanal passa a incluir as organizações.
create or replace function public.backup_dados(p_chave text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare res jsonb;
begin
  if not chave_lembretes_ok(p_chave) then
    raise exception 'Chave do robô inválida.' using errcode = '42501';
  end if;
  select jsonb_build_object(
    'site', 'Calendário de Atividades Ala Ceilândia Sul',
    'ano', ano_agenda(),
    'gerado', now(),
    'versao', 3,
    'tabelas', jsonb_build_object(
      'organizacoes',       coalesce((select jsonb_agg(to_jsonb(t) order by t.ordem) from organizacoes t), '[]'),
      'atividades',         coalesce((select jsonb_agg(to_jsonb(t) order by t.criado) from atividades t), '[]'),
      'solicitacoes',       coalesce((select jsonb_agg(to_jsonb(t) order by t.criado) from solicitacoes t), '[]'),
      'avisos',             coalesce((select jsonb_agg(to_jsonb(t)) from avisos t), '[]'),
      'perfis',             coalesce((select jsonb_agg(to_jsonb(t)) from perfis t), '[]'),
      'aprovacoes',         coalesce((select jsonb_agg(to_jsonb(t)) from aprovacoes t), '[]'),
      'admins',             coalesce((select jsonb_agg(to_jsonb(t)) from admins t), '[]'),
      'config',             coalesce((select jsonb_agg(to_jsonb(t)) from config t), '[]'),
      'config_priv',        coalesce((select jsonb_agg(to_jsonb(t)) from config_priv t), '[]'),
      'responsaveis',       coalesce((select jsonb_agg(to_jsonb(t)) from responsaveis t), '[]'),
      'planos',             coalesce((select jsonb_agg(to_jsonb(t)) from planos t), '[]'),
      'relatorios',         coalesce((select jsonb_agg(to_jsonb(t)) from relatorios t), '[]'),
      'orcamento_org',      coalesce((select jsonb_agg(to_jsonb(t)) from orcamento_org t), '[]'),
      'lembretes_enviados', coalesce((select jsonb_agg(to_jsonb(t) order by t.id) from lembretes_enviados t), '[]'),
      'historico',          coalesce((select jsonb_agg(to_jsonb(t) order by t.id) from historico t), '[]')
    )
  ) into res;
  insert into robo_estado (chave, em) values ('ultimo_backup', now())
  on conflict (chave) do update set em = excluded.em;
  return res;
end $$;
revoke execute on function public.backup_dados(text) from public;
grant  execute on function public.backup_dados(text) to anon, authenticated;
