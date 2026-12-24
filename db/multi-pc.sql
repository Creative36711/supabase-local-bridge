-- Upgrade existing channels without replacing hosts, tokens or tasks.


alter table relay_hosts add column if not exists approved boolean not null default true;

-- continue_on_error описан в docs/usage.md и читается мостом, но колонки в старой
-- схеме не было: флаг до ПК не доезжал, и задача всегда останавливалась на первом
-- сбое. Колонка добавляется, данные задач не трогаются.
alter table relay_tasks add column if not exists continue_on_error boolean not null default false;


-- Заголовок шага храним отдельно от action: иначе SQL-запросы к журналу
-- прогресса с `title` падают с 42703. Старые записи остаются с NULL.
alter table relay_steps add column if not exists title text;

-- версия схемы: единственный способ узнать, что аккаунт Supabase отстал от
-- кода моста. Код объявляет свою в bridge/version.json (поле schema).
create table if not exists relay_schema (
    id         int primary key default 1 check (id = 1),
    version    int not null,
    applied_at timestamptz not null default now()
);


-- Читается мостом при setup/status: 0 = функции нет (схема старше первой),
-- число = версия, которую этот файл (или db/channel.sql) уже применил.
create or replace function relay_schema_version()
returns int
language sql stable security definer set search_path = public, extensions as $$
    select coalesce((select version from relay_schema where id = 1), 0);
$$;

revoke all on table relay_schema from anon, authenticated;
alter table relay_schema enable row level security;
revoke all on function relay_schema_version() from public;
-- Версия схемы — не данные: число не выдаёт ни задач, ни файлов, ни токенов.
grant execute on function relay_schema_version() to anon;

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
-- Старая четырёхаргументная версия осталась бы рядом с новой: две функции с
-- одним именем, и вызов с четырьмя аргументами уходил бы в прежнюю, без флага.
drop function if exists relay_dispatch(jsonb,text,text,text);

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


-- Статус 'timeout' (шаг не уложился в ожидание, но продолжает работать
-- фоновым заданием). Констрейнт пересоздаётся идемпотентно: повторное
-- применение файла не должно падать.
alter table relay_tasks drop constraint if exists relay_tasks_status_check;
alter table relay_tasks add constraint relay_tasks_status_check
    check (status in ('queued','claimed','ok','error','rejected','cancelled','timeout'));

-- relay_report должен принимать этот статус, иначе мост не сможет отчитаться
-- и задача осталась бы в claimed до повторного выполнения.
-- Пересоздаём relay_step с необязательным p_title в конце, сохраняя совместимость
-- со старыми мостами, которые пока не передают это поле.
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
revoke all on function relay_step(text, text, uuid, text, text, text, int, text) from public;
grant execute on function relay_step(text, text, uuid, text, text, text, int, text) to anon;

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

revoke all on function relay_report(text, text, uuid, text, jsonb, text) from public;
grant execute on function relay_report(text, text, uuid, text, jsonb, text) to anon;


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

-- Отметка схемы: ставится, когда весь файл применился. 5 — версия из
-- bridge/version.json (поле schema). Меняются только вместе.
insert into relay_schema (id, version, applied_at)
values (1, 5, now())
on conflict (id) do update set version = excluded.version, applied_at = now();

notify pgrst, 'reload schema';
