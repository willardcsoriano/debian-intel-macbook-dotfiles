#!/usr/bin/env python3
"""publish: export this repo's chosen files, one way, to its public copy.

This repo is the only place files are edited; the public copy is output and
is never edited by hand. publish.list, at the repo root, decides every
tracked file:

    path              published at the same path
    source => dest    published at another path
    !pattern          kept private (a glob, such as notes/*)
    allow: GLOB TERM  let the scan pass TERM in files matching GLOB: for a
                      false positive, such as a version number read as an
                      IP address, or a private repo name that is also an
                      ordinary word

Inside a published file, a line that is only a comment reading
publish:private-begin, through the next one reading publish:private-end, is
left out of the public copy: for a section that is yours alone, such as an
inventory of the tools you use. The comment is `<!-- ... -->` or `# ...`;
the words mentioned anywhere else are ordinary text, and so is a mistyped
marker: an unmatched one is refused, but if both are mistyped the section is
published.

Usage:
    publish.py [status] [--to DIR]   show what a publish would do; writes nothing
    publish.py publish [--to DIR]    write it into the public clone as one commit

DIR is a clone of the public repo, by default ../debian-intel-macbook-dotfiles
next to this checkout. status lists:

    undecided  tracked files publish.list neither publishes nor keeps private:
               the files to choose about next. They are not published.
    pending    published files that would be added, changed or removed.
    blocked    published content the scan flags: likely secrets, or personal
               and private detail (this machine's hostname, the hosts in your
               SSH config, email addresses, public IP addresses, the names of
               your private GitHub repos, and any term in
               ~/.config/dotfiles/publish-deny). Nothing is published while
               anything is blocked.

The scan's terms are derived on this machine at run time, never stored in the
repo, since the repo itself is what gets published. Mentions of this repo
("owner/name") are rewritten to the public repo's in what is published, so
clone commands point at the copy they are read in.

publish refuses while anything is blocked, while a published file has
uncommitted changes here, while the public clone has uncommitted changes, or
when the public clone's commit email is not a GitHub noreply address. It
commits on a new branch publish/<commit> (on the default branch only for the
repo's first commit) and never pushes: pushing is a shipping step.
"""
from __future__ import annotations

import fnmatch
import importlib.util
import ipaddress
import json
import os
import re
import stat
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

LIST_NAME = "publish.list"
PUBLIC_NAME = "debian-intel-macbook-dotfiles"
NOREPLY = "@users.noreply.github.com"
# Domains reserved for examples (RFC 2606), GitHub's noreply addresses and
# the git@github.com of SSH remotes are not anyone's mailbox.
SAFE_EMAIL = re.compile(r"(?i)(^git@github\.com|@users\.noreply\.github\.com|@example\.(com|org|net)|\.(example|invalid|test|localhost))$")
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")
IPV4 = re.compile(r"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?!\d|\.\d)")
MARKER = re.compile(r"^\s*(?:<!--|#)\s*publish:private-(begin|end)\s*(?:-->)?\s*$")
# Any run of hex digits and colons with two colons or more; ipaddress decides
# whether it is an address, compressed (::) or not.
IPV6 = re.compile(r"(?<![\w:])[0-9A-Fa-f]*:[0-9A-Fa-f]*:[0-9A-Fa-f:]*(?![\w:])")
# A link to an issue or PR here would point at a different one in the public
# repo once rewritten.
ISSUE_LINK = r"(?:#\d+|/(?:issues|pull)/\d+)"


class Refused(Exception):
    """A condition that stops the run, explained in its message."""


def run(*args: str, cwd: Path | None = None, check: bool = True) -> str:
    try:
        res = subprocess.run(args, cwd=cwd, capture_output=True, text=True)
    except FileNotFoundError:
        raise Refused(f"{args[0]} is not installed")
    if check and res.returncode != 0:
        raise Refused(f"{' '.join(args[:3])} failed: {res.stderr.strip() or res.returncode}")
    return res.stdout if res.returncode == 0 else ""


def redact(s: str) -> str:
    return "****" if len(s) <= 6 else f"{s[:2]}…{s[-2:]}"


# --- publish.list ---------------------------------------------------------

@dataclass
class Choices:
    publish: dict[str, str] = field(default_factory=dict)  # dest -> source
    private: list[str] = field(default_factory=list)       # patterns
    allow: list[tuple[str, str]] = field(default_factory=list)  # (glob, term)
    errors: list[str] = field(default_factory=list)


