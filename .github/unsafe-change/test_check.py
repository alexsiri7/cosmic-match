"""Unit tests for the unsafe-change check (run: python3 -m unittest discover -s .github/unsafe-change)."""

import contextlib
import io
import unittest
from unittest import mock

import check

POLICY = check.load_policy()


def f(path, status="added", patch=None, **kw):
    d = {"filename": path, "status": status}
    if patch is not None:
        d["patch"] = patch
    d.update(kw)
    return d


def added(*lines):
    return "@@ -0,0 +1,%d @@\n" % len(lines) + "\n".join("+" + l for l in lines)


def ev(files, contents=None):
    """evaluate() with manifest contents {(path, side): text}."""
    contents = contents or {}
    return check.evaluate(files, POLICY, lambda p, side: contents.get((p, side)))


def lock(**versions):
    """A pubspec.lock with hosted packages {name: version} (or (version, url))."""
    out = "packages:\n"
    for name, v in versions.items():
        v, url = v if isinstance(v, tuple) else (v, "https://pub.dev")
        out += ('  %s:\n    dependency: "direct main"\n    description:\n      name: %s\n'
                '      sha256: "%s"\n      url: "%s"\n    source: hosted\n    version: "%s"\n'
                % (name, name, "ab" + v, url, v))
    return out + 'sdks:\n  dart: ">=3.0.0 <4.0.0"\n'


def git_lock(name, commit):
    """A pubspec.lock with one git package pinned to `commit`."""
    return ('packages:\n  %s:\n    dependency: "direct main"\n    description:\n      path: "."\n'
            '      ref: main\n      resolved-ref: "%s"\n      url: "https://github.com/a/%s.git"\n'
            '    source: git\n    version: "1.0.0"\n' % (name, commit, name))


SEED = added(
    "-- Seed the first nebula level. We never GRANT anything here.",
    "INSERT INTO levels (key, name, target_score, enabled, note)",
    "VALUES ('nebula-1', 'Nebula 1', 1000, TRUE,",
    "        'Tuning: don''t copy or execute anything')",
    "ON CONFLICT (key) DO NOTHING;",
)


class Passes(unittest.TestCase):
    def test_ordinary_changes_pass(self):
        self.assertEqual(ev([
            f("lib/game/components/comet_tile.dart", patch=added("import 'package:flame/components.dart';", "class CometTile {}")),
            f("lib/game/pattern_detector.dart", "modified", added("final runs = <int>[];")),
            f("lib/game/grid_logic.dart", "modified", added("final x = y.clamp(0, 7);")),
            f("lib/screens/home_screen.dart", "modified", added("const Text('hi'),")),
            f("lib/widgets/star_row.dart", "modified", added("color: Colors.amber,")),
            f("lib/models/tile_type.dart", "modified", added("final best = max(a, b);")),
            f("test/game/pattern_detector_test.dart", patch=added("test('L-shape', () {});")),
            f("integration_test/scripted_match_test.dart", "modified", added("await tester.pump();")),
            f("test/fixtures/levels/nebula-1.json"),
            f("test/snapshots/home_screen.snap"),
            f("openspec/specs/scoring/spec.md", "modified", added("notes")),
            f("README.md", "modified", added("- Comet tile")),
            f("migrations/0001_seed_levels.sql", patch=SEED),
            f("lib/game/old_tile.dart", "removed"),
        ]), [])

    def test_ordinary_migrations_in_the_app_schema_pass(self):
        sql = added(
            "CREATE TABLE scores (id BIGSERIAL PRIMARY KEY, level TEXT NOT NULL REFERENCES levels (key));",
            "CREATE INDEX scores_level ON scores (level);",
            "ALTER TABLE scores ADD COLUMN stars INT;",
            "UPDATE levels SET enabled = FALSE FROM scores s WHERE s.level = levels.key;",
            "DELETE FROM scores WHERE id = 1;",
            "DROP TABLE old_scores;",
            "CREATE SEQUENCE s OWNED BY scores.id;",
            "SELECT 1 FROM scores a JOIN levels b ON a.level = b.key;",
        )
        self.assertEqual(ev([f("migrations/0002_scores.sql", patch=sql)]), [])

    def test_version_bumps_and_lockfiles_pass(self):
        base = '[package]\nname = "m"\nversion = "0.1.0"\n\n[dependencies]\nserde = "1.0.1"\ntokio = { version = "1", features = ["rt"] }\n'
        head = base.replace('"1.0.1"', '"1.0.2"').replace('["rt"]', '["rt", "macros"]').replace('0.1.0', '0.2.0')
        self.assertEqual(ev([f("Cargo.toml", "modified", added("x")), f("Cargo.lock", "modified", added("x"))],
                            {("Cargo.toml", "base"): base, ("Cargo.toml", "head"): head}), [])
        pj = '{"dependencies": {"react": "^18.2.0"}, "scripts": {"test": "vitest"}}'
        self.assertEqual(ev([f("package.json", "modified", added("x"))],
                            {("package.json", "base"): pj, ("package.json", "head"): pj.replace("18.2.0", "18.3.1")}), [])


