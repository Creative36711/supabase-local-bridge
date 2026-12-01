-- ============================================================================
-- relay — разовое удаление прошлого канала
-- ============================================================================
-- Здесь единственные доменные имена во всей папке db/, и это нормально: файл
-- описывает не схему, а уборку. Применён миграцией relay_channel_v1 в проекте
-- relay-bridge 2026-12-01. На чистом проекте можно не применять.
--
-- Прошлый канал отдавал anon чтение таблицы задач и принимал регистрацию по
-- зашитому в публичный репозиторий заголовку. Для задачи «выполняй PowerShell на
-- моём ПК» это недопустимо, поэтому старые объекты удалены целиком, а не
-- переиспользованы.
-- ============================================================================

drop function if exists public.agent_authorize(text) cascade;
drop function if exists public.agent_enroll(text, text) cascade;
drop function if exists public.agent_hello(text, text, text, text, text, bigint, text, text) cascade;
drop function if exists public.agent_claim(text, text) cascade;
drop function if exists public.agent_report(text, uuid, text, jsonb, text) cascade;
drop function if exists public.claim_task(text) cascade;
drop function if exists public.p_hostname() cascade;

drop table if exists public.agent_host_tokens cascade;
drop table if exists public.agent_secret cascade;
drop table if exists public.agent_hosts cascade;
drop table if exists public.map_artifacts cascade;
drop table if exists public.task_results cascade;
drop table if exists public.tasks cascade;
