-- 0106_engine_layout.sql
--
-- The owner's layout: what the Engine owner changed on top of the shipped
-- templates (own shelves, extra sections and fields, new names on screen,
-- hidden fields and sections), kept as ONE JSON document per version. The
-- database holds only what the owner changed, never a copy of the templates:
-- the Engine merges it with the shipped templates it runs
-- (engine/src/entities/layout.ts), so a new release's template changes still
-- arrive for everything the owner did not touch.
--
--   engine_layout_versions   every saved layout, newest = current. Append
--                            only (a trigger refuses update and delete): the
--                            history. A restore is a NEW version.
--   engine_layout_get()      one read for the Engine: chosen templates (the
--                            same answer as engine_templates_get), the
--                            current version, overlay and house style note.
--   engine_layout_usage()    what the pages hold (pages per shelf, field
--                            names in use per shelf): the facts the guard
--                            rails need.
--   app_layout_get / _version_get / _check   administrators read.
--   app_layout_apply / _restore              the Engine OWNER only.
--
-- The database cannot run the Engine's schema check, so it checks what it
-- can see (the owner, size, shape, a stale version, a shelf that holds pages,
-- a field that holds values) and the Engine checks the merged result before
-- calling apply. Any problem refuses the whole save with one reason per
-- line; nothing half-saves.
--
-- The house style note (13c) is stored beside the layout in the same version
-- row, so the history and a restore cover both. Nothing reads it yet.
--
-- Before this migration the Engine runs on the shipped templates exactly as
-- before (the Engine falls back when engine_layout_get is missing).

create table if not exists workspace.engine_layout_versions (
    version      integer     primary key check (version > 0),
    layout       jsonb       not null check (jsonb_typeof(layout) = 'object' and length(layout::text) <= 65536),
    house_style  text        not null default '' check (length(house_style) <= 600),
    note         text        not null default '' check (length(note) <= 200),
    created_at   timestamptz not null default now(),
    created_by   text        not null
);

comment on table workspace.engine_layout_versions is
    'The owner''s layout overlay, one row per saved version (newest is current). Append only.';

alter table workspace.engine_layout_versions enable row level security;
revoke all on workspace.engine_layout_versions from public;
revoke all on workspace.engine_layout_versions from anon, authenticated;

create or replace function workspace._engine_layout_append_only()
returns trigger
language plpgsql
set search_path = workspace, pg_temp
as $$
begin
    raise exception 'the layout history is append only' using errcode = '42501';
end;
$$;

drop trigger if exists engine_layout_versions_append_only on workspace.engine_layout_versions;
create trigger engine_layout_versions_append_only
    before update or delete on workspace.engine_layout_versions
    for each row execute function workspace._engine_layout_append_only();

-- ── reads ───────────────────────────────────────────────────────────────────

create or replace function workspace.engine_layout_get()
returns jsonb
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select jsonb_build_object(
        'templates',   to_jsonb(workspace.engine_templates_get()),
        'version',     coalesce(v.version, 0),
        'overlay',     coalesce(v.layout, '{}'::jsonb),
        'house_style', coalesce(v.house_style, ''))
    from (select 1) one
    left join lateral (select * from workspace.engine_layout_versions order by version desc limit 1) v on true;
$$;

-- Pages per shelf and the field names in use per shelf (deleted pages count:
-- a deleted page can be restored).
create or replace function workspace.engine_layout_usage()
returns jsonb
language sql
stable
security definer
set search_path = workspace, pg_temp
as $$
    select jsonb_build_object(
        'drawers', coalesce((select jsonb_object_agg(x.drawer, x.n)
                             from (select p.drawer, count(*) as n from workspace.pages p group by p.drawer) x), '{}'::jsonb),
        'fields',  coalesce((select jsonb_object_agg(y.drawer, y.names)
                             from (select p.drawer, jsonb_agg(distinct k.key) as names
                                   from workspace.pages p,
                                        jsonb_object_keys(case when jsonb_typeof(p.fields) = 'object' then p.fields else '{}'::jsonb end) as k(key)
                                   group by p.drawer) y), '{}'::jsonb));
$$;

-- ── the rules the database can check ────────────────────────────────────────

