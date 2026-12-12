"""Two simultaneous Flutter clients + a sender on disposable local GoTrue/PostgREST."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from uuid import uuid4

from local_e2e_api import BASE, sql, status
from local_e2e_schema import CONTAINER, ROOT
from qa_local_archive import account, gateway, section


def install(schema, students, chat):
    push = "20260718101311_stage11_push_notifications.sql"
    sources = [
        section(push, "create table if not exists public.app_notifications",
                "and deleted_at is null\n  );"),
        section(push, "create or replace function public._notification_prefs_or_defaults(",
                "jsonb, text, text, boolean) from authenticated;"),
        section(push, "create or replace function public.get_my_app_notifications(",
                "grant execute on function public.hide_notification_for_me(uuid) to authenticated;"),
        section(push, "create or replace function public.trg_fn_enqueue_message_notifications()",
                "execute function public.trg_fn_enqueue_message_notifications();"),
        section("20261029214551_private_chat_file_access.sql",
                "CREATE OR REPLACE FUNCTION public.send_message_in_chat_with_files(",
                "grant execute on function public.send_message_in_chat_with_files(uuid,text,uuid,uuid[]) to authenticated;"),
        section("20261125183103_monotonic_chat_read_cursor.sql",
                "create or replace function public.mark_chat_read(", "end\n$function$;"),
    ]
    functions = "\n".join(sources).replace("public.", schema + ".").replace("private.", schema + ".")
    tables = ("users teams chats chat_members team_members chat_user_settings messages chat_reads "
              "chat_academic_archives chat_files user_blocks notification_preferences notification_outbox").split()
    shapes = "\n".join(f"create table {t} (like public.{t} including all);" for t in tables)
    owner, peer = (item["id"] for item in students)
    sql(f"""begin;
      create schema {schema};
      set local search_path to {schema};
      grant usage on schema {schema} to authenticated;
      {shapes}
      create table dm_pairs(chat_id uuid primary key, a uuid, b uuid);
      alter table chat_files add column if not exists is_sensitive boolean not null default false;
      create table chat_file_objects(file_id uuid, confirmed boolean, delete_requested_at timestamptz,
        deleted_at timestamptz, file_key text, chat_id uuid, uploaded_by uuid);
      create table group_collection_contributions(proof_file_id uuid);
      {functions}
      revoke all on function mark_chat_read(uuid,uuid) from public,anon;
      grant execute on function mark_chat_read(uuid,uuid) to authenticated;
      alter table chat_members enable row level security;
      alter table messages enable row level security;
      alter table chat_reads enable row level security;
      grant select on chat_members, messages, chat_reads to authenticated;
      create policy my_memberships on chat_members for select to authenticated using (user_id = auth.uid());
      create policy own_messages on messages for select to authenticated using (
        exists(select from chat_members m where m.chat_id = messages.chat_id and m.user_id = auth.uid()));
      create policy my_cursor on chat_reads for select to authenticated using (user_id = auth.uid());
      insert into users(id,login,name,surname) values
        ('{owner}','student_center_a','Anna','Center'), ('{peer}','student_center_b','Boris','Center');
      insert into chats(id,type) values ('{chat}','dm');
      insert into chat_members(chat_id,user_id) values ('{chat}','{owner}'), ('{chat}','{peer}');
      insert into dm_pairs(chat_id,a,b) values ('{chat}','{owner}','{peer}');
      commit;""")


def run():
    expected = "/supabase_db_student_platform_e2e"
    actual = subprocess.check_output(["docker", "inspect", "--format", "{{.Name}}", CONTAINER], text=True)
    if actual.strip() != expected or BASE != "http://127.0.0.1:55321":
        raise RuntimeError("Only the isolated local test stack is allowed")
    schema = "e2e_center_" + uuid4().hex[:12]
    chat = str(uuid4())
    with ExitStack() as stack:
        students = [stack.enter_context(account(f"{schema}{suffix}@student.local")) for suffix in ("a", "b")]
        install(schema, students, chat)
        stack.callback(sql, f"drop schema {schema} cascade;")
        port = stack.enter_context(gateway(schema))
        signals = stack.enter_context(TemporaryDirectory(prefix=schema))
        fixture = dict(schema=schema, accounts=students, chat=chat, restPort=port,
                       anon=status["ANON_KEY"], signals=signals)
        result = subprocess.run([
            "flutter.bat" if os.name == "nt" else "flutter", "test", "--no-pub", "--concurrency=2",
            "--reporter=expanded", "--dart-define=SUPABASE_URL=" + BASE,
            "test/notification_center_pair_local_test.dart", "test/notification_center_secondary_local_test.dart",
        ], cwd=ROOT, env=dict(os.environ, STUDENT_CENTER_PAIR=json.dumps(fixture)))
        if not result.returncode:
            if Path(signals, "primary").read_text() == Path(signals, "secondary").read_text():
                raise RuntimeError("Two independent test processes required")
            owner = students[0]["id"]
            sql(f"""begin; set local search_path to {schema};
              do $$begin
                if (select count(*) from messages) <> 6
                   or (select count(*) from notification_outbox) <> 6
                   or (select count(*) from app_notifications where recipient_id='{owner}') <> 6
                   or (select count(*) from app_notifications where read_at is null and deleted_at is null) <> 1
                   or not exists(select from app_notifications where body='pair-5' and read_at is null and deleted_at is null)
                   or not exists(select from chat_reads r join messages m on r.last_read_message_id=m.id
                      where r.user_id='{owner}' and m.body='pair-3' and r.last_read_at=m.created_at)
                then raise exception 'Final cursor, unread row or outbox mismatch'; end if;
              end$$; rollback;""")
            print("PASS database: 6 messages, 6 outbox rows, cursor at #3, only #5 unread", flush=True)
    if "(0 rows)" not in sql(f"select 1 from pg_namespace where nspname='{schema}';"):
        raise RuntimeError("Temporary notification schema was not removed")
    print("PASS cleanup: both local students, isolated schema, gateway and signals", flush=True)
    return result.returncode


if __name__ == "__main__":
    sys.exit(run())
