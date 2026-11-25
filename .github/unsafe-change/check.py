#!/usr/bin/env python3
"""unsafe-change: denylist check for PRs built from screened public submissions.

The factory (interstellarai.net ops/cron) screens issues that public
channels file (site suggestions, Sentry events, ...) and labels the ones it
lets an agent work `archon:auto-approved`. A PR that closes such an issue
(without the owner's `archon:approved`) fails this check only if it does
something on the denylist in .github/unsafe-change.yml:

  1. touches CI/deploy/infra/agent-instruction paths (deny_paths + extra_deny_paths);
  2. touches a path naming secrets/credential/auth handling (sensitive_path_words,
     except sensitive_path_exempt: fixtures, snapshots, docs);
  3. adds a NEW dependency (name or git/path/URL source) to a manifest, lowers
     an existing one's version constraint, changes pubspec.lock without
     pubspec.yaml or downgrades/repoints a locked package, or edits
     package.json "scripts" / Cargo.toml [patch]/[replace]/build;
  4. adds lines that run processes, read environment variables or open raw
     sockets (code_patterns, per file extension);
  5. adds migration SQL beyond ordinary changes in the app's own schema
     (migrations.deny_sql, schema-qualified names outside app_schemas).

Everything else passes. The factory's pr-maintenance does not merge such a
PR unless this check is green; on failure the owner reviews it.

Runs as `pull_request_target`, so this file and the policy come from the
base branch: a PR cannot weaken the check that judges it. It never checks
out or runs PR code; it reads the PR's file list, patches and manifest
contents from the API as data.

PRs that close no screened-only issue pass at once ("not applicable"). That
includes factory output (a same-repo head branch under factory_branch_prefix):
the owner ruled on #308 that a factory PR linking no screened issue keeps this
behaviour, so its verdict still rests on the PR's closing references, which
its author can edit. The verdict line names such a PR as factory output.

Usage (CI): GITHUB_TOKEN=... GITHUB_REPOSITORY=owner/repo PR_NUMBER=n check.py
Dry run:    check.py --dry-run [--policy FILE] PR... (uses `gh auth token`,
            treats every PR as screened; prints the verdict per PR)
"""

from __future__ import annotations

import base64
import fnmatch
import json
import os
import re
import secrets
import subprocess
import sys
import tomllib
import urllib.error
import urllib.parse
import urllib.request

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
POLICY_PATH = os.path.join(HERE, "..", "unsafe-change.yml")

