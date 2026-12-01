-- ============================================================================
-- board — слой координации поверх канала.  Слой 0.5.
-- ============================================================================
-- Задача файла: превратить очередь «сделай и забудь» в доску, на которой может
-- работать несколько агентов и человек, не заводя координатора-процесса.
--
-- Что здесь есть и чего нет
-- -------------------------
--   * Транспорт НЕ дублируется. Задача по-прежнему строка relay_tasks, её
--     берёт тот же relay_claim, шаги и результат пишутся теми же функциями.
--     Доска — это надстройка: несколько полей, вопросы, журнал, зависимости.
--     Поэтому мост на ПК (bridge.ps1) не меняется ни на строку.
--   * Координатора нет. Всё, что он держал в памяти процесса, лежит данными:
--     зависимость — массив uuid, вопрос — строка board_questions со статусом
--     waiting, история — board_events. Упал любой агент — доска цела.
--   * Домена здесь нет. Ни миссий, ни репозиториев по имени, ни ролей по
--     названию: p_repo, p_assignee, p_scope — свободные метки.
--
-- Состояния (в relay_tasks.status)
-- --------------------------------
--   queued    готова к выдаче (в прежней доске — Ready)
--   held      ждёт: незакрытые зависимости или открытый вопрос
--   claimed   выполняется (Running)
--   ok        принята: результат есть, evidence записан (Accepted)
--   error     провал или возврат на доработку (Rework)
--   cancelled снята автором
--
-- Права
-- -----
-- Таблицы и функции board_* наружу (anon/authenticated) НЕ отдаются: доска —
-- это рабочее место агентов, а агенты ходят в базу через коннектор Supabase
-- (service role), который живёт только в песочнице и никогда не попадает на ПК.
-- ПК о существовании доски не знает и знать не должен.
--
-- Применить после db/channel.sql, повторно — безопасно.
-- ============================================================================

-- ---------------------------------------------------- состояние 'held' -------
-- Мост берёт только status = 'queued', поэтому 'held' для него невидим: задача
-- с зависимостями просто лежит, пока её не отпустит board_release.
do $$
declare c text;
begin
    for c in select conname from pg_constraint
              where conrelid = 'relay_tasks'::regclass and contype = 'c'
                and pg_get_constraintdef(oid) like '%queued%'
    loop
        execute format('alter table relay_tasks drop constraint %I', c);
    end loop;
    alter table relay_tasks
      add constraint relay_tasks_status_check
      check (status in ('queued', 'held', 'claimed', 'ok', 'error', 'rejected', 'cancelled'));
end $$;

-- ---------------------------------------------------------------- таблицы ----
-- 1:1 к relay_tasks: строка доски — это метаданные задачи, а не вторая задача.
create table if not exists board_items (
    task_id    uuid primary key references relay_tasks(id) on delete cascade,
    seq        bigserial,
    repo       text,                                     -- единственный репозиторий записи
    assignee   text,                                     -- роль/агент, свободная метка
    scope      jsonb not null default '{}'::jsonb,       -- что разрешено писать
    acceptance text,                                     -- чем доказывается готовность
    depends_on uuid[] not null default '{}',
    evidence   jsonb not null default '{}'::jsonb,       -- pr, sha, drive id, ссылки
    opened_at  timestamptz not null default now(),
    closed_at  timestamptz
);
create index if not exists board_items_assignee_idx on board_items (assignee, opened_at desc);
create index if not exists board_items_open_idx on board_items (opened_at desc) where closed_at is null;
create index if not exists board_items_deps_idx on board_items using gin (depends_on);

-- Вопрос, который переживает и агента, и перезапуск. Пока он waiting, задача
-- стоит в held: молча ждать внутри прогона — это и был отказ прошлой схемы.
create table if not exists board_questions (
    id          uuid primary key default gen_random_uuid(),
    task_id     uuid not null references relay_tasks(id) on delete cascade,
    asked_by    text,
    body        text not null,
    options     jsonb not null default '[]'::jsonb,
    status      text not null default 'waiting'
                check (status in ('waiting', 'answered', 'cancelled')),
    answer      text,
    answered_by text,
    answered_at timestamptz,
    created_at  timestamptz not null default now()
);
create index if not exists board_questions_task_idx on board_questions (task_id, status);
create index if not exists board_questions_wait_idx on board_questions (created_at) where status = 'waiting';

-- Журнал: кто, когда, что. Пишется триггером, а не дисциплиной агентов.
create table if not exists board_events (
    id      bigserial primary key,
    task_id uuid references relay_tasks(id) on delete cascade,
    at      timestamptz not null default now(),
    actor   text,
    kind    text not null,
    payload jsonb not null default '{}'::jsonb
);
create index if not exists board_events_task_idx on board_events (task_id, id);

