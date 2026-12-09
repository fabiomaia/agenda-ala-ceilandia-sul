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