-- The field names a layout adds, per shelf id: {"<id>": {"<field>": "<kind>"}}.
-- An owner shelf's own fields, and the fields added to any shelf by edits.
create or replace function workspace._layout_fields(p_layout jsonb)
returns jsonb
language sql
immutable
set search_path = workspace, pg_temp
as $$
    select coalesce(jsonb_object_agg(t.id, t.f), '{}'::jsonb)
    from (
        select s->>'id' as id,
               coalesce((select jsonb_object_agg(f->>'name', f->>'kind') from jsonb_array_elements(coalesce(s->'fields', '[]'::jsonb)) f), '{}'::jsonb) as f
        from jsonb_array_elements(case when jsonb_typeof(p_layout->'shelves') = 'array' then p_layout->'shelves' else '[]'::jsonb end) s
        union all
        select e.key,
               coalesce((select jsonb_object_agg(f->>'name', f->>'kind') from jsonb_array_elements(coalesce(e.value->'add_fields', '[]'::jsonb)) f), '{}'::jsonb)
        from jsonb_each(case when jsonb_typeof(p_layout->'edits') = 'object' then p_layout->'edits' else '{}'::jsonb end) e
    ) t;
$$;

-- Plain reasons the layout may not replace the current one, one per element.
create or replace function workspace._layout_problems(p_prev jsonb, p_next jsonb, p_style text)
returns text[]
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_out    text[] := array[]::text[];
    v_usage  jsonb := workspace.engine_layout_usage();
    v_key    text;
    v_sid    jsonb;
    v_ids    text[];
    v_pages  integer;
    v_before jsonb := workspace._layout_fields(p_prev);
    v_after  jsonb := workspace._layout_fields(p_next);
    v_f      record;
begin
    if p_next is null or jsonb_typeof(p_next) <> 'object' then
        return array['The layout must be a JSON object.'];
    end if;
    if length(p_next::text) > 65536 then
        v_out := v_out || 'The layout is too large.'::text;
    end if;
    if length(coalesce(p_style, '')) > 600 then
        v_out := v_out || 'The house style is over 600 characters.'::text;
    end if;
    for v_key in select k from jsonb_object_keys(p_next) k loop
        if v_key not in ('shelves', 'edits') then
            v_out := v_out || format('The layout has a part the Engine does not know: %s.', left(v_key, 40));
        end if;
    end loop;
    if p_next ? 'shelves' and jsonb_typeof(p_next->'shelves') <> 'array' then
        return v_out || 'The shelves must be a list.'::text;
    end if;
    if p_next ? 'edits' and jsonb_typeof(p_next->'edits') <> 'object' then
        return v_out || 'The edits must be an object.'::text;
    end if;

    v_ids := array[]::text[];
    for v_sid in select s from jsonb_array_elements(coalesce(p_next->'shelves', '[]'::jsonb)) s loop
        if coalesce(v_sid->>'id', '') !~ '^[a-z][a-z-]{0,38}[a-z]$' then
            v_out := v_out || format('A shelf id is lower-case letters and hyphens, 2 to 40 characters (not "%s").', left(coalesce(v_sid->>'id', ''), 40));
        elsif v_sid->>'id' = any(v_ids) then
            v_out := v_out || format('The shelf id "%s" is used twice.', v_sid->>'id');
        end if;
        v_ids := v_ids || coalesce(v_sid->>'id', '');
    end loop;

    -- A shelf that held pages is never removed.
    for v_sid in select s from jsonb_array_elements(coalesce(p_prev->'shelves', '[]'::jsonb)) s loop
        if not (v_sid->>'id') = any(v_ids) then
            v_pages := coalesce((v_usage->'drawers'->>(v_sid->>'id'))::integer, 0);
            if v_pages > 0 then
                v_out := v_out || format('The shelf "%s" holds %s page%s and cannot be removed.',
                                         v_sid->>'label', v_pages, case when v_pages = 1 then '' else 's' end);
            end if;
        end if;
    end loop;

    -- A field that holds values on pages keeps its name and kind (hide it instead).
    for v_f in
        select d.key as shelf, f.key as field, f.value #>> '{}' as kind
        from jsonb_each(v_before) d, jsonb_each(d.value) f
    loop
        if (v_usage->'fields'->v_f.shelf) ? v_f.field then
            if not coalesce((v_after->v_f.shelf) ? v_f.field, false) then
                v_out := v_out || format('%s: the field "%s" holds values on pages and cannot be removed. Hide it instead.', v_f.shelf, v_f.field);
            elsif (v_after->v_f.shelf->>v_f.field) is distinct from v_f.kind then
                v_out := v_out || format('%s: the field "%s" holds values, so its kind cannot change.', v_f.shelf, v_f.field);
            end if;
        end if;
    end loop;
    return v_out;
