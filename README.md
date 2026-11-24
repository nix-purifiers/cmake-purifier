# cmake-purifier

cmake-purifier keeps CMake's development workflow on locked,
Nix-resolved dependencies. Use the normal build and test commands in your
working tree.

## Quickstart

From the project root, with your existing CMake and C/C++ compiler environment:

```zsh
nix shell 'github:nix-purifiers/cmake-purifier#cmake-purifier'
cmake-purifier lock
cmake-purifier prefetch
cmake -B build -C .cmake-purifier/initial-cache.txt
cmake --build build
ctest --test-dir build
```

Commit the lockfiles that the lock command writes, including the build
tool's own lockfile when it has one. Keep using the project's usual build,
test and editor commands with this setup. Nix provides the locked
dependencies; the development commands above run outside the Nix sandbox.
No project Nix files are needed for this workflow.

The command uses the CMake on your `PATH`, your `CC`/`CXX` settings, and explicit
toolchain arguments. Local locking and prefetching do not require a Nix CMake
or compiler SDK. Capture needs CMake's dependency-provider and top-level-include
features, introduced upstream in CMake 3.24. Packaged SDK selection for a full
sandboxed project build is separate from this local workflow.

For downloads outside FetchContent, use the replay commands described in
[Development loop](#development-loop).

Sandboxed builds of the whole project are an optional
[next step](#building-the-project-with-nix).

For persistent use, add these packages through your usual Nix configuration.


## Development loop

Prefetch the locked downloads once, then work with CMake's own commands
on the initial cache that the prefetch writes:

```zsh
cmake-purifier prefetch
cmake -B build -C .cmake-purifier/initial-cache.txt
cmake --build build
ctest --test-dir build
```

The initial cache points FetchContent at copies of the locked sources and
git, hg, svn and cvs at the locked checkouts, and sets the configure
arguments of the lock run. A build directory configured with it keeps
those settings, so later runs of `cmake --build build` reconfigure with
them too.

A project that downloads files outside FetchContent, with `file(DOWNLOAD)`
or `ExternalProject_Add()` with a URL, runs the configure and the build
under `cmake-purifier replay --`, which starts mitm-cache as their HTTP
and HTTPS proxy, replaying the locked files:

```zsh
cmake-purifier replay -- cmake -B build -C \
  .cmake-purifier/initial-cache.txt
cmake-purifier replay -- cmake --build build
```

`prefetch` says when a project needs this. CMake makes these downloads
with its own HTTP client, some of them in `cmake -P` scripts that the
build runs, so only a proxy reaches them.

To add or upgrade a dependency, edit its `FetchContent_Declare()` (or its
`ExternalProject_Add()`, or its CPM.cmake call), run `cmake-purifier lock`
and `cmake-purifier prefetch` again, and configure again. A relock takes
about as long as a clean configure and build of the project.

`lock` keeps what the lockfile already resolved. A checkout whose ref
moves, such as a `GIT_TAG` that names a branch, a Subversion checkout at
HEAD, or a CVS checkout without a tag, stays at its locked revision.
`cmake-purifier update` moves such checkouts to where their refs point
now, and relocks with the configure arguments of the lockfile.
`cmake-purifier update <name>...` moves only the named FetchContent
dependencies or repositories.

## Builds that are not CMake projects

Some builds run CMake from another tool, or download files themselves. A
pip build of a project whose setup.py runs CMake is one; a setup.py that
downloads a tarball with Python's urllib is another. `lock` records the
downloads of such a build when the command follows `--`:

```zsh
cmake-purifier lock -S <source dir> --lockfile downloads.lock.json -- \
  pip wheel . --no-build-isolation --no-index
```

The command runs in a copy of the source directory, behind the same
recording proxy and version-control wrappers as a CMake lock run. The
proxy variables and `SSL_CERT_FILE`, `CURL_CA_BUNDLE` and
`REQUESTS_CA_BUNDLE` reach CMake, curl, git and Python. The lockfile
holds the command in `command`, and holds no configure arguments, no
FetchContent dependencies and no outputs. The HTTP handlers apply as in
a CMake lock run. `update` runs the command again.
`cmake-purifier replay -- <command>` replays the lockfile after a
`prefetch`, as in the development loop.

In the Nix sandbox, `replayHook` replays such a lockfile around the
build of any derivation:

```nix
stdenv.mkDerivation {
  # ...
  nativeBuildInputs = [
    (pkgs.cmake-purifier.replayHook {
      lockFile = ./downloads.lock.json;
    })
  ];
}
```

Before the configure phase, or before the build phase when there is no
configure phase, the hook starts mitm-cache with the locked files and
exports the proxy and certificate variables. Shims for the locked
checkouts go first on `PATH`. After the install phase it stops the proxy
and restores the variables. Nix fetches the locked files as fixed-output
derivations, so the derivation needs no prefetch. It also takes
`fetchers`, as `buildCMakeProject` does. On macOS the derivation sets
`__darwinAllowLocalNetworking = true`, since the proxy listens on
loopback.

The hook does not compare the lockfile with the derivation's source.
After a change to what the build downloads, run `lock` again. A command
that runs git, hg, svn or cvs by an absolute path, rather than from
`PATH`, reaches neither the wrappers of the lock run nor the shims of
the replay.

## Building the project with Nix

Once the native development workflow is working, you can also build and
test the whole project in the Nix sandbox. For this step, keep a flake or
another Nix build definition in the project's repository, or maintain an
external packaging repository that points at its sources and lockfiles.
The builder consumes the same lockfiles as the development workflow.

The package is named after the top-level `project()`. Libraries that
`find_package()` looks for come from nixpkgs as usual, as `buildInputs =
[ pkgs.zlib ];` beside `src`.

A project whose authors want a flake packages itself with the same call,
in the project's repository or in another one:

```nix
{
  inputs.cmake-purifier.url =
    "github:nix-purifiers/cmake-purifier";
  inputs.nixpkgs.follows = "cmake-purifier/nixpkgs";

  outputs =
    { nixpkgs, cmake-purifier, ... }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        overlays = [ cmake-purifier.overlays.default ];
      };
      project = pkgs.cmake-purifier.buildCMakeProject {
        src = ./.;
      };
    in
    {
      packages.${system}.default =
        project.packages.my-project;
      checks.${system}.tests = project.tests;
    };
}
```

The result has four attributes, each known at evaluation time:

- `packages.<name>` is the installed project, under the name of the
  top-level `project()`. Its `targets.<name>` and `installed."<path>"`
  name every output from the lockfile, without a build.
- `tests` is the same build with ctest run after it. The lock run does not
  run the tests, so the lockfile holds nothing that the tests download,
  and ctest runs without the replaying proxy: a test sees the sandbox
  without a network, as it expects of a host that does not resolve.
- `release` is a directory with the installed project as one
  reproducible tarball, which `cmake-purifier publish <tag> <installable>`
  uploads to a GitHub release with `gh`.
- `fetches` is the list of downloads, as entries of the shared library
  [purifier](https://github.com/nix-purifiers/purifier), for SBOM,
  license and vulnerability tools.

`buildCMakeProject` takes every argument of `stdenv.mkDerivation`, and
nixpkgs' CMake setup hook runs the build. `pkgs/build-cmake-project/default.nix`
documents the arguments of its own: `src`, `lockFile`, `cmakeFlags`
(after the locked ones), and `fetchers`. It takes the packages it builds
with by name, so `cmake-purifier.buildCMakeProject.override` replaces
them, and `pkgs.cmake-purifier.overrideScope` replaces what the scope
shares. A lockfile kept
outside `src`, as `lockFile`, is the one the build reads, so a packaging
flake can lock a project it does not change. Every command takes it as
`--lockfile <path>` or from the environment variable
`CMAKE_PURIFIER_LOCKFILE`, which the packaging flake's development shell
can set to the path it passes as `lockFile`.

For applications that force an install bundle inside the build directory,
`lock` records files relative to that effective prefix, including targets with
absolute install destinations. Their Nix recipes still need to copy the bundle
to `$out` in `postInstall`; recording metadata does not relocate the install.
The capture requires one owned prefix and rejects mixed roots, missing files,
and symlinks that escape it.

`lib.cmake-purifier.readLock { src, lockFile ? … }` reads the lockfile
into the shape that every nix-purifier shares,
`{ purifier, entries, outputs, problems }`, for tools that read the locks
of every ecosystem, such as an SBOM generator.

### One-off builds without a project Nix file

For an ad hoc build, the builder can also be evaluated directly from the
project root. Replace the example package name with one from your project:

```zsh
nix build --impure --expr 'let
  purifier = builtins.getFlake "github:nix-purifiers/cmake-purifier";
  pkgs = import purifier.inputs.nixpkgs {
    system = builtins.currentSystem;
    overlays = [ purifier.overlays.default ];
  };
in
(pkgs.cmake-purifier.buildCMakeProject { src = ./.; })
.packages.my-project'
```

This uses the purifier's pinned nixpkgs, matching the lock command above.
To build with ambient `<nixpkgs>` from your Nix search path instead,
replace `import purifier.inputs.nixpkgs` with `import <nixpkgs>`.
Both forms need no Nix files in your project. The build tool and language
versions must match the lockfile; with ambient nixpkgs, lock with the
purifier from that package set or pass a compatible toolchain to the builder.

## Working offline

`cmake-purifier prefetch` builds every download of the lockfile through
Nix and keeps it alive with a garbage-collector root,
`.cmake-purifier/sources-root`, beside the lockfile. After a prefetch, the
configure, the build, ctest and the editor work with the network cut off.
The directory `.cmake-purifier/` ignores itself in git.

`prefetch` realizes what the lockfile lists, and a CMake lockfile lists
only the project's downloads. The compilers, CMake itself and clangd come
from your toolchain. The `#toolchain` package supplies them through
`nix shell`.

## Editor

The initial cache sets `CMAKE_EXPORT_COMPILE_COMMANDS`, so the configure
writes `build/compile_commands.json`. clangd and other tools that read it
find every dependency's headers in the prefetched sources, offline. The
development shell of this flake has clangd; a project's own shell takes
`clang-tools` from nixpkgs.

## Troubleshooting

Each of these stops the command, the evaluation or the build with a
message that names the problem and the command that fixes it:

- **A dependency that the lockfile does not hold**, such as a new
  `FetchContent_Declare()`, a new ExternalProject repository or ref, or a
  new git clone: "the build declares the dependency …, which the lockfile
  does not hold. Run `cmake-purifier lock`".
- **A dependency whose declaration changed** without a change to the
  CMake files, such as a version from a `-D` argument: "the dependency …
  now declares the download …, but the lockfile holds …. Run
  `cmake-purifier lock`".
- **A lockfile older than the project.** The lockfile records a hash of
  every `CMakeLists.txt` and `*.cmake` file. When they hash differently,
  `prefetch`, the Nix evaluation (for a `src` that is a path) and the
  sandbox build stop: "… is older than the project … Run
  `cmake-purifier lock`".
- **A lockfile that was edited by hand.** The lockfile records the hash of
  its own content, and an edit, such as a changed hash of a download,
  stops the evaluation: "… was edited: its content no longer matches its
  contentHash".
- **An output that the sandbox build did not install**: "the lockfile
  names the output …, which the install did not write". The lock run
  builds with every program on your current `PATH`. A build that does
  more when it finds a program installs more in the lock run than in the
  sandbox. The build of curl is one such build: it writes its man pages
  when it finds Perl. Add the program to the inputs of the package and of
  the shell, and run `cmake-purifier lock` again.
- **A lockfile that is not valid JSON, or not a cmake-purifier lockfile**:
  the message names the file, and says to restore it from version control
  or run `cmake-purifier lock`.

## Supported language repositories

The lock run records downloads from HTTP and HTTPS servers, through
mitmproxy as the proxy of CMake and everything it runs, and from git,
Mercurial, Subversion and CVS repositories, through wrappers that CMake
finds as its `GIT_EXECUTABLE`, `HG_EXECUTABLE`,
`Subversion_SVN_EXECUTABLE` and `CVS_EXECUTABLE`. A checkout that names a
branch locks the commit the branch pointed at, and the next lock moves it.
A git repository cloned over SSH is locked by the HTTPS URL of the same
host, since the sandbox has no SSH credentials. `docs/development/product.md`
describes the lock run and the builds from the lockfile in full.

These are refused or unsupported:

- **A download by a program that ignores the proxy variables or
  `SSL_CERT_FILE`.** The recording and the replay both work as the proxy
  of everything the build runs. A program that opens its own connections,
  or trusts only a certificate store of its own, reaches neither. CMake,
  curl, git and most HTTP libraries honour both variables.
- **Requests other than GET.** A POST or another request with effects on
  the server has no response that is a fixed file, so the lockfile cannot
  hold it.
- **Two URLs that differ only in their query.** mitm-cache replays a URL
  from the path of its file, which carries no query, so the lock run
  refuses such a pair with an error that names both URLs.
- **A repository that needs a login**, with the default fetchers. The
  sandbox has no credentials. `buildCMakeProject` takes fetchers that
  have them in `fetchers`, such as nixpkgs' fetchgit with a `netrcPhase`
  as `fetchers.fetchgit`; a company mirror goes in `fetchers.fetchurl`.
- **CVS on aarch64-linux.** nixpkgs' cvs does not run on aarch64-linux, so
  a project with a CVS checkout locks and builds on x86_64-linux only.
- **Shared libraries across Linux and macOS.** `outputs` records the files
  of the lock run's install, and shared libraries have other names on each
  (`lib/libcpr.so` on Linux, `lib/libcpr.dylib` on macOS), so a project
  that installs them builds only on the OS its lockfile was locked on.
- **Version-control commands other than the checkout steps, on a locked
  checkout.** A locked checkout holds the files of its revision and no
  history, which keeps its hash reproducible. The shims answer the
  commands of a checkout and of its update steps, `git rev-parse`,
  `git describe`, and `git sparse-checkout` with the directories of
  cone mode. Any other command on a locked checkout, such as `git log`
  in a dependency's CMakeLists.txt, or `git sparse-checkout --no-cone`,
  fails with a message that names it.

## Examples

For day-to-day work on these projects, use the native-tool setup and
commands in [Quickstart](#quickstart) and [Development loop](#development-loop).
The Nix expressions below show optional sandboxed packaging of those
projects.

### cpr

[cpr](https://github.com/libcpr/cpr) is a C++ HTTP library whose build
takes curl, zlib-ng, googletest and mongoose from FetchContent archives,
and libpsl from a FetchContent git checkout that it builds with meson. It
finds OpenSSL with `find_package()`, so locking it takes a shell with
OpenSSL besides the tools of its build. In a checkout of cpr, start that
shell, lock the project with its tests, and work on it:

```zsh
nix-shell -E '
  let
    purifier = builtins.getFlake "github:nix-purifiers/cmake-purifier";
    pkgs = import purifier.inputs.nixpkgs {
      system = builtins.currentSystem;
      overlays = [ purifier.overlays.default ];
    };
  in
  pkgs.mkShell {
    # curl writes its man pages when it finds Perl.
    nativeBuildInputs = [
      pkgs.cmake pkgs.perl pkgs.pkg-config pkgs.meson pkgs.ninja pkgs.python3
      pkgs.clang-tools pkgs.cmake-purifier.cmake-purifier
    ];
    buildInputs = [ pkgs.openssl ];
  }'
cmake-purifier lock -DCPR_BUILD_TESTS=ON
cmake-purifier prefetch
cmake -B build -C .cmake-purifier/initial-cache.txt
cmake --build build
ctest --test-dir build
```

Then build it with Nix from the same directory, with the same inputs:

```zsh
nix build --impure --expr 'let
  purifier = builtins.getFlake "github:nix-purifiers/cmake-purifier";
  pkgs = import purifier.inputs.nixpkgs {
    system = builtins.currentSystem;
    overlays = [ purifier.overlays.default ];
  };
in
(pkgs.cmake-purifier.buildCMakeProject {
  src = ./.;
  nativeBuildInputs = [
    pkgs.perl
    pkgs.pkg-config
    pkgs.meson
    pkgs.ninja
    pkgs.python3
  ];
  buildInputs = [ pkgs.openssl ];
}).packages.cpr'
```

cpr's tests need no network: they talk to a server that the tests start
on the machine itself. Its test suites each use the same port, so a
build that runs them sets `enableParallelChecking = false;` beside `src`.

## Native projections

Installed `SHARED_LIBRARY` targets expose `projections.native`,
`projections.python-ffi`, and `projections.java-ffi` on the builder result
and its package. Targets and paths come from native lock metadata. Static-only
projects have no FFI projections. Unsupported or ambiguous shared artifacts
fail when the projection is requested.

The catalog records producer identity, target system, library paths, headers
and pkg-config directories. Add the `python-ffi` view to `PYTHONPATH`, use
`purifier_native.load("target-name")`, and set ctypes signatures for its C API.
Java can load catalog paths through FFM or use the `java-ffi/java.args` library
path with existing JNI bindings. C++ requires compatible bindings; JNI is not
generated. Libraries retain their Nix runtime closure. The integration check
exercises ctypes, Java 21 FFM with preview enabled, and ordinary C/pkg-config,
including zlib's version and its actual loaded library path through `dladdr`.
Other systems are not implied by this local proof.

## Installed resources and schema bundles

Select installed public artifacts using `resourceRoots`, mapping public paths
to paths relative to the installation prefix. For example:

```nix
resourceRoots."." = "share/schemas";
resourceSchema = { format = "thrift"; entrypoints = [ "main.thrift" ]; };
```

The build result exposes `projections.resources`, `web`, and `java-resources`
alongside its existing native-library projections. The full installed package
exposes the same views. Use `.directory` as a compiler include root,
`.documentRoot` for static serving, and `.classPath` for Java resources at their
native paths. `resourceDependencies` can contribute other resource bundles;
collisions fail. Empty/default selections produce no resource projection.

Optional `resourceSchema` records native format and entrypoints. Select the
complete import/include tree; the adapter does not parse schemas or manufacture
language bindings. Existing project downloads and compiler/runtime choices stay
in their native inputs. A Thrift fixture installs a schema with a separate
included schema, compiles the projected tree with ordinary Thrift, round-trips a
message with its pinned Python runtime, and checks every selected resource over
HTTP and Java. Private installed siblings are excluded. Other formats may use
this resource mechanism but need their own native compiler/runtime validation.

## Credits

The purifier idea was inspired by nixcloud's
[cargo (libnix)](https://github.com/nixcloud/cargo).

### Historical CMake

An explicitly selected `legacy-external-v1` profile has executed CMake
2.8.12.2 and 3.0.2 on x86_64 Linux. These are measured points, not a version
range. The default profile and format-3 locks keep the modern
FetchContent behavior. The historical profile records actual HTTP download
URLs and body hashes through the existing proxy, including downloads made
by nested `ExternalProject` builds. Native CMake performs its own
`URL_HASH` checks, extraction, dependency ordering, build, CTest and install.
It records the installed files from the native install manifest.

Supply the SDK as a derivation in the consumer's Nix source, with its source
archive identity, and select the same scope for the command and builder:

```nix
legacy = pkgs.cmake-purifier.overrideScope (_: _: {
  nativeProfile = "legacy-external-v1";
  cmake = cmake28;
  legacyProjectName = "my_project"; # The root project's exact native name.
  legacySdkAdapter = {
    version = 1;
    package = cmake28;
    moduleRoot = "share/cmake-2.8"; # Relative to this selected SDK.
    source = {
      url = "https://cmake.org/files/v2.8/cmake-2.8.12.2.tar.gz";
      sha256 = "8c6574e9afabcb9fc66f463bb1f2f051958d86c85c37fccf067eb1a44a120e5e";
    };
  };
});
# Use legacy.cmake-purifier in the development environment, and:
project = legacy.buildCMakeProject { src = ./.; };
```

The SDK must contain its real executable and module tree; a launcher that
runs another package's executable fails the startup identity check. The
command checks the native executable through `/proc`, its module root,
full version and root project. The adapter owns a safe relative module path
(`share/cmake-3.0` for the 3.0.2 fixture). Locks record that live scope's identity and never
reconstruct an SDK from a serialized path. Changing SDK scope requires a
new capture into a new `--lockfile`; an existing lock never silently changes
its SDK.

`lock -S <source>` runs the full native lifecycle. Configure definitions use
`-Dname=value`; their argument values are preserved. The measured SDKs cannot
persist newline definitions in their caches, so the profile rejects those
definitions.
Definitions replacing the observation or install context are also rejected.
`lock` keeps a previous lock intact on failure or changed bytes at a locked
URL; `update` explicitly accepts changed downloads after the native build
and hash checks pass. There is no named-dependency update selector.

`prefetch` fetches the observed archives through Nix. With the origin stopped,
use `replay -S <source> -- <command>` around the native configure/build/test
loop. Replay requires the prefetched tree to match the current lock.
`buildCMakeProject` uses the same selected SDK and locked archives in the Nix
sandbox, checks the install manifest, and provides an installed-tree release
archive. The profile requires a working native install target; it does not
provide `--no-build`, publishing, resource projections or extra configure
flags on the builder.

Historical locks have a separate closed format 4. They explicitly set
`dependencyMetadataAvailable = false` and `targetMetadataAvailable = false`:
observed downloads are an acquisition closure, not a named dependency
model. There is no File API target metadata; target/native projections fail
with an unavailable-metadata error. Installed file paths remain available.
No original publication-byte parity, arbitrary code confinement, general
proxy-bypass detection, additional SDK points, historical Darwin or a version range is
claimed. HTTPS also depends on the selected old SDK's native TLS support;
the repeatable legacy fixture exercises HTTP.

The consumer SDK recipe and repeatable original-source fixture are in
`tests/legacy-external`. They cover nested downloads, deterministic and
relocated relock, source preservation, native SDK origins at three levels,
installed consumers, cold replay, pure builds and failure controls.

### Generated FlatBuffers C++ packages

An installed FlatBuffers include tree can also produce a ready C++ package:

```nix
resourceRoots."." = "share/schemas";
resourceSchema = { format = "flatbuffers"; entrypoints = [ "main.fbs" ]; };
flatbuffersPackage = { name = "my_schemas"; version = "1.0.0"; };
```

The result exposes `packages.flatbuffers-bindings` and
`projections.flatbuffers-cpp`. CMake consumers use
`find_package(my_schemas 1.0 CONFIG REQUIRED)` and link `my_schemas::bindings`;
pkg-config consumers use `my_schemas`. Native `flatc` discovers the transitive
schema dependencies and generates headers with their include paths preserved.
The package propagates the same FlatBuffers SDK used for generation. Its
`flatbuffers-products.json` records compiler commands, native dependency rules,
and schema/header hashes. Resource dependencies join the selected schema tree
before generation. The original installed package keeps the same derivation
with or without `flatbuffersPackage`. The legacy profile rejects this option.

### Generated Cap’n Proto C++ packages

Select an installed schema tree and opt into its generated C++ package:

```nix
resourceRoots."." = "share/schemas";
resourceSchema = { format = "capnproto"; entrypoints = [ "main.capnp" ]; };
capnprotoPackage = { name = "my_capnp"; version = "1.0.0"; };
```

Use `packages.capnproto-bindings` or `projections.capnproto-cpp` as a build
input. CMake consumers find `my_capnp` and link `my_capnp::bindings`;
pkg-config consumers use `my_capnp`. Both carry the selected native SDK’s
requirements. The package contains generated headers, a shared C++ library,
and generated sources and provenance under `share/my_capnp`.

The native compiler’s `CodeGeneratorRequest` supplies the transitive file IDs,
imports, and SDK version. Captured imported schemas become part of the package;
SDK schemas reuse the SDK implementation, with different shadow copies
rejected. Schema, generated-source, SDK-schema, and installed-library hashes
are retained. The original installed package keeps its derivation identity
with or without the opt-in. The legacy profile rejects this option.

### Thrift C++ schema packages

Select `resourceRoots` and `resourceSchema = { format = "thrift"; entrypoints = [ "main.thrift" ]; };`, then set `thriftPackage = { name = "schema_package"; version = "1.0.0"; };` to expose `packages.thrift-bindings` and `projections.thrift-cpp`.

The native Thrift compiler generates C++ types and RPC client/processor classes from the captured include tree. Its verbose scan, parse and generation records must agree and identify captured inputs. Inputs outside that tree and duplicate program basenames are rejected. Generated code is packaged as a shared library with CMake and pkg-config metadata, tied to the selected Thrift SDK. CMake probes the generated implementation against that SDK to select and propagate a working C++ standard. Source hashes, native models, compiler input records, generated source and installed library hashes accompany the package.

This projection packages the captured schema closure together. It does not acquire schema dependencies or infer separate package ownership from Thrift includes.

### Thrift C/GLib libraries and foreign calls

Set `thriftCGLibPackage = { name = "example_schemas"; version = "1.0.0"; };` with selected Thrift resources. `packages.thrift-c-glib-bindings` and `projections.thrift-c-glib` provide a shared C library, unchanged native generated headers and sources, CMake targets, pkg-config metadata and source/runtime provenance. Native program basenames and generated filenames must be unambiguous. Compiler input traces and native JSON models establish the included schema graph.

The default runtime builds C/GLib from the selected Thrift SDK source. It configures the SDK's original pkg-config template, which upstream CMake omits, and retains its license and notice. An explicit `thriftCGLibRuntimeBuilder` callback receives that source and SDK version and can supply a native runtime producer. Its `thrift_c_glib.pc` prefix/version, installed headers and native configuration version must match the selected SDK. The callback owns runtime construction; it does not replace the selected compiler.

Python ctypes/CFFI and Java FFM can load the shared library directly and use the generated `get_type` functions with public GObject constructors/properties and Thrift transport/protocol APIs. Follow native GObject reference ownership and process-wide type naming. The consumer examples under `tests/thrift-c-glib` exercise those APIs without private struct offsets, including exact C++ wire compatibility across two field-ID revisions and qualified types. Native C and CMake/pkg-config consumers also exercise generated clients/processors and inherited RPC methods.

For compiler outputs whose service-specific `dispatch_call` is not installed in `ThriftDispatchProcessor`'s inherited virtual slot, the package supplies `purifier_thrift_c_glib_processor.h`. Include the actual native service header and define a GObject subclass with the generated names:

```c
#include <answer_service.h>
#include <purifier_thrift_c_glib_processor.h>
PURIFIER_THRIFT_DEFINE_PROCESSOR(ReadyProcessor, ready_processor,
                               AnswerServiceProcessor,
                               answer_service_processor_get_type)
/* Instantiate ready_processor_get_type() with the native "handler" property. */
```

The helper forwards to the original generated dispatch callback through public class declarations. It changes no generated bytes or wire handling. The selected 0.24.0 SDK is tested; other generated class layouts require their own compatibility proof. Tests retain the unadapted root processor's actual invalid-method response, then exercise adapted root and inherited services successfully. The artifact is a native library; it does not invent Python or Java schema packages.

### Thrift Python schema packages

With selected Thrift `resourceRoots` and `resourceSchema`, set `thriftPythonPackage = { name = "example-schemas"; version = "1.0.0"; };`. `packages.thrift-python-bindings.projections.python` and the project's `projections.python` expose an ordinary Python wheelhouse.

The native compiler supplies the schema graph, Python packages and RPC classes. Each program is generated separately so conflicting output modules are rejected before a recursive generator can overwrite them. Native scan and parse records must identify captured files; outside inputs, changed hashes and a generated package shadowing `thrift` are rejected. Namespaces follow the selected IDL.

The runtime is built by the selected compiler release's own Python PEP 517 backend, including its native optional-extension policy. Native wheel metadata must match the actual compiler version. The existing Python projector gives the runtime an immutable identity and pins generated-wheel requirements to it. The adapter retains captured schema, native graph, generated source, runtime source and native extension hashes. It does not substitute a separately versioned Python runtime or infer independent schema-package ownership from includes.

### FlatBuffers Python schema packages

With selected FlatBuffers `resourceRoots` and `resourceSchema`, set `flatbuffersPythonPackage = { name = "example-schemas"; version = "1.0.0"; };`. `packages.flatbuffers-python-bindings.projections.python` and the project's `projections.python` expose a wheelhouse for ordinary Python installers.

Native binary-schema reflection records the complete schema graph with absolute input paths. The selected SDK's own reflection schema decodes that metadata; captured file hashes and include membership are checked before native Python generation. Each schema uses the normal native package generator, preserving imports and qualified names such as `a.Value` and `b.Value`. Conflicting output files and packages shadowing the runtime are rejected. Generated Python source is retained byte-for-byte in the wheel.

The runtime wheel comes from the selected FlatBuffers compiler release's own Python backend. Native wheel metadata must match the actual compiler version. The existing Python projector retains and pins this runtime through a typed provider. The adapter keeps the native reflection data, generated and runtime source hashes, and raw wheel hashes. NumPy remains the native runtime's optional consumer dependency. One schema resource selection exposes one Python distribution; independent schema-package ownership is not inferred from includes.

### FlatBuffers Java schema packages

Select FlatBuffers resources and set `flatbuffersJavaPackage = { groupId = "org.example.schemas"; artifactId = "answer"; version = "1.0.0"; };`. Also supply `flatbuffersJavaRuntimeBuilder = args: pkgs.maven.buildMavenPackage (args // { mvnHash = /* captured native SDK build dependencies */; });`.

The callback builds the selected compiler release's own Java runtime with its native Maven bundle backend. The adapter supplies that SDK source and configures the backend's reproducible-build instructions; it retains both the original SDK POM and the configured native publication. It preserves the native JAR and sources JAR bytes. The native runtime POM version must match the actual `flatc` version. There is no SDK version table or replacement dependency resolver.

The native binary-schema reflection graph binds code generation to captured input files. Normal per-schema Java generation retains namespaces and rejects conflicting outputs or SDK type shadows. Native `javac` targets the selected runtime's base class-file level, and native Maven model APIs write the declared library publication. `packages.flatbuffers-java-bindings.projections.maven` and the project's `projections.maven` expose the resulting repository, with the SDK runtime supplied as a typed dependency and pinned to its immutable identity. The original CMake producer is unchanged by selection of this projection.

### Thrift JavaScript and TypeScript schema packages

Select Thrift resources and set `thriftJavaScriptPackage = { name = "@example/schemas"; version = "1.0.0"; entrypoints = { schema = "main_types"; service = "AnswerService"; }; };`. Each entrypoint names an actual generated JavaScript module, without its extension. `packages.thrift-javascript-bindings.projections.npm` and the project's `projections.npm` expose the package and its matched SDK runtime as a native npm repository. The package supplies CommonJS and ESM entrypoints and the compiler's native declaration files. Select one schema npm product per project-level npm view.

Supply `thriftJavaScriptRuntimeBuilder` as a callback to the released npm purifier's `buildNpmProject`, using its overlay scope so implementation and SDK configuration remain intact. It receives the selected Thrift SDK source and builds the full SDK root manifest and native package lock, with no additional build or upstream test scripts. An evaluation-ready copy of that exact source tree can be supplied by the callback using its declared source URL and NAR hash. Native compiler version, original runtime manifest and captured runtime publication must agree. Native npm installs the supplied archive closure and the shared native capturer records the complete dependency graph. The adapter does not resolve imports to package names or versions.

`thriftJavaScriptDependencies` accepts additional native npm producers. For example, an explicitly captured `@types/thrift` package supplies the selected SDK's missing Node runtime declarations for strict TypeScript consumers. Without such a declaration provider, the generated schema declarations retain the SDK's ordinary TypeScript behavior; strict mode reports its actual missing-declaration diagnostic. No replacement SDK declarations are invented. The consumer checks exercise strict compilation with a real provider and reject incorrect field types.

Every generated `.js` and `.d.ts` byte remains unchanged. Only package entrypoint wiring is adapter owned. Native JSON and verbose compiler output bind source ownership and includes; hashes and containment are checked, and ambiguous program basenames and colliding service output files fail. Tests use ordinary offline npm consumers, both module systems, native TypeScript, C++ binary wire compatibility and real generated RPC through the SDK's Unix-socket client and server. Browser output is optional, as described below.

Set `thriftJavaScriptBrowserBuilder` to the released npm constructor callback to additionally capture the selected SDK’s `lib/js` manifest and lock. Native esbuild bundles the generated modules with the SDK’s declared browser runtime and its native Browserify polyfills. The npm `./browser` export supplies the ES module bundle and declaration entrypoint. Bundle metadata retains every actual input and its hash. Browser runtime declarations expose the transport and protocol constructors covered by the supplied native type provider; browser-specific connection methods remain JavaScript APIs until a matching declaration provider is supplied. Strict TypeScript with browser bundler resolution is supported; the unchanged upstream declarations produce TS1479 under NodeNext because they import the ESM `uuid` package from CommonJS declaration files.

The browser product exposes `projections.web.documentRoot` for HTTP serving and `projections.java-resources.classPath` for classloader resources. Set `thriftJavaScriptWebjar = { artifactId = "example-schemas"; version = "1.0.0"; };` to publish the bundle as a WebJar in the project’s Maven and Ivy repositories. This requires the browser builder. Consumer checks serve the bundle over HTTP to Chromium, compare native C++ wire bytes, and load the same bytes through Java classloaders and offline Gradle Maven/Ivy resolution.

### Thrift documentation packages

Set `thriftDocumentation = { formats = [ "html" "markdown" "gv" "mmd" ]; };` alongside selected Thrift resource roots and schema entrypoints. The default formats are HTML and Markdown. `packages.thrift-documentation` retains native documentation, JSON models, compiler input records and hashes. Its `projections.web.documentRoot` and `projections.java-resources.classPath` expose the complete assets. Paths retain the format and entrypoint program name, for example `html/main/index.html`, with included modules and the native stylesheet beside it. Separate entrypoints keep their native indexes in separate directories.

An optional `thriftDocumentation.webjar = { artifactId = "schema-docs"; version = "1.0.0"; };` publishes the assets through Maven and Ivy, including the project's combined JVM views. The project's `projections.thrift-documentation` names this product explicitly so documentation does not replace another product's web root. Native Graphviz and Mermaid outputs remain source diagrams; they are not pre-rendered HTML. These packages document the captured schema closure and do not acquire external schema packages.

### Thrift Go schema modules

With selected Thrift schema resources, set `thriftGoPackage.modulePath = "example.org/schemas";` and supply a native Go purifier CLI as `thriftGoProjector`. `packages.thrift-go-bindings.projections.go` and the project's `projections.go` expose a native Go module proxy. The selected IDL's Go namespaces determine importable package names; no generated import statements are rewritten.

The existing Go projector first packages the exact compiler SDK's root Go module. The adapter reads that native catalog identity and the SDK's native `go.mod`, then uses native Go manifest edits to bind generated modules to that runtime. No SDK release tag is invented for an otherwise unversioned source module. The native Thrift graph and compiler scan/parse paths must identify captured inputs; programs are generated separately and conflicting output bytes or ambiguous source names are rejected. Ordinary Go compilation validates the resulting namespaces and types. Schema dependencies in the selected resource closure are packaged together, with no separate schema-module ownership inference.

### Thrift Rust schema crates

Select Thrift resources and set `thriftRustPackage = { name = "example_schemas"; };`. Supply `thriftRustRuntimeLock` with a native Cargo lock captured from the selected SDK's `lib/rs` directory, `thriftRustVendorBuilder` with a captured `pkgs.rustPlatform.fetchCargoVendor` callback, and `thriftRustProjector` with the Cargo purifier's native projection constructor. `packages.thrift-rust-bindings.projections.cargo` and the project's `projections.cargo` expose the generated crate and matched SDK runtime in a local registry for ordinary offline Cargo consumers. Select one schema Rust product per project-level Cargo view.

Native Thrift JSON and verbose compiler output establish the captured program/include graph; every captured source hash is checked. Each native program is generated separately, preserving every generated Rust source byte. The adapter supplies only the crate root's module declarations, using the compiler's program names. Ambiguous program basenames and output collisions fail. Native Cargo creates the crate manifest and dependency lock using the runtime's actual manifest and projected coordinate. One captured resource closure produces one crate; includes do not imply independently acquired schema crates.

The selected Thrift 0.24 compiler warns that its Rust target is deprecated because it lacks active maintainers. Raw native compiler logs retain this warning. This product binds the explicitly selected compiler and matching runtime; it makes no future SDK or minimum Rust version guarantee. Native generated types and RPC are tested through an ordinary Cargo consumer, including C++ wire compatibility and source/archive origin checks.

### FlatBuffers Rust schema crates

Select FlatBuffers resources and set `flatbuffersRustPackage = { name = "example_schemas"; };`. Supply `flatbuffersRustRuntimeLock` with a Cargo lock generated from the selected SDK's `rust/flatbuffers` directory, `flatbuffersRustVendorBuilder = args: pkgs.rustPlatform.fetchCargoVendor (args // { hash = /* captured native vendor hash */; });`, and `flatbuffersRustProjector` with the Cargo purifier's native projection constructor. `packages.flatbuffers-rust-bindings.projections.cargo` and the project's `projections.cargo` expose a local registry for ordinary offline Cargo consumers.

The runtime comes from the selected compiler's own SDK source. Native Cargo generates manifests, resolves the captured runtime lock and packages both crates; published dependency versions come from the Cargo projector's catalog. Native BFBS reflection verifies the complete captured schema input graph and hashes. The SDK's type-per-file Rust mode generates each selected root independently. Native type files remain unchanged; the adapter supplies namespace module wiring from their paths and retains the original native root modules in its receipt. Identical shared outputs merge; conflicting native outputs fail. This supports multiple independent roots and qualified types with the same short name. One captured resource closure produces one crate; separate external schema crate ownership is not inferred from includes.

### FlatBuffers Go schema modules

Select FlatBuffers resources and set `flatbuffersGoPackage = { modulePath = "example.org/schemas"; };`, `flatbuffersGoRuntimeModulePath = "github.com/google/flatbuffers/go";`, and `flatbuffersGoProjector` to the released Go purifier CLI. `packages.flatbuffers-go-bindings.projections.go` and the project's `projections.go` expose a standard offline module proxy.

The selected SDK supplies the runtime's exact Go sources. Since this SDK source has no Go module manifest, its module identity is explicit: native `go mod init` creates a manifest using the selected Go toolchain. The existing Go projector publishes this source module, and its actual catalog coordinate is required by the generated module. This coordinate is not presented as an upstream tagged release or a minimum Go compatibility claim. Native flatc uses its supported runtime-import and module-prefix options; generated source bytes are preserved. Native BFBS reflection records and verifies the captured include graph. Each selected schema root generates separately; identical shared files merge and conflicting outputs fail. One captured resource closure produces one Go module; separate schema module ownership and gRPC service dependencies are not inferred.

### FlatBuffers TypeScript, JavaScript and browser packages

Select FlatBuffers resources and set `flatbuffersTypeScriptPackage = { name = "example-schemas"; version = "1.0.0"; entrypoints = { "." = "main.fbs"; "./extra" = "other.fbs"; }; };`. The entrypoint map explicitly names each captured root's npm export. Supply `flatbuffersTypeScriptVendorBuilder = args: pkgs.fetchPnpmDeps (args // { hash = /* captured native SDK pnpm dependencies */; });`.

`packages.flatbuffers-typescript-bindings.projections.npm` and the project's `projections.npm` expose a native npm package with CommonJS, ES modules, declarations and generated TypeScript. The selected SDK's own pnpm lock and build script build its JavaScript runtime and compiler tools. Native npm packages that runtime; its typed provider supplies the exact published dependency version. Native TypeScript compiles unchanged flatc outputs, retaining source/declaration hashes and the actual compiler input list. Each root's complete native tree is isolated, preserving namespace barrels even when separate roots share a namespace. One captured resource closure produces one npm distribution; external schema package ownership is not inferred.

The package's `projections.web.documentRoot` serves native esbuild ES module bundles named by the retained `flatbuffers-typescript.json` entrypoint map, plus `runtime.mjs`. Native bundler input graphs and hashes identify every generated/runtime source. `projections.java-resources.classPath` contains the same browser bytes as Java resources. Set `flatbuffersTypeScriptWebjar = { artifactId = "example-schemas"; version = "1.0.0"; };` to publish Maven and Ivy WebJars. Project-level JVM views compose selected Java schema libraries and browser WebJars through the existing typed JVM projector; the schema resource view remains separate from browser resources. These outputs are library assets; they do not deploy a website or implement an application.

### Thrift Java schema and RPC packages

Select Thrift resources and set `thriftJavaPackage = { groupId = "org.example.schemas"; artifactId = "answer"; version = "1.0.0"; };`. Supply `thriftJavaRuntimeLock`, the native Gradle purifier lock of the selected SDK's `lib/java` build; `thriftJavaRuntimeWrapper`, companion wrapper files generated by native Gradle; and `thriftJavaRuntimeBuilder`, the released Gradle purifier's native project constructor. The package's `projections.maven` and `projections.ivy`, and the project's combined JVM views, publish the generated types and RPC service with the SDK runtime and its native dependency graph.

The adapter retains the full SDK tree and builds from `lib/java`, preserving its references to the SDK license, notice and test schemas. It adds only the native wrapper companion. The captured native Gradle project supplies the runtime's publication coordinates, POM, binaries, source archives and resolved runtime dependencies. The shared JVM projector supplies their exact immutable consumer versions. SDK acquisition can exclude upstream checks; the projection's own wire and generated RPC consumers are validated separately. The native source build and its runtime dependencies remain selected SDK inputs; this does not change impure compiler adoption.

Native Thrift verbose input traces and JSON models establish the complete captured include graph. Each native program generates independently with Jakarta and undated generated annotations; original generated source bytes are preserved and conflicting Java outputs fail. Native Gradle compiles the library and publishes its POM, module metadata and source archive. Its compile target comes from the actual SDK `TBase.class`; its compile classpath includes the SDK's resolved runtime configuration, without mapping Java imports to guessed artifact names. One captured schema resource closure produces one JVM publication; separate external schema package ownership and a blanket JVM compatibility range are not inferred.

For these Maven-native Java outputs, the Ivy view is produced by the selected Gradle SDK's Apache Ivy POM parser and descriptor writer. That native converter resolves parents, scopes and available source/Javadoc classifiers from the completed local Maven view, preserves its published coordinates and artifact bytes, and permits no HTTP input. It fixes only the generated descriptor's publication date to the standard 1980 epoch. This supplies a real Ivy repository; requesting an Ivy format from the shared JVM projector alone preserves existing Ivy publications and does not convert Maven descriptors.

Native Thrift Ruby packages can be selected with
`thriftRubyPackage = { name = "example-types"; version = "1.0.0"; };`
and `thriftRubyDependencies = [ loggerProject ];`, alongside the captured
Thrift resource roots and entrypoints. Dependency projects carry their
`projections.rubygems` repositories; supply the runtime dependencies declared
by the selected SDK's native gemspec. Missing dependencies fail through the
native offline installer.

`packages.thrift-ruby-bindings` is the native schema gem, and
`projections.rubygems` is its composed repository. `sdkRuntime` exposes the
matching native SDK gem and its repository. Generation uses the compiler's
`rb:namespaced` layout, so Ruby `require` paths follow the declared native
namespaces. Compiler-generated Ruby bytes are preserved. Native Ruby parsing
checks class and constant ownership across active programs, and packaging
verifies the gem's source bytes against the compiler output. The caller's
Ruby and Thrift packages remain overridable through the package scope.

Native Thrift Dart packages can be selected with
`thriftDartPackage = { roots = [ "main" "value" ]; };` alongside captured
Thrift resources. List the package roots emitted for every active program,
including imported programs. `packages.thrift-dart-bindings` retains the
compiler's complete native package trees and manifests; names and versions
come from those manifests. Native Dart namespaces determine the package roots.

Pass `.projections.pub.pathSources` to the released Pub purifier's
`buildPubProject` constructor when building an ordinary Dart consumer. The
declarations retain the generated source producer and the original matching
Thrift SDK source package. Native Pub resolves the SDK's complete dependency
constraints against the consumer's captured hosted downloads. Generated Dart
and SDK method bytes stay unchanged. Per-program generation rejects output
collisions, SDK package shadowing and an incomplete declared package graph.

Native Thrift Erlang applications can be selected with
`thriftErlangPackage = { name = "example_types"; version = "1.0.0"; };`
alongside captured Thrift resources. `packages.thrift-erlang-bindings` contains
compiled OTP modules, native record headers, and an application descriptor;
its `sdkRuntime` contains the matching selected Thrift runtime application.
The `.projections.otp.applicationRoot` view composes the native compiled
schema and runtime applications for `ERL_LIBS`. The native Erlang compiler supplies
module metadata, and generated source bytes remain unchanged. The selected
`beamPackages` and `thrift` packages remain overridable through the package scope.

## Native Thrift OCaml packages

Select `thriftOCamlPackage = { oasis = ./_oasis; };` with captured Thrift
resources. Supply an original authored Oasis library definition covering all
native generated modules and depending on the native `thrift` findlib package.
The manifest bytes, compiler module names and generated method bytes are kept.

`packages.thrift-ocaml-bindings` installs native findlib metadata, interfaces,
bytecode and native archives through Oasis. Its `projections.ocaml` exposes
`findlibPath`, `runtimeFindlibPath` and the original compiler `scope`. Ordinary
consumers can add those paths to `OCAMLPATH` and use `ocamlfind ocamlc` or
`ocamlfind ocamlopt` with the native package name from their Oasis definition.

The default scope is the existing original Nix
`ocaml-ng.ocamlPackages_4_14_unsafe_string`. This real compiler configuration is
needed by the original SDK's legacy string APIs; modern OCaml 5.x support is not
claimed. An explicitly supplied compatible original `scope` must contain its
matching `ocaml`, `findlib`, `ocamlbuild` and `ocaml_oasis` tools. The SDK is built
from the selected Thrift compiler's complete original source and authored Oasis
metadata. No SDK methods, metadata versions or generated exports are patched.

Native findlib queries verify package/runtime resolution and archives. Native
interface CRCs and compiler typed-source digests join installed modules to the
original SDK, selected compiler and unchanged generated source. The library must
include every generated implementation/interface; SDK/standard-module shadowing,
foreign interface ownership and per-program output collisions are rejected.
Native-code and bytecode binary/RPC consumers cover two field revisions. Cross
compilation and other OCaml compiler configurations need their own verification.

Native Thrift PHP packages can be selected with
`thriftPhpPackage = { name = "example/types"; version = "1.0.0"; };`
alongside captured Thrift resources. `packages.thrift-php-bindings` is the
native installed Composer project and `.projections.composer` is its artifact
repository, including the selected SDK and its transitive packages.

Pass `thriftPhpRuntimeBuilder = { thrift, php, composer }: ...;` to build the
complete original SDK Composer root from its native lock. The callback returns
`{ producer; source; installedRoot; }`: the original Nix producer with a
`projections.composer` repository, its original SDK source root, and the native
Composer installation inside that producer. The adapter verifies the SDK's
source manifest, all declared autoload files and the full locked installation.
`thriftPhpRuntime` can select the original PHP package, including its extensions;
its Composer is used for generation and installation too.

The native compiler supplies each program's PHP files. Native Composer class
metadata rejects collisions between programs and with the actual SDK autoload
roots. Generated method and wire bytes remain unchanged. The generated package
is installed against the SDK's artifact repository using the released Composer
purifier's native root capture; generated catalogs and SDK metadata are read
inside builders.

## Native Thrift Lua packages

Request `thriftLuaPackage = { };` alongside captured Thrift resources:

```nix
project = pkgs.cmake-purifier.buildCMakeProject {
  src = ./.;
  pname = "example-schemas";
  version = "1.0.0";
  resourceRoots."." = "share/schemas";
  resourceSchema = { format = "thrift"; entrypoints = [ "main.thrift" ]; };
  thriftLuaPackage = { lua = pkgs.lua5_4; };
};
```

`project.packages.thrift-lua-bindings` contains unchanged native generated Lua
modules. The original Thrift SDK is built from the selected compiler's full source
through its own Autotools recipes, including all four native C libraries. Its
original Lua source files and C modules are installed using the selected Lua 5.4
SDK's standard layout and native `toLuaModule` constructor.

An ordinary Nix Lua consumer can use
`pkgs.lua5_4.withPackages (_: [ project.packages.thrift-lua-bindings ])` and call
`require()` with the native compiler's module names. The package's
`projections.lua` also exposes `runtime`, `modulePath`, `moduleCatalog` and `abi`.
A native dotted namespace such as `proof.main` keeps its module identity
`proof.main_ttypes`; its unchanged generated file is installed as
`proof/main_ttypes.lua` for Lua's standard module searcher. Native generated
classes remain global, as defined by the original backend. Included type modules
can be loaded explicitly before client use; no replacement exports are added.

The builder records every original SDK source file, native library, compiler
source dependency and loaded module. It checks generated files against their
isolated native compiler outputs and rejects output collisions or changes to
original SDK/builtin/earlier generated bindings. The selected interpreter must be
an original unwrapped Lua 5.4 package. No LuaRocks metadata is manufactured.
Binary protocol and generated client/processor RPC consumers are covered; other
protocol behavior and cross compilation are not claimed.
