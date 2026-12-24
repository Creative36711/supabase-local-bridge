-- ============================================================================
-- relay — канал агента (Supabase / Postgres).  Слой 0.
-- ============================================================================
-- Задача файла: держать очередь задач и передачу файлов между песочницей и ПК.
-- Здесь НЕТ ни одного слова про конкретную задачу: ни игр, ни браузеров, ни
-- путей к чему-либо. Всё доменное живёт в репозитории плагина.
--
-- Модель доверия
-- --------------
--   * В публичном репозитории лежит publishable-ключ (config/channel.json).
--     Он НЕ читает таблицы: ни одной таблицы, ни одной политики для anon.
--   * Ключ даёт доступ только к execute на relay_*-функциях, и каждая из них
--     проверяет пару (токен ПК, имя ПК). Токен генерируется на ПК, в базу
--     попадает только sha256.
--   * Задачи создаёт песочница через коннектор Supabase (service role). Эта
--     роль никогда не покидает песочницу и на ПК не попадает.
--   * Новые ПК автоматически создают pending-заявку через relay_register.
--     До подтверждения владельцем через управляющий коннектор у них нет
--     доступа к задачам/блобам. Общий секрет в репозитории не требуется.
--     Legacy relay_enroll оставлен для старых клиентов с прежними кодами.
--   * ПК не может взять задачу, если он не «в окне»: relay_claim требует
--     свежий last_seen (МОСТ ОТКРЫТ). Закрыл окно → задачи не берутся.
--   * Задача принадлежит тому ПК, который её взял: чужой отчёт и чужие шаги
--     отклоняются. Взятие — это аренда: мост продлевает её каждым
--     сердцебиением, а задача без продления 10 минут возвращается в очередь.
--     Так второй агент (или второй мост) не может ни заклинить очередь, ни
--     перезаписать чужой результат.
--
-- Применить на чистом проекте: целиком этот файл (create_migration или psql).
-- ============================================================================

create extension if not exists pgcrypto;

-- прошлый канал (доменный) удаляется отдельным файлом db/legacy-drop.sql:
-- это разовая операция, а не часть схемы, поэтому доменные имена в чистой схеме
-- не встречаются.


-- ---------------------------------------------------------------- таблицы ----
-- ПК, на которых открыт мост
create table if not exists relay_hosts (
    hostname      text primary key,
    os            text,
    agent_version text,
    meta          jsonb not null default '{}'::jsonb,   -- что угодно, схема не растёт
    approved      boolean not null default true,        -- старые ПК сохраняют доступ; новые register = false
    online        boolean not null default false,       -- окно моста открыто
    last_seen     timestamptz,
    enrolled_at   timestamptz not null default now(),
    seen_count    int not null default 0
);

create table if not exists relay_host_tokens (
    hostname   text primary key references relay_hosts(hostname) on delete cascade,
    token_sha  text not null,
    created_at timestamptz not null default now()
);

-- одноразовые коды регистрации
create table if not exists relay_enroll_codes (
    code_sha   text primary key,
    note       text,
    created_at timestamptz not null default now(),
    expires_at timestamptz not null,
    used_at    timestamptz,
    used_by    text
);

-- очередь работ
create table if not exists relay_tasks (
    id          uuid primary key default gen_random_uuid(),
    created_at  timestamptz not null default now(),
    kind        text,                                  -- свободная метка: probe, build, ...
    title       text,
    steps       jsonb not null default '[]'::jsonb,
    -- continue_on_error: не останавливаться на первом сбое. Лежит в строке
    -- задачи, а не в steps: это свойство задачи, и мост читает его до шагов.
    continue_on_error boolean not null default false,
    target_host text,                                  -- null = любой ПК
    status      text not null default 'queued'
                -- timeout: шаг не получил результата за отведённое время, но
                -- процесс не убит молча — он стал фоновым заданием (см. docs/jobs.md)
                check (status in ('queued','claimed','ok','error','rejected','cancelled','timeout')),
    claimed_by  text,
    claimed_at  timestamptz,
    finished_at timestamptz,
    attempts    int not null default 0,
    result      jsonb,
    error       text,
    created_by  text                                   -- метка автора задачи, свободная
);
create index if not exists relay_tasks_queue_idx on relay_tasks (status, created_at);
create index if not exists relay_tasks_author_idx on relay_tasks (created_by, created_at desc);
create index if not exists relay_tasks_target_idx on relay_tasks (target_host, status);