-- --------------------------------------------------------------- функции ----
-- Зависимости закрыты и вопросов нет -> в очередь. Одна функция на все случаи:
-- её зовут board_new, board_answer и триггер, а не три разных копии правила.
create or replace function board_release()
returns int
language plpgsql security definer set search_path = public, extensions as $$
declare n int;
begin
    with ready as (
        update relay_tasks t set status = 'queued'
         where t.status = 'held'
           and not exists (
               select 1 from board_items i
                 join relay_tasks d on d.id = any (i.depends_on)
                where i.task_id = t.id and d.status <> 'ok')
           and not exists (
               select 1 from board_questions q
                where q.task_id = t.id and q.status = 'waiting')
        returning t.id)
    select count(*) into n from ready;
    return n;
end;
$$;

-- Поставить карточку. Задача и метаданные — одной транзакцией: карточки без
-- задачи не бывает.
create or replace function board_new(
    p_title     text,
    p_steps     jsonb,
    p_repo      text  default null,
    p_assignee  text  default null,
    p_scope     jsonb default '{}'::jsonb,
    p_accept    text  default null,
    p_deps      uuid[] default '{}'::uuid[],
    p_target    text  default null,
    p_kind      text  default null,
    p_by        text  default null
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare t relay_tasks;
begin
    insert into relay_tasks (kind, title, steps, target_host, created_by, status)
    values (p_kind, p_title, coalesce(p_steps, '[]'::jsonb), p_target, p_by, 'held')
    returning * into t;

    insert into board_items (task_id, repo, assignee, scope, acceptance, depends_on)
    values (t.id, p_repo, p_assignee, coalesce(p_scope, '{}'::jsonb), p_accept,
            coalesce(p_deps, '{}'::uuid[]));

    perform board_release();

    insert into board_events (task_id, actor, kind, payload)
    values (t.id, coalesce(p_by, 'agent'), 'opened',
            jsonb_build_object('repo', p_repo, 'assignee', p_assignee,
                               'deps', to_jsonb(coalesce(p_deps, '{}'::uuid[]))));

    return jsonb_build_object('id', t.id,
                              'state', (select status from relay_tasks where id = t.id));
end;
$$;

-- Спросить. Задача уходит в held, аренда снимается: ждать внутри прогона нельзя,
-- потому что прогон кончится раньше ответа.
create or replace function board_ask(
    p_task    uuid,
    p_body    text,
    p_options jsonb default '[]'::jsonb,
    p_by      text  default null
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare q uuid;
begin
    if not exists (select 1 from relay_tasks where id = p_task) then
        return jsonb_build_object('ok', false, 'reason', 'no_task');
    end if;

    insert into board_questions (task_id, asked_by, body, options)
    values (p_task, p_by, p_body, coalesce(p_options, '[]'::jsonb))
    returning id into q;

    update relay_tasks set status = 'held'
     where id = p_task and status in ('queued', 'claimed');

    insert into board_events (task_id, actor, kind, payload)
    values (p_task, coalesce(p_by, 'agent'), 'asked', jsonb_build_object('question', q));

    return jsonb_build_object('ok', true, 'question', q, 'state', 'held');
end;
$$;

create or replace function board_answer(
    p_question uuid,
    p_answer   text,
    p_by       text default null
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare q board_questions;
begin
    update board_questions
       set status = 'answered', answer = p_answer,
           answered_by = p_by, answered_at = now()
     where id = p_question and status = 'waiting'
    returning * into q;

    if q.id is null then
        return jsonb_build_object('ok', false, 'reason', 'not_waiting');
    end if;

    update relay_tasks set status = 'held'
     where id = q.task_id and status = 'held';
    perform board_release();

    insert into board_events (task_id, actor, kind, payload)
    values (q.task_id, coalesce(p_by, 'human'), 'answered',
            jsonb_build_object('question', q.id, 'answer', left(coalesce(p_answer, ''), 400)));

    return jsonb_build_object('ok', true,
                              'state', (select status from relay_tasks where id = q.task_id));
end;
$$;

-- Закрыть карточку из песочницы: аудит, ревью, отказ — без ПК и без шагов.
create or replace function board_close(
    p_task     uuid,
    p_outcome  text,
    p_evidence jsonb default '{}'::jsonb,
    p_by       text  default null
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
    if p_outcome not in ('ok', 'error', 'cancelled') then
        raise exception 'bad outcome %', p_outcome using errcode = 'P0001';
    end if;

    update relay_tasks
       set status = p_outcome, finished_at = now(),
           error = case when p_outcome = 'error'
                        then coalesce(nullif(error, ''), 'закрыто из песочницы')
                        else error end
     where id = p_task and status not in ('ok', 'error', 'cancelled');

    if not found then
        return jsonb_build_object('ok', false, 'reason', 'already_closed');
    end if;

    update board_items
       set evidence = coalesce(evidence, '{}'::jsonb) || coalesce(p_evidence, '{}'::jsonb),
           closed_at = now()
     where task_id = p_task;

    return jsonb_build_object('ok', true);
end;
$$;

-- Короткая выдача для чтения: только то, что нужно решить «брать или нет».
-- Полное тело задачи, шаги и результат сюда не попадают намеренно.
create or replace function board_brief(
    p_limit    int  default 20,
    p_state    text default null,
    p_assignee text default null
) returns setof jsonb
language sql stable security definer set search_path = public, extensions as $$
    select jsonb_build_object(
             'id',    t.id,
             'seq',   i.seq,
             'state', t.status,
             'title', left(coalesce(t.title, ''), 90),
             'who',   i.assignee,
             'repo',  i.repo,
             'deps',  (select count(*) from unnest(i.depends_on) d
                         join relay_tasks x on x.id = d where x.status <> 'ok'),
             'q',     (select count(*) from board_questions q
                        where q.task_id = t.id and q.status = 'waiting'),
             'ev',    coalesce((select array_agg(k) from jsonb_object_keys(i.evidence) k),
                               '{}'::text[]))
      from relay_tasks t
      join board_items i on i.task_id = t.id
     where (p_state is null or t.status = p_state)
       and (p_assignee is null or i.assignee = p_assignee)
     order by i.seq desc
     limit greatest(1, least(coalesce(p_limit, 20), 200));
$$;

-- --------------------------------------------------------------- журнал -----
create or replace function board_on_task()
returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
    if new.status is distinct from old.status
       and new.status in ('held', 'ok', 'error', 'rejected', 'cancelled') then
        insert into board_events (task_id, actor, kind, payload)
        values (new.id, coalesce(nullif(new.claimed_by, ''), 'agent'),
                'status:' || new.status,
                jsonb_build_object('from', old.status, 'to', new.status,
                                   'attempts', new.attempts));
    end if;

    -- закрылась зависимость -> отпускаем тех, кто её ждал. Рекурсии нет:
    -- board_release ставит 'queued', а это состояние в ветку выше не попадает.
    if new.status is distinct from old.status and new.status in ('ok', 'error') then
        perform board_release();
    end if;

    return null;
end;
$$;

drop trigger if exists board_task_event on relay_tasks;
create trigger board_task_event
    after update of status on relay_tasks
    for each row execute function board_on_task();

-- ------------------------------------------------------------ права доступа --
alter table board_items     enable row level security;
alter table board_questions enable row level security;
alter table board_events    enable row level security;

revoke all on table board_items     from anon, authenticated;
revoke all on table board_questions from anon, authenticated;
revoke all on table board_events    from anon, authenticated;
revoke all on sequence board_items_seq_seq  from anon, authenticated;
revoke all on sequence board_events_id_seq  from anon, authenticated;

revoke all on function board_release() from public;
revoke all on function board_new(text, jsonb, text, text, jsonb, text, uuid[], text, text, text) from public;
revoke all on function board_ask(uuid, text, jsonb, text) from public;
revoke all on function board_answer(uuid, text, text) from public;
revoke all on function board_close(uuid, text, jsonb, text) from public;
revoke all on function board_brief(int, text, text) from public;
revoke all on function board_on_task() from public;

revoke all on function board_release() from anon, authenticated;
revoke all on function board_new(text, jsonb, text, text, jsonb, text, uuid[], text, text, text) from anon, authenticated;
revoke all on function board_ask(uuid, text, jsonb, text) from anon, authenticated;
revoke all on function board_answer(uuid, text, text) from anon, authenticated;
revoke all on function board_close(uuid, text, jsonb, text) from anon, authenticated;
revoke all on function board_brief(int, text, text) from anon, authenticated;
revoke all on function board_on_task() from anon, authenticated;

-- ============================================================================
-- Как этим пользуются (всё — из песочницы, service role)
-- ============================================================================
-- поставить две карточки, вторая ждёт первую:
--   select board_new('снимок экрана', '[{"action":"ps","code":"& $env:USERPROFILE\\relay\\tools\\shot.ps1"}]',
--                    p_repo => 'owner/tech', p_assignee => 'transport', p_by => 'warden');
--   select board_new('отчёт по снимку', '[]', p_repo => 'owner/tech', p_assignee => 'auditor',
--                    p_deps => array['<id первой>']::uuid[], p_by => 'warden');
--
-- что на доске:
--   select jsonb_pretty(x) from board_brief(20) x;
--   select id, state from board_brief(20, 'queued') x;   -- ждёт выдачи
--
-- спросить и ответить:
--   select board_ask('<id>', 'какой репозиторий считать референсом?', '["A","B"]'::jsonb, 'transport');
--   select board_answer('<question id>', 'A', 'warden');
--
-- закрыть без ПК (аудит, ревью):
--   select board_close('<id>', 'ok', '{"pr":"#5","sha":"28c9a62"}'::jsonb, 'auditor');
-- ============================================================================
