#!/usr/bin/env bash
# Tests for publish.py, run for real against a throwaway source repo and
# public clone: real git, the real shared secrets.py and the real global git
# hooks; gh and ssh are stubbed so the scan's terms are known.
#   bash scripts/publish.test.sh
# Values the scan must block are assembled at run time (split with "") so this
# file, which is itself published, holds none of them.
# The bash -c bodies in checks expand in the child shell, not here (SC2016).
# shellcheck disable=SC2016
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
HOOKS=$(git config --type=path --get core.hooksPath)
[ -f "$HOOKS/../../scripts/secrets.py" ] || { echo "FAIL  needs secrets.py beside the global git hooks ($HOOKS)"; exit 1; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" XDG_CONFIG_HOME="$T/home/.config" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME/.ssh" "$XDG_CONFIG_HOME/dotfiles" "$T/bin"
git config --global core.hooksPath "$HOOKS"
git config --global init.defaultBranch main
git config --global user.name tester
git config --global user.email "tester@example.com"

# gh repo list: the owner's private repos, or a failure when GH_FAIL=1.
cat > "$T/bin/gh" << 'EOF'
#!/bin/sh
[ "${GH_FAIL:-0}" = 1 ] && { echo "gh: offline" >&2; exit 1; }
echo '[{"name":"src"},{"name":"owner"},{"name":"hushproject"},{"name":"content"}]'
EOF
# ssh -G ALIAS: what the alias resolves to.
cat > "$T/bin/ssh" << 'EOF'
#!/bin/sh
case $2 in
    box) echo "hostname vm-17.hosting.invalid" ;;
    *) echo "hostname $2" ;;
esac
EOF
chmod +x "$T/bin/gh" "$T/bin/ssh"
export PATH="$T/bin:$PATH"
printf 'Host box\n    User me\nHost *\n    ServerAliveInterval 15\n' > "$HOME/.ssh/config"
echo "ProviderName" > "$XDG_CONFIG_HOME/dotfiles/publish-deny"

fails=0
check() {
    local desc=$1
    shift
    if "$@"; then
        printf 'ok    %s\n' "$desc"
    else
        printf 'FAIL  %s\n' "$desc"
        fails=$((fails + 1))
    fi
}

