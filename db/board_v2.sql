-- ============================================================================
-- board v2: миссия, покрытие оракула, приёмка.  Применить после board_v1.sql.
-- ============================================================================
-- Зачем это здесь
-- --------------
-- Нарезка карточек вернулась к тому, кто держит замысел. Значит нужны три
-- вещи, которых у доски не было:
--   1. карточка должна принадлежать миссии, а не быть одинокой строкой;
--   2. должно быть видно, какой пункт критерия закрывает какая карточка, и
--      какие пункты не закрыты никем — до начала работы, а не на приёмке;
--   3. приёмка миссии — событие, а не разговор: подпись невозможна, пока
--      хоть одна карточка миссии не закрыта.
--
-- Оракула здесь нет и быть не может: в базу попадают только метки пунктов
-- (p_clauses) и метки, которые карточка на себя берёт (covers). Текст
-- критерия живёт там, где его пишут, — вне этого репозитория.
-- ============================================================================

alter table board_items add column if not exists mission text;
alter table board_items add column if not exists covers  text[] not null default '{}';

create index if not exists board_items_mission_idx on board_items (mission, opened_at desc);
create index if not exists board_items_covers_idx  on board_items using gin (covers);

-- --------------------------------------------------------------- нарезка ----
-- Сигнатура изменилась, поэтому старую функцию снимаем, а не перегружаем:
-- две почти одинаковые board_new — это гарантированный вызов не той.
drop function if exists board_new(text, jsonb, text, text, jsonb, text, uuid[], text, text, text);

