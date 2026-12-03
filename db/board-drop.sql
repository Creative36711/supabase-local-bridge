-- ============================================================================
-- relay — удаление устаревшего слоя координации агентов (board_v1 / board_v2)
-- ============================================================================
-- Оркестрация и распределение задач между агентами перенесены локально на ПК
-- (Git + Python-оркестратор + OpenRouter), поэтому таблицы и функции board_*
-- удалены из Supabase, чтобы не мешать работе чистого транспортного моста.
-- Применено миграцией drop_legacy_board в проекте relay-bridge 2026-12-03.
-- ============================================================================

drop trigger if exists board_task_event on public.relay_tasks;

drop function if exists public.board_on_task() cascade;
drop function if exists public.board_release() cascade;
drop function if exists public.board_new(text, jsonb, text, text, jsonb, text, uuid[], text, text, text) cascade;
drop function if exists public.board_new(text, jsonb, text, text, jsonb, text, uuid[], text, text, text, text, text[]) cascade;
drop function if exists public.board_ask(uuid, text, jsonb, text) cascade;
drop function if exists public.board_answer(uuid, text, text) cascade;
drop function if exists public.board_close(uuid, text, jsonb, text) cascade;
drop function if exists public.board_brief(int, text, text) cascade;
drop function if exists public.board_mission(text) cascade;
drop function if exists public.board_missions() cascade;
drop function if exists public.board_coverage(text, text[]) cascade;
drop function if exists public.board_mission_close(text, text, text, text) cascade;

drop table if exists public.board_events cascade;
drop table if exists public.board_questions cascade;
drop table if exists public.board_items cascade;

update public.relay_tasks set status = 'cancelled', error = coalesce(error, 'cancelled: legacy board removed')
 where status = 'held';

do $$
declare c text;
begin
    for c in select conname from pg_constraint
              where conrelid = 'public.relay_tasks'::regclass and contype = 'c'
                and pg_get_constraintdef(oid) like '%queued%'
    loop
        execute format('alter table public.relay_tasks drop constraint %I', c);
    end loop;
    alter table public.relay_tasks
      add constraint relay_tasks_status_check
      check (status in ('queued','claimed','ok','error','rejected','cancelled'));
end $$;
