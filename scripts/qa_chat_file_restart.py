"""Crash one isolated Flutter test process and reopen its real disk cache offline."""
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]


def main():
    (ROOT / "build").mkdir(exist_ok=True)
    with TemporaryDirectory(prefix="file-restart-", dir=ROOT / "build") as tmp:
        directory = Path(tmp)
        (directory / "fixture").write_text("chat-restart-v1", encoding="utf8")
        for phase in ("stop", "resume"):
            env = dict(os.environ, STUDENT_FILE_RESTART_ROOT=tmp,
                       STUDENT_FILE_RESTART_PHASE=phase)
            result = subprocess.run(
                ["flutter.bat" if os.name == "nt" else "flutter", "test",
                 "--no-pub", "--reporter=expanded",
                 "test/chat_file_offline_restart_test.dart"],
                env=env, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                timeout=180)
            log = result.stdout.decode("utf8", errors="replace")
            if phase == "stop":
                marker = directory / "stop"
                if result.returncode == 0 or not marker.is_file() or not marker.read_text().isdigit():
                    raise RuntimeError(log)
                stopped = marker.read_text()
                print(f"PASS intentional process exit after seeding grants, pid={stopped}", flush=True)
            else:
                print(log, flush=True)
                if (result.returncode or "PASS offline photo and PDF" not in log or
                        f"pid={stopped}\n" in log.replace("\r", "")):
                    raise RuntimeError("Independent offline restart failed")


if __name__ == "__main__":
    main()
