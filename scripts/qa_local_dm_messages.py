"""Test the ordinary DM composer on two unused local E2E accounts.

Run: python scripts/qa_local_dm_messages.py FIRST.json SECOND.json
The minimal local fixture borrows chat RPCs for the duration of the test.
Use --prepared when the DM functions, pair table and Realtime are already installed.
Use --history to exercise equal-timestamp pagination in the message search.
Run: python scripts/qa_local_dm_messages.py --human
Run: python scripts/qa_local_dm_messages.py --send
Both modes create and remove their own pair of local students.
"""
import argparse
from contextlib import contextmanager, nullcontext
import json
import os
from pathlib import Path
import subprocess
from uuid import UUID, uuid4

from local_e2e_schema import ROOT, sql


def value(query):
    return sql("\\pset format unaligned\n\\pset tuples_only on\n" + query).strip()


def qa_accounts(paths):
    users = []
    for path in paths:
        account = json.loads(path.read_text(encoding="utf-8-sig"))
        if account["port"] != 55321 or not account["login"].startswith("e2e_"):
            raise ValueError("A synthetic local student on port 55321 is required")
        users.append(str(UUID(account["recipientId"])))
    if len(set(users)) != 2:
        raise ValueError("Two distinct students are required")
    ids = ",".join(f"'{user}'" for user in users)
    if value(f"select count(*) from public.users where id in ({ids}) and starts_with(login,'e2e_');") != "2":
        raise ValueError("Use two disposable local profiles")
    return users


@contextmanager
def chat_journey_rpcs():
    """Lease the checked-in chat functions only on the minimal local fixture."""
    summary = "public.get_my_chat_summaries()"
    additional = [
        "public.get_unread_in_chat(uuid)",
        "public.mark_chat_read(uuid,uuid)",
        "public.send_chat_message(uuid,text,text,uuid,text,uuid,uuid)",
    ]
    if value("select to_regprocedure('public.get_unread_in_chat(uuid)') is not null;") == "t":
        yield
        return
    # Preserve the placeholder's identity, owner, ACL and exact function body.
    saved = "e2e_summary_" + uuid4().hex
    signatures = [summary, *additional, f"public.{saved}()"]
    targets = ",".join(f"to_regprocedure('{name}')" for name in signatures)
    signature = f"""select md5(string_agg(p::text, ',' order by p.oid))
                    from pg_proc p where p.oid in ({targets})"""
    projection = (ROOT / "supabase/migrations/20260717155000_get_my_chat_summaries_rpc.sql").read_text("utf-8")
    baseline = (ROOT / "supabase/local/chat_journey_rpcs.sql").read_text("utf-8")
    already_present = " or ".join(f"to_regprocedure('{name}') is not null" for name in additional)
    expected = value(f"""
      begin;
      do $$ begin
        if {already_present}
          or to_regclass('public.chat_members_user_chat_idx') is null
          or to_regclass('public.chat_reads_user_chat_idx') is null
          or not exists(select 1 from pg_proc where oid=to_regprocedure('{summary}')
            and pg_get_function_result(oid)='TABLE(chat_id uuid)'
            and btrim(prosrc,E' \\r\\n\\t')='select null::uuid where false;')
        then raise exception 'Expected the minimal local chat fixture'; end if;
      end $$;
      alter function {summary} rename to {saved};
    """ + projection + baseline + f"""
      {signature};
      notify pgrst,'reload schema';
      commit;
    """)
    try:
        yield
    finally:
        drops = "\n".join(f"drop function {name};" for name in [summary, *additional])
        sql(f"""
          begin;
          do $$ begin
            if ({signature}) is distinct from '{expected}'
            then raise exception 'Chat RPC fixture changed; preserving the current schema'; end if;
          end $$;
          {drops}
          alter function public.{saved}() rename to get_my_chat_summaries;
          notify pgrst,'reload schema';
          commit;
        """)
        print("PASS original local chat summary restored and temporary RPCs removed", flush=True)


