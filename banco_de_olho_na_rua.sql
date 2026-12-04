-- =====================================================================
-- DE OLHO NA RUA | BANCO UNIFICADO (Supabase / PostgreSQL + PostGIS)
-- Versão 3.0 — 2026-12-03
--
-- Substitui schema_de_olho_na_rua.sql + schema_login_identidade.sql.
-- Execute UMA vez no Supabase > SQL Editor. Pode ser reexecutado
-- (inclusive por cima das versões antigas) sem perder dados.
--
-- Onde cada dado fica:
--   auth        -> e-mail e senha (gerenciado pelo Supabase)
--   identidade  -> telefone e username (PRIVADO, sem acesso pela API)
--   public      -> ocorrências, fotos, confirmações, histórico
--
-- Funções do site cobertas:
--   cadastro/login (e-mail + senha + telefone) ........ auth + identidade
--   escolher username (uma única vez) .................. definir_username
--   listar/filtrar ocorrências, prioridade, autor ...... vw_ocorrencias
--   ranking por bairro ................................. vw_ranking_regioes
--   detalhe: fotos e histórico ......................... vw_midias_publicas,
--                                                        vw_historico_publico
--   registrar ocorrência (CEP, rua, bairro, 0-3 fotos) . criar_ocorrencia_com_foto
--                                                        + adicionar_foto_ocorrencia
--   confirmar / desfazer confirmação ................... confirmacoes_ocorrencia
--   gestor: mudar status, ocultar foto ................. mudar_status, ocultar_midia
--   mapa em tempo real ................................. Realtime (broadcast)
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 0) EXTENSÕES E SCHEMA PRIVADO
-- ---------------------------------------------------------------------
create extension if not exists postgis with schema extensions;

create schema if not exists identidade;
revoke all on schema identidade from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 1) TABELAS DO APLICATIVO (public)
-- ---------------------------------------------------------------------
create table if not exists public.categorias (
    id          integer generated always as identity primary key,
    nome        varchar(50) not null unique,
    peso_risco  smallint not null default 1 check (peso_risco between 1 and 5)
);

create table if not exists public.status (
    id     integer generated always as identity primary key,
    nome   varchar(30) not null unique,
    ordem  integer not null
);

-- A ORDEM das linhas abaixo define os ids 1..N, que o index.html usa.
insert into public.status (nome, ordem) values
    ('registrado', 1),
    ('em análise', 2),
    ('em andamento', 3),
    ('resolvido', 4)
on conflict (nome) do update set ordem = excluded.ordem;

insert into public.categorias (nome, peso_risco) values
    ('Buraco na via', 4),
    ('Árvore caída', 5),
    ('Acúmulo de lixo', 2),
    ('Iluminação pública', 3),
    ('Falha na calçada', 3),
    ('Alagamento / bueiro', 5)
on conflict (nome) do update set peso_risco = excluded.peso_risco;

create table if not exists public.perfis (
    id         uuid primary key references auth.users(id) on delete cascade,
    nome       varchar(100) not null check (length(trim(nome)) between 2 and 100),
    perfil     varchar(10) not null default 'cidadao'
               check (perfil in ('cidadao', 'gestor')),
    criado_em  timestamptz not null default now()
);

create table if not exists public.ocorrencias (
    id             bigint generated always as identity primary key,
    usuario_id     uuid not null references public.perfis(id),
    categoria_id   integer not null references public.categorias(id),
    status_id      integer not null references public.status(id),
    titulo         varchar(120) not null check (length(trim(titulo)) between 5 and 120),
    descricao      text check (descricao is null or
                               (length(descricao) <= 2000 and length(trim(descricao)) > 0)),
    gravidade      smallint not null check (gravidade between 1 and 5),
    latitude       double precision not null check (latitude between -90 and 90),
    longitude      double precision not null check (longitude between -180 and 180),
    localizacao    extensions.geography(Point, 4326)
                   generated always as (
                       extensions.st_setsrid(
                           extensions.st_makepoint(longitude, latitude), 4326
                       )::extensions.geography
                   ) stored,
    endereco       varchar(200) check (endereco is null or
                                       (length(endereco) <= 200 and length(trim(endereco)) > 0)),
    -- campos separados do endereço (o ranking do site é por bairro)
    rua            varchar(150),
    numero         varchar(20),
    bairro         varchar(100),
    cep            varchar(9) check (cep is null or cep ~ '^[0-9]{5}-[0-9]{3}$'),
    criado_em      timestamptz not null default now(),
    atualizado_em  timestamptz not null default now()
);

-- Para quem já tinha a tabela da versão anterior
alter table public.ocorrencias add column if not exists rua    varchar(150);
alter table public.ocorrencias add column if not exists numero varchar(20);
alter table public.ocorrencias add column if not exists bairro varchar(100);
alter table public.ocorrencias add column if not exists cep    varchar(9);

create table if not exists public.midias_ocorrencia (
    id             bigint generated always as identity primary key,
    ocorrencia_id  bigint not null references public.ocorrencias(id) on delete cascade,
    usuario_id     uuid not null references public.perfis(id),
    url_foto       varchar(500) not null check (url_foto ~* '^https?://[^[:space:]]+$'),
    removida       boolean not null default false,
    removida_por   uuid references public.perfis(id),
    removida_em    timestamptz,
    enviado_em     timestamptz not null default now(),
    check (
        (removida = false and removida_por is null and removida_em is null)
        or
        (removida = true and removida_por is not null and removida_em is not null)
    )
);

