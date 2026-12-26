"""Two disposable local DM students, real PDF PUTs and abrupt app restarts.

Run python scripts/qa_local_attachment_send.py. Only the local fixture is
supported. Object signing/confirmation is simulated, not the message RPC.
"""
from contextlib import contextmanager
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread
from uuid import uuid4

from reportlab.pdfgen.canvas import Canvas

from local_e2e_schema import ROOT, sql
from qa_local_account_journey import disposable_students
from qa_local_dm_messages import chat_journey_rpcs, dm_schema, qa_accounts, value


@contextmanager
def conversation(a, b, chat):
    first, second = sorted((a, b))
    source = (ROOT / "supabase/migrations/20261029214551_private_chat_file_access.sql").read_text("utf-8")
    create = source[source.index("create or replace function public.save_chat_file("):source.index("-- One overload")]
    grants = source[source.index("revoke all on function public.save_chat_file("):source.index("-- Match get_chat_messages_page")]
    signature = "public.save_chat_file(uuid,text,text,text,text,bigint,uuid,uuid)"
    sql(f"""
        begin;
        insert into public.chats(id,type) values('{chat}','dm');
        insert into public.dm_pairs(a,b,chat_id) values('{first}','{second}','{chat}');
        insert into public.chat_members(chat_id,user_id) values('{chat}','{a}'),('{chat}','{b}');
        {create.replace('create or replace function', 'create function', 1)}
        {grants}
        notify pgrst,'reload schema';
        commit;
    """)
    oid = int(value(f"select '{signature}'::regprocedure::oid;"))
    try:
        yield
    finally:
        sql(f"""
          begin;
          do $$ begin
            if '{signature}'::regprocedure::oid <> {oid}
              or not exists(select 1 from public.dm_pairs where a='{first}' and b='{second}' and chat_id='{chat}')
              or exists(select 1 from public.chat_members where chat_id='{chat}' and user_id not in ('{a}','{b}'))
              or exists(select 1 from public.messages where chat_id='{chat}' and author_id<>'{a}')
              or exists(select 1 from public.chat_files where chat_id='{chat}' and uploaded_by<>'{a}')
            then raise exception 'Unexpected local test ownership'; end if;
          end $$;
          delete from public.notification_outbox where recipient_id in ('{a}','{b}') and
            app_notification_id in(select id from public.app_notifications where data->>'chat_id'='{chat}');
          delete from public.app_notifications where recipient_id in ('{a}','{b}') and data->>'chat_id'='{chat}';
          delete from private.chat_file_objects where chat_id='{chat}' and uploaded_by='{a}';
          delete from public.chat_files where chat_id='{chat}' and uploaded_by='{a}';
          delete from public.chats where id='{chat}';
          drop function {signature};
          notify pgrst,'reload schema';
          commit;
        """)