end;
$$;

-- ── reads for administrators ────────────────────────────────────────────────

create or replace function workspace.app_layout_get(p_email text)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._admin_require(p_email);
    v_cur workspace.engine_layout_versions%rowtype;
begin
    select * into v_cur from workspace.engine_layout_versions order by version desc limit 1;
    return jsonb_build_object(
        'version',     coalesce(v_cur.version, 0),
        'overlay',     coalesce(v_cur.layout, '{}'::jsonb),
        'house_style', coalesce(v_cur.house_style, ''),
        'is_owner',    lower(btrim(v_who.email)) is not distinct from workspace._engine_owner_email(),
        'history',     coalesce((select jsonb_agg(jsonb_build_object(
                                    'version', h.version, 'at', h.created_at, 'by', h.created_by, 'note', h.note)
                                 order by h.version desc)
                         from (select * from workspace.engine_layout_versions order by version desc limit 50) h), '[]'::jsonb));
end;
$$;

create or replace function workspace.app_layout_version_get(p_email text, p_version integer)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._admin_require(p_email);
    v_row workspace.engine_layout_versions%rowtype;
begin
    select * into v_row from workspace.engine_layout_versions where version = p_version;
    if not found then
        raise exception 'no such layout version' using errcode = '22023';
    end if;
    return jsonb_build_object('version', v_row.version, 'overlay', v_row.layout, 'house_style', v_row.house_style,
                              'at', v_row.created_at, 'by', v_row.created_by, 'note', v_row.note);
end;
$$;

-- What the database would refuse about this layout, without saving anything.
create or replace function workspace.app_layout_check(p_email text, p_layout jsonb, p_house_style text default null)
returns text[]
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._admin_require(p_email);
    v_cur workspace.engine_layout_versions%rowtype;
begin
    select * into v_cur from workspace.engine_layout_versions order by version desc limit 1;
    return workspace._layout_problems(coalesce(v_cur.layout, '{}'::jsonb), p_layout, coalesce(p_house_style, v_cur.house_style, ''));
end;
$$;

-- ── writes: the Engine owner only ───────────────────────────────────────────