create table if not exists public.confirmacoes_ocorrencia (
    id                bigint generated always as identity primary key,
    ocorrencia_id     bigint not null references public.ocorrencias(id) on delete cascade,
    usuario_id        uuid not null references public.perfis(id),
    data_confirmacao  timestamptz not null default now(),
    unique (ocorrencia_id, usuario_id)
);

create table if not exists public.historico_status (
    id                bigint generated always as identity primary key,
    ocorrencia_id     bigint not null references public.ocorrencias(id) on delete cascade,
    status_anterior   integer references public.status(id),
    novo_status       integer not null references public.status(id),
    alterado_por      uuid not null references public.perfis(id),
    observacao        text check (observacao is null or length(observacao) <= 1000),
    data_atualizacao  timestamptz not null default now()
);

create index if not exists idx_ocorrencias_geo       on public.ocorrencias using gist (localizacao);
create index if not exists idx_ocorrencias_status    on public.ocorrencias (status_id);
create index if not exists idx_ocorrencias_categoria on public.ocorrencias (categoria_id);
create index if not exists idx_ocorrencias_usuario   on public.ocorrencias (usuario_id);
create index if not exists idx_ocorrencias_criado_em on public.ocorrencias (criado_em desc);
create index if not exists idx_midias_ocorrencia     on public.midias_ocorrencia (ocorrencia_id);
create index if not exists idx_historico_ocorrencia  on public.historico_status (ocorrencia_id, data_atualizacao desc);
create index if not exists idx_confirmacoes_ocorrencia on public.confirmacoes_ocorrencia (ocorrencia_id);

-- ---------------------------------------------------------------------
-- 2) IDENTIDADE (schema privado): telefone e username
-- ---------------------------------------------------------------------
create table if not exists identidade.contas (
    id                   uuid primary key references auth.users(id) on delete cascade,
    telefone             varchar(14)
                         check (telefone is null or telefone ~ '^\+55[1-9][0-9][0-9]{8,9}$'),
    username             varchar(20)
                         check (username is null or username ~ '^[a-z][a-z0-9_]{2,19}$'),
    username_definido_em timestamptz,
    criado_em            timestamptz not null default now(),
    constraint contas_telefone_unico unique (telefone)
);

create unique index if not exists contas_username_unico
    on identidade.contas (lower(username)) where username is not null;

create table if not exists identidade.usernames_reservados (
    username varchar(20) primary key check (username = lower(username))
);
insert into identidade.usernames_reservados (username) values
    ('admin'), ('administrador'), ('gestor'), ('gestao'), ('moderador'),
    ('prefeitura'), ('prefeito'), ('suporte'), ('sistema'), ('oficial'),
    ('root'), ('anonimo'), ('deolhonarua'), ('teixeiradefreitas'),
    ('defesacivil'), ('samu'), ('policia'), ('ajuda')
on conflict do nothing;

alter table identidade.contas enable row level security;
alter table identidade.usernames_reservados enable row level security;
revoke all on identidade.contas, identidade.usernames_reservados
    from public, anon, authenticated;

create or replace function identidade.normalizar_telefone(p_raw text)
returns text
language plpgsql
immutable
as $$
declare
    d text := regexp_replace(coalesce(p_raw, ''), '\D', '', 'g');
begin
    if length(d) in (12, 13) and left(d, 2) = '55' then
        d := substr(d, 3);
    end if;
    if length(d) not in (10, 11) then return null; end if;
    if substr(d, 1, 2)::int < 11 then return null; end if;                    -- DDD válido
    if length(d) = 11 and substr(d, 3, 1) <> '9' then return null; end if;    -- celular
    return '+55' || d;
end;
$$;

-- ---------------------------------------------------------------------
-- 3) NOVO USUÁRIO: cria perfil (public) e conta (identidade) juntos
-- ---------------------------------------------------------------------
-- Uma única trigger garante a ordem: perfil primeiro, identidade depois.
drop trigger if exists on_auth_user_created_identidade on auth.users;
drop function if exists identidade.criar_conta();

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public, identidade, pg_temp
as $$
declare
    v_bruto text := new.raw_user_meta_data ->> 'telefone';
    v_tel   text := identidade.normalizar_telefone(new.raw_user_meta_data ->> 'telefone');
begin
    if v_bruto is not null and btrim(v_bruto) <> '' and v_tel is null then
        raise exception 'telefone_invalido' using errcode = '22023';
    end if;

    -- Nome provisório neutro: o e-mail nunca vira nome público.
    -- O nome real passa a ser o username (definir_username).
    insert into public.perfis (id, nome) values (new.id, 'Cidadão')
    on conflict (id) do nothing;

    -- telefone repetido => violação de unicidade => cadastro recusado
    insert into identidade.contas (id, telefone) values (new.id, v_tel)
    on conflict (id) do nothing;

    return new;
end;
$$;

revoke all on function public.handle_new_user() from public, anon, authenticated;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
after insert on auth.users
for each row execute function public.handle_new_user();