@contextmanager
def uploads(folder, chat, author):
    expected = {}
    accepted = []
    for i, name in enumerate(["Plan.pdf", "Plan.pdf", "Notes.pdf", "Final.pdf"]):
        path = folder / str(i) / name
        path.parent.mkdir()
        doc = Canvas(str(path), invariant=True)
        doc.drawString(100, 500, f"Lab sheet {i + 1}")
        doc.save()
        expected[sha256(path.read_bytes()).digest()] = (i, name)
    prefix = f"chats/{chat}/{uuid4().hex}"
    attempts = []

    class LocalStore(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_PUT(self):
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size < 100_000:
                self.send_error(400)
                return
            row = expected.get(sha256(self.rfile.read(size)).digest())
            if not row or self.path != f"/{prefix}/{row[0]}.pdf":
                self.send_error(400)
                return
            index, name = row
            attempts.append(index)
            if len(attempts) == 1:
                self.close_connection = True  # disconnect before accepting a single object
                return
            key = f"{prefix}/{index}.pdf"
            if index in accepted:
                self.send_error(409)
                return
            sql(f"""
                insert into private.chat_file_objects
                  (file_key,chat_id,uploaded_by,file_name,file_type,file_size,file_url,confirmed)
                values('{key}','{chat}','{author}','{name}','application/pdf',{size},'{origin}/{key}',true);
            """)
            accepted.append(index)
            self.send_response(200)
            self.send_header("Content-Length", "0")
            self.end_headers()

    with HTTPServer(("127.0.0.1", 0), LocalStore) as server:
        origin = f"http://127.0.0.1:{server.server_port}"
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield origin, prefix, attempts, accepted
        finally:
            server.shutdown()
            thread.join()


def run():
    with disposable_students() as (paths, users, _), chat_journey_rpcs(), dm_schema(users):
        if qa_accounts(paths) != list(users):
            raise ValueError("Only the two disposable local students are allowed")
        a, b = users
        chat = uuid4()
        with conversation(a, b, chat), TemporaryDirectory(dir=ROOT / "build") as tmp:
            folder = Path(tmp)
            with uploads(folder, chat, a) as (origin, prefix, attempts, accepted):
                for phase in ["pick", "send", "recover"]:
                    env = dict(os.environ, STUDENT_PDF_PAIR=json.dumps([str(p) for p in paths]),
                               STUDENT_PDF_DIR=tmp, STUDENT_PDF_PHASE=phase,
                               STUDENT_PDF_STORE=origin, STUDENT_PDF_PREFIX=prefix)
                    result = subprocess.run([
                        "flutter.bat", "test", "--no-pub", "--reporter=expanded",
                        "--dart-define=SUPABASE_URL=http://127.0.0.1:55321",
                        "test/ordinary_attachment_send_local_test.dart",
                    ], cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                        encoding="utf-8", errors="replace", timeout=150)
                    marker = folder / phase
                    if not marker.is_file() or (result.returncode == 0) != (phase == "recover"):
                        print(result.stdout[-5200:])
                        raise RuntimeError(f"Unexpected end of {phase}, PUTs={attempts}")
                    # On Windows, exit(73) can bypass the last stdout line.
                    # The checkpoint is written only after the UI assertions.
                    for line in result.stdout.splitlines():
                        if line.startswith("PASS PDF-") and not line.startswith("PASS PDF-02"):
                            print(line)
                    if phase == "pick":
                        print("PASS PDF-02 two distinct same-name PDFs, no third slot on reselection")
                    print(phase, "Flutter PID", int(marker.read_text()), "PUT order", attempts)
                    counts = value(f"""
                        select count(*)||':'||count(distinct f.id)||':'||count(distinct m.id)
                        from public.chat_files f left join public.messages m on f.message_id=m.id
                        where f.chat_id='{chat}' and f.uploaded_by='{a}' and not f.is_deleted;
                    """)
                    messages = int(value(f"select count(*) from public.messages where chat_id='{chat}';"))
                    if messages != {"pick": 0, "send": 2, "recover": 3}[phase]:
                        raise AssertionError(f"Unexpected total messages: {messages}")
                    if counts != {"pick": "1:1:0", "send": "3:3:2", "recover": "4:4:3"}[phase]:
                        raise AssertionError(f"File linkage after {phase}: {counts}")
                if attempts != [0, 1, 0, 2, 3] or accepted != [1, 0, 2, 3]:
                    raise AssertionError(f"Unexpected object requests {attempts}")
                links = value(f"""
                    select string_agg(k,',' order by k) from (
                    select string_agg(right(file_key,5),'+' order by file_key) k from public.chat_files
                    where chat_id='{chat}' group by message_id) groups_;
                """)
                if links != "0.pdf+1.pdf,2.pdf,3.pdf":
                    raise AssertionError("Unexpected attachment grouping: " + links)
                if value(f"select count(*) from private.dm_send_receipts where chat_id='{chat}';") != "3":
                    raise AssertionError("Expected exactly three distinct receipts")
                print("PASS SQL three separate messages/receipts, four byte-verified files, no orphan or duplicate")


if __name__ == "__main__":
    run()