-- журнал шагов: чтобы видеть прогресс длинной задачи, не дожидаясь конца
create table if not exists relay_steps (
    id         bigserial primary key,
    task_id    uuid references relay_tasks(id) on delete cascade,
    hostname   text,
    action     text,
    status     text,                                   -- ok/error/timeout/progress
    output     text,
    ms         int,
    title      text,
    created_at timestamptz not null default now()
);
alter table relay_steps add column if not exists title text;
create index if not exists relay_steps_task_idx on relay_steps (task_id, id);

-- файлы песочница -> ПК (шаг file)
create table if not exists relay_blobs (
    name       text primary key,
    body       text not null,                          -- base64
    updated_at timestamptz not null default now()
);

-- файлы ПК -> песочница (шаг pull)
create table if not exists relay_uploads (
    id         bigserial primary key,
    task_id    uuid,
    hostname   text,
    name       text not null,
    body       text not null,                          -- base64
    created_at timestamptz not null default now()
);
create index if not exists relay_uploads_task_idx on relay_uploads (task_id);

-- версия схемы: единственный способ узнать, что аккаунт Supabase отстал от
-- кода моста. Код объявляет свою в bridge/version.json (поле schema).
create table if not exists relay_schema (
    id         int primary key default 1 check (id = 1),
    version    int not null,
    applied_at timestamptz not null default now()
);

-- ------------------------------------------------------------ внутреннее ----
create or replace function relay_authorize(p_token text, p_host text)
returns boolean
language sql stable security definer set search_path = public, extensions as $$
    select exists (
        select 1 from relay_host_tokens t
          join relay_hosts h on h.hostname = t.hostname and h.approved
         where t.hostname = p_host
           and t.token_sha = encode(digest(p_token, 'sha256'), 'hex')
    );
$$;