-- Contas que já existiam antes desta versão
insert into public.perfis (id, nome)
select id, 'Cidadão' from auth.users
on conflict (id) do nothing;

insert into identidade.contas (id)
select id from auth.users
on conflict (id) do nothing;

-- ---------------------------------------------------------------------
-- 4) FUNÇÕES AUXILIARES E TRIGGERS DE REGRA
-- ---------------------------------------------------------------------
create or replace function public.is_gestor()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
    select exists (
        select 1 from public.perfis
         where id = auth.uid() and perfil = 'gestor'
    );
$$;
revoke all on function public.is_gestor() from public, anon;
grant execute on function public.is_gestor() to authenticated;

create or replace function public.fn_atualizado_em()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
    new.atualizado_em := now();
    return new;
end;
$$;

drop trigger if exists trg_ocorrencias_atualizado_em on public.ocorrencias;
create trigger trg_ocorrencias_atualizado_em
before update on public.ocorrencias
for each row execute function public.fn_atualizado_em();

create or replace function public.fn_historico_inicial()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
    insert into public.historico_status (
        ocorrencia_id, status_anterior, novo_status,
        alterado_por, observacao, data_atualizacao
    )
    values (new.id, null, new.status_id, new.usuario_id,
            'Ocorrência registrada', new.criado_em);
    return new;
end;
$$;
revoke all on function public.fn_historico_inicial() from public, anon, authenticated;

drop trigger if exists trg_ocorrencias_historico_inicial on public.ocorrencias;
create trigger trg_ocorrencias_historico_inicial
after insert on public.ocorrencias
for each row execute function public.fn_historico_inicial();

-- Só quem escolheu username registra ocorrência ou confirma
create or replace function public.exigir_username()
returns trigger
language plpgsql
security definer
set search_path = identidade, public, pg_temp
as $$
begin
    if not exists (
        select 1 from identidade.contas
         where id = new.usuario_id and username is not null
    ) then
        raise exception 'Defina seu nome de usuário antes de participar'
            using errcode = '42501';
    end if;
    return new;
end;
$$;
revoke all on function public.exigir_username() from public, anon, authenticated;

drop trigger if exists trg_ocorrencias_exigir_username on public.ocorrencias;
create trigger trg_ocorrencias_exigir_username
before insert on public.ocorrencias
for each row execute function public.exigir_username();

drop trigger if exists trg_confirmacoes_exigir_username on public.confirmacoes_ocorrencia;
create trigger trg_confirmacoes_exigir_username
before insert on public.confirmacoes_ocorrencia
for each row execute function public.exigir_username();

-- Fotos: só URLs do próprio bucket, na pasta do autor, no máximo 3 por ocorrência
create or replace function public.validar_midia()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
    if new.url_foto !~ (
        '^https://[^/]+/storage/v1/object/public/fotos-ocorrencias/'
        || new.usuario_id::text || '/[^/[:space:]]+$'
    ) then
        raise exception 'URL de foto inválida: envie a imagem pelo aplicativo'
            using errcode = '22023';
    end if;

    if (select count(*) from public.midias_ocorrencia
         where ocorrencia_id = new.ocorrencia_id) >= 3 then
        raise exception 'limite_fotos' using errcode = '22023';
    end if;
    return new;
end;
$$;
revoke all on function public.validar_midia() from public, anon, authenticated;

drop trigger if exists trg_midias_validar on public.midias_ocorrencia;
create trigger trg_midias_validar
before insert on public.midias_ocorrencia
for each row execute function public.validar_midia();

-- Usada pela policy de confirmação (a policy roda com os privilégios do
-- usuário, que não lê public.ocorrencias; por isso a checagem é uma função).
create or replace function public.pode_confirmar(p_ocorrencia_id bigint)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
    select exists (
        select 1
          from public.ocorrencias o
          join public.status s on s.id = o.status_id
         where o.id = p_ocorrencia_id
           and o.usuario_id <> auth.uid()
           and s.nome <> 'resolvido'
    );
$$;
revoke all on function public.pode_confirmar(bigint) from public, anon;
grant execute on function public.pode_confirmar(bigint) to authenticated;

-- ---------------------------------------------------------------------
-- 5) VIEWS PÚBLICAS
-- ---------------------------------------------------------------------
drop view if exists public.vw_ranking_regioes;
drop materialized view if exists public.mv_ranking_regioes;
drop view if exists public.vw_ocorrencias;
drop view if exists public.vw_perfis_publicos;
drop view if exists public.vw_midias_publicas;
drop view if exists public.vw_historico_publico;

-- Perfis públicos: só quem já escolheu username
create view public.vw_perfis_publicos
with (security_barrier = true) as
select p.id, p.nome
from public.perfis p
join identidade.contas c on c.id = p.id
where c.username is not null;

-- Lista principal do site. Não expõe o id do autor: o site recebe
-- "autor" (username) e dois booleanos calculados para o usuário logado.
create view public.vw_ocorrencias
with (security_barrier = true) as
select
    o.id,
    o.titulo,
    o.descricao,
    o.categoria_id,
    c.nome  as categoria,
    o.status_id,
    s.nome  as status,
    o.gravidade,
    o.latitude,
    o.longitude,
    o.endereco,
    o.rua,
    o.numero,
    o.bairro,
    o.cep,
    o.criado_em,
    o.atualizado_em,
    ct.username as autor,
    coalesce(o.usuario_id = auth.uid(), false) as eh_autor,
    coalesce(bool_or(cf.usuario_id = auth.uid()), false) as confirmei,
    count(cf.id)::integer as confirmacoes,
    round(
        (o.gravidade * c.peso_risco * (1 + ln(1 + count(cf.id))))::numeric, 2
    ) as prioridade