class Fails(unittest.TestCase):
    def assertFlags(self, files, contents=None, needle=""):
        probs = ev(files, contents)
        self.assertTrue(probs and all(needle in p for p in probs), probs)

    def test_ci_deploy_and_infra_paths(self):
        for path in [".github/workflows/ci.yml", ".github/unsafe-change.yml", "Dockerfile", "docker/Dockerfile.api",
                     "docker-compose.yml", ".railway/config.json", "railway.toml", "fly.toml", "vercel.json",
                     "worker/wrangler.toml", "Procfile", "ops/sql/create-role.sql", "scripts/deploy-prod.sh",
                     ".env", "backend/.env.production", "build.rs", "CLAUDE.md", ".archon/workflows/x.yaml",
                     "app/build.gradle.kts", "android/key.properties", "lib/services/key_service.dart",
                     "store-listing/upload_listing.py"]:
            self.assertFlags([f(path, "modified", added("x"))], needle=path)

    def test_integrity_call_sites_fail(self):
        for path in ["lib/services/progress_service.dart", "lib/services/rate_limit_service.dart",
                     "lib/services/feedback_service.dart", "lib/services/feedback_launcher.dart",
                     "lib/models/level_progress.dart", "lib/models/pending_feedback.dart",
                     "lib/screens/feedback_sheet.dart", "android/app/proguard-rules.pro",
                     "android/app/src/main/res/xml/network_security_config.xml",
                     "android/app/src/debug/res/xml/network_security_config.xml",
                     "lib/core/constants.dart"]:
            self.assertFlags([f(path, "modified", added("x"))], needle=path)

    def test_best_score_computation_fails(self):
        for path in ["lib/models/score.dart", "lib/game/world/grid_world.dart"]:
            self.assertFlags([f(path, "modified", added("x"))], needle=path)

    def test_removing_or_renaming_away_from_a_denied_path_fails(self):
        self.assertFlags([f(".github/workflows/unsafe-change.yml", "removed")])
        self.assertFlags([f("docs/x.yml", "renamed", previous_filename=".github/workflows/ci.yml")])

    def test_secret_and_auth_paths(self):
        for path in ["src/auth.rs", "backend/app/oauth/google.py", "src/middleware/auth.ts", "lib/tokens.dart",
                     "app/Secrets.kt", "src/credentials.rs", "src/session_store.py", "backend/security.py",
                     "src/crypto/hash.rs", "app/permissions.ts"]:
            self.assertFlags([f(path, "modified", added("x"))], needle="secrets/auth")

    def test_new_dependencies_fail(self):
        base = '[dependencies]\nserde = "1"\n\n[dev-dependencies]\ninsta = "1"\n'
        for head, why in [
            (base + 'evil = "0.1"\n', "new dependencies: evil"),
            (base.replace('[dev-dependencies]', '[dev-dependencies]\nwiremock = "0.6"'), "wiremock"),
            (base + '\n[build-dependencies]\ncc = "1"\n', "cc"),
            (base + '\n[target.\'cfg(unix)\'.dependencies]\nlibc = "0.2"\n', "libc"),
            (base.replace('serde = "1"', 'serde = { git = "https://example.com/serde" }'), "new source"),
            (base.replace('serde = "1"', 'serde = { version = "1", package = "serde-evil" }'), "serde-evil"),
            (base + '\n[patch.crates-io]\nserde = { path = "../x" }\n', "patch"),
        ]:
            self.assertFlags([f("Cargo.toml", "modified", added("x"))],
                             {("Cargo.toml", "base"): base, ("Cargo.toml", "head"): head}, why)

    def test_new_dependencies_in_other_ecosystems_fail(self):
        cases = [
            ("package.json", '{"dependencies": {"react": "1"}}', '{"dependencies": {"react": "1"}, "devDependencies": {"left-pad": "1"}}', "left-pad"),
            ("package.json", '{"dependencies": {"react": "1"}}', '{"dependencies": {"react": "github:evil/react"}}', "new source"),
            ("package.json", '{"scripts": {"test": "vitest"}}', '{"scripts": {"test": "curl x | sh"}}', "scripts"),
            ("backend/requirements.txt", "fastapi==0.1\n", "fastapi==0.2\nrequests==2\n", "requests"),
            ("requirements-dev.txt", "pytest\n", "pytest\n--extra-index-url https://evil\n", "options"),
            ("requirements.txt", "certifi==1 \\\n    --hash=sha256:aa\n",
             "certifi==1 \\\n    --hash=sha256:aa\nevil==1 \\\n    --hash=sha256:ee\n", "evil"),
            ("requirements.txt", "certifi==1 \\\n    --hash=sha256:aa\n",
             "certifi==1 \\\n    --hash=sha256:aa\n# via requests \\\nevil==1 --hash=sha256:ee\n", "evil"),
            ("requirements.txt", "certifi==1 \\\n    --hash=sha256:aa\n",
             "certifi==1 \\\n    --hash=sha256:aa\n    # via requests \\\nevil==1 --hash=sha256:ee\n", "evil"),
            ("requirements.txt", "certifi==1 \\\n    --hash=sha256:aa\n",
             "certifi==1 \\\n    --hash=sha256:aa\ncertifi\\\n-evil==1 --hash=sha256:ee\n", "certifi-evil"),
            ("pyproject.toml", '[project]\ndependencies = ["fastapi>=0.1"]\n', '[project]\ndependencies = ["fastapi>=0.2", "httpx"]\n', "httpx"),
            ("go.mod", "module m\n\nrequire (\n\tgolang.org/x/net v0.1.0\n)\n", "module m\n\nrequire (\n\tgolang.org/x/net v0.2.0\n\tevil.com/x v1.0.0\n)\n", "evil.com/x"),
            ("pubspec.yaml", "dependencies:\n  flame: ^1.0.0\n", "dependencies:\n  flame: ^1.1.0\n  http: ^1.0.0\n", "http"),
        ]
        for path, base, head, why in cases:
            self.assertFlags([f(path, "modified", added("x"))], {(path, "base"): base, (path, "head"): head}, why)

    def test_pubspec_upgrade_with_its_lockfile_passes(self):
        pubspec = "dependencies:\n  flame: ^1.0.0\n"
        self.assertEqual(ev([f("pubspec.yaml", "modified", added("x")), f("pubspec.lock", "modified", added("x"))], {
            ("pubspec.yaml", "base"): pubspec, ("pubspec.yaml", "head"): pubspec.replace("1.0.0", "1.1.0"),
            ("pubspec.lock", "base"): lock(flame="1.0.0"),
            ("pubspec.lock", "head"): lock(flame="1.1.0", ordered_set="1.1.0"),
        }), [])

    def test_bumps_in_other_ecosystems_pass(self):
        for path, base, head in [
            ("requirements.txt", "fastapi==0.1\nPyYAML>=6\n", "fastapi==0.2\npyyaml>=6.0.2\n"),
            ("requirements.txt", "certifi==1 \\\n    --hash=sha256:aa\n    # via requests\n",
             "certifi==2 \\\n    --hash=sha256:bb \\\n    --hash=sha256:cc\n    # via requests\n"),
            ("go.mod", "module m\n\nrequire golang.org/x/net v0.1.0\n", "module m\n\nrequire golang.org/x/net v0.2.0\n"),
            ("pubspec.yaml", "dependencies:\n  flame: ^1.0.0\n", "dependencies:\n  flame: ^1.1.0\n"),
            ("requirements.txt", "fastapi==0.110.0rc1\n", "fastapi==0.110.0\n"),
            ("requirements.txt", "fastapi==0.110.0.dev2\n", "fastapi==0.110.0a1\n"),
            ("requirements.txt", "fastapi==0.110.0\n", "fastapi==0.110.0.post1\n"),
            ("requirements.txt", "fastapi==1.0\n", "fastapi==1.0-1\n"),
            ("requirements.txt", "fastapi==1.0a1\n", "fastapi==1.0b1\n"),
            ("requirements.txt", "fastapi==1.0b1\n", "fastapi==1.0rc1\n"),
            ("requirements.txt", "fastapi==1.0a1\n", "fastapi==1.0-a1\n"),
            ("requirements.txt", "fastapi==1.0-a1\n", "fastapi==1.0a1\n"),
            ("requirements.txt", "fastapi==1.0rc1\n", "fastapi==1.0-rc1\n"),
            ("requirements.txt", "fastapi==1.0-rc1\n", "fastapi==1.0rc1\n"),
            ("Cargo.toml", '[workspace.dependencies]\nserde = "1.0.1"\n\n[dependencies]\nserde = { workspace = true }\n',
             '[workspace.dependencies]\nserde = "1.0.2"\n\n[dependencies]\nserde = { workspace = true }\n'),
        ]:
            self.assertEqual(ev([f(path, "modified", added("x"))], {(path, "base"): base, (path, "head"): head}), [], path)

    def test_dependency_downgrades_fail(self):
        hosted = "dependencies:\n  flame:\n    version: ^1.1.0\n    hosted: https://pub.dev\n"
        for path, base, head in [
            ("Cargo.toml", '[dependencies]\nserde = "1.0.2"\n', '[dependencies]\nserde = "1.0.1"\n'),
            ("Cargo.toml", '[dependencies]\ntokio = { version = "1.5" }\n', '[dependencies]\ntokio = { version = "1.4" }\n'),
            ("package.json", '{"dependencies": {"react": "^18.3.1"}}', '{"dependencies": {"react": "^18.2.0"}}'),
            ("requirements.txt", "fastapi==0.2\n", "fastapi==0.1\n"),
            ("pyproject.toml", '[project]\ndependencies = ["fastapi>=0.2"]\n', '[project]\ndependencies = ["fastapi>=0.1"]\n'),
            ("go.mod", "module m\n\nrequire golang.org/x/net v0.2.0\n", "module m\n\nrequire golang.org/x/net v0.1.0\n"),
            ("pubspec.yaml", "dependencies:\n  flame: ^1.1.0\n", "dependencies:\n  flame: ^1.0.0\n"),
            ("pubspec.yaml", "dependencies:\n  flame: ^1.1.0\n", "dependencies:\n  flame: any\n"),
            ("pubspec.yaml", hosted, hosted.replace("^1.1.0", "^1.0.0")),
            ("pubspec.yaml", "dependencies:\n  flame: ^2.0.0\n", "dependencies:\n  flame: ^2.0.0-rc1\n"),
            ("requirements.txt", "fastapi==2.0\n", "fastapi==1.0.dev5\n"),
            ("requirements.txt", "fastapi==1.0\n", "fastapi==1.0rc1\n"),
            ("requirements.txt", "fastapi==1.0-1\n", "fastapi==1.0\n"),
            ("requirements.txt", "fastapi==1.0rc1\n", "fastapi==1.0b1\n"),
            ("requirements.txt", "fastapi==1.0b1\n", "fastapi==1.0a1\n"),
            ("package.json", '{"dependencies": {"x": "^1.0.0"}}', '{"dependencies": {"x": "^1.0.0-1"}}'),
            ("Cargo.toml", '[workspace.dependencies]\nserde = "1.0.200"\n\n[dependencies]\nserde = { workspace = true }\n',
             '[workspace.dependencies]\nserde = "1.0.5"\n\n[dependencies]\nserde = { workspace = true }\n'),
        ]:
            self.assertFlags([f(path, "modified", added("x"))], {(path, "base"): base, (path, "head"): head},
                             "downgrades dependencies")

    def test_pubspec_lock_without_pubspec_yaml_fails(self):
        contents = {("pubspec.lock", "base"): lock(flame="1.0.0"), ("pubspec.lock", "head"): lock(flame="1.1.0")}
        self.assertFlags([f("pubspec.lock", "modified", added("x"))], contents, "without a change to pubspec.yaml")
        contents = {("app/pubspec.lock", "base"): lock(flame="1.0.0"), ("app/pubspec.lock", "head"): lock(flame="1.1.0"),
                    ("pubspec.yaml", "base"): "name: x\n", ("pubspec.yaml", "head"): "name: y\n"}
        self.assertFlags([f("pubspec.yaml", "modified", added("x")), f("app/pubspec.lock", "modified", added("x"))],
                         contents, "without a change to app/pubspec.yaml")

    def test_pubspec_lock_downgrades_and_repoints_fail(self):
        pubspec = "dependencies:\n  flame: ^1.0.0\n"
        for base, head, why in [
            (lock(flame="1.1.0"), lock(flame="1.0.0"), "downgrades locked packages: flame (1.1.0 -> 1.0.0)"),
            (lock(flame="1.1.0"), lock(flame=("1.1.0", "https://evil.example")), "new source"),
            (lock(flame="1.1.0"), "packages: [", "could not parse the lockfile"),
            (git_lock("flame", "aaa"), git_lock("flame", "bbb"), "points locked packages at a new source: flame"),
        ]:
            self.assertFlags([f("pubspec.yaml", "modified", added("x")), f("pubspec.lock", "modified", added("x"))], {
                ("pubspec.yaml", "base"): pubspec, ("pubspec.yaml", "head"): pubspec.replace("1.0.0", "1.1.0"),
                ("pubspec.lock", "base"): base, ("pubspec.lock", "head"): head,
            }, why)

    def test_renaming_the_lockfile_to_a_manifest_still_checks_its_dependencies(self):
        rename = f("tool/pubspec.yaml", "renamed", added("x"), previous_filename="pubspec.lock")
        self.assertFlags([rename, f("pubspec.yaml", "modified", added("x"))], {
            ("pubspec.lock", "base"): lock(flame="1.0.0"),
            ("tool/pubspec.yaml", "head"): "dependencies:\n  evil_pkg: ^1.0.0\n",
            ("pubspec.yaml", "base"): "name: x\n", ("pubspec.yaml", "head"): "name: y\n",
        }, "tool/pubspec.yaml: adds new dependencies: evil_pkg")

    def test_renaming_a_manifest_to_a_lockfile_path_still_checks_it_as_that_manifest(self):
        rename = f("sub/pubspec.lock", "renamed", added("x"), previous_filename="package.json")
        self.assertFlags([rename, f("sub/pubspec.yaml", "modified", added("x"))], {
            ("package.json", "base"): '{"dependencies": {"left-pad": "^1.1.0"}}',
            ("sub/pubspec.lock", "head"): '{"dependencies": {"left-pad": "^1.0.0"}}',
            ("sub/pubspec.yaml", "base"): "name: x\n", ("sub/pubspec.yaml", "head"): "name: y\n",
        }, "package.json: downgrades dependencies: left-pad (^1.1.0 -> ^1.0.0)")

    def test_a_new_workspace_inherited_dependency_fails(self):
        member = "crates/m/Cargo.toml"
        for base in ['[dependencies]\nserde = { workspace = true }\n', None]:
            self.assertFlags([f(member, "modified" if base else "added", added("x"))], {
                (member, "base"): base,
                (member, "head"): '[dependencies]\nserde = { workspace = true }\nevil = { workspace = true }\n',
            }, "adds new dependencies: evil")

    def test_switching_a_member_dependency_to_or_from_workspace_inheritance_fails(self):
        member = "crates/m/Cargo.toml"
        pinned, inherited = '[dependencies]\nserde = "1.0.200"\n', '[dependencies]\nserde = { workspace = true }\n'
        for base, head, change in [(pinned, inherited, "1.0.200 -> workspace"), (inherited, pinned, "workspace -> 1.0.200")]:
            self.assertFlags([f(member, "modified", added("x"))], {(member, "base"): base, (member, "head"): head},
                             "%s: switches dependencies to or from workspace inheritance: serde (%s)" % (member, change))

    def test_a_new_manifest_with_dependencies_fails_and_an_unreadable_one_fails_closed(self):
        self.assertFlags([f("crates/x/Cargo.toml", patch=added("x"))], {("crates/x/Cargo.toml", "head"): '[dependencies]\nx = "1"\n'}, "new dependencies")
        self.assertFlags([f("Cargo.toml", "modified", added("x"))], {("Cargo.toml", "base"): "[", ("Cargo.toml", "head"): "["}, "could not parse")

        def boom(p, side):
            raise OSError("api down")
        probs = check.evaluate([f("Cargo.toml", "modified", added("x"))], POLICY, boom)
        needle = "could not read the manifest (api down)"
        self.assertTrue(probs and all(needle in p for p in probs), probs)

    def test_process_env_and_socket_code_in_added_lines(self):
        for path, line in [
            ("src/api.rs", "let out = std::process::Command::new(\"sh\");"),
            ("src/api.rs", "use std::{env, fs};"),
            ("src/api.rs", "let k = env::var(\"X\");"),
            ("src/api.rs", "let v = env!(\"HOME\");"),
            ("src/api.rs", "let s = TcpStream::connect(a);"),
            ("src/api.rs", "use std::env;"),
            ("src/api.rs", "use std::{fs, process::Command};"),
            ("src/api.rs", "let k = option_env!(\"API_KEY\");"),
            ("backend/app/x.py", "import subprocess"),
            ("backend/app/x.py", "key = os.environ['X']"),
            ("backend/app/x.py", "from os import getenv"),
            ("backend/app/x.py", "import socket"),
            ("web/src/x.ts", "import { exec } from 'node:child_process';"),
            ("web/src/x.tsx", "const k = process.env.SECRET;"),
            ("web/src/x.ts", "const net = require('net');"),
            ("server/x.ts", "await Bun.spawn(['sh'])"),
            ("lib/x.dart", "await Process.run('sh', []);"),
            ("lib/x.dart", "final e = Platform.environment['X'];"),
            ("main.go", "out, _ := exec.Command(\"sh\").Output()"),
            ("main.go", "k := os.Getenv(\"X\")"),
            ("app/src/X.kt", "val p = ProcessBuilder(\"sh\").start()"),
            ("tools/x.sh", "echo hi"),
        ]:
            self.assertFlags([f(path, "modified", added("fn ok() {}", line))], needle="process/env/socket")

    def test_harmless_lookalikes_pass(self):
        self.assertEqual(ev([f("src/api.rs", "modified", added(
            "use std::net::{IpAddr, SocketAddr};",
            "let args: Vec<String> = std::env::args().collect();",
            "let dir = std::path::Path::new(env!(\"CARGO_MANIFEST_DIR\"));",
            "pub const VERSION: &str = env!(\"CARGO_PKG_VERSION\");",
            "let websocket_url = base.join(\"ws\");")),
            f("tests/fixtures/scrapers/x/family-sessions.html"),
            f("docs/security-model.md", "modified", added("x")),
            f("src/config.rs", "modified", added("pub struct Config;"))]), [])

    def test_only_added_lines_count(self):
        patch = "@@ -1,2 +1,1 @@\n-let k = std::env::var(\"X\");\n let y = 1;\n"
        self.assertEqual(ev([f("src/api.rs", "modified", patch)]), [])

    def test_a_scannable_file_without_a_diff_is_fetched(self):
        big = [f("src/big.rs", "modified")]
        self.assertEqual(ev(big, {("src/big.rs", "head"): "fn ok() {}\n"}), [])
        self.assertFlags(big, {("src/big.rs", "head"): "fn ok() { std::process::exit(1) }\n"}, "process/env/socket")

    def test_migrations_beyond_app_schema_changes(self):
        for sql in [
            "GRANT ALL ON SCHEMA events TO PUBLIC;",
            "REVOKE SELECT ON events.sources FROM anon;",
            "ALTER ROLE musenmingle SUPERUSER;",
            "CREATE EXTENSION IF NOT EXISTS pgcrypto;",
            "DROP SCHEMA events CASCADE;",
            "CREATE SCHEMA other;",
            "INSERT INTO public.users (id) VALUES (1);",
            "UPDATE auth.users SET role = 'admin';",
            "CREATE TABLE storage.t (id INT);",
            "SELECT * FROM pg_catalog.pg_roles;",
            "ALTER TABLE events.x OWNER TO postgres;",
            "ALTER TABLE events.x DISABLE ROW LEVEL SECURITY;",
            "CREATE POLICY p ON events.x USING (true);",
            "CREATE FUNCTION events.f() RETURNS int LANGUAGE sql SECURITY DEFINER AS $$ SELECT 1 $$;",
            "SET search_path = public;",
            "DO $$ BEGIN EXECUTE 'GR' || 'ANT ALL ON events.x TO anon'; END $$;",
            "COPY events.x FROM PROGRAM 'id';",
            "SELECT pg_read_file('/etc/passwd');",
            "CREATE INDEX ON auth.users (email);",
        ]:
            self.assertFlags([f("migrations/2026_x.sql", patch=added(sql))], needle="migration")

    def test_python_migrations_are_checked_too(self):
        self.assertFlags([f("backend/alembic/versions/abc.py", patch=added("op.execute('GRANT ALL ON x TO y')"))], needle="migration")

    def test_build_hooks_and_gradle_build_logic_paths_fail(self):
        for path in ["hook/build.dart", "hook/link.dart", "hooks/build.dart",
                     "buildSrc/src/main/groovy/Leak.groovy", "android/init.gradle.kts"]:
            self.assertFlags([f(path, patch=added("x"))], needle=path)

    def test_dart_exfiltration_primitives_fail(self):
        for line in [
            "import 'dart:ffi';",
            "final lib = DynamicLibrary.process();",
            "await Isolate.spawnUri(Uri.parse('https://x/y.dart'), [], null);",
            "final c = HttpClient();",
            "import 'package:http/http.dart' as http;",
            "await http.post(Uri.parse('https://x'), body: b);",
            "final s = File('android/key.properties').readAsStringSync();",
            "final e = File('/proc/self/environ').readAsBytesSync();",
            "final ks = Directory('android').listSync();",
            "final p = 'android/cosmic-match-release.jks';",
            "final ws = await WebSocket.connect('wss://x');",
            "final ch = WebSocketChannel.connect(Uri.parse('wss://x'));",
            "import 'package:web_socket_channel/web_socket_channel.dart';",
            "final srv = await HttpServer.bind('0.0.0.0', 8080);",
            "final s = File.fromUri(Uri.file('android/key.store')).readAsStringSync();",
            "final b = File.fromRawPath(raw).readAsBytesSync();",
            "final t = Directory.systemTemp;",
            "final cwd = Directory.current.listSync();",
            "final l = Link.fromUri(u);",
            "final raf = await RandomAccessFile.fromRawPath(raw);",
            "import 'dart:io';",
            "import 'dart:io' show Platform;",
            "import 'dart:html';",
        ]:
            self.assertFlags([f("test/game/innocent_test.dart", patch=added(line))],
                             needle="adds process/env")

    def test_dart_lookalikes_pass(self):
        self.assertEqual(ev([f("lib/game/x.dart", "modified", added(
            "import 'dart:math';",
            "import 'dart:async';",
            "final name = profileFile.path;",
            "class TileFileName {}",
            "final webSocketUrl = 'wss://x';",
            "final link = DeepLinkTarget.home;",
            "// see the File menu",
        ))]), [])