SRC="$T/src" PUB="$T/debian-intel-macbook-dotfiles"
git init -q -b work "$SRC"
git -C "$SRC" remote add origin https://github.com/owner/src.git
mkdir -p "$SRC/scripts"
cp "$REPO/scripts/publish.py" "$SRC/scripts/"
printf 'Install: gh repo clone owner/src dotfiles && ./dotfiles/install.sh\nPublic part.\n<!-- publish:private-begin -->\nMy own tool list.\n<!-- publish:private-end -->\nAfter.\n' > "$SRC/README.md"
printf '#!/bin/sh\necho hi\n' > "$SRC/tool.sh"
chmod +x "$SRC/tool.sh"
echo "mine alone" > "$SRC/diary.md"
echo "not decided yet" > "$SRC/new.md"
cat > "$SRC/publish.list" << 'EOF'
# test list
!publish.list
!scripts/*
!diary.md
README.md
tool.sh
EOF
git -C "$SRC" add -A && git -C "$SRC" commit -qm "test: fixture"

git init -q "$PUB"
git -C "$PUB" remote add origin git@github.com:owner/debian-intel-macbook-dotfiles.git

P() { (cd "$SRC" && python3 scripts/publish.py "$@"); }
run() { OUT=$(P "$@" 2>&1); RC=$?; }
has() { grep -qF -- "$1" <<< "$OUT"; }
pub_commits() { git -C "$PUB" rev-list --all --count 2> /dev/null || echo 0; }

# --- status
run
check "status: exits 0 when nothing is blocked" [ "$RC" -eq 0 ]
check "lists an undecided file" has "  new.md"
check "but not a published or private one" bash -c '! sed -n "/^undecided/,/^pending/p" <<< "$1" | grep -qE "diary|README|publish.list|scripts/"' _ "$OUT"
check "lists what would be added" has "add     README.md"
check "writes nothing" [ -z "$(find "$PUB" -mindepth 1 -maxdepth 1 -not -name .git)" ]

# --- publish: the first commit
run publish
check "publish refuses a public clone whose email is not noreply" [ "$RC" -ne 0 ]
check "and says so" has "not a GitHub noreply address"
git -C "$PUB" config user.email "1+owner@users.noreply.github.com"
GIT_COMMITTER_EMAIL="someone@""mailhost.net" run publish
check "a committer email from the environment is checked too" bash -c '[ "$1" -ne 0 ] && grep -q GIT_COMMITTER_IDENT <<< "$2"' _ "$RC" "$OUT"
run publish
check "publish: exits 0" [ "$RC" -eq 0 ]
check "the first commit goes on main" [ "$(git -C "$PUB" branch --show-current)" = main ]
check "with the noreply author" [ "$(git -C "$PUB" log -1 --format=%ae)" = "1+owner@users.noreply.github.com" ]
check "the clone command names the public repo" grep -qx "Install: gh repo clone owner/debian-intel-macbook-dotfiles dotfiles && ./dotfiles/install.sh" "$PUB/README.md"
check "a private block is left out, markers and all" bash -c '! grep -qE "tool list|publish:private" "$1" && grep -qx After. "$1"' _ "$PUB/README.md"
check "an executable stays executable" [ -x "$PUB/tool.sh" ]
check "private and undecided files are not published" bash -c '[ ! -e "$1/diary.md" ] && [ ! -e "$1/new.md" ] && [ ! -e "$1/publish.list" ] && [ ! -e "$1/scripts" ]' _ "$PUB"
check "the public clone is left clean" [ -z "$(git -C "$PUB" status --porcelain)" ]
run
check "afterwards, nothing is pending" has "none: the public copy is up to date"
chmod g+w "$PUB/README.md"   # as a checkout under umask 002 writes it
run
check "a group-write bit git does not track is not a change" has "none: the public copy is up to date"
chmod -x "$PUB/tool.sh"
run
check "a lost executable bit is a change" has "change  tool.sh"
chmod +x "$PUB/tool.sh"
n=$(pub_commits)
run publish
check "nothing to publish: says so" has "Nothing to publish."
check "and makes no commit" [ "$(pub_commits)" -eq "$n" ]

# --- a later publish: a change and a removal, on a branch
echo "Changed." >> "$SRC/README.md"
sed -i '/^tool.sh$/d' "$SRC/publish.list"
echo '!tool.sh' >> "$SRC/publish.list"
run publish
check "uncommitted changes to published files: refused" [ "$RC" -ne 0 ]
check "and says so" has "uncommitted changes in"
check "and commits nothing" [ "$(pub_commits)" -eq "$n" ]
git -C "$SRC" commit -qam "docs: change"
run
check "status shows the change" has "change  README.md"
check "and the removal" has "remove  tool.sh"
echo "hand edit" >> "$PUB/README.md"
run publish
check "a public clone with uncommitted edits: refused" [ "$RC" -ne 0 ]
check "and left as it was" grep -qx "hand edit" "$PUB/README.md"
git -C "$PUB" checkout -q -- README.md
run publish
check "a later publish exits 0" [ "$RC" -eq 0 ]
check "on a branch named for the source commit" [ "$(git -C "$PUB" branch --show-current)" = "publish/$(git -C "$SRC" rev-parse --short=12 HEAD)" ]
check "with the change" grep -qx Changed. "$PUB/README.md"
check "and the removal" [ ! -e "$PUB/tool.sh" ]
check "main is untouched" [ "$(git -C "$PUB" rev-list --count main)" -eq 1 ]
git -C "$PUB" switch -q main

# --- the scan
key="AKIA""QWERTYUIOPASDFGH"
mail="someone@""mailhost.net"
cat > "$SRC/leaky.md" << EOF
line one
host $(uname -n).lan here
ssh to vm-17.hosting.invalid
mail $mail
ip 8.8.""8.8
ip $(printf '%s.%s' 9.9 9.9)
built for hushproject
from ProviderName
ssh vm-17.hosting.invalid.
clone git@github.com:owner/hushproject.git
at $(printf '%s.%s' 9.9 9.9).
v6 $(printf '%s:%s' 2a01:4f8:c17:1234: 1)
see owner/src#12 and https://github.com/owner/src/issues/3
EOF
echo leaky.md >> "$SRC/publish.list"
git -C "$SRC" add -A && git -C "$SRC" commit -qm "docs: leaky"
# The global pre-commit hook refuses to commit a key, so this one is only
# staged: the scan reads the working tree.
echo "key $key" >> "$SRC/leaky.md"
git -C "$SRC" add leaky.md
run
check "status exits 1 when anything is blocked" [ "$RC" -eq 1 ]
check "this machine's hostname, at its source line" has "leaky.md:2: this machine's hostname"
check "a host from the SSH config" has "leaky.md:3: a host in your SSH config"
check "an email address" has "leaky.md:4: an email address"
check "a public IP address" has "leaky.md:6: a public IP address"
check "a private repo's name, in full" has "leaky.md:7: the name of a private repo: hushproject"
check "a publish-deny term" has "leaky.md:8: a term in publish-deny"
check "a host followed by a dot" has "leaky.md:9: a host in your SSH config"
check "a private repo in a git URL" has "leaky.md:10: the name of a private repo: hushproject"
check "an IPv4 address ending a sentence" has "leaky.md:11: a public IP address"
check "a compressed IPv6 address" has "leaky.md:12: a public IP address"
check "a link to an issue here, which the public repo would number differently" has "leaky.md:13: a link to an issue or PR in the source repo"
check "a secret, via secrets.py" has "leaky.md:14: AWS access key"
check "personal values are not printed" bash -c '! grep -qF -e "$2" -e "$3" -e "vm-17.hosting" -e "$4" <<< "$1"' _ "$OUT" "$(uname -n)" "$mail" "$key"
check "the profile repo, named after the owner, is not flagged" bash -c '! grep -q "private repo: owner" <<< "$1"' _ "$OUT"
git -C "$SRC" reset -q && git -C "$SRC" checkout -- leaky.md
# Committed now, so only the scan stands in the way.
n=$(pub_commits)
run publish
check "publish refuses while blocked" bash -c '[ "$1" -ne 0 ] && grep -q "Not published" <<< "$2"' _ "$RC" "$OUT"
check "and writes nothing" bash -c '[ ! -e "$1/leaky.md" ] && [ "$(git -C "$1" status --porcelain)" = "" ] && [ "$(git -C "$1" rev-list --all --count)" -eq "$2" ]' _ "$PUB" "$n"

# Safe look-alikes pass: private and documentation addresses, noreply and
# example mail, a repo name inside a longer word.
cat > "$SRC/leaky.md" << 'EOF'
lan 192.168.1.5, docs 203.0.113.7 and 2001:db8::9, loopback 127.0.0.1 and ::1, at 12:30:45, steps[::2]
mail 1+owner@users.noreply.github.com, me@example.com, git@github.com:owner/x
contents of discontent, the hushprojects
Web Content
EOF
git -C "$SRC" commit -qam "docs: safe"
run
check "private and documentation IPs, noreply and example mail, longer words: not blocked" bash -c '! sed -n "/^blocked/,\$p" <<< "$1" | grep -q "leaky.md:[123]:"' _ "$OUT"
check "a private repo name that is also a word is still caught" has "leaky.md:4: the name of a private repo: Content"
echo "allow: leaky.md content" >> "$SRC/publish.list"
echo "allow: other.md hushproject" >> "$SRC/publish.list"
echo "hushproject" >> "$SRC/leaky.md"
git -C "$SRC" commit -qam "docs: allow"
run
check "allow passes that term in that file" bash -c '! grep -q "leaky.md:4:" <<< "$1"' _ "$OUT"
check "but not a term allowed only in another file" has "leaky.md:5: the name of a private repo: hushproject"
sed -i '$d' "$SRC/leaky.md"
git -C "$SRC" commit -qam "docs: drop"

# --- refusals that stop the run
GH_FAIL=1 run
check "private repo names unavailable: refuses rather than scanning less" [ "$RC" -ne 0 ]
check "and says why" has "gh repo list"
HOOKS_SAVED=$HOOKS
git config --global core.hooksPath "$T/nowhere/git/hooks"
run publish
check "secrets.py not found: refuses to publish unscanned" bash -c '[ "$1" -ne 0 ] && grep -q "cannot find secrets.py" <<< "$2"' _ "$RC" "$OUT"
git config --global core.hooksPath "$HOOKS_SAVED"

printf 'the publish:private-begin marker, mentioned in prose, is just text\n# publish:private-begin\nopen forever\n' >> "$SRC/leaky.md"
git -C "$SRC" commit -qam "docs: unclosed"
run
check "a private block never closed: refused, naming where it opened" bash -c '[ "$1" -ne 0 ] && grep -q "leaky.md:6: private block never closed" <<< "$2"' _ "$RC" "$OUT"
git -C "$SRC" revert --no-edit HEAD > /dev/null

cat >> "$SRC/publish.list" << 'EOF'
missing.md
diary.md
README.md
../outside
tool.sh => .git/hooks/post-commit
link.md
blob.bin
EOF
ln -s ../outside-secret "$SRC/link.md"
printf '\377\376b\000l\000o\000b\000' > "$SRC/blob.bin"
git -C "$SRC" add link.md blob.bin
git -C "$SRC" commit -qam "chore: bad list"
run
check "list errors: exits 1" [ "$RC" -eq 1 ]
check "a listed file that is not tracked" has "missing.md: listed, but not a tracked file"
check "a file both published and private" has "diary.md: both published and kept private"
check "a path published twice" has "README.md is published twice"
check "a path outside the repo" has "not a plain relative path: ../outside"
check "a path into the public clone's .git" has "not a plain relative path: tool.sh => .git/hooks/post-commit"
check "a symlink" has "link.md: not a regular file"
check "a file that is not UTF-8 text" has "blob.bin: not UTF-8 text"
check "publish refuses with list errors" bash -c 'cd "$1" && ! python3 scripts/publish.py publish > /dev/null 2>&1' _ "$SRC"

run bogus
check "an unknown command prints usage and exits 2" [ "$RC" -eq 2 ]

echo
if [ "$fails" -eq 0 ]; then echo "All tests passed."; else echo "$fails test(s) failed."; fi
[ "$fails" -eq 0 ]