@contextmanager
def dm_schema(users):
    # This is the minimal historical database. Refuse to replace existing RPCs,
    # publication settings or table definitions. --prepared skips all DDL.
    migrations = ROOT / "supabase/migrations"
    files = (migrations / "20261029214551_private_chat_file_access.sql").read_text("utf-8")
    objects, boundary, _ = files.partition("-- Audited legacy rows")
    send_start = files.index("CREATE OR REPLACE FUNCTION public.send_message_in_chat_with_files(")
    if not boundary:
        raise RuntimeError("Canonical DM migration boundary missing")
    send = files[send_start:]
    receipts = (migrations / "20261029203453_idempotent_dm_send.sql").read_text("utf-8")
    pair = "public.dm_pairs"
    tables = ["private.chat_file_objects", "private.dm_send_receipts", "public.group_collection_contributions"]
    procs = ["public.send_dm_message_once(uuid,text,text,uuid,uuid[])",
             "public.send_message_in_chat_with_files(uuid,text,uuid,uuid[])"]
    owned = [f"to_regclass('{table}')::oid" for table in [pair, *tables]] + [
        f"to_regprocedure('{proc}')::oid" for proc in procs]
    signature = "select concat_ws(':'," + ",".join(owned) + ");"
    ids = ",".join(f"'{uid}'::uuid" for uid in users)
    sql(f"""
      begin;
      do $$begin
        if num_nonnulls({','.join(owned)}) <> 0
          or to_regprocedure('public.get_unread_in_chat(uuid)') is null
          or to_regprocedure('public.ensure_dm_chat(uuid)') is null
          or exists(select 1 from pg_publication_tables where pubname='supabase_realtime'
                    and schemaname='public' and tablename='messages')
          or exists(select 1 from information_schema.columns where table_schema='public'
                    and table_name='chat_files' and column_name='is_sensitive')
          or (select relreplident from pg_class where oid='public.messages'::regclass)<>'d'
        then raise exception 'Expected minimal local chat schema; use --prepared for an existing DM setup'; end if;
      end$$;
      create table public.dm_pairs(
        a uuid references public.users(id) on delete cascade, b uuid references public.users(id) on delete cascade,
        chat_id uuid unique not null references public.chats(id) on delete cascade, primary key(a,b));
      alter table public.dm_pairs enable row level security;
      revoke all on public.dm_pairs from public, anon, authenticated;
      alter table public.chat_files add column is_sensitive boolean not null default false;
      -- Local baseline shape used by text-only sends (no collection or file rows).
      create table public.group_collection_contributions(proof_file_id uuid,user_id uuid,collection_id uuid);
      alter table public.group_collection_contributions enable row level security;
      revoke all on public.group_collection_contributions from public,anon,authenticated;
      alter table public.messages replica identity full;
      alter publication supabase_realtime add table public.messages where (author_id in ({ids}));
    """ + objects + send + receipts + "notify pgrst,'reload schema'; commit;")
    expected = value(signature)
    try:
        yield
    finally:
        if value(signature) != expected:
            raise RuntimeError("Local DM dependency changed; preserving database objects")
        sql("""
          begin; do $$begin
          if exists(select 1 from public.dm_pairs) or exists(select 1 from private.dm_send_receipts)
            or exists(select 1 from private.chat_file_objects) or exists(select 1 from public.group_collection_contributions)
            or exists(select 1 from public.chat_files where is_sensitive)
          then raise exception 'Local DM fixture contains additional data'; end if; end$$;
          alter publication supabase_realtime drop table public.messages;
          alter table public.messages replica identity default;
          drop function public.send_dm_message_once(uuid,text,text,uuid,uuid[]);
          drop function public.send_message_in_chat_with_files(uuid,text,uuid,uuid[]);
          drop table private.dm_send_receipts, private.chat_file_objects, public.group_collection_contributions, public.dm_pairs;
          alter table public.chat_files drop column is_sensitive;
          notify pgrst,'reload schema'; commit;
        """)