from public.ocorrencias o
join public.categorias c on c.id = o.categoria_id
join public.status s on s.id = o.status_id
left join identidade.contas ct on ct.id = o.usuario_id
left join public.confirmacoes_ocorrencia cf on cf.ocorrencia_id = o.id
group by o.id, c.id, s.id, ct.id;

create view public.vw_midias_publicas
with (security_barrier = true) as
select id, ocorrencia_id, url_foto, enviado_em
from public.midias_ocorrencia
where removida = false;

-- Histórico visível a todos (o site mostra no detalhe); sem dados de quem alterou.
create view public.vw_historico_publico
with (security_barrier = true) as
select h.id,
       h.ocorrencia_id,
       sa.nome as status_anterior,
       sn.nome as novo_status,
       h.observacao,
       h.data_atualizacao
from public.historico_status h
left join public.status sa on sa.id = h.status_anterior
join public.status sn on sn.id = h.novo_status;

-- Ranking por bairro (view comum: sempre atualizado, sem precisar de pg_cron)
create view public.vw_ranking_regioes
with (security_barrier = true) as
select
    coalesce(nullif(btrim(bairro), ''), 'Bairro não informado') as bairro,
    count(*)::integer      as qtd_ocorrencias,
    sum(prioridade)        as prioridade_total,
    max(prioridade)        as maior_prioridade
from public.vw_ocorrencias
where status <> 'resolvido'
group by 1;

-- ---------------------------------------------------------------------
-- 6) RPCs
-- ---------------------------------------------------------------------

-- 6.1 Conta e username -------------------------------------------------
create or replace function public.minha_conta()
returns jsonb
language plpgsql
stable
security definer
set search_path = identidade, public, pg_temp
as $$
declare
    v_uid uuid := auth.uid();
    c identidade.contas%rowtype;
begin
    if v_uid is null then
        raise exception 'Autenticação necessária' using errcode = '42501';
    end if;
    select * into c from identidade.contas where id = v_uid;
    if not found then
        return jsonb_build_object('username', null, 'tem_telefone', false,
                                  'telefone_mascarado', null);
    end if;
    return jsonb_build_object(
        'username', c.username,
        'tem_telefone', c.telefone is not null,
        'telefone_mascarado',
            case when c.telefone is null then null
                 else '+55 (' || substr(c.telefone, 4, 2) || ') *****-' || right(c.telefone, 4) end
    );
end;
$$;

-- 'ok' | 'invalido' | 'reservado' | 'em_uso'
create or replace function public.username_disponivel(p_username text)
returns text
language plpgsql
stable
security definer
set search_path = identidade, public, pg_temp
as $$
declare
    v_u text := lower(btrim(coalesce(p_username, '')));
begin
    if auth.uid() is null then
        raise exception 'Autenticação necessária' using errcode = '42501';
    end if;
    if v_u !~ '^[a-z][a-z0-9_]{2,19}$' then return 'invalido'; end if;
    if exists (select 1 from identidade.usernames_reservados where username = v_u) then
        return 'reservado';
    end if;
    if exists (select 1 from identidade.contas where lower(username) = v_u) then
        return 'em_uso';
    end if;
    return 'ok';
end;
$$;

-- Define o username UMA única vez
create or replace function public.definir_username(p_username text)
returns text
language plpgsql
security definer
set search_path = identidade, public, pg_temp
as $$
declare
    v_uid uuid := auth.uid();
    v_u   text := lower(btrim(coalesce(p_username, '')));
    c     identidade.contas%rowtype;
begin
    if v_uid is null then
        raise exception 'Autenticação necessária' using errcode = '42501';
    end if;
    if v_u !~ '^[a-z][a-z0-9_]{2,19}$' then
        raise exception 'username_invalido' using errcode = '22023';
    end if;
    if exists (select 1 from identidade.usernames_reservados where username = v_u) then
        raise exception 'username_reservado' using errcode = '22023';
    end if;

    insert into identidade.contas (id) values (v_uid) on conflict (id) do nothing;
    select * into c from identidade.contas where id = v_uid for update;

    if c.username is not null then
        raise exception 'username_ja_definido' using errcode = '23505';
    end if;
    if c.telefone is null then
        raise exception 'telefone_obrigatorio' using errcode = '22023';
    end if;

    begin
        update identidade.contas
           set username = v_u, username_definido_em = now()
         where id = v_uid;
    exception when unique_violation then
        raise exception 'username_em_uso' using errcode = '23505';
    end;

    update public.perfis set nome = v_u where id = v_uid;
    return v_u;
end;
$$;

-- Contas antigas / criadas pelo painel, sem telefone (só se estiver vazio)
create or replace function public.definir_telefone(p_telefone text)
returns void
language plpgsql
security definer
set search_path = identidade, public, pg_temp
as $$
declare
    v_uid uuid := auth.uid();
    v_tel text := identidade.normalizar_telefone(p_telefone);
