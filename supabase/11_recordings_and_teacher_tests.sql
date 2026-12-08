-- Applied to the live database on 2026-12-08.
-- 1) Results list teacher/admin test plays (qb_quiz_results returns 'teacher_test'; the page labels them
--    and leaves them out of class stats). See the live function for the full body.
-- 2) Pupils' speaking recordings: private bucket "speak-rec", teachers play them back from result sheets,
--    deleted after 30 days by the "pronounce" Edge Function (qb_speak_expired).

alter table public.answers add column if not exists audio_path text;

insert into storage.buckets (id, name, public) values ('speak-rec', 'speak-rec', false)
on conflict (id) do nothing;

create or replace function public.qb_set_speak_audio(p_attempt uuid, p_question uuid, p_path text)
returns void language sql security definer set search_path = public as $$
  update public.answers set audio_path = p_path where attempt_id = p_attempt and question_id = p_question;
$$;

create or replace function public.qb_speak_audio(p_token uuid, p_answer uuid)
returns text language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']); n public.answers; a public.attempts;
begin
  select * into n from public.answers where id = p_answer;
  if n.id is null then raise exception 'Answer not found'; end if;
  select * into a from public.attempts where id = n.attempt_id;
  if not public.qb_can_manage_quiz(u, a.quiz_id) then raise exception 'Not your quiz'; end if;
  if n.audio_path is null or n.answered_at < now() - interval '30 days' then raise exception 'No recording (recordings are kept for 30 days)'; end if;
  return n.audio_path;
end $$;

create or replace function public.qb_speak_expired(p_limit int default 100)
returns text[] language plpgsql security definer set search_path = public as $$
declare ids uuid[]; paths text[];
begin
  select array_agg(id), array_agg(audio_path) into ids, paths from (
    select id, audio_path from public.answers
     where audio_path is not null and answered_at < now() - interval '30 days' limit p_limit) o;
  update public.answers set audio_path = null where id = any(coalesce(ids, '{}'));
  return coalesce(paths, '{}');
end $$;

create or replace function public.qb_quiz_answers(p_token uuid, p_quiz uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']);
begin
  if not public.qb_can_manage_quiz(u, p_quiz) then raise exception 'Not your quiz'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', n.id, 'attempt_id', n.attempt_id, 'question_id', n.question_id,
      'choice', n.choice, 'written', n.written, 'speak_score', n.speak_score, 'is_correct', n.is_correct,
      'has_audio', n.audio_path is not null and n.answered_at > now() - interval '30 days',
      'points', n.points, 'time_ms', n.time_ms))
    from public.answers n join public.attempts a on a.id = n.attempt_id where a.quiz_id = p_quiz), '[]'::jsonb);
end $$;

revoke all on function public.qb_set_speak_audio(uuid, uuid, text) from public, anon, authenticated;
revoke all on function public.qb_speak_audio(uuid, uuid) from public, anon, authenticated;
revoke all on function public.qb_speak_expired(int) from public, anon, authenticated;
grant execute on function public.qb_set_speak_audio(uuid, uuid, text) to service_role;
grant execute on function public.qb_speak_audio(uuid, uuid) to service_role;
grant execute on function public.qb_speak_expired(int) to service_role;