def parse_list(text: str) -> Choices:
    c = Choices()
    for n, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("allow:"):
            parts = line[len("allow:"):].split(None, 1)
            if len(parts) != 2:
                c.errors.append(f"{LIST_NAME}:{n}: allow needs a glob and a term: {line}")
            else:
                c.allow.append((parts[0], parts[1].strip()))
            continue
        if line.startswith("!"):
            pat = line[1:].strip()
            if not pat:
                c.errors.append(f"{LIST_NAME}:{n}: '!' with no pattern")
            else:
                c.private.append(pat)
            continue
        if "=>" in line:
            src, _, dest = (p.strip() for p in line.partition("=>"))
        else:
            src = dest = line
        bad = [p for p in (src, dest) if not p or p.startswith("/") or ".." in Path(p).parts or ".git" in Path(p).parts or any(ch in p for ch in "*?[")]
        if bad:
            c.errors.append(f"{LIST_NAME}:{n}: not a plain relative path: {line}")
            continue
        if dest in c.publish:
            c.errors.append(f"{LIST_NAME}:{n}: {dest} is published twice")
            continue
        c.publish[dest] = src
    return c


def is_private(path: str, patterns: list[str]) -> bool:
    return any(fnmatch.fnmatchcase(path, p) for p in patterns)


# --- what the scan looks for ----------------------------------------------

def repo_slug(repo: Path) -> str:
    """owner/name from the clone's origin URL."""
    url = run("git", "remote", "get-url", "origin", cwd=repo, check=False).strip()
    m = re.search(r"github\.com[:/]([^/\s]+/[^/\s]+?)(?:\.git)?/?$", url)
    if not m:
        raise Refused(f"{repo} has no GitHub origin to name it by")
    return m.group(1)


