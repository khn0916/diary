begin;
revoke execute on function public.diary_documents(text,text,uuid,integer,jsonb) from public, anon;
revoke execute on function public.diary_study(text,jsonb) from public, anon;
notify pgrst, 'reload schema';
commit;