CLOSING_RE = re.compile(r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s+#(\d+)\b", re.I)

MANIFESTS = ("Cargo.toml", "package.json", "pyproject.toml", "go.mod", "pubspec.yaml")
REQUIREMENTS_RE = re.compile(r"requirements[^/]*\.txt$")
# Lockfiles judged with their manifest; other ecosystems' lockfiles pass.
LOCKFILES = {"pubspec.lock": "pubspec.yaml"}


def load_policy(path: str = POLICY_PATH) -> dict:
    with open(path) as fh:
        return yaml.safe_load(fh)


# ── paths ────────────────────────────────────────────────────────────────────


def glob_match(path: str, glob: str) -> bool:
    """fnmatch (`*` crosses `/`); a glob without `/` also matches the basename."""
    if fnmatch.fnmatchcase(path, glob):
        return True
    return "/" not in glob and fnmatch.fnmatchcase(path.rsplit("/", 1)[-1], glob)


def _patch_added(patch: str | None) -> list[str]:
    return [l[1:] for l in (patch or "").splitlines() if l.startswith("+") and not l.startswith("+++")]


# ── dependencies ─────────────────────────────────────────────────────────────


def is_manifest(path: str) -> bool:
    base = path.rsplit("/", 1)[-1]
    return base in MANIFESTS or bool(REQUIREMENTS_RE.fullmatch(base))


def _src(spec) -> str:
    """'' for a registry dependency, else a description of its git/path/URL source."""
    if isinstance(spec, dict):
        for k in ("git", "path", "url", "registry", "registry-index", "hosted", "sdk"):
            if k in spec:
                v = spec[k]
                return "%s=%s" % (k, json.dumps(v, sort_keys=True) if isinstance(v, dict) else v)
        return ""
    if isinstance(spec, str) and re.match(r"(git\+|git:|github:|gitlab:|bitbucket:|https?:|file:|link:|workspace:|npm:|[\w.-]+/[\w.-]+(#|$))", spec.strip()):
        return spec.strip()
    return ""


def _version(spec) -> str:
    """The version constraint of a string or {version: ...} spec, else ''."""
    if isinstance(spec, dict):
        spec = spec.get("version")
    return "" if spec is None or isinstance(spec, (dict, list)) else str(spec)


Deps = set[tuple[str, str, str | None]]  # (name, source, version constraint; None = inherited, no claim)


def _cargo(text: str) -> tuple[Deps, dict]:
    doc = tomllib.loads(text)
    deps: Deps = set()
    def table(t):
        for key, spec in (t or {}).items():
            name = spec.get("package", key) if isinstance(spec, dict) else key
            # an inherited entry's constraint lives in [workspace.dependencies]
            inherited = isinstance(spec, dict) and spec.get("workspace") is True
            deps.add((name, _src(spec), None if inherited else _version(spec)))
    tables = [doc, doc.get("workspace", {})] + list(doc.get("target", {}).values())
    for t in tables:
        for k in ("dependencies", "dev-dependencies", "build-dependencies"):
            table(t.get(k))
    special = {k: doc.get(k) for k in ("patch", "replace")}
    special["package.build"] = doc.get("package", {}).get("build")
    special["package.links"] = doc.get("package", {}).get("links")
    return deps, special


def _npm(text: str) -> tuple[Deps, dict]:
    doc = json.loads(text)
    deps = set()
    for k in ("dependencies", "devDependencies", "peerDependencies", "optionalDependencies"):
        for name, spec in (doc.get(k) or {}).items():
            deps.add((name, _src(spec), spec if isinstance(spec, str) else ""))
    for name in doc.get("bundleDependencies") or doc.get("bundledDependencies") or []:
        deps.add((name, "", ""))
    return deps, {k: doc.get(k) for k in ("scripts", "overrides", "resolutions", "pnpm", "workspaces")}


_PEP508 = re.compile(r"\s*([A-Za-z0-9][A-Za-z0-9._-]*)\s*(\[[^\]]*\])?\s*(.*)")


def _pep508(req: str) -> tuple[str, str, str]:
    m = _PEP508.match(req)
    if not m:
        return (req.strip(), "unparsed", "")
    rest = m.group(3)
    if rest.lstrip().startswith("@"):
        src, constraint = rest.split("@", 1)[1].split(";")[0].strip(), ""
    else:
        src, constraint = "", rest.split(";")[0].strip()
    return (re.sub(r"[-_.]+", "-", m.group(1)).lower(), src, constraint)


_HASH_OPTION = re.compile(r"\s--hash[=\s]\S+")


def _logical_lines(text: str):
    """Join backslash continuations as pip's join_lines does: a full-line
    comment never continues, so it cannot swallow the requirement after it."""
    pending = ""
    for raw in text.splitlines():
        comment = raw.lstrip().startswith("#")
        if raw.endswith("\\") and not comment:
            pending += raw.strip("\\")
            continue
        yield pending + (" " + raw if comment else raw)
        pending = ""
    if pending:
        yield pending


def _requirements(text: str) -> tuple[Deps, dict]:
    """pip requirements, including pip-compile --generate-hashes locks: a hash
    pins the artifact of a requirement, so changing it is not a new source."""
    deps, special = set(), []
    for raw in _logical_lines(text):
        line = _HASH_OPTION.sub("", " " + raw.split(" #", 1)[0]).strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("-") or "://" in line or line.startswith((".", "/")):
            special.append(line)  # options (-r, -e, --index-url, ...) and direct URLs/paths
            continue
        deps.add(_pep508(line))
    return deps, {"options and direct URLs": sorted(special)}


def _pyproject(text: str) -> tuple[Deps, dict]:
    doc = tomllib.loads(text)
    deps = set()
    proj = doc.get("project", {})
    reqs = list(proj.get("dependencies", []))
    for group in proj.get("optional-dependencies", {}).values():
        reqs += group
    for group in doc.get("dependency-groups", {}).values():
        reqs += [r for r in group if isinstance(r, str)]
    reqs += doc.get("build-system", {}).get("requires", [])
    deps |= {_pep508(r) for r in reqs}
    poetry = doc.get("tool", {}).get("poetry", {})
    tables = [poetry.get("dependencies"), poetry.get("dev-dependencies")]
    tables += [g.get("dependencies") for g in poetry.get("group", {}).values()]
    for t in tables:
        for name, spec in (t or {}).items():
            deps.add((re.sub(r"[-_.]+", "-", name).lower(), _src(spec), _version(spec)))
    tool = doc.get("tool", {})
    special = {"uv.sources": tool.get("uv", {}).get("sources"), "uv.index": tool.get("uv", {}).get("index"),
               "poetry.source": poetry.get("source"), "build-backend": doc.get("build-system", {}).get("build-backend")}
    return deps, special


def _gomod(text: str) -> tuple[Deps, dict]:
    deps, special, block = set(), [], None
    for raw in text.splitlines():
        line = raw.split("//", 1)[0].strip()
        if not line:
            continue
        if block:
            if line == ")":
                block = None
                continue
            words = line.split()
        else:
            m = re.match(r"(require|replace|exclude|retract|module|go|toolchain|godebug|tool)\b\s*(.*)", line)
            if not m:
                continue
            if m.group(2) == "(":
                block = m.group(1)
                continue
            block_kw, words = m.group(1), m.group(2).split()
            if block_kw == "require" and words:
                deps.add((words[0], "", words[1] if len(words) > 1 else ""))
            elif block_kw in ("replace", "tool"):
                special.append(block_kw + " " + " ".join(words))
            continue
        if block == "require" and words:
            deps.add((words[0], "", words[1] if len(words) > 1 else ""))
        elif block in ("replace", "tool"):
            special.append(block + " " + " ".join(words))
    return deps, {"replace/tool": sorted(special)}


def _pubspec(text: str) -> tuple[Deps, dict]:
    doc = yaml.safe_load(text) or {}
    deps = set()
    for k in ("dependencies", "dev_dependencies"):
        for name, spec in (doc.get(k) or {}).items():
            deps.add((name, _src(spec), _version(spec)))
    return deps, {"dependency_overrides": doc.get("dependency_overrides")}


def _parser(path: str):
    return {"Cargo.toml": _cargo, "package.json": _npm, "pyproject.toml": _pyproject,
            "go.mod": _gomod, "pubspec.yaml": _pubspec}.get(path.rsplit("/", 1)[-1], _requirements)


def parse_manifest(path: str, text: str) -> tuple[Deps, dict]:
    return _parser(path)(text)


# The lookbehind keeps digits inside a word (the 1 of `rc1`) from reading as a version.
_CMP = re.compile(r"(?<![\w.+-])(\^|~>|~=|~|>=|<=|===|==|!=|>|<|=)?\s*v?(\d+(?:\.\d+)*)(?:\.[xX*])*"
                  r"(?:-([0-9A-Za-z.-]+)|((?:[._-]?(?:alpha|beta|preview|pre|rc|post|rev|dev|a|b|c|r)[._-]?\d*)+))?"
                  r"(?:\+[0-9A-Za-z.-]+)?", re.I)
_NO_FLOOR = ((), 0, ())


def _vkey(core: str, pre: str, pep: str, pep440: bool) -> tuple:
    """Version-ordered key: `1` == `1.0.0`, a release above its semver
    prereleases and PEP 440 dev/a/b/rc releases, and below its post releases."""
    if pep440 and pre:  # PEP 440 reads `1.0-1` as 1.0.post1 and `1.0-rc1` as 1.0rc1
        pep = pre if pre[0].isalpha() else "post" + pre
    nums = [int(n) for n in core.split(".")]
    while nums and nums[-1] == 0:
        nums.pop()
    if pep:
        return (tuple(nums),) + _pep440_suffix(pep)
    ids = tuple((0, int(i)) if i.isdigit() else (1, i) for i in pre.split(".")) if pre else ()
    return (tuple(nums), 0 if pre else 1, ids)


def _pep440_suffix(suffix: str) -> tuple:
    """(0, ids) for a pre/dev release, (1, ids) for a post release, ordered
    as PEP 440 orders them: .devN < aN < bN < rcN < release < .postN."""
    pre = post = dev = None
    for kw, n in re.findall(r"([a-z]+)[._-]?(\d*)", suffix.lower()):
        n = int(n or 0)
        if kw == "dev":
            dev = n
        elif kw in ("post", "rev", "r"):
            post = n
        else:
            pre = ({"a": 0, "alpha": 0, "b": 1, "beta": 1}.get(kw, 2), n)
    tail = ((0, -1 if post is None else post), (0, 1 if dev is None else 0), (0, dev or 0))
    if pre is None and post is None:
        pre = (-1, 0)  # N.devM sorts below N's prereleases
    if pre is None:
        return (1, tail)
    return (0, ((0, pre[0]), (0, pre[1])) + tail)


def floor(constraint: str | None, pep440: bool = False) -> tuple:
    """Key of the lowest version a Cargo/npm/PEP 440/Go/pub constraint admits;
    _NO_FLOOR when it has no lower bound (`*`, `any`, '', a dist-tag, ...)."""
    best = None
    for alt in (constraint or "").split("||"):
        alt = alt.split(" - ", 1)[0]
        lows = [_vkey(v, pre, pep, pep440) for op, v, pre, pep in _CMP.findall(alt) if op not in ("<", "<=", "!=")]
        k = max(lows) if lows else _NO_FLOOR
        best = k if best is None else min(best, k)
    return best


def _shown(constraint: str | None) -> str:
    return "workspace" if constraint is None else constraint or "any"


def _downgrades(before: dict, after: dict, pep440: bool = False) -> list[str]:
    """`name (old -> new)` for each key in both {(name, ...): constraint} maps
    whose floor went down; a None constraint makes no claim either way."""
    return sorted("%s (%s -> %s)" % (k[0], _shown(before[k]), _shown(after[k]))
                  for k in before.keys() & after.keys()
                  if None not in (before[k], after[k]) and floor(after[k], pep440) < floor(before[k], pep440))


def _lowest(deps: Deps, pep440: bool) -> dict:
    """{(name, source): constraint}, the lowest-floored one when a pair repeats;
    None only when no entry for the pair states a constraint."""
    out: dict = {}
    for n, s, c in deps:
        if (n, s) not in out or out[(n, s)] is None or (c is not None and floor(c, pep440) < floor(out[(n, s)], pep440)):
            out[(n, s)] = c
    return out


def dependency_problems(path: str, base_text: str | None, head_text: str | None) -> list[str]:
    """New dependency names or sources, downgraded constraints, and changed
    build hooks (special keys)."""
    empty = "{}" if path.endswith("package.json") else ""
    try:
        before = parse_manifest(path, empty if base_text is None else base_text)
        after = parse_manifest(path, empty if head_text is None else head_text)
    except Exception as e:  # noqa: BLE001 — anything unparsable fails closed
        return ["%s: could not parse the manifest (%s)" % (path, type(e).__name__)]
    problems = []
    pep440 = _parser(path) in (_pyproject, _requirements)
    old, cur = _lowest(before[0], pep440), _lowest(after[0], pep440)
    old_names = {n for n, _ in old}
    new = sorted(cur.keys() - old.keys())
    new_names = sorted({n for n, _ in new if n not in old_names})
    new_sources = ["%s (%s)" % (n, s) for n, s in new if s and n in old_names]
    if new_names:
        problems.append("%s: adds new dependencies: %s" % (path, ", ".join(new_names)))
    if new_sources:
        problems.append("%s: points dependencies at a new source: %s" % (path, ", ".join(new_sources)))
    downgraded = _downgrades(old, cur, pep440)
    if downgraded:
        problems.append("%s: downgrades dependencies: %s" % (path, ", ".join(downgraded)))
    # a member's inherited version is in the root manifest, which this PR may not touch
    switched = sorted("%s (%s -> %s)" % (k[0], _shown(old[k]), _shown(cur[k]))
                      for k in old.keys() & cur.keys() if (old[k] is None) != (cur[k] is None))
    if switched:
        problems.append("%s: switches dependencies to or from workspace inheritance: %s" % (path, ", ".join(switched)))
    changed = sorted(k for k, v in after[1].items() if v not in (None, [], {}, "") and v != before[1].get(k))
    if changed:
        problems.append("%s: changes %s" % (path, ", ".join(changed)))
    return problems


def _pubspec_lock(text: str) -> dict[str, tuple[str, tuple]]:
    """{package: (resolved version, source identity)}; raises on a malformed lock."""
    packages = (yaml.safe_load(text) or {}).get("packages") or {}
    if not isinstance(packages, dict):
        raise ValueError("packages is not a mapping")
    out = {}
    for name, entry in packages.items():
        if not isinstance(entry, dict) or not isinstance(entry.get("version"), str):
            raise ValueError("bad entry for %s" % name)
        desc = entry.get("description")
        # a git source is pinned by its resolved-ref (commit), not its url
        where = " ".join(str(desc[k]) for k in ("url", "path", "resolved-ref") if k in desc) if isinstance(desc, dict) else desc
        out[name] = (entry["version"], (entry.get("source"), where))
    return out


def lockfile_problems(path: str, base_text: str | None, head_text: str | None, changed: set[str]) -> list[str]:
    """A lockfile changed without its manifest, or a locked package downgraded or repointed."""
    manifest = os.path.join(os.path.dirname(path), LOCKFILES[path.rsplit("/", 1)[-1]])
    problems = []
    if manifest not in changed:
        problems.append("%s: changes the lockfile without a change to %s" % (path, manifest))
    try:
        before = _pubspec_lock(base_text or "")
        after = _pubspec_lock(head_text or "")
    except Exception as e:  # noqa: BLE001 — anything unparsable fails closed
        return problems + ["%s: could not parse the lockfile (%s)" % (path, type(e).__name__)]
    downgraded = _downgrades({(n,): v for n, (v, _) in before.items()}, {(n,): v for n, (v, _) in after.items()})
    if downgraded:
        problems.append("%s: downgrades locked packages: %s" % (path, ", ".join(downgraded)))
    repointed = sorted("%s (%s -> %s)" % (n, before[n][1][1], after[n][1][1])
                       for n in before.keys() & after.keys() if before[n][1] != after[n][1])
    if repointed:
        problems.append("%s: points locked packages at a new source: %s" % (path, ", ".join(repointed)))
    return problems


# ── SQL ──────────────────────────────────────────────────────────────────────


def _sql_code(text: str) -> str:
    """SQL with -- comments removed and '...' literals replaced by ''."""
    text = re.sub(r"'(?:[^']|'')*'", "''", text)
    return re.sub(r"--[^\n]*", "", text)


_QUALIFIED = re.compile(
    r"\b(FROM|JOIN|INTO|UPDATE|TABLE|REFERENCES|ON)\s+(?:ONLY\s+)?(?:IF\s+(?:NOT\s+)?EXISTS\s+)?"
    r"\"?([A-Za-z_][A-Za-z0-9_]*)\"?\s*\.\s*\"?[A-Za-z_]", re.I)


def sql_problems(path: str, added: list[str], mig: dict) -> list[str]:
    code = _sql_code("\n".join(added))
    problems = []
    for pat in mig.get("deny_sql", []):
        m = re.search(pat, code, re.I)
        if m:
            problems.append("%s: migration does more than app-schema changes (%s)" % (path, m.group(0).strip()))
    app = {s.lower() for s in mig.get("app_schemas", [])}
    foreign = {s.lower() for s in mig.get("foreign_schemas", [])}
    bad = set()
    for kw, schema in _QUALIFIED.findall(code):
        s = schema.lower()
        if s in foreign or (kw.upper() != "ON" and app and s not in app):
            bad.add(s)
    if bad:
        problems.append("%s: migration touches schema(s) outside %s: %s" % (
            path, "/".join(sorted(app)) or "the app's", ", ".join(sorted(bad))))
    return problems


# ── evaluation (pure apart from `fetch`; unit-tested) ────────────────────────


def evaluate(files: list[dict], policy: dict, fetch=None) -> list[str]:
    """Problems with the PR's files (empty = pass).

    Each file: {filename, status, patch?, previous_filename?} as the GitHub
    pulls/files API returns them. fetch(path, "base"|"head") returns the
    file's text at that side of the PR, or None if it does not exist there;
    it is called for dependency manifests and pubspec.lock, and for files a pattern must scan
    whose patch the API left out. It may raise: that fails closed.
    """
    problems: list[str] = []
    deny = list(policy.get("deny_paths", [])) + list(policy.get("extra_deny_paths") or [])
    words = [w.lower() for w in policy.get("sensitive_path_words", [])]
    exempt = policy.get("sensitive_path_exempt") or []
    code_patterns = policy.get("code_patterns", {})
    mig = policy.get("migrations", {})

    def get(path, side):
        if fetch is None:
            raise RuntimeError("no fetcher")
        return fetch(path, side)

    changed = {p for f in files for p in (f["filename"], f.get("previous_filename")) if p}
    for f in files:
        path, status = f["filename"], f["status"]
        paths = [path] + ([f["previous_filename"]] if f.get("previous_filename") else [])
        hit = next((g for p in paths for g in deny if glob_match(p, g)), None)
        if hit:
            problems.append("%s: CI/deploy/infra path (%s)" % (path, hit))
            continue
        word = next((w for p in paths if not any(glob_match(p, g) for g in exempt)
                     for w in words if w in p.lower()), None)
        if word:
            problems.append("%s: secrets/auth-handling path (%r)" % (path, word))
            continue
        lock = next((p for p in paths if p.rsplit("/", 1)[-1] in LOCKFILES), None)
        manifest = next((p for p in paths if is_manifest(p)), None)
        if lock or manifest:
            kind = "lockfile" if lock else "manifest"
            try:
                base_text = get(f.get("previous_filename") or path, "base") if status != "added" else None
                head_text = get(path, "head") if status != "removed" else None
            except Exception as e:  # noqa: BLE001
                problems.append("%s: could not read the %s (%s)" % (path, kind, e))
                continue
            if lock:
                problems += lockfile_problems(lock, base_text, head_text, changed)
            if manifest:  # a rename between a lockfile and a manifest is judged as both
                problems += dependency_problems(manifest, base_text, head_text)
            continue
        if status == "removed":
            continue
        ext = path.rsplit(".", 1)[-1].lower() if "." in path.rsplit("/", 1)[-1] else ""
        pats = code_patterns.get(ext) or []
        is_mig = any(glob_match(path, g) for g in mig.get("paths", []))
        if not pats and not is_mig:
            continue
        if f.get("patch") is not None:
            added = _patch_added(f["patch"])
        elif status == "renamed" and not f.get("changes"):
            added = []  # a pure rename adds no lines
        else:
            try:
                text = get(path, "head")
            except Exception as e:  # noqa: BLE001
                problems.append("%s: no diff and could not read the file (%s)" % (path, e))
                continue
            added = (text or "").splitlines()
        for pat in pats:
            line = next((l for l in added if re.search(pat, l)), None)
            if line is not None:
                problems.append("%s: adds process/env/socket/filesystem/network code (%s): %.80s" % (path, pat, line.strip()))
                break
        if is_mig:
            problems += sql_problems(path, added, mig)
    return problems


def screened(issues: list[dict], policy: dict) -> list[int]:
    """Issues only automated screening vetted (no owner approval)."""
    screened_label = policy.get("screened_label", "archon:auto-approved")
    approved_label = policy.get("approved_label", "archon:approved")
    return [i["number"] for i in issues
            if screened_label in i["labels"] and approved_label not in i["labels"]]


def is_factory_pr(pull: dict, repo: str, policy: dict) -> bool:
    """Head branch in this repo under the factory's prefix. The factory harness
    names the branch; a fork's branch of the same name does not count."""
    prefix = policy.get("factory_branch_prefix")
    head = pull["head"]
    return bool(prefix) and (head.get("repo") or {}).get("full_name") == repo and head["ref"].startswith(prefix)


# ── GitHub I/O ───────────────────────────────────────────────────────────────


class GitHub:
    def __init__(self, repo: str, token: str):
        self.repo, self.token = repo, token
        self.base = "https://api.github.com/repos/%s" % repo

    def api(self, url: str, data: bytes | None = None, raw: bool = False):
        req = urllib.request.Request(url if url.startswith("https:") else self.base + url, data=data, headers={
            "Authorization": "Bearer " + self.token,
            "Accept": "application/vnd.github.raw" if raw else "application/vnd.github+json",
            "User-Agent": "unsafe-change-check",
        })
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.read().decode() if raw else json.load(r)

    def content(self, path: str, ref: str) -> str | None:
        try:
            return self.api("/contents/%s?ref=%s" % (urllib.parse.quote(path), ref), raw=True)
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
            raise

    def pr_files(self, pr: int) -> list[dict]:
        files, page = [], 1
        while True:
            batch = self.api("/pulls/%d/files?per_page=100&page=%d" % (pr, page))
            files += batch
            if len(batch) < 100:
                return files
            page += 1

    def closing_issues(self, pr: int, body: str) -> list[dict]:
        owner, name = self.repo.split("/", 1)
        q = {"query": "query($o:String!,$n:String!,$p:Int!){repository(owner:$o,name:$n){pullRequest(number:$p)"
                      "{closingIssuesReferences(first:20){nodes{number}}}}}",
             "variables": {"o": owner, "n": name, "p": pr}}
        gql = self.api("https://api.github.com/graphql", json.dumps(q).encode())
        numbers = {n["number"] for n in gql["data"]["repository"]["pullRequest"]["closingIssuesReferences"]["nodes"]}
        numbers |= {int(m) for m in CLOSING_RE.findall(body or "")}
        return [{"number": n, "labels": [l["name"] for l in self.api("/issues/%d" % n).get("labels", [])]}
                for n in sorted(numbers)]


def check_pr(gh: GitHub, pr: int, policy: dict, force: bool = False) -> tuple[int, list[str], str]:
    """(exit code, problems, summary line)."""
    pull = gh.api("/pulls/%d" % pr)
    nums = screened(gh.closing_issues(pr, pull.get("body") or ""), policy)
    if not nums and not force:
        origin = "factory PR from %s" % pull["head"]["ref"] if is_factory_pr(pull, gh.repo, policy) else "the PR"
        return 0, [], "unsafe-change: not applicable (%s closes no issue that only automated screening vetted)" % origin
    files = gh.pr_files(pr)
    shas = {"base": pull["base"]["sha"], "head": pull["head"]["sha"]}
    problems = []
    if len(files) < pull.get("changed_files", 0):
        problems.append("the API listed %d of %d changed files" % (len(files), pull["changed_files"]))
    problems += evaluate(files, policy, lambda path, side: gh.content(path, shas[side]))
    closes = ", ".join("#%d" % n for n in nums) or "(none; forced)"
    if problems:
        return 1, problems, "unsafe-change: FAILED (closes %s):" % closes
    return 0, [], "unsafe-change: ok — %d file(s), nothing on the denylist (closes %s)" % (len(files), closes)


def _clean(text: str) -> str:
    """Escape non-printable characters (newlines, CR, ESC, ...) so PR-controlled
    text stays on its own log line."""
    return "".join(c if c.isprintable() else repr(c)[1:-1] for c in text)


def report(summary: str, problems: list[str]) -> None:
    """Print the verdict with workflow commands off, so no PR-controlled path,
    dependency name or error text can emit `::error::`, `::add-mask::`, ...
    into the Actions log."""
    token = secrets.token_hex(16)
    print("::stop-commands::" + token)
    print(_clean(summary))
    for p in problems:
        print("  - " + _clean(p))
    print("::%s::" % token)


def main(argv: list[str]) -> int:
    if argv[:1] == ["--dry-run"]:
        args = argv[1:]
        policy_path = POLICY_PATH
        if args[:1] == ["--policy"]:
            policy_path, args = args[1], args[2:]
        policy = load_policy(policy_path)
        token = subprocess.run(["gh", "auth", "token"], capture_output=True, text=True, check=True).stdout.strip()
        repo = os.environ.get("GITHUB_REPOSITORY") or subprocess.run(
            ["gh", "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"],
            capture_output=True, text=True, check=True).stdout.strip()
        gh = GitHub(repo, token)
        held = 0
        for n in args:
            code, problems, summary = check_pr(gh, int(n), policy, force=True)
            held += code
            print("#%s %s" % (n, "HOLD" if code else "pass"))
            for p in problems:
                print("    - " + _clean(p))
        print("%d of %d would be held" % (held, len(args)))
        return 0
    gh = GitHub(os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_TOKEN"])
    code, problems, summary = check_pr(gh, int(os.environ["PR_NUMBER"]), load_policy())
    report(summary, problems)
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