begin
    if v_uid is null then
        raise exception 'Autenticação necessária' using errcode = '42501';
    end if;
    if v_tel is null then
        raise exception 'telefone_invalido' using errcode = '22023';
    end if;
    insert into identidade.contas (id) values (v_uid) on conflict (id) do nothing;
    begin
        update identidade.contas set telefone = v_tel
         where id = v_uid and telefone is null;
    exception when unique_violation then
        raise exception 'telefone_em_uso' using errcode = '23505';
    end;
end;
$$;

-- 6.2 Busca por proximidade -------------------------------------------
create or replace function public.buscar_proximas(
    p_lat          double precision,
    p_lng          double precision,
    p_categoria_id integer default null,
    p_raio_m       integer default 50
)
returns table (
    id bigint, titulo varchar, categoria varchar, status varchar,
    confirmacoes integer, prioridade numeric, distancia_m integer
)
language plpgsql
stable
security definer
set search_path = public, extensions, pg_temp
as $$
begin
    if p_lat is null or p_lng is null
       or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
        raise exception 'Coordenadas inválidas' using errcode = '22023';
    end if;
    if p_raio_m is null or p_raio_m < 1 or p_raio_m > 5000 then
        raise exception 'Raio inválido (1..5000 m)' using errcode = '22023';
    end if;
    if p_categoria_id is not null
       and not exists (select 1 from public.categorias c where c.id = p_categoria_id) then
        raise exception 'Categoria inválida' using errcode = '22023';
    end if;

    return query
    select
        v.id, v.titulo, v.categoria, v.status, v.confirmacoes, v.prioridade,
        round(extensions.st_distance(
            o.localizacao,
            extensions.st_setsrid(extensions.st_makepoint(p_lng, p_lat), 4326)::extensions.geography
        ))::integer as distancia_m
    from public.vw_ocorrencias v
    join public.ocorrencias o on o.id = v.id
    where v.status <> 'resolvido'
      and (p_categoria_id is null or v.categoria_id = p_categoria_id)
      and extensions.st_dwithin(
          o.localizacao,
          extensions.st_setsrid(extensions.st_makepoint(p_lng, p_lat), 4326)::extensions.geography,
          p_raio_m)
    order by distancia_m;
end;
$$;

-- 6.3 Criar ocorrência -------------------------------------------------
-- Troca a assinatura antiga (8 parâmetros) pela nova (12), com rua/número/bairro/CEP.
drop function if exists public.criar_ocorrencia_com_foto(
    varchar, text, smallint, double precision, double precision, varchar, integer, varchar);

create or replace function public.criar_ocorrencia_com_foto(
    p_titulo       varchar,
    p_descricao    text,
    p_gravidade    smallint,
    p_latitude     double precision,
    p_longitude    double precision,
    p_endereco     varchar,
    p_categoria_id integer,
    p_url_foto     varchar default null,
    p_rua          varchar default null,
    p_numero       varchar default null,
    p_bairro       varchar default null,
    p_cep          varchar default null
)
returns bigint
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
    v_id      bigint;
    v_usuario uuid := auth.uid();
    v_status  integer;
    v_cep     text;
    -- limites de Teixeira de Freitas - BA (os mesmos do mapa no site)
    c_sul   constant double precision := -17.75;
    c_norte constant double precision := -17.35;
    c_oeste constant double precision := -39.95;
    c_leste constant double precision := -39.55;
begin
    if v_usuario is null then
        raise exception 'Autenticação necessária' using errcode = '42501';
    end if;
    if not exists (select 1 from public.perfis p where p.id = v_usuario) then
        raise exception 'Perfil do usuário não encontrado' using errcode = '42501';
    end if;
    if p_categoria_id is null
       or not exists (select 1 from public.categorias where id = p_categoria_id) then
        raise exception 'Categoria inválida' using errcode = '22023';
    end if;
    if p_titulo is null or length(trim(p_titulo)) not between 5 and 120 then
        raise exception 'Título deve ter entre 5 e 120 caracteres' using errcode = '22023';
    end if;
    if p_descricao is not null
       and (length(p_descricao) > 2000 or length(trim(p_descricao)) = 0) then
        raise exception 'Descrição inválida' using errcode = '22023';
    end if;
    if p_gravidade is null or p_gravidade not between 1 and 5 then
        raise exception 'Gravidade inválida' using errcode = '22023';
    end if;
    if p_latitude is null or p_longitude is null
       or p_latitude not between -90 and 90 or p_longitude not between -180 and 180 then
        raise exception 'Coordenadas inválidas' using errcode = '22023';
    end if;
    if p_latitude not between c_sul and c_norte
       or p_longitude not between c_oeste and c_leste then
        raise exception 'Local fora de Teixeira de Freitas' using errcode = '22023';
    end if;
    if p_endereco is not null
       and (length(p_endereco) > 200 or length(trim(p_endereco)) = 0) then
        raise exception 'Endereço inválido' using errcode = '22023';
    end if;
    if length(coalesce(p_rua, '')) > 150 or length(coalesce(p_numero, '')) > 20
       or length(coalesce(p_bairro, '')) > 100 then
        raise exception 'Endereço inválido' using errcode = '22023';
    end if;

    v_cep := regexp_replace(coalesce(p_cep, ''), '\D', '', 'g');
    if v_cep = '' then
        v_cep := null;
    elsif length(v_cep) = 8 then
        v_cep := substr(v_cep, 1, 5) || '-' || substr(v_cep, 6);
    else
        raise exception 'CEP inválido' using errcode = '22023';
    end if;

    if p_url_foto is not null
       and (length(p_url_foto) > 500 or p_url_foto !~* '^https?://[^[:space:]]+$') then
        raise exception 'URL de foto inválida' using errcode = '22023';
    end if;

    select id into v_status from public.status where nome = 'registrado';
    if v_status is null then
        raise exception 'Status inicial "registrado" não configurado' using errcode = 'P0001';
    end if;

    insert into public.ocorrencias (
        usuario_id, categoria_id, status_id, titulo, descricao, gravidade,
        latitude, longitude, endereco, rua, numero, bairro, cep
    )
    values (
        v_usuario, p_categoria_id, v_status, trim(p_titulo),
        nullif(trim(p_descricao), ''), p_gravidade, p_latitude, p_longitude,
        nullif(trim(p_endereco), ''), nullif(trim(p_rua), ''),
        nullif(trim(p_numero), ''), nullif(trim(p_bairro), ''), v_cep
    )
    returning id into v_id;

    if p_url_foto is not null then
        insert into public.midias_ocorrencia (ocorrencia_id, usuario_id, url_foto)
        values (v_id, v_usuario, trim(p_url_foto));
    end if;

    return v_id;