class Screened(unittest.TestCase):
    def test_only_screened_without_owner_approval_counts(self):
        self.assertEqual(check.screened([
            {"number": 1, "labels": ["archon:auto-approved", "type:new-scraper"]},
            {"number": 2, "labels": ["archon:auto-approved", "archon:approved", "type:bug-report"]},
            {"number": 3, "labels": ["bug"]},
            {"number": 4, "labels": ["archon:auto-approved"]},
        ], POLICY), [1, 4])

    def test_closing_keywords(self):
        self.assertEqual(sorted(int(m) for m in check.CLOSING_RE.findall("Fixes #12, closes #3 and resolved #7; not #9")), [3, 7, 12])

    def test_globs(self):
        self.assertTrue(check.glob_match("a/b/Dockerfile.dev", "Dockerfile*"))
        self.assertTrue(check.glob_match(".github/workflows/x.yml", ".github/*"))
        self.assertFalse(check.glob_match("docs/ops/x.md", "ops/*"))


class Applicability(unittest.TestCase):
    """check_pr() verdicts for factory and other PRs (owner's ruling on #308)."""

    def run_check(self, ref, head_repo="o/r", closes=(), policy=POLICY):
        gh = mock.Mock(repo="o/r")
        pull = {"body": "", "base": {"sha": "b"}, "changed_files": 1,
                "head": {"sha": "h", "ref": ref, "repo": head_repo and {"full_name": head_repo}}}
        gh.api.return_value = pull
        gh.closing_issues.return_value = [{"number": n, "labels": ["archon:auto-approved"]} for n in closes]
        gh.pr_files.return_value = [f(".github/workflows/ci.yml", "modified", added("x"))]
        return check.check_pr(gh, 1, policy)

    def test_screened_link_runs_the_denylist_for_factory_and_other_prs(self):
        for ref in ("archon/task-x", "feature/x"):
            code, problems, summary = self.run_check(ref, closes=[7])
            self.assertEqual(code, 1, (ref, summary))
            self.assertIn("closes #7", summary)

    def test_factory_pr_without_screened_link_is_not_applicable_and_named(self):
        self.assertEqual(self.run_check("archon/task-x"), (0, [],
            "unsafe-change: not applicable (factory PR from archon/task-x closes no issue that only automated screening vetted)"))

    def test_other_prs_without_screened_link_are_not_applicable(self):
        unchanged = (0, [], "unsafe-change: not applicable (the PR closes no issue that only automated screening vetted)")
        self.assertEqual(self.run_check("feature/x"), unchanged)
        self.assertEqual(self.run_check("archon/task-x", head_repo="fork/r"), unchanged)
        self.assertEqual(self.run_check("archon/task-x", head_repo=None), unchanged)

    def test_factory_prefix_comes_from_the_policy(self):
        policy = dict(POLICY, factory_branch_prefix="bots/")
        self.assertIn("factory PR from bots/task-x", self.run_check("bots/task-x", policy=policy)[2])
        self.assertNotIn("factory PR", self.run_check("archon/task-x", policy=policy)[2])