-- ------------------------------------------------------------- регистрация ---
-- Возвращает jsonb: {ok: true} либо {ok: false, reason: '...'}.
-- Legacy API: повторный вызов для известного host требует его действующий
-- токен. Публичный код сам по себе не даёт перезаписать токен существующего ПК.
create or replace function relay_enroll(
    p_code    text,
    p_host    text,
    p_token   text,
    p_os      text default null,
    p_version text default null,
    p_meta    jsonb default '{}'::jsonb
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
    c  relay_enroll_codes;
    h  text := nullif(trim(p_host), '');
    sh text;
begin
    if h is null or length(h) < 1 or length(h) > 64 then
        return jsonb_build_object('ok', false, 'reason', 'bad_host');
    end if;
    if p_token is null or length(p_token) < 32 then
        return jsonb_build_object('ok', false, 'reason', 'bad_token');
    end if;

    -- блокируем строку кода: два одновременных enroll не должны оба пройти
    select * into c from relay_enroll_codes
     where code_sha = encode(digest(p_code, 'sha256'), 'hex')
     for update;

    if c.code_sha is null then
        return jsonb_build_object('ok', false, 'reason', 'no_code');
    end if;

    if c.used_at is not null and coalesce(c.used_by, '') <> h then
        return jsonb_build_object('ok', false, 'reason', 'code_used');
    end if;

    if c.used_at is null and c.expires_at < now() then
        return jsonb_build_object('ok', false, 'reason', 'code_expired');
    end if;

    -- Публичный код не позволяет перезаписать токен уже известной машины.
    if exists (select 1 from relay_hosts where hostname = h)
       and not relay_authorize(p_token, h) then
        return jsonb_build_object('ok', false, 'reason', 'host_exists');
    end if;

    update relay_enroll_codes
       set used_at = coalesce(used_at, now()), used_by = h
     where code_sha = c.code_sha;

    insert into relay_hosts (hostname, os, agent_version, meta, last_seen)
    values (h, p_os, p_version, coalesce(p_meta, '{}'::jsonb), now())
    on conflict (hostname) do update set
        os = coalesce(excluded.os, relay_hosts.os),
        agent_version = coalesce(excluded.agent_version, relay_hosts.agent_version),
        meta = relay_hosts.meta || coalesce(excluded.meta, '{}'::jsonb);

    sh := encode(digest(p_token, 'sha256'), 'hex');
    insert into relay_host_tokens (hostname, token_sha) values (h, sh)
    on conflict (hostname) do update set token_sha = excluded.token_sha, created_at = now();

    return jsonb_build_object('ok', true, 'host', h);
end;
$$;

-- --------------------------------------------------------------- рукопожатие -
-- Мост жив, окно открыто. Заодно закрывает «зависшие» задачи этого ПК:
-- если мост упал посреди шага, задача не перезапустится молча, а станет error
-- (повторное выполнение команды без спроса - хуже, чем пропущенный шаг).
create or replace function relay_hello(
    p_token   text,
    p_host    text,
    p_os      text default null,
    p_version text default null,
    p_meta    jsonb default null
) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin
    if not exists (select 1 from relay_host_tokens where hostname = p_host
                    and token_sha = encode(digest(p_token, 'sha256'), 'hex')) then
        return false;
    end if;

    update relay_hosts set
        online = true,
        last_seen = now(),
        seen_count = seen_count + 1,
        os = coalesce(p_os, os),
        agent_version = coalesce(p_version, agent_version),
        meta = meta || coalesce(p_meta, '{}'::jsonb)
     where hostname = p_host;

    -- аренда: пока окно открыто, задачи этого ПК живы. Просроченные не трогаем —
    -- их вернёт в очередь relay_claim, иначе упавший мост держал бы задачу вечно.
    update relay_tasks set claimed_at = now()
     where status = 'claimed'
       and claimed_by = p_host
       and claimed_at > now() - interval '10 minutes';

    return true;
end;
$$;

-- Окно закрыто: с этой секунды задачи этому ПК не выдаются.
create or replace function relay_bye(p_token text, p_host text)
returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin
    if not exists (select 1 from relay_host_tokens where hostname = p_host
                    and token_sha = encode(digest(p_token, 'sha256'), 'hex')) then
        return false;
    end if;
    update relay_hosts set online = false, last_seen = now() where hostname = p_host;
    return true;
end;
$$;

-- --------------------------------------------------------------- очередь -----
-- Берём задачу под условием «окно открыто и не молчит дольше 90 секунд».
create or replace function relay_claim(p_token text, p_host text)
returns setof relay_tasks
language plpgsql security definer set search_path = public, extensions as $$
begin
    if not relay_authorize(p_token, p_host) then
        -- Подтверждение нового ПК ожидается без ошибок и без перезапуска окна.
        if exists (select 1 from relay_host_tokens t join relay_hosts h using (hostname)
                    where t.hostname = p_host and not h.approved
                      and t.token_sha = encode(digest(p_token, 'sha256'), 'hex')) then
            return;
        end if;
        raise exception 'unauthorized' using errcode = 'P0001';
    end if;
    if not exists (select 1 from relay_hosts
                    where hostname = p_host and online
                      and last_seen > now() - interval '90 seconds') then
        return;   -- окно не подтверждено: молчим, задача останется в очереди
    end if;

    -- страховка на несколько агентов сразу: задача, которую мост взял и бросил
    -- (упал, уснул, закрылся), не висит в claimed вечно. Три неудачных взятия —
    -- это уже не случайность, дальше задачу не выдаём.
    update relay_tasks set
        status = case when attempts >= 3 then 'error' else 'queued' end,
        claimed_by = null,
        claimed_at = null,
        finished_at = case when attempts >= 3 then now() else null end,
        error = case when attempts >= 3 then 'сдано: мост трижды не отчитался' else error end
     where status = 'claimed'
       and claimed_at < now() - interval '10 minutes';

    return query
    update relay_tasks set
        status = 'claimed', claimed_by = p_host, claimed_at = now(),
        attempts = attempts + 1
     where id = (
        select id from relay_tasks
         where status = 'queued'
           and attempts < 3
           -- задача без шагов — не задача для ПК: это карточка ручной работы
           -- (аудит, ревью, подпись). Мост её не берёт и не может «выполнить».
           and jsonb_array_length(steps) > 0
           and (target_host is null or target_host = p_host)
         order by created_at
         limit 1
         for update skip locked
     )
    returning *;
end;
$$;

-- Шаг выполнен: пишем в журнал сразу, не дожидаясь конца задачи.
-- Снимаем старую сигнатуру до создания новой, чтобы PostgREST не видел overload.
drop function if exists relay_step(text, text, uuid, text, text, text, int);
create or replace function relay_step(
    p_token  text,
    p_host   text,
    p_task   uuid,
    p_action text,
    p_status text,
    p_output text default null,
    p_ms     int default null,
    p_title  text default null
) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin
    if not relay_authorize(p_token, p_host) then return false; end if;
    -- шаг пишет только тот, кто держит задачу; заодно продлеваем аренду
    update relay_tasks set claimed_at = now()
     where id = p_task and status = 'claimed' and claimed_by = p_host;
    if not found then return false; end if;
    insert into relay_steps (task_id, hostname, action, status, output, ms, title)
    values (p_task, p_host, p_action, p_status, left(coalesce(p_output, ''), 20000), p_ms, nullif(p_title, ''));
    return true;
end;
$$;

-- Итог задачи.
create or replace function relay_report(
    p_token  text,
    p_host   text,
    p_task   uuid,
    p_status text,
    p_result jsonb default '{}'::jsonb,
    p_error  text default null
) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin
    if not relay_authorize(p_token, p_host) then return false; end if;
    -- timeout: задача завершилась без результата, потому что шаг продолжает
    -- работать фоновым заданием. Это не «error» и не «ok».
    if p_status not in ('ok', 'error', 'rejected', 'timeout') then
        raise exception 'bad status %', p_status using errcode = 'P0001';
    end if;
    update relay_tasks set
        status = p_status,
        finished_at = now(),
        result = coalesce(p_result, '{}'::jsonb),
        error = p_error
     where id = p_task
       and status = 'claimed'
       and claimed_by = p_host;
    return found;
end;
$$;

-- ----------------------------------------------------------------- файлы -----
create or replace function relay_blob_get(p_token text, p_host text, p_name text)
returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare b relay_blobs;
begin
    if not relay_authorize(p_token, p_host) then
        return jsonb_build_object('ok', false, 'reason', 'unauthorized');
    end if;
    select * into b from relay_blobs where name = p_name;
    if b.name is null then
        return jsonb_build_object('ok', false, 'reason', 'not_found');
    end if;
    return jsonb_build_object('ok', true, 'body', b.body);
end;
$$;

create or replace function relay_upload_put(
    p_token text,
    p_host  text,
    p_task  uuid,
    p_name  text,
    p_body  text
) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin
    if not relay_authorize(p_token, p_host) then return false; end if;
    if length(coalesce(p_body, '')) > 8388608 then   -- 8 МБ base64 (~6 МБ файла)
        raise exception 'file too large' using errcode = 'P0001';
    end if;
    insert into relay_uploads (task_id, hostname, name, body)
    values (p_task, p_host, p_name, p_body);
    return true;
end;
$$;

-- ------------------------------------------------------------- схема --------
-- Читается мостом при setup/status: 0 = функции нет (схема старше первой),
-- число = версия, которую этот файл (или db/multi-pc.sql) уже применил.
create or replace function relay_schema_version()
returns int
language sql stable security definer set search_path = public, extensions as $$
    select coalesce((select version from relay_schema where id = 1), 0);
$$;

-- ------------------------------------------------------------ права доступа --
-- Таблицы: закрыты полностью. anon не читает и не пишет ничего.
alter table relay_hosts         enable row level security;
alter table relay_host_tokens   enable row level security;
alter table relay_enroll_codes  enable row level security;
alter table relay_tasks         enable row level security;
alter table relay_steps         enable row level security;
alter table relay_blobs         enable row level security;
alter table relay_uploads       enable row level security;
alter table relay_schema        enable row level security;

revoke all on table relay_hosts        from anon, authenticated;
revoke all on table relay_host_tokens  from anon, authenticated;
revoke all on table relay_enroll_codes from anon, authenticated;
revoke all on table relay_tasks        from anon, authenticated;
revoke all on table relay_steps        from anon, authenticated;
revoke all on table relay_blobs        from anon, authenticated;
revoke all on table relay_uploads      from anon, authenticated;
revoke all on table relay_schema       from anon, authenticated;
revoke all on sequence relay_steps_id_seq   from anon, authenticated;
revoke all on sequence relay_uploads_id_seq from anon, authenticated;

-- Функции: сначала снимаем EXECUTE с PUBLIC (Postgres выдаёт его по умолчанию),
-- потом выдаём точечно anon. relay_authorize наружу не отдаём вообще.
-- ВАЖНО: Supabase выдаёт anon явный EXECUTE на каждую новую функцию в public
-- через ALTER DEFAULT PRIVILEGES, поэтому revoke только с PUBLIC недостаточно —
-- внутреннюю функцию надо отзывать у anon и authenticated поимённо.
revoke all on function relay_authorize(text, text) from public;
revoke all on function relay_authorize(text, text) from anon, authenticated;

revoke all on function relay_enroll(text, text, text, text, text, jsonb) from public;
revoke all on function relay_hello(text, text, text, text, jsonb) from public;
revoke all on function relay_bye(text, text) from public;
revoke all on function relay_claim(text, text) from public;
revoke all on function relay_step(text, text, uuid, text, text, text, int, text) from public;
revoke all on function relay_report(text, text, uuid, text, jsonb, text) from public;
revoke all on function relay_blob_get(text, text, text) from public;
revoke all on function relay_upload_put(text, text, uuid, text, text) from public;
revoke all on function relay_schema_version() from public;

grant execute on function relay_enroll(text, text, text, text, text, jsonb) to anon;
grant execute on function relay_hello(text, text, text, text, jsonb) to anon;
grant execute on function relay_bye(text, text) to anon;
grant execute on function relay_claim(text, text) to anon;
grant execute on function relay_step(text, text, uuid, text, text, text, int, text) to anon;
grant execute on function relay_report(text, text, uuid, text, jsonb, text) to anon;
grant execute on function relay_blob_get(text, text, text) to anon;
grant execute on function relay_upload_put(text, text, uuid, text, text) to anon;
-- Версия схемы — не данные: число не выдаёт ни задач, ни файлов, ни токенов.
grant execute on function relay_schema_version() to anon;

-- ============================================================================
-- Операции (делаются из песочницы через коннектор, service role)
-- ============================================================================
-- 1) выпустить код регистрации на сутки:
--    insert into relay_enroll_codes (code_sha, note, expires_at)
--    values (encode(digest('<КОД>','sha256'),'hex'), 'первый запуск', now() + interval '1 day');
--
-- 2) поставить задачу:
--    insert into relay_tasks (kind, title, steps, created_by) values
--      ('probe', 'ping', '[{"action":"ps","code":"$env:COMPUTERNAME; $PSVersionTable.PSVersion.ToString()"}]');
--
-- 3) забрать результат:
--    select id, status, result, error from relay_tasks order by created_at desc limit 5;
--    select title, action, status, ms, left(output, 400) from relay_steps
--     where task_id = '<id>' order by id;
--
-- 4) положить файл для шага file:
--    insert into relay_blobs (name, body) values ('hello.ps1', '<base64>')
--    on conflict (name) do update set body = excluded.body, updated_at = now();
--
-- 5) забрать файл, отданный шагом pull:
--    select name, body from relay_uploads order by id desc limit 1;
-- ============================================================================