end;
$$;

-- 6.4 Fotos extras (a 1ª vai junto com a criação) ----------------------
create or replace function public.adicionar_foto_ocorrencia(
    p_ocorrencia_id bigint,
    p_url_foto      varchar
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
    v_uid uuid := auth.uid();
begin
    if v_uid is null then
        raise exception 'Autenticação necessária' using errcode = '42501';
    end if;
    if not exists (
        select 1 from public.ocorrencias
         where id = p_ocorrencia_id and usuario_id = v_uid
    ) then
        raise exception 'Somente o autor pode anexar fotos' using errcode = '42501';
    end if;
    insert into public.midias_ocorrencia (ocorrencia_id, usuario_id, url_foto)
    values (p_ocorrencia_id, v_uid, btrim(p_url_foto));
end;
$$;

-- 6.5 Gestor: mudar status e ocultar foto -----------------------------
create or replace function public.mudar_status(
    p_ocorrencia_id  bigint,
    p_novo_status_id integer,
    p_observacao     text default null
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
    v_atual   integer;
    v_usuario uuid := auth.uid();
begin
    if v_usuario is null or not public.is_gestor() then
        raise exception 'Apenas gestores podem alterar o status' using errcode = '42501';
    end if;
    if p_ocorrencia_id is null then
        raise exception 'Identificador da ocorrência inválido' using errcode = '22023';
    end if;
    if p_novo_status_id is null
       or not exists (select 1 from public.status where id = p_novo_status_id) then
        raise exception 'Status inválido' using errcode = '22023';
    end if;
    if p_observacao is not null and length(p_observacao) > 1000 then
        raise exception 'Observação muito longa (máx. 1000)' using errcode = '22001';
    end if;

    select status_id into v_atual
      from public.ocorrencias where id = p_ocorrencia_id for update;
    if not found then
        raise exception 'Ocorrência não encontrada' using errcode = 'P0002';
    end if;
    if v_atual = p_novo_status_id then
        raise exception 'A ocorrência já está nesse status' using errcode = '22023';
    end if;

    insert into public.historico_status (
        ocorrencia_id, status_anterior, novo_status, alterado_por, observacao
    )
    values (p_ocorrencia_id, v_atual, p_novo_status_id, v_usuario,
            nullif(trim(p_observacao), ''));

    update public.ocorrencias set status_id = p_novo_status_id
     where id = p_ocorrencia_id;
end;
$$;

create or replace function public.ocultar_midia(p_midia_id bigint)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
    v_uid uuid := auth.uid();
begin
    if v_uid is null or not public.is_gestor() then
        raise exception 'Apenas gestores podem ocultar fotos' using errcode = '42501';
    end if;
    update public.midias_ocorrencia
       set removida = true, removida_por = v_uid, removida_em = now()
     where id = p_midia_id and removida = false;
    if not found then
        raise exception 'Foto não encontrada' using errcode = 'P0002';
    end if;
end;
$$;

-- ---------------------------------------------------------------------
-- 7) RLS E PRIVILÉGIOS
-- ---------------------------------------------------------------------
alter table public.categorias              enable row level security;
alter table public.status                  enable row level security;
alter table public.perfis                  enable row level security;
alter table public.ocorrencias             enable row level security;
alter table public.midias_ocorrencia       enable row level security;
alter table public.confirmacoes_ocorrencia enable row level security;
alter table public.historico_status        enable row level security;

grant usage on schema public to anon, authenticated;

revoke all on public.categorias, public.status, public.perfis,
    public.ocorrencias, public.midias_ocorrencia,
    public.confirmacoes_ocorrencia, public.historico_status
from anon, authenticated;

revoke all on public.vw_ocorrencias, public.vw_perfis_publicos,
    public.vw_midias_publicas, public.vw_historico_publico,
    public.vw_ranking_regioes
from anon, authenticated;

-- leitura pública
grant select on public.categorias, public.status to anon, authenticated;
grant select on public.vw_ocorrencias, public.vw_perfis_publicos,
    public.vw_midias_publicas, public.vw_historico_publico,
    public.vw_ranking_regioes
to anon, authenticated;

-- perfis: cada um lê o seu; gestor lê todos; ninguém edita direto
-- (o nome público só muda via definir_username, evitando falsificar identidade)
grant select on public.perfis to authenticated;
-- gestor consulta o histórico completo (com "alterado_por")
grant select on public.historico_status to authenticated;
-- confirmações: SELECT é necessário porque o DELETE filtra por colunas
grant select, insert, delete on public.confirmacoes_ocorrencia to authenticated;

grant usage, select on all sequences in schema public to authenticated;

drop policy if exists "categorias leitura"             on public.categorias;
drop policy if exists "status leitura"                 on public.status;
drop policy if exists "perfil proprio"                 on public.perfis;
drop policy if exists "gestor consulta perfis"         on public.perfis;
drop policy if exists "editar nome proprio"            on public.perfis;
drop policy if exists "gestor consulta historico"      on public.historico_status;
drop policy if exists "gestor modera midia"            on public.midias_ocorrencia;
drop policy if exists "confirmar ocorrencia"           on public.confirmacoes_ocorrencia;
drop policy if exists "desfazer confirmacao propria"   on public.confirmacoes_ocorrencia;
drop policy if exists "ver confirmacao propria"        on public.confirmacoes_ocorrencia;

create policy "categorias leitura" on public.categorias
    for select to anon, authenticated using (true);
create policy "status leitura" on public.status
    for select to anon, authenticated using (true);

create policy "perfil proprio" on public.perfis
    for select to authenticated using (id = auth.uid());
create policy "gestor consulta perfis" on public.perfis
    for select to authenticated using (public.is_gestor());

create policy "gestor consulta historico" on public.historico_status
    for select to authenticated using (public.is_gestor());

create policy "ver confirmacao propria" on public.confirmacoes_ocorrencia
    for select to authenticated using (usuario_id = auth.uid());
create policy "confirmar ocorrencia" on public.confirmacoes_ocorrencia
    for insert to authenticated
    with check (usuario_id = auth.uid() and public.pode_confirmar(ocorrencia_id));
create policy "desfazer confirmacao propria" on public.confirmacoes_ocorrencia
    for delete to authenticated using (usuario_id = auth.uid());

-- funções chamáveis pela API
revoke all on function
    public.minha_conta(), public.username_disponivel(text),
    public.definir_username(text), public.definir_telefone(text),
    public.mudar_status(bigint, integer, text), public.ocultar_midia(bigint),
    public.adicionar_foto_ocorrencia(bigint, varchar),
    public.criar_ocorrencia_com_foto(varchar, text, smallint, double precision,
        double precision, varchar, integer, varchar, varchar, varchar, varchar, varchar),
    public.buscar_proximas(double precision, double precision, integer, integer)
from public, anon;

grant execute on function
    public.minha_conta(), public.username_disponivel(text),
    public.definir_username(text), public.definir_telefone(text),
    public.mudar_status(bigint, integer, text), public.ocultar_midia(bigint),
    public.adicionar_foto_ocorrencia(bigint, varchar),
    public.criar_ocorrencia_com_foto(varchar, text, smallint, double precision,
        double precision, varchar, integer, varchar, varchar, varchar, varchar, varchar)
to authenticated;

grant execute on function
    public.buscar_proximas(double precision, double precision, integer, integer)
to anon, authenticated;

-- ---------------------------------------------------------------------
-- 8) STORAGE (fotos)
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('fotos-ocorrencias', 'fotos-ocorrencias', true, 5242880,
        array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update
set file_size_limit = excluded.file_size_limit,
    allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "fotos: leitura publica"        on storage.objects;
drop policy if exists "fotos: upload na propria pasta" on storage.objects;
drop policy if exists "fotos: apagar as proprias"     on storage.objects;
drop policy if exists "fotos: gestor remove"          on storage.objects;

create policy "fotos: leitura publica" on storage.objects
    for select to anon, authenticated
    using (bucket_id = 'fotos-ocorrencias');

create policy "fotos: upload na propria pasta" on storage.objects
    for insert to authenticated
    with check (bucket_id = 'fotos-ocorrencias'
                and (storage.foldername(name))[1] = auth.uid()::text);

create policy "fotos: apagar as proprias" on storage.objects
    for delete to authenticated
    using (bucket_id = 'fotos-ocorrencias'
           and (storage.foldername(name))[1] = auth.uid()::text);

create policy "fotos: gestor remove" on storage.objects
    for delete to authenticated
    using (bucket_id = 'fotos-ocorrencias' and public.is_gestor());

-- ---------------------------------------------------------------------
-- 9) REALTIME (broadcast privado no canal "mapa-ocorrencias")
-- ---------------------------------------------------------------------
do $$
begin
    if to_regclass('realtime.messages') is not null then
        execute 'drop policy if exists "escutar broadcast publico" on realtime.messages';
        execute $p$
            create policy "escutar broadcast publico" on realtime.messages
                for select to anon, authenticated
                using (realtime.topic() = 'mapa-ocorrencias' and extension = 'broadcast')
        $p$;
    end if;
