alter table public.quizzes add column if not exists quiz_minutes int not null default 0 check (quiz_minutes between 0 and 180);
create or replace function public.qb_set_quiz_timer(p_token uuid, p_quiz uuid, p_minutes int)
returns void language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']);
begin
  if not public.qb_can_manage_quiz(u, p_quiz) then raise exception 'Not your quiz'; end if;
  update public.quizzes set quiz_minutes = greatest(0, least(coalesce(p_minutes,0), 180)) where id = p_quiz;
end $$;
revoke execute on function public.qb_set_quiz_timer(uuid, uuid, int) from public;
grant execute on function public.qb_set_quiz_timer(uuid, uuid, int) to anon, authenticated;
