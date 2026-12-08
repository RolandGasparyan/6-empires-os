"""Exercise the release script against command doubles, without Docker or network access."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


RELEASE = Path(__file__).with_name("deploy-release.sh")
SHA = "a" * 40


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.cert = self.root / "certs/live/6-empires.com"
        self.cert.mkdir(parents=True)
        self.env = {
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "TRACE": str(self.root / "trace"),
            "EXPECTED_TEST_SHA": SHA,
            "CERTBOT_CONF_DIR": str(self.root / "certs"),
        }
        (self.root / ".env").write_text(
            "POSTGRES_PASSWORD=test\nDATABASE_URL=test\nJWT_SECRET=test\nFOUNDER_BOOTSTRAP_TOKEN=test\n"
        )
        self.command("git", 'echo "$EXPECTED_TEST_SHA"')
        self.command("sleep", ":")
        self.command("curl", '''printf '%s' "${READY_BODY:-unavailable}"''')
        self.command("docker", r"""echo "$*" >> "$TRACE"
case "$*" in
  *" config --quiet"|*" build --pull api web")
    exit 0 ;;
  *" ps --status running -q nginx")
    echo "${NGINX_ID:-}" ;;
  run\ --rm*)
    test -z "${PORT_BUSY:-}" || exit 1
    printf cert > "$CERTBOT_CONF_DIR/live/6-empires.com/fullchain.pem"
    printf key > "$CERTBOT_CONF_DIR/live/6-empires.com/privkey.pem" ;;
  *" up -d --wait "*|*" run --rm --no-deps api alembic upgrade head"|*" exec -T nginx nginx "*|*" ps")
    exit 0 ;;
  *) echo "Unexpected Docker operation: $*" >&2; exit 9 ;;
esac""")
        for command in ("fuser", "lsof", "ss", "kill", "xargs"):
            self.command(command, 'echo "unexpected host operation" >> "$TRACE"; exit 9')

    def command(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/sh\n" + body + "\n")
        path.chmod(0o755)

    def run_release(self, **env):
        result = subprocess.run(
            ["bash", str(RELEASE), SHA], cwd=self.root,
            env={**self.env, **env}, capture_output=True, text=True, timeout=15,
        )
        trace = (self.root / "trace").read_text()
        self.assertNotIn("unexpected host operation", trace)
        return result, trace

    def with_cert(self):
        for name in ("fullchain.pem", "privkey.pem"):
            (self.cert / name).write_text("present")

    def test_existing_stack_reloads_only_the_project_proxy(self):
        self.with_cert()
        result, trace = self.run_release(READY_BODY=json.dumps({"status": "ready"}))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("exec -T nginx nginx -s reload", trace)
        self.assertNotIn(" down", trace)
        self.assertNotIn("--remove-orphans", trace)
        self.assertFalse(any(line.startswith(("stop ", "rm ", "ps ")) for line in trace.splitlines()))

    def test_busy_port_blocks_bootstrap_before_migration(self):
        result, trace = self.run_release(PORT_BUSY="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("-p 80:80", trace)
        self.assertNotIn("alembic", trace)
        self.assertNotIn(" up ", trace)

    def test_running_project_proxy_uses_webroot(self):
        result, trace = self.run_release(NGINX_ID="project-proxy", READY_BODY='{"status":"ready"}')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--webroot -w /var/www/certbot", trace)
        self.assertNotIn("-p 80:80", trace)

    def test_unready_external_route_fails_the_release(self):
        self.with_cert()
        result, _ = self.run_release(READY_BODY='{"status":"starting"}')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("external readiness check failed", result.stderr)
        self.assertNotIn("[deploy] verified", result.stdout)


if __name__ == "__main__":
    unittest.main()