create or replace function workspace._layout_store(
    p_who      workspace.principals,
    p_layout   jsonb,
    p_style    text,
    p_expected integer,
    p_note     text
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_cur      workspace.engine_layout_versions%rowtype;
    v_style    text;
    v_problems text[];
    v_next     integer;
begin
    perform pg_advisory_xact_lock(hashtext('engine_layout'));
    select * into v_cur from workspace.engine_layout_versions order by version desc limit 1;
    if coalesce(v_cur.version, 0) is distinct from coalesce(p_expected, -1) then
        raise exception 'The layout changed since you opened it. Reload and try again.' using errcode = '22023';
    end if;
    v_style := coalesce(p_style, v_cur.house_style, '');
    v_problems := workspace._layout_problems(coalesce(v_cur.layout, '{}'::jsonb), p_layout, v_style);
    if cardinality(v_problems) > 0 then
        raise exception '%', array_to_string(v_problems, E'\n') using errcode = '22023';
    end if;
    if v_cur.version is not null and v_cur.layout = p_layout and v_cur.house_style = v_style then
        return jsonb_build_object('version', v_cur.version, 'changed', false);
    end if;
    v_next := coalesce(v_cur.version, 0) + 1;
    insert into workspace.engine_layout_versions (version, layout, house_style, note, created_by)
    values (v_next, p_layout, v_style, left(coalesce(p_note, ''), 200), lower(btrim(p_who.email)));
    return jsonb_build_object('version', v_next, 'changed', true);
end;
$$;

create or replace function workspace.app_layout_apply(
    p_email            text,
    p_layout           jsonb,
    p_house_style      text,
    p_expected_version integer,
    p_note             text default null
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._engine_owner_require(p_email);
begin
    return workspace._layout_store(v_who, p_layout, p_house_style, p_expected_version, p_note);
end;
$$;

-- An earlier version, saved again as the newest (the history keeps everything).
create or replace function workspace.app_layout_restore(p_email text, p_version integer, p_expected_version integer)
returns jsonb
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_who workspace.principals%rowtype := workspace._engine_owner_require(p_email);
    v_old workspace.engine_layout_versions%rowtype;
begin
    select * into v_old from workspace.engine_layout_versions where version = p_version;
    if not found then
        raise exception 'no such layout version' using errcode = '22023';
    end if;
    return workspace._layout_store(v_who, v_old.layout, v_old.house_style, p_expected_version,
                                   format('restored from version %s', p_version));
end;
$$;

-- ── who may call ────────────────────────────────────────────────────────────

revoke all on function workspace._engine_layout_append_only() from public;
revoke all on function workspace._layout_fields(jsonb) from public;
revoke all on function workspace._layout_fields(jsonb) from anon, authenticated;
revoke all on function workspace._layout_problems(jsonb, jsonb, text) from public;
revoke all on function workspace._layout_problems(jsonb, jsonb, text) from anon, authenticated;
revoke all on function workspace._layout_store(workspace.principals, jsonb, text, integer, text) from public;
revoke all on function workspace._layout_store(workspace.principals, jsonb, text, integer, text) from anon, authenticated;

revoke all on function workspace.engine_layout_get() from public;
revoke all on function workspace.engine_layout_get() from anon, authenticated;
grant execute on function workspace.engine_layout_get() to kb_engine;
revoke all on function workspace.engine_layout_usage() from public;
revoke all on function workspace.engine_layout_usage() from anon, authenticated;
grant execute on function workspace.engine_layout_usage() to kb_engine;
revoke all on function workspace.app_layout_get(text) from public;
revoke all on function workspace.app_layout_get(text) from anon, authenticated;
grant execute on function workspace.app_layout_get(text) to kb_engine;
revoke all on function workspace.app_layout_version_get(text, integer) from public;
revoke all on function workspace.app_layout_version_get(text, integer) from anon, authenticated;
grant execute on function workspace.app_layout_version_get(text, integer) to kb_engine;
revoke all on function workspace.app_layout_check(text, jsonb, text) from public;
revoke all on function workspace.app_layout_check(text, jsonb, text) from anon, authenticated;
grant execute on function workspace.app_layout_check(text, jsonb, text) to kb_engine;
revoke all on function workspace.app_layout_apply(text, jsonb, text, integer, text) from public;
revoke all on function workspace.app_layout_apply(text, jsonb, text, integer, text) from anon, authenticated;
grant execute on function workspace.app_layout_apply(text, jsonb, text, integer, text) to kb_engine;
revoke all on function workspace.app_layout_restore(text, integer, integer) from public;
revoke all on function workspace.app_layout_restore(text, integer, integer) from anon, authenticated;
grant execute on function workspace.app_layout_restore(text, integer, integer) to kb_engine;

-- ROLLBACK
-- drop function if exists workspace.app_layout_restore(text, integer, integer);
-- drop function if exists workspace.app_layout_apply(text, jsonb, text, integer, text);
-- drop function if exists workspace.app_layout_check(text, jsonb, text);
-- drop function if exists workspace.app_layout_version_get(text, integer);
-- drop function if exists workspace.app_layout_get(text);
-- drop function if exists workspace._layout_store(workspace.principals, jsonb, text, integer, text);
-- drop function if exists workspace._layout_problems(jsonb, jsonb, text);
-- drop function if exists workspace._layout_fields(jsonb);
-- drop function if exists workspace.engine_layout_usage();
-- drop function if exists workspace.engine_layout_get();
-- drop table if exists workspace.engine_layout_versions;
-- drop function if exists workspace._engine_layout_append_only();