end $$;

create or replace function public.fn_broadcast_ocorrencia()
returns trigger
language plpgsql
security definer
set search_path = public, realtime, pg_temp
as $$
declare
    v_id     bigint;
    v_evento text;
begin
    if tg_table_name = 'ocorrencias' then
        v_id := case when tg_op = 'DELETE' then old.id else new.id end;
        v_evento := 'ocorrencia_' || lower(tg_op);
    else
        v_id := case when tg_op = 'DELETE' then old.ocorrencia_id else new.ocorrencia_id end;
        v_evento := 'confirmacao_alterada';
    end if;

    begin
        perform realtime.send(
            jsonb_build_object('ocorrencia_id', v_id, 'timestamp', now()),
            v_evento, 'mapa-ocorrencias', true
        );
    exception when others then
        -- Não impede o salvamento da ocorrência caso o Realtime não esteja habilitado
        null;
    end;
    return coalesce(new, old);
end;
$$;
revoke all on function public.fn_broadcast_ocorrencia() from public, anon, authenticated;

drop trigger if exists trg_broadcast_ocorrencias on public.ocorrencias;
create trigger trg_broadcast_ocorrencias
after insert or update or delete on public.ocorrencias
for each row execute function public.fn_broadcast_ocorrencia();

drop trigger if exists trg_broadcast_confirmacoes on public.confirmacoes_ocorrencia;
create trigger trg_broadcast_confirmacoes
after insert or delete on public.confirmacoes_ocorrencia
for each row execute function public.fn_broadcast_ocorrencia();

