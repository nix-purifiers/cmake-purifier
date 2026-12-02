# SPDX-License-Identifier: MIT
#
# Checks records.py on sample records of each kind. The flake check
# `lock-records` runs it.
import sys

sys.path.insert(0, sys.argv[1])
import records

failures = []


def check(name, got, want):
    if got != want:
        failures.append(f"{name}: got {got!r}, want {want!r}")


def raises(name, function):
    try:
        function()
    except records.RecordError:
        return
    failures.append(f"{name}: no RecordError")


# A redirect counts as the file it leads to, under the URL the build asked
# for, and the signed target of the redirect is left out.
signed = "https://objects.example.com/blob?sig=abc"
files = records.file_artifacts([
    {"method": "GET", "url": "https://example.com/a.zip", "status": 302, "location": signed},
    {"method": "GET", "url": signed, "status": 200, "hash": "sha256-A"},
    {"method": "GET", "url": "https://example.com/b.h", "status": 200, "hash": "sha256-B"},
    {"method": "GET", "url": "https://example.com/missing", "status": 404},
    {"method": "POST", "url": "https://example.com/api", "status": 200, "hash": "sha256-C"},
])
check("files", sorted(files), ["https://example.com/a.zip", "https://example.com/b.h"])
check("redirect hash", files["https://example.com/a.zip"]["hash"], "sha256-A")
check("file path", files["https://example.com/b.h"]["path"], "https/example.com/b.h")
check("mirrors", files["https://example.com/b.h"]["mirrors"], [])

# A relative redirect resolves against the URL it came from.
relative = records.file_artifacts([
    {"method": "GET", "url": "https://example.com/dl/x", "status": 301, "location": "/files/x"},
    {"method": "GET", "url": "https://example.com/files/x", "status": 200, "hash": "sha256-X"},
])
check("relative redirect", sorted(relative), ["https://example.com/dl/x"])

# A redirect to a file that an HTTP handler claimed, which is no longer in
# the record: the file is an artifact under the URL the build asked for,
# with the hash of the handler's entry and its URL as the mirror. A file
# the handler claimed that no redirect leads to is the handler's alone.
mirror = "https://mirrors.example.com/gnu/tool-1.0.tar.gz"
handled = {
    mirror: {"path": "https/mirrors.example.com/gnu/tool-1.0.tar.gz", "url": mirror, "mirrors": [], "hash": "sha256-T"},
    "https://example.com/pkg-2.0.tar.gz": {
        "path": "https/example.com/pkg-2.0.tar.gz", "url": "https://example.com/pkg-2.0.tar.gz", "mirrors": [], "hash": "sha256-P",
    },
}
claimed_target = records.file_artifacts([
    {"method": "GET", "url": "https://ftpmirror.example.org/gnu/tool-1.0.tar.gz", "status": 302, "location": mirror},
    {"method": "GET", "url": "https://example.com/via/tool", "status": 301, "location": "/hop/tool"},
    {"method": "GET", "url": "https://example.com/hop/tool", "status": 302, "location": mirror},
    {"method": "GET", "url": "https://example.com/gone", "status": 302, "location": "https://elsewhere.example.com/x"},
], handled)
check("redirect to a handled file", claimed_target, {
    "https://ftpmirror.example.org/gnu/tool-1.0.tar.gz": {
        "path": "https/ftpmirror.example.org/gnu/tool-1.0.tar.gz",
        "url": "https://ftpmirror.example.org/gnu/tool-1.0.tar.gz",
        "mirrors": [mirror],
        "hash": "sha256-T",
    },
    "https://example.com/via/tool": {
        "path": "https/example.com/via/tool",
        "url": "https://example.com/via/tool",
        "mirrors": [mirror],
        "hash": "sha256-T",
    },
})

raises("query clash", lambda: records.file_artifacts([
    {"method": "GET", "url": "https://example.com/f?v=1", "status": 200, "hash": "sha256-1"},
    {"method": "GET", "url": "https://example.com/f?v=2", "status": 200, "hash": "sha256-2"},
]))

