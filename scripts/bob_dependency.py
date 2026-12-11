"""Serve a job's dependency and run Bob in a private copy of the fixture."""

from contextlib import contextmanager
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread


HARNESS = Path(__file__).resolve().parents[1] / "test/bob-harness"
NATIVE_SMOKE_PASS = 42


class FixtureHandler(SimpleHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/config/v1/smoke/smoke":
            return super().do_GET()
        body = b'{"version":1,"values":{"native_smoke":true}}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


@contextmanager
def dependency_server(archive):
    handler = partial(FixtureHandler, directory=archive.parent)
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}/{archive.name}"
        finally:
            server.shutdown()
            worker.join()


def run_native(project, base_url):
    engines = [
        file for file in (project / "bundle").glob("*/*")
        if file.is_file() and os.access(file, os.X_OK)
    ]
    if len(engines) != 1:
        raise SystemExit("expected one executable in the Linux bundle")
    engine = engines[0]
    if not engine.with_name("game.arcd").is_file():
        raise SystemExit("expected the game archive beside the bundled executable")
    save_dir = project / "save-data"
    save_dir.mkdir()
    try:
        result = subprocess.run(
            [engine, "--config=bootstrap.main_collection=/main/native.collectionc",
             f"--config=project.smoke_url={base_url}"],
            cwd=engine.parent,
            env={**os.environ, "DM_SAVE_HOME": str(save_dir)},
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=30,
        )
    except subprocess.TimeoutExpired as error:
        print((error.stdout or b"").decode(errors="replace"), end="")
        raise SystemExit("the bundled engine did not exit within 30 seconds") from error
    print(result.stdout, end="")
    if result.returncode != NATIVE_SMOKE_PASS:
        raise SystemExit(f"the bundled engine exited {result.returncode} without a fresh configuration")
    print("Native Remote Config smoke passed")


def build(archive, command):
    with TemporaryDirectory(prefix="defold-bob-") as directory:
        project = Path(directory)
        for name in ("input", "main"):
            shutil.copytree(HARNESS / name, project / name)
        with dependency_server(archive) as url:
            settings = (HARNESS / "game.project").read_text(encoding="utf-8")
            if settings.count("[project]\n") != 1:
                raise SystemExit("expected one [project] section in the Bob fixture")
            (project / "game.project").write_text(
                settings.replace("[project]\n", f"[project]\ndependencies#0 = {url}\n", 1),
                encoding="utf-8",
            )
            subprocess.run(command, cwd=project, check=True)
            run_native(project, url.rsplit("/", 1)[0])
        if not any(path.is_file() for path in (project / ".internal/lib").rglob("*.zip")):
            raise SystemExit("bob resolve did not fetch the library ZIP into .internal/lib")
        for output in (
            "main/harness.collectionc", "main/harness.scriptc", "shardpilot/sdk.luac",
            "main/native.collectionc", "shardpilot/crash.luac", "shardpilot/remote_config.luac",
            "shardpilot/samples/more-games/more_games.guic",
        ):
            if not (project / "build/default" / output).is_file():
                raise SystemExit(f"expected build output missing: build/default/{output}")


if __name__ == "__main__":
    build(Path(sys.argv[1]).resolve(strict=True), sys.argv[2:])