-- ---------------------------------------------------------------------
-- 10) PAINEL DA GESTÃO (aba exclusiva do gestor)
-- ---------------------------------------------------------------------
-- Só responde para gestor. Traz indicadores e a atividade recente COM o
-- nome de quem alterou cada status (dado que o público nunca vê).
create or replace function public.painel_gestao()
returns jsonb
language plpgsql
stable
security definer
set search_path = public, identidade, pg_temp
as $$
begin
    if auth.uid() is null or not public.is_gestor() then
        raise exception 'Apenas gestores podem ver o painel' using errcode = '42501';
    end if;

    return jsonb_build_object(
        'por_status', (
            select coalesce(jsonb_agg(jsonb_build_object('status', s.nome, 'qtd', coalesce(q.qtd, 0))
                                      order by s.ordem), '[]'::jsonb)
              from public.status s
              left join (select status_id, count(*) as qtd
                           from public.ocorrencias group by status_id) q on q.status_id = s.id
        ),
        'por_categoria', (
            select coalesce(jsonb_agg(jsonb_build_object('categoria', c.nome, 'ativas', coalesce(q.ativas, 0))
                                      order by coalesce(q.ativas, 0) desc, c.nome), '[]'::jsonb)
              from public.categorias c
              left join (select o.categoria_id,
                                count(*) filter (where s.nome <> 'resolvido') as ativas
                           from public.ocorrencias o
                           join public.status s on s.id = o.status_id
                          group by o.categoria_id) q on q.categoria_id = c.id
        ),
        'paradas_3_dias', (
            select count(*) from public.ocorrencias o
              join public.status s on s.id = o.status_id
             where s.nome = 'registrado' and o.criado_em < now() - interval '3 days'
        ),
        'tempo_medio_dias', (
            select round((avg(extract(epoch from (h.quando - o.criado_em))) / 86400)::numeric, 1)
              from public.ocorrencias o
              join public.status s on s.id = o.status_id and s.nome = 'resolvido'
              join lateral (select max(data_atualizacao) as quando
                              from public.historico_status
                             where ocorrencia_id = o.id and novo_status = o.status_id) h on true
        ),
        'atividade', (
            select coalesce(jsonb_agg(to_jsonb(t) order by t.data desc), '[]'::jsonb)
              from (
                select h.ocorrencia_id, o.titulo, sa.nome as de, sn.nome as para,
                       h.observacao as obs, coalesce(ct.username, 'gestão') as por,
                       h.data_atualizacao as data
                  from public.historico_status h
                  join public.ocorrencias o on o.id = h.ocorrencia_id
                  left join public.status sa on sa.id = h.status_anterior
                  join public.status sn on sn.id = h.novo_status
                  left join identidade.contas ct on ct.id = h.alterado_por
                 where h.status_anterior is not null
                 order by h.data_atualizacao desc
                 limit 15
              ) t
        )
    );
end;
$$;
revoke all on function public.painel_gestao() from public, anon;
grant execute on function public.painel_gestao() to authenticated;

commit;

-- =====================================================================
-- DEPOIS DE RODAR
-- 1) Para tornar alguém gestor (rode no SQL Editor, trocando o e-mail):
--      update public.perfis set perfil = 'gestor'
--       where id = (select id from auth.users where email = 'gestor@exemplo.com');
-- 2) Painel Supabase (não é SQL):
--      Authentication > Email: exigir confirmação de e-mail
--      Authentication > Passwords: mínimo 8
--      Authentication > Attack Protection: CAPTCHA
--      Authentication > URL Configuration: Site URL do seu site
--      Settings > API > Exposed schemas: deixar somente "public"
-- =====================================================================