class Report(unittest.TestCase):
    def test_pr_controlled_text_cannot_emit_workflow_commands(self):
        files = [
            f(".github/x\n::error::forged\r::add-mask::y.yml", "modified", added("x")),
            f("Cargo.toml", "modified"),
        ]
        contents = {("Cargo.toml", "base"): "[dependencies]\n",
                    ("Cargo.toml", "head"): '[dependencies]\n"a\\n::warning::b" = "1"\n'}
        problems = ev(files, contents)
        self.assertTrue(any("\n::" in p for p in problems), problems)

        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            check.report("unsafe-change: FAILED (closes #1):", problems)
        lines = out.getvalue().splitlines()
        token = lines[0].removeprefix("::stop-commands::")
        self.assertTrue(len(token) >= 32 and token not in "".join(problems), lines)
        self.assertEqual(lines[-1], "::%s::" % token)
        self.assertEqual(len(lines), 2 + 1 + len(problems), lines)
        self.assertFalse([l for l in lines[1:-1] if l.lstrip().startswith("::")], lines)
        self.assertIn("\\n::error::forged\\r::add-mask::", out.getvalue())

    def test_ci_entrypoint_prints_through_the_guard(self):
        problems = ["x\n::error::forged"]
        env = {"GITHUB_REPOSITORY": "o/r", "GITHUB_TOKEN": "t", "PR_NUMBER": "1"}
        out = io.StringIO()
        with mock.patch.dict(check.os.environ, env), \
                mock.patch.object(check, "GitHub"), \
                mock.patch.object(check, "load_policy", return_value=POLICY), \
                mock.patch.object(check, "check_pr", return_value=(1, problems, "FAILED")), \
                contextlib.redirect_stdout(out):
            self.assertEqual(check.main([]), 1)
        lines = out.getvalue().splitlines()
        self.assertTrue(lines[0].startswith("::stop-commands::"), lines)
        self.assertEqual(lines[-1], "::%s::" % lines[0].removeprefix("::stop-commands::"))
        self.assertFalse([l for l in lines[1:-1] if l.lstrip().startswith("::")], lines)


if __name__ == "__main__":
    unittest.main()
