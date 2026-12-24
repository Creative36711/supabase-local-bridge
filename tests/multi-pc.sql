-- Run against an isolated test database after db/channel.sql or db/multi-pc.sql.
-- Assertions roll back all fixture hosts, credentials and tasks.
begin;
do $$
declare
    a text := '__relay_test_pc_a';
    b text := '__relay_test_pc_b';
    ta text := repeat('a', 64);
    tb text := repeat('b', 64);
    job relay_tasks;
    other relay_tasks;
    reply jsonb;
begin
    -- схема: номер версии обязателен для файла и читается кем угодно (это число),
    -- а сама таблица закрыта
    assert relay_schema_version() >= 2, 'schema version not stamped';
    assert has_function_privilege('anon','relay_schema_version()','execute');
    assert not has_table_privilege('anon','relay_schema','select');
    assert not has_table_privilege('anon','relay_computers','select');
    assert not has_function_privilege('anon','relay_dispatch(jsonb,text,text,text,boolean)','execute');
    assert not has_function_privilege('authenticated','relay_dispatch(jsonb,text,text,text,boolean)','execute');
    assert not has_function_privilege('anon','relay_authorize(text,text)','execute');
    assert has_function_privilege('anon','relay_register(text,text,text,text,jsonb)','execute');
    assert not has_function_privilege('anon','relay_wait(uuid,integer)','execute');
    assert has_function_privilege('service_role','relay_wait(uuid,integer)','execute');
    assert has_function_privilege('anon','relay_step(text,text,uuid,text,text,text,integer,text)','execute');
    assert (relay_register(a, ta)->>'ok')::boolean;
    assert (relay_register(b, tb)->>'ok')::boolean;
    assert (relay_register(a, ta)->>'ok')::boolean, 'registration must be idempotent';
    assert not (relay_register(a, tb)->>'ok')::boolean, 'token takeover';
    assert relay_hello(ta, a);
    assert not relay_authorize(ta, a), 'pending host authorized';
    assert (select state = 'pending' and connected and not available from relay_computers where hostname = a);
    assert not exists(select 1 from relay_claim(ta, a)), 'pending host claimed work';
end;
$$;
do $$
declare
    a text := '__relay_test_pc_a'; b text := '__relay_test_pc_b';
    ta text := repeat('a',64); tb text := repeat('b',64);
    job relay_tasks; second_job relay_tasks; reply jsonb;
begin
    assert relay_blob_get(ta,a,'anything')->>'reason' = 'unauthorized', 'pending host read blobs';
    assert not relay_upload_put(ta,a,null,'test',''), 'pending upload';
    update relay_hosts set approved = true where hostname in (a,b);
    assert relay_hello(tb,b);
    assert relay_authorize(ta,a);
    job := relay_dispatch('[{"action":"ps","code":"hostname"}]', a, 'targeted test');
    assert job.target_host = a;
    assert not job.continue_on_error, 'флаг задачи по умолчанию должен быть false';
    assert not exists(select 1 from relay_claim(tb,b)), 'wrong host took targeted task';
    select * into second_job from relay_claim(ta,a);
    assert second_job.id = job.id;
    assert relay_step(ta,a,job.id,'ps','progress','step output',12,'проверка заголовка');
    assert (select title = 'проверка заголовка' from relay_steps where task_id = job.id and status = 'progress');
    assert (select state = 'busy' from relay_computers where hostname = a);
    second_job := relay_dispatch('[{"action":"ps","code":"hostname"}]', null, null, null, true);
    assert second_job.target_host = b, 'dispatch must prefer idle host';
    -- флаг читает мост; если он не доехал до строки задачи, задача остановится
    -- на первом же сбое, хотя в steps просили обратное
    assert second_job.continue_on_error, 'continue_on_error не доехал до задачи';
    assert (select status = 'claimed' from relay_wait(job.id, 1));
    assert relay_report(ta,a,job.id,'ok','{}',null);
    assert (select status = 'ok' from relay_wait(job.id, 1));
    assert (select state = 'idle' from relay_computers where hostname = a);
    update relay_hosts set last_seen = now() - interval '91 seconds' where hostname = b;
    assert (select not available and state = 'offline' from relay_computers where hostname = b);
    assert not exists(select 1 from relay_claim(tb,b));
    begin
        perform relay_dispatch('[{"action":"ps"}]',b);
        raise exception 'dispatched to offline host';
    exception when sqlstate 'P0001' then
        if sqlerrm not like 'no available computer%' then raise; end if;
    end;
    assert relay_bye(ta,a);
    assert (select not available from relay_computers where hostname = a);
    assert not relay_hello(tb,a), 'wrong token accepted';
    delete from relay_host_tokens where hostname = a;
    assert not (relay_register(a,ta)->>'ok')::boolean, 'revoked token recreated';
    insert into relay_enroll_codes(code_sha,expires_at)
    values(encode(digest('multi-pc-test-code','sha256'),'hex'),now()+interval '1 day');
    reply := relay_enroll('multi-pc-test-code',b,ta);
    assert reply->>'reason' = 'host_exists', 'legacy enroll overwrote existing token';
end;
$$;
rollback;
