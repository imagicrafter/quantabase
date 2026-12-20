-- 0096_curator_left_out.sql
--
-- Phase 0, slice 2: keep the curator's "left out" reasons per item.
--
-- The curator already writes one plain line for each part of a reply it
-- leaves out or repairs (a new page bulk mail may not make, a field too far
-- in the future, ...), but only their COUNT reached the run stats
-- (reply_parts_dropped), so finding why a page was not made meant guessing.
--
--   curator_left_out            the latest run's lines for each item
--   curator_left_out_record     the curator writes them (replaces the item's
--                               earlier lines: a re-run never stacks)
--   admin_item_left_out         an administrator reads them, with the item's
--                               outcome, its kept reason and any uncertain
--                               decisions (0062). Caller shape as in 0095.

create table if not exists workspace.curator_left_out (
    id          uuid        primary key default gen_random_uuid(),
    item_id     uuid        not null references workspace.source_items(id) on delete cascade,
    kind        text        not null,
    position    integer     not null,
    line        text        not null,
    recorded_at timestamptz not null default now(),
    constraint curator_left_out_kind_values check (kind in ('left_out', 'repaired')),
    constraint curator_left_out_line_len check (length(line) between 1 and 1000)
);

comment on table workspace.curator_left_out is
    'The curator''s latest left-out and repaired lines per item. Reached only '
    'through curator_left_out_record and admin_item_left_out.';

create index if not exists curator_left_out_item on workspace.curator_left_out (item_id, kind, position);

alter table workspace.curator_left_out enable row level security;
revoke all on workspace.curator_left_out from public;
revoke all on workspace.curator_left_out from anon, authenticated;


create or replace function workspace.curator_left_out_record(
    p_item_id  uuid,
    p_left_out text[],
    p_repaired text[]
)
returns void
language plpgsql
volatile
security definer
set search_path = workspace, pg_temp
as $$
begin
    if not exists (select 1 from workspace.source_items s where s.id = p_item_id) then
        raise exception 'no such item' using errcode = '22023';
    end if;

    delete from workspace.curator_left_out o where o.item_id = p_item_id;

    insert into workspace.curator_left_out (item_id, kind, position, line)
    select p_item_id, k.kind, l.n, left(l.line, 1000)
    from (values ('left_out', coalesce(p_left_out, array[]::text[])),
                 ('repaired', coalesce(p_repaired, array[]::text[]))) as k(kind, lines)
    cross join lateral unnest(k.lines) with ordinality as l(line, n)
    where l.n <= 100
      and length(btrim(coalesce(l.line, ''))) > 0;
end;
$$;

comment on function workspace.curator_left_out_record(uuid, text[], text[]) is
    'The curator''s left-out and repaired lines for one item, replacing its '
    'earlier ones. At most 100 lines per kind, 1000 characters per line.';


create or replace function workspace.admin_item_left_out(p_caller jsonb, p_item_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = workspace, pg_temp
as $$
declare
    v_item workspace.source_items%rowtype;
begin
    perform workspace._caller_admin(p_caller);

    select * into v_item from workspace.source_items s where s.id = p_item_id;
    if v_item.id is null then
        raise exception 'no item with that id' using errcode = '22023';
    end if;

    return jsonb_build_object(
        'item', jsonb_build_object(
            'id', v_item.id, 'source', v_item.source, 'title', v_item.title,
            'version', v_item.version, 'outcome', v_item.curator_outcome,
            'reason', v_item.curator_error, 'curated_at', v_item.curated_at),
        'left_out', coalesce((
            select jsonb_agg(o.line order by o.position) from workspace.curator_left_out o
            where o.item_id = p_item_id and o.kind = 'left_out'), '[]'::jsonb),
        'repaired', coalesce((
            select jsonb_agg(o.line order by o.position) from workspace.curator_left_out o
            where o.item_id = p_item_id and o.kind = 'repaired'), '[]'::jsonb),
        'uncertain', coalesce((
            select jsonb_agg(jsonb_build_object('decision', u.decision, 'proposals', u.proposals,
                                                'at', u.created_at) order by u.created_at desc)
            from workspace.curator_uncertain u where u.item_id = p_item_id), '[]'::jsonb));
end;
$$;

comment on function workspace.admin_item_left_out(jsonb, uuid) is
    'Administrators: why the curator left parts of one item out (latest run), '
    'with its outcome, kept reason and uncertain decisions.';


revoke all on function workspace.curator_left_out_record(uuid, text[], text[]) from public, anon, authenticated;
grant execute on function workspace.curator_left_out_record(uuid, text[], text[]) to kb_engine;
revoke all on function workspace.admin_item_left_out(jsonb, uuid) from public, anon, authenticated;
grant execute on function workspace.admin_item_left_out(jsonb, uuid) to kb_engine;