create or replace function board_new(
    p_title     text,
    p_steps     jsonb,
    p_repo      text   default null,
    p_assignee  text   default null,
    p_scope     jsonb  default '{}'::jsonb,
    p_accept    text   default null,
    p_deps      uuid[] default '{}'::uuid[],
    p_target    text   default null,
    p_kind      text   default null,
    p_by        text   default null,
    p_mission   text   default null,
    p_covers    text[] default '{}'::text[]
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare t relay_tasks;
begin
    insert into relay_tasks (kind, title, steps, target_host, created_by, status)
    values (p_kind, p_title, coalesce(p_steps, '[]'::jsonb), p_target, p_by, 'held')
    returning * into t;

    insert into board_items (task_id, repo, assignee, scope, acceptance, depends_on, mission, covers)
    values (t.id, p_repo, p_assignee, coalesce(p_scope, '{}'::jsonb), p_accept,
            coalesce(p_deps, '{}'::uuid[]), p_mission, coalesce(p_covers, '{}'::text[]));

    perform board_release();

    insert into board_events (task_id, actor, kind, payload)
    values (t.id, coalesce(p_by, 'agent'), 'opened',
            jsonb_build_object('repo', p_repo, 'assignee', p_assignee,
                               'mission', p_mission, 'covers', to_jsonb(coalesce(p_covers, '{}'::text[])),
                               'deps', to_jsonb(coalesce(p_deps, '{}'::uuid[]))));

    return jsonb_build_object('id', t.id, 'state', (select status from relay_tasks where id = t.id));
end;
$$;

-- ------------------------------------------------------------- чтение -------
create or replace function board_brief(
    p_limit    int  default 20,
    p_state    text default null,
    p_assignee text default null
) returns setof jsonb
language sql stable security definer set search_path = public, extensions as $$
    select jsonb_build_object(
             'id',      t.id,
             'seq',     i.seq,
             'state',   t.status,
             'title',   left(coalesce(t.title, ''), 90),
             'who',     i.assignee,
             'repo',    i.repo,
             'mission', i.mission,
             'deps',    (select count(*) from unnest(i.depends_on) d
                           join relay_tasks x on x.id = d where x.status <> 'ok'),
             'q',       (select count(*) from board_questions q
                          where q.task_id = t.id and q.status = 'waiting'),
             'ev',      coalesce((select array_agg(k) from jsonb_object_keys(i.evidence) k),
                                 '{}'::text[]))
      from relay_tasks t
      join board_items i on i.task_id = t.id
     where (p_state is null or t.status = p_state)
       and (p_assignee is null or i.assignee = p_assignee)
     order by i.seq desc
     limit greatest(1, least(coalesce(p_limit, 20), 200));
$$;

-- Одна миссия целиком: те же короткие поля плюс что карточка на себя берёт.
create or replace function board_mission(p_mission text)
returns setof jsonb
language sql stable security definer set search_path = public, extensions as $$
    select jsonb_build_object(
             'id',     t.id,
             'seq',    i.seq,
             'state',  t.status,
             'title',  left(coalesce(t.title, ''), 90),
             'who',    i.assignee,
             'covers', to_jsonb(i.covers),
             'deps',   (select count(*) from unnest(i.depends_on) d
                          join relay_tasks x on x.id = d where x.status <> 'ok'),
             'q',      (select count(*) from board_questions q
                         where q.task_id = t.id and q.status = 'waiting'))
      from relay_tasks t
      join board_items i on i.task_id = t.id
     where i.mission = p_mission
     order by i.seq;
$$;

-- Миссии списком: что открыто, что ждёт ответа. Это то, что смотрят первым.
create or replace function board_missions()
returns setof jsonb
language sql stable security definer set search_path = public, extensions as $$
    select jsonb_build_object(
             'mission', i.mission,
             'cards',   count(*),
             'open',    count(*) filter (where t.status not in ('ok', 'cancelled')),
             'q',       (select count(*) from board_questions q
                          join board_items j on j.task_id = q.task_id
                         where j.mission = i.mission and q.status = 'waiting'))
      from board_items i
      join relay_tasks t on t.id = i.task_id
     where i.mission is not null
     group by i.mission
     order by i.mission;
$$;

-- ------------------------------------------------------------ покрытие ------
-- Главная проверка нарезки: у каждого пункта критерия есть карточка.
-- Зовётся до первой выдачи и на приёмке.
create or replace function board_coverage(p_mission text, p_clauses text[])
returns jsonb
language sql stable security definer set search_path = public, extensions as $$
    select jsonb_build_object(
             'mission', p_mission,
             'clauses', coalesce(array_length(p_clauses, 1), 0),
             'cards',   (select count(*) from board_items where mission = p_mission),
             'missing', coalesce((select jsonb_agg(c) from unnest(coalesce(p_clauses, '{}'::text[])) c
                                   where not exists (select 1 from board_items i
                                                      where i.mission = p_mission and c = any (i.covers))),
                                 '[]'::jsonb),
             'unknown', coalesce((select jsonb_agg(distinct cv) from board_items i, unnest(i.covers) cv
                                   where i.mission = p_mission
                                     and not (cv = any (coalesce(p_clauses, '{}'::text[])))),
                                 '[]'::jsonb));
$$;

-- -------------------------------------------------------------- приёмка -----
-- Подпись миссии. Пока хоть одна карточка не закрыта или висит вопрос —
-- приёмки нет, и это проверяет база, а не добросовестность.
create or replace function board_mission_close(
    p_mission text,
    p_verdict text,
    p_by      text default null,
    p_note    text default null
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare open_cards int;
declare open_q int;
begin
    if p_verdict not in ('accepted', 'rework') then
        raise exception 'bad verdict %', p_verdict using errcode = 'P0001';
    end if;

    select count(*) into open_cards
      from board_items i join relay_tasks t on t.id = i.task_id
     where i.mission = p_mission and t.status not in ('ok', 'cancelled');

    select count(*) into open_q
      from board_questions q join board_items i on i.task_id = q.task_id
     where i.mission = p_mission and q.status = 'waiting';

    if p_verdict = 'accepted' and (open_cards > 0 or open_q > 0) then
        return jsonb_build_object('ok', false, 'reason', 'not_ready',
                                  'open_cards', open_cards, 'open_q', open_q);
    end if;

    insert into board_events (task_id, actor, kind, payload)
    values (null, coalesce(p_by, 'warden'), 'mission:' || p_verdict,
            jsonb_build_object('mission', p_mission,
                               'note', left(coalesce(p_note, ''), 400),
                               'open_cards', open_cards));

    return jsonb_build_object('ok', true, 'mission', p_mission, 'verdict', p_verdict);
end;
$$;

-- ------------------------------------------------------------ права ---------
revoke all on function board_new(text, jsonb, text, text, jsonb, text, uuid[], text, text, text, text, text[]) from public, anon, authenticated;
revoke all on function board_brief(int, text, text) from public, anon, authenticated;
revoke all on function board_mission(text) from public, anon, authenticated;
revoke all on function board_missions() from public, anon, authenticated;
revoke all on function board_coverage(text, text[]) from public, anon, authenticated;
revoke all on function board_mission_close(text, text, text, text) from public, anon, authenticated;

-- ============================================================================
-- Порядок работы с миссией
-- ============================================================================
-- 1) нарезать пачкой, каждую карточку привязать к миссии и к пунктам критерия:
--    select board_new('...', '[]'::jsonb, p_mission => 'M-1', p_covers => array['c1'],
--                     p_assignee => 'executor', p_by => 'warden');
-- 2) проверить покрытие до старта:
--    select board_coverage('M-1', array['c1','c2','c3']);
--    missing <> [] -> нарезка неполная, работа не начинается;
-- 3) смотреть миссию целиком:
--    select * from board_mission('M-1');
--    select * from board_missions();
-- 4) подписать или вернуть:
--    select board_mission_close('M-1', 'accepted', 'warden', 'оракул прогнан, 3/3');
--    select board_mission_close('M-1', 'rework',   'warden', 'c2 не выполнен');
-- ============================================================================