# ExternalProject's git clone, checkout and submodule update.
git = records.git_clones([
    {"cwd": "/b/_deps", "args": ["--version"]},
    {"cwd": "/b/_deps", "args": ["clone", "--depth", "1", "--no-single-branch", "--config", "advice.detachedHead=false",
                                 "https://example.com/r.git", "r-src"]},
    {"cwd": "/b/_deps/r-src", "args": ["checkout", "v1", "--"]},
    {"cwd": "/b/_deps/r-src", "args": ["-c", "http.sslVerify=true", "submodule", "update", "--recursive", "--init"]},
    {"cwd": "/b/ep", "args": ["clone", "git@example.com:o/s.git", "s"]},
    {"cwd": "/b", "args": ["-C", "ep/s", "checkout", "main"]},
])
check("git clones", git, {
    "/b/_deps/r-src": {"url": "https://example.com/r.git", "ref": "v1", "submodules": True},
    "/b/ep/s": {"url": "git@example.com:o/s.git", "ref": "main", "submodules": False},
})

# A clone of a branch from a project's execute_process(), which checks
# out by itself, and a clone with --branch that a checkout follows.
git = records.git_clones([
    {"cwd": "/b/build", "args": ["clone", "--depth", "1", "--filter=blob:none", "--sparse", "--branch", "develop",
                                 "https://example.com/big.git", "/b/build/external/big"]},
    {"cwd": "/b/build/external/big", "args": ["sparse-checkout", "set", "projects/schema"]},
    {"cwd": "/b", "args": ["clone", "--branch=v2", "https://example.com/t.git", "t"]},
    {"cwd": "/b", "args": ["clone", "-b", "main", "https://example.com/u.git", "u"]},
    {"cwd": "/b/u", "args": ["checkout", "v3"]},
])
check("git clones of a branch", git, {
    "/b/build/external/big": {"url": "https://example.com/big.git", "ref": "develop", "submodules": False},
    "/b/t": {"url": "https://example.com/t.git", "ref": "v2", "submodules": False},
    "/b/u": {"url": "https://example.com/u.git", "ref": "v3", "submodules": False},
})

# ExternalProject's hg clone and update.
hg = records.hg_clones([
    {"cwd": "/b/src", "args": ["clone", "-U", "file:///repo/hg", "hglib"]},
    {"cwd": "/b/src/hglib", "args": ["update", "v1"]},
    {"cwd": "/b/src/hglib", "args": ["pull"]},
])
check("hg clones", hg, {"/b/src/hglib": {"url": "file:///repo/hg", "ref": "v1"}})

# ExternalProject's svn checkout, with and without a revision.
svn = records.svn_checkouts([
    {"cwd": "/b/src", "args": ["co", "https://svn.example.com/trunk", "-r1234", "--non-interactive", "lib"]},
    {"cwd": "/b/src", "args": ["checkout", "https://svn.example.com/other", "--non-interactive", "--username=u", "other"]},
    {"cwd": "/b/src/lib", "args": ["up", "-r1234", "--non-interactive"]},
])
check("svn checkouts", svn, [
    {"url": "https://svn.example.com/trunk", "ref": "1234", "dir": "/b/src/lib"},
    {"url": "https://svn.example.com/other", "ref": "", "dir": "/b/src/other"},
])
raises("svn without a directory", lambda: records.svn_checkouts([{"cwd": "/", "args": ["co", "url"]}]))

# ExternalProject's cvs checkout, with a tag, a date and neither.
cvs = records.cvs_checkouts([
    {"cwd": "/b/src", "args": ["-d", ":pserver:anon@cvs.example.com:/cvs", "-q", "co", "-rv1", "-d", "lib", "mod"]},
    {"cwd": "/b/src", "args": ["-d", "/local/cvs", "-q", "co", "-D", "2020-01-01", "-d", "dated", "mod"]},
    {"cwd": "/b/src", "args": ["-q", "checkout", "plain"]},
    {"cwd": "/b/src/lib", "args": ["-d", ":pserver:anon@cvs.example.com:/cvs", "-q", "up", "-dP", "-rv1"]},
], "/env/cvsroot")
check("cvs checkouts", cvs, [
    {"root": ":pserver:anon@cvs.example.com:/cvs", "module": "mod", "tag": "v1", "date": None, "ref": "r:v1", "dir": "/b/src/lib"},
    {"root": "/local/cvs", "module": "mod", "tag": None, "date": "2020-01-01", "ref": "D:2020-01-01", "dir": "/b/src/dated"},
    {"root": "/env/cvsroot", "module": "plain", "tag": None, "date": None, "ref": "", "dir": "/b/src/plain"},
])
raises("cvs without a module", lambda: records.cvs_checkouts([{"cwd": "/", "args": ["co", "-rv1"]}], ""))

for failure in failures:
    print(failure)
sys.exit(1 if failures else 0)