def secrets_module(src: Path):
    """The shared secret scanner, next to the global git hooks it serves."""
    # The value git itself uses, includes and all: the global hooks path may
    # live in a file ~/.gitconfig only includes.
    hooks = run("git", "config", "--type=path", "--get", "core.hooksPath", cwd=src, check=False).strip()
    path = Path(hooks).expanduser().parent.parent / "scripts" / "secrets.py" if hooks else None
    if not path or not path.is_file():
        raise Refused("cannot find secrets.py (beside git's core.hooksPath); refusing to publish unscanned")
    spec = importlib.util.spec_from_file_location("secrets_scanner", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def ssh_hosts() -> set[str]:
    """Every concrete host in the SSH config, and the HostName it resolves to."""
    names: set[str] = set()
    cfg = Path.home() / ".ssh"
    todo, seen = [cfg / "config"], set()
    while todo:
        f = todo.pop()
        if f in seen:
            continue
        seen.add(f)
        try:
            lines = f.read_text(errors="ignore").splitlines()
        except OSError:
            continue
        for line in lines:
            parts = line.strip().replace("=", " ", 1).split()
            if len(parts) < 2:
                continue
            key = parts[0].lower()
            if key == "host":
                names.update(h for h in parts[1:] if not any(ch in h for ch in "*?!"))
            elif key == "include":
                for pat in parts[1:]:
                    pat = os.path.expanduser(pat)
                    base = Path(pat) if pat.startswith("/") else cfg / pat
                    todo.extend(sorted(Path(base.anchor).glob(str(base.relative_to(base.anchor)))))
    out: set[str] = set()
    for alias in names:
        for line in run("ssh", "-G", alias, check=False).splitlines():
            if line.startswith("hostname "):
                out.add(line.split(None, 1)[1])
    # An alias is a name only you use, but a short one ("dev") is also an
    # ordinary word: flag what it resolves to, and the alias only when it
    # looks like a real hostname.
    out.update(a for a in names if "." in a)
    return {h for h in out if h not in ("localhost", "127.0.0.1", "::1")}


@dataclass
class Terms:
    words: dict[str, str]  # term -> what it is (matched whole-word, any case)
    emails: set[str]


def derive_terms(src: Path, own_slug: str) -> Terms:
    words: dict[str, str] = {}
    node = os.uname().nodename
    if node:
        words[node] = "this machine's hostname"
    for h in ssh_hosts():
        words.setdefault(h, "a host in your SSH config")
    owner, own_name = own_slug.split("/", 1)
    listing = run("gh", "repo", "list", owner, "--visibility", "private", "--limit", "1000", "--json", "name")
    try:
        repos = [r["name"] for r in json.loads(listing)]
    except (ValueError, KeyError, TypeError):
        raise Refused("could not read your private repo names from gh")
    for name in repos:
        # The profile repo is named after the owner, whose name is public.
        if name not in (own_name, owner):
            words.setdefault(name, "the name of a private repo")
    deny = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "dotfiles" / "publish-deny"
    try:
        for line in deny.read_text().splitlines():
            if line.strip() and not line.lstrip().startswith("#"):
                words.setdefault(line.strip(), "a term in publish-deny")
    except FileNotFoundError:
        pass
    emails = {e.strip().lower() for e in [run("git", "config", "user.email", cwd=src, check=False)] if e.strip()}
    return Terms(words, emails)


def scan(text: str, terms: Terms, secrets) -> list[tuple[int, str, str]]:
    """(line, what, value) for everything in text that must not be published.
    Secret values come back already redacted by the scanner."""
    out = [(ln, label, sample) for ln, label, sample in secrets.scan_text(text)]
    patterns = [(re.compile(rf"(?i)(?<![\w-]){re.escape(t)}(?![\w-])"), t, what) for t, what in terms.words.items()]
    for ln, line in enumerate(text.splitlines(), 1):
        for rx, term, what in patterns:
            m = rx.search(line)
            if m:
                out.append((ln, what, m.group(0)))
        for m in EMAIL.finditer(line):
            e = m.group(0)
            if e.lower() in terms.emails or not SAFE_EMAIL.search(e):
                out.append((ln, "an email address", e))
        for m in [*IPV4.finditer(line), *IPV6.finditer(line)]:
            # A routable IPv6 address keeps at least three groups even
            # compressed; fewer is code (steps[::2]) or a time (12:30).
            if ":" in m.group(0) and len([g for g in m.group(0).split(":") if g]) < 3:
                continue
            try:
                ip = ipaddress.ip_address(m.group(0))
            except ValueError:
                continue
            if ip.is_global:
                out.append((ln, "a public IP address", m.group(0)))
    return out


# --- the plan -------------------------------------------------------------

@dataclass
class Plan:
    undecided: list[str]
    writes: dict[str, tuple[bytes, int]]  # dest -> (content, mode) to add or change
    adds: list[str]
    changes: list[str]
    removes: list[str]
    blocked: list[str]
    errors: list[str]


def strip_private(text: str, name: str) -> tuple[str, list[int]]:
    """text without its publish:private-begin ... publish:private-end blocks,
    and the original line number of each line kept."""
    out, kept, inside = [], [], None
    for n, line in enumerate(text.splitlines(keepends=True), 1):
        marker = MARKER.match(line)
        kind = marker.group(1) if marker else None
        if kind == "begin":
            if inside:
                raise Refused(f"{name}:{n}: private block opened inside the one at line {inside}")
            inside = n
        elif kind == "end":
            if not inside:
                raise Refused(f"{name}:{n}: private block closed but never opened")
            inside = None
        elif not inside:
            out.append(line)
            kept.append(n)
    if inside:
        raise Refused(f"{name}:{inside}: private block never closed")
    return "".join(out), kept


def shown(what: str, value: str) -> str:
    """A finding as printed: repo names and terms in full, so an allow line can
    name them; personal values redacted, since this output is read by others."""
    full = what in ("the name of a private repo",)
    return f"{what}: {value if full else redact(value)}"


def tracked(repo: Path) -> list[str]:
    return [p for p in run("git", "ls-files", "-z", cwd=repo).split("\0") if p]


def make_plan(src: Path, dest_repo: Path, terms: Terms, secrets) -> Plan:
    try:
        choices = parse_list((src / LIST_NAME).read_text())
    except FileNotFoundError:
        raise Refused(f"no {LIST_NAME} at the root of {src}")
    errors = list(choices.errors)
    files = tracked(src)
    in_repo = set(files)
    sources = set(choices.publish.values())
    for dest, s in choices.publish.items():
        if s not in in_repo:
            errors.append(f"{s}: listed, but not a tracked file")
        elif is_private(s, choices.private):
            errors.append(f"{s}: both published and kept private")
    undecided = [f for f in files if f not in sources and not is_private(f, choices.private)]

    own, public = repo_slug(src), repo_slug(dest_repo)
    public_files = set(tracked(dest_repo)) if (dest_repo / ".git").exists() else set()
    writes, adds, changes, blocked = {}, [], [], []
    for dest, s in sorted(choices.publish.items()):
        if s not in in_repo:
            continue
        path = src / s
        if path.is_symlink() or not path.is_file():
            errors.append(f"{s}: not a regular file (a symlink would publish what it points at)")
            continue
        try:
            raw = path.read_bytes().decode("utf-8")
        except UnicodeDecodeError:
            errors.append(f"{s}: not UTF-8 text, so it cannot be scanned")
            continue
        text, kept = strip_private(raw, s)
        for ln, line in enumerate(text.splitlines(), 1):
            if re.search(re.escape(own) + ISSUE_LINK, line):
                blocked.append(f"{s}:{kept[ln - 1]}: a link to an issue or PR in the source repo")
        text = text.replace(own, public)
        for ln, what, value in scan(text, terms, secrets):
            if any(fnmatch.fnmatchcase(s, g) and value.lower() == t.lower() for g, t in choices.allow):
                continue
            blocked.append(f"{s}:{kept[ln - 1]}: {shown(what, value)}")
        data = text.encode("utf-8")
        mode = 0o755 if path.stat().st_mode & stat.S_IXUSR else 0o644
        target = dest_repo / dest
        if not target.is_file():
            adds.append(dest)
        # Git records only the executable bit, so compare that alone: a checkout
        # under umask 002 writes 664 where the export would write 644.
        elif target.read_bytes() != data or bool(target.stat().st_mode & stat.S_IXUSR) != bool(mode & stat.S_IXUSR):
            changes.append(dest)
        else:
            continue
        writes[dest] = (data, mode)
    removes = sorted(public_files - set(choices.publish))
    return Plan(undecided, writes, adds, changes, removes, blocked, errors)


def report(plan: Plan) -> None:
    def section(title: str, items: list[str], none: str) -> None:
        print(f"{title}:")
        for i in items or [none]:
            print(f"  {i}")
    section("undecided (neither published nor kept private; not published)", plan.undecided, "none")
    section("pending", [f"add     {p}" for p in plan.adds] + [f"change  {p}" for p in plan.changes]
            + [f"remove  {p}" for p in plan.removes], "none: the public copy is up to date")
    section("blocked", plan.blocked, "none")
    if plan.errors:
        section("errors in publish.list", plan.errors, "none")


# --- publishing -----------------------------------------------------------

def publish(src: Path, dest_repo: Path, plan: Plan) -> int:
    if plan.errors or plan.blocked:
        print("\nNot published: fix what is listed above first.", file=sys.stderr)
        return 1
    sources = {d: s for d, s in parse_list((src / LIST_NAME).read_text()).publish.items()}
    dirty = run("git", "status", "--porcelain", "--", LIST_NAME, *sources.values(), cwd=src).strip()
    if dirty:
        raise Refused(f"published files have uncommitted changes in {src}; commit them first:\n{dirty}")
    if run("git", "status", "--porcelain", cwd=dest_repo).strip():
        raise Refused(f"{dest_repo} has uncommitted changes; it is output, so nothing should be edited there")
    for who in ("GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT"):
        ident = run("git", "var", who, cwd=dest_repo, check=False)
        m = re.search(r"<([^>]*)>", ident)
        if not m or not m.group(1).endswith(NOREPLY):
            raise Refused(f"{dest_repo}'s commit email ({who}) is not a GitHub noreply address; "
                          f"set it with git -C {dest_repo} config user.email <id+login>{NOREPLY}, "
                          "and unset any GIT_AUTHOR_EMAIL, GIT_COMMITTER_EMAIL, author.email or committer.email")
    if not (plan.writes or plan.removes):
        print("\nNothing to publish.")
        return 0
    commit = run("git", "rev-parse", "--short=12", "HEAD", cwd=src).strip()
    has_history = bool(run("git", "rev-parse", "--verify", "--quiet", "HEAD", cwd=dest_repo, check=False).strip())
    if has_history:
        run("git", "switch", "--quiet", "-c", f"publish/{commit}", cwd=dest_repo)
    for dest, (data, mode) in plan.writes.items():
        target = dest_repo / dest
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
        target.chmod(mode)
    for dest in plan.removes:
        run("git", "rm", "--quiet", "--", dest, cwd=dest_repo)
    run("git", "add", "--all", cwd=dest_repo)
    run("git", "commit", "--quiet", "-m", f"chore(publish): update from the source repo at {commit}",
        "-m", "Exported by scripts/publish.py in the source repo, which is where these files are edited; "
        "changes made here directly would be overwritten.", cwd=dest_repo)
    branch = run("git", "branch", "--show-current", cwd=dest_repo).strip()
    print(f"\nCommitted on {branch} in {dest_repo}. Push it and open a PR to publish.")
    return 0


def main(argv: list[str]) -> int:
    args = list(argv)
    to = None
    if "--to" in args:
        i = args.index("--to")
        if i + 1 >= len(args):
            print(__doc__, file=sys.stderr)
            return 2
        to = args[i + 1]
        del args[i:i + 2]
    cmd = args[0] if args else "status"
    if cmd not in ("status", "publish") or len(args) > 1:
        print(__doc__, file=sys.stderr)
        return 2
    src = Path(run("git", "rev-parse", "--show-toplevel", cwd=Path(__file__).resolve().parent).strip())
    dest_repo = Path(to).resolve() if to else src.parent / PUBLIC_NAME
    try:
        if not (dest_repo / ".git").exists():
            raise Refused(f"{dest_repo} is not a clone of the public repo")
        secrets = secrets_module(src)
        terms = derive_terms(src, repo_slug(src))
        plan = make_plan(src, dest_repo, terms, secrets)
        report(plan)
        if cmd == "publish":
            return publish(src, dest_repo, plan)
        return 1 if plan.errors or plan.blocked else 0
    except Refused as e:
        print(f"publish: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