-- Несколько ПК и безопасная регистрация без ручных кодов
-- Новые установки не используют общий секрет из публичного репозитория.
-- Регистрация создаёт только изолированную заявку: approved=false.
create or replace function relay_register(
    p_host text, p_token text, p_os text default null,
    p_version text default null, p_meta jsonb default '{}'::jsonb
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
    h text := nullif(trim(p_host), '');
begin
    if h is null or length(h) > 64 then
        return jsonb_build_object('ok', false, 'reason', 'bad_host');
    end if;
    if p_token is null or length(p_token) < 32 or length(p_token) > 256 then
        return jsonb_build_object('ok', false, 'reason', 'bad_token');
    end if;
    if jsonb_typeof(coalesce(p_meta, '{}'::jsonb)) <> 'object'
       or octet_length(p_meta::text) > 16384 then
        return jsonb_build_object('ok', false, 'reason', 'bad_meta');
    end if;
    insert into relay_hosts(hostname, os, agent_version, meta, approved)
    values (h, p_os, p_version, coalesce(p_meta, '{}'::jsonb), false)
    on conflict (hostname) do nothing;
    -- Сериализация двух регистраций одного id. Чужой токен не заменяется.
    perform 1 from relay_hosts where hostname = h for update;
    if exists (select 1 from relay_host_tokens where hostname = h) then
        if not exists (select 1 from relay_host_tokens where hostname = h
                       and token_sha = encode(digest(p_token, 'sha256'), 'hex')) then
            return jsonb_build_object('ok', false, 'reason', 'host_exists');
        end if;
    else
        -- Существующий одобренный ПК без токена = отозванный, не новая заявка.
        if (select approved from relay_hosts where hostname = h) then
            return jsonb_build_object('ok', false, 'reason', 'revoked');
        end if;
        insert into relay_host_tokens(hostname, token_sha)
        values (h, encode(digest(p_token, 'sha256'), 'hex'));
    end if;
    return jsonb_build_object('ok', true, 'host', h,
        'approved', (select approved from relay_hosts where hostname = h));
end;
$$;
revoke all on function relay_register(text,text,text,text,jsonb) from public, anon, authenticated;
grant execute on function relay_register(text,text,text,text,jsonb) to anon;

-- Только управляющая сторона видит список ПК. online сам по себе не индикатор:
-- доступность всегда вычисляется с учётом свежести heartbeat.
create or replace view relay_computers with (security_invoker = true) as
select h.hostname,
       coalesce(h.meta->>'machine_name', h.hostname) as machine_name,
       h.approved,
       h.online and h.last_seen > now() - interval '90 seconds' as connected,
       h.approved and h.online and h.last_seen > now() - interval '90 seconds' as available,
       case when not h.approved then 'pending'
            when not h.online or h.last_seen is null or h.last_seen <= now() - interval '90 seconds' then 'offline'
            when exists (select 1 from relay_tasks t where t.claimed_by = h.hostname and t.status = 'claimed') then 'busy'
            else 'idle' end as state,
       (select count(*) from relay_tasks t where t.claimed_by = h.hostname and t.status = 'claimed') as active_tasks,
       (select count(*) from relay_tasks t where t.target_host = h.hostname and t.status = 'queued') as queued_tasks,
       h.os, h.agent_version, h.last_seen, h.meta
  from relay_hosts h;
revoke all on relay_computers from public, anon, authenticated;
grant select on relay_computers to service_role;

-- Явный выбор агента имеет приоритет. Без него — наименее занятый доступный ПК.
-- Сохраняем target_host: исчезновение ПК не переносит локальную работу на другой.
create or replace function relay_dispatch(
    p_steps jsonb, p_host text default null, p_title text default null,
    p_created_by text default null, p_continue_on_error boolean default false
) returns relay_tasks
language plpgsql security definer set search_path = public, extensions as $$
declare
    chosen text;
    job relay_tasks;
begin
    if p_steps is null or jsonb_typeof(p_steps) <> 'array' then
        raise exception 'steps must be a non-empty array';
    end if;
    if jsonb_array_length(p_steps) = 0 then
        raise exception 'steps must be a non-empty array';
    end if;
    -- Короткая блокировка только выбора/постановки, не выполнения задачи.
    perform pg_advisory_xact_lock(70952416);
    select hostname into chosen from relay_computers
     where available and (p_host is null or hostname = p_host)
     order by active_tasks + queued_tasks, last_seen desc, hostname limit 1;
    if chosen is null then
        raise exception 'no available computer (requested: %)', coalesce(p_host, 'any');
    end if;
    insert into relay_tasks (target_host, title, steps, created_by, continue_on_error)
    values (chosen, p_title, p_steps, p_created_by, coalesce(p_continue_on_error, false))
    returning * into job;
    return job;
end;
$$;
revoke all on function relay_dispatch(jsonb,text,text,text,boolean) from public, anon, authenticated;
grant execute on function relay_dispatch(jsonb,text,text,text,boolean) to service_role;

-- Ожидание результата одной задачи за один вызов коннектора: вместо серии
-- опросов relay_tasks агент вызывает relay_wait(id, 45) и получает строку
-- задачи сразу, как только она перешла из queued/claimed в терминальный статус.
-- Только service_role: publishable-ключ не должен удерживать соединение БД.
create or replace function relay_wait(p_task uuid, p_seconds int default 30)
returns setof relay_tasks
language plpgsql security definer set search_path = public, extensions as $$
declare
    secs int := least(greatest(coalesce(p_seconds, 30), 1), 60);
    row relay_tasks;
begin
    for i in 1..secs loop
        select * into row from relay_tasks where id = p_task;
        if not found then return; end if;
        if row.status not in ('queued', 'claimed') then
            return query select * from relay_tasks where id = p_task;
            return;
        end if;
        perform pg_sleep(1);
    end loop;
    return query select * from relay_tasks where id = p_task;
end;
$$;
revoke all on function relay_wait(uuid, int) from public, anon, authenticated;
grant execute on function relay_wait(uuid, int) to service_role;

-- ============================================================================
-- Отметка схемы. Ставится последней строкой файла: если применить его
-- наполовину (обрыв, ошибка), версия останется прежней, и мост об этом скажет,
-- вместо того чтобы молча работать на полусхеме.
-- 5 — заголовки шагов, RPC relay_step и relay_wait. Меняются вместе с bridge/version.json.
-- ============================================================================
insert into relay_schema (id, version, applied_at)
values (1, 5, now())
on conflict (id) do update set version = excluded.version, applied_at = now();

notify pgrst, 'reload schema';