def run(paths, users, *, hold_page=False, history=False, human=False, send=False):
    a, b = users
    pair = f"a=least('{a}'::uuid,'{b}'::uuid) and b=greatest('{a}'::uuid,'{b}'::uuid)"
    if value(f"select chat_id from public.dm_pairs where {pair};"):
        raise ValueError("Use two disposable students with no existing direct conversation")
    marker = uuid4().hex
    env = dict(os.environ, STUDENT_ORDINARY_DM_CONFIGS=json.dumps([str(p) for p in paths]),
               STUDENT_DM_MARKER=marker, STUDENT_DM_HOLD_PAGE="1" if hold_page else "0",
               STUDENT_DM_HISTORY="1" if history else "0",
               STUDENT_DM_HUMAN="1" if human else "0",
               STUDENT_DM_SEND="1" if send else "0")
    try:
        if history:
            if list(users) != qa_accounts(paths):
                raise ValueError("Use only the local pair for the search journey")
            chat_id = uuid4()
            first, second = sorted(users)
            sql(f"""
              begin;
              insert into public.chats(id,type) values('{chat_id}','dm');
              insert into public.dm_pairs(a,b,chat_id) values('{first}','{second}','{chat_id}');
              insert into public.chat_members(chat_id,user_id)
                values('{chat_id}','{a}'),('{chat_id}','{b}');
              insert into public.messages(chat_id,author_id,body,content,msg_type,created_at)
                select '{chat_id}','{b}',txt,txt,'text',now()-interval '1 day'
                from (select 'Лекция '||i||' {marker}' as txt from generate_series(1,119) i) s;
              insert into public.messages(chat_id,author_id,body,content,msg_type,created_at)
                values('{chat_id}','{b}','Аудитория 305 {marker}','Аудитория 305 {marker}',
                       'text',now()-interval '2 days');
              commit;
            """)
        result = subprocess.call(["flutter.bat" if os.name == "nt" else "flutter", "test", "--no-pub",
                                "--reporter=expanded", "--dart-define=SUPABASE_URL=http://127.0.0.1:55321",
                                "test/ordinary_dm_messages_local_test.dart"], cwd=ROOT, env=env)
        if send and not result:
            counts = value(f"""select count(*),
                count(*) filter (where m.author_id='{a}'),
                count(*) filter (where m.author_id='{a}' and parent.author_id='{b}'),
                count(*) filter (where m.author_id='{b}' and parent.author_id='{a}'),
                count(distinct receipt.message_id),
                count(distinct m.body)
              from public.messages m
              left join public.messages parent on parent.id=m.reply_to_id and parent.chat_id=m.chat_id
              left join private.dm_send_receipts receipt on receipt.message_id=m.id
                and receipt.actor_id=m.author_id and receipt.chat_id=m.chat_id
              where m.chat_id=(select chat_id from public.dm_pairs where {pair});""")
            if counts != "8|4|2|1|8|7":
                raise AssertionError(f"Unexpected send and receipt counts: {counts}")
            print("PASS PostgreSQL confirmed four messages per student, three linked replies, "
                  "eight distinct receipts and one shared phrase", flush=True)
        if human and not result:
            counts = value(f"""select count(*),
                count(*) filter (where m.author_id='{a}'),
                count(*) filter (where m.author_id='{a}' and parent.author_id='{b}'),
                count(distinct m.reply_to_id),
                count(*) filter (where m.author_id='{a}' and m.edited_at is not null),
                count(*) filter (where m.author_id='{b}' and m.edited_at is not null)
              from public.messages m
              left join public.messages parent on parent.id=m.reply_to_id and parent.chat_id=m.chat_id
              where m.chat_id=(select chat_id from public.dm_pairs where {pair});""")
            if counts != "9|7|6|2|1|1":
                raise AssertionError(f"Unexpected personal chat message counts: {counts}")
            print("PASS PostgreSQL confirmed nine messages, six replies to two peer messages "
                  "and one edited row per student", flush=True)
        return result
    finally:
        chat = value(f"select chat_id from public.dm_pairs where {pair};")
        if chat:
            chat = str(UUID(chat))
            sql(f"""
              begin; do $$begin
                if exists(select 1 from public.chat_members where chat_id='{chat}' and user_id not in ('{a}','{b}'))
                  or exists(select 1 from public.messages where chat_id='{chat}' and
                    (author_id not in ('{a}','{b}') or right(coalesce(body,''),33)<>' {marker}'))
                then raise exception 'Preserving foreign data in local test chat'; end if;
              end$$;
              delete from public.notification_outbox where recipient_id in ('{a}','{b}') and
                app_notification_id in(select id from public.app_notifications where data->>'chat_id'='{chat}');
              delete from public.app_notifications where recipient_id in ('{a}','{b}') and data->>'chat_id'='{chat}';
              delete from public.chats where id='{chat}' and exists(select 1 from public.dm_pairs where {pair} and chat_id='{chat}');
              commit;
            """)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("accounts", type=Path, nargs="*")
    isolated = parser.add_mutually_exclusive_group()
    isolated.add_argument("--human", action="store_true")
    isolated.add_argument("--send", action="store_true")
    parser.add_argument("--prepared", action="store_true")
    parser.add_argument("--history", action="store_true")
    args = parser.parse_args()
    if args.human or args.send:
        if args.accounts or args.history or args.prepared:
            parser.error("--human and --send require an isolated fixture and create their own accounts")
        from qa_local_account_journey import disposable_students
        if value("select to_regclass('public.dm_pairs') is null;") != "t":
            raise RuntimeError("DM fixture is already in use")
        with disposable_students() as (paths, users, _), chat_journey_rpcs(), dm_schema(users):
            if qa_accounts(paths) != list(users):
                raise RuntimeError("Unexpected local test pair")
            result = run(paths, users, human=args.human, send=args.send)
        if value("select to_regclass('public.dm_pairs') is null;") != "t":
            raise RuntimeError("DM fixture was not removed")
        print("PASS isolated DM fixture removed", flush=True)
        raise SystemExit(result)
    if len(args.accounts) != 2:
        parser.error("provide two local accounts or use --human or --send")
    paths = [p.resolve(strict=True) for p in args.accounts]
    users = qa_accounts(paths)
    with (nullcontext() if args.prepared else chat_journey_rpcs()), (
        nullcontext() if args.prepared else dm_schema(users)
    ):
        if args.history:
            raise SystemExit(run(paths, users, history=True))
        for hold_page in (False, True):
            print("Testing Realtime join with initial history " +
                  ("in flight" if hold_page else "already displayed"), flush=True)
            result = run(paths, users, hold_page=hold_page)
            if result:
                raise SystemExit(result)
