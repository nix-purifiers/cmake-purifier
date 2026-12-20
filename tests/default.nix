# SPDX-License-Identifier: MIT
#
# The flake's checks. Every one builds in the sandbox; the only network
# access is the fixed-output fetches of locked downloads.
#
# The `conformance-*` checks are the ones the purifier contract names.
# `conformance-relock`, `conformance-rebuild` and `conformance-offline`
# need Nix or the network outside the sandbox, so they are jobs of the CI
# workflow (.github/workflows/check.yml) instead.
{
  pkgs,
  goProjector,
  cargoProjector,
  npmProjector,
  gradleProjector,
  pubProjectorSource,
  composerPurifierSource,
  haxelibPurifierSource,
  # The shared library's functions.
  purifier,
  # buildCMakeProject of the flake's package overlay, and
  # lib.cmake-purifier.readLock.
  buildCMakeProject,
  readLock,
  # replayHook of the flake's package overlay.
  replayHook,
  cmake-purifier,
  # The command with pip-purifier's PyPI handler in its scope.
  pypiLockCommand,
}:
let
  inherit (pkgs) lib;

  # A configure that installs a package with pip, which pip builds with
  # setuptools from PyPI, from the lockfile that pip-purifier's PyPI
  # handler wrote the index page of. The build replays the page and the
  # wheel, with no handler.
  pipConfigure =
    (buildCMakeProject {
      src = ./fixtures/pip-configure;
      nativeBuildInputs = [
        # Python 3.13 enabled strict X.509 validation by default. The replay
        # proxy's generated leaf certificates lack Authority Key Identifier.
        (if pkgs.stdenv.buildPlatform.isDarwin then pkgs.python312 else pkgs.python3)
      ];
      postPatch = lib.optionalString pkgs.stdenv.buildPlatform.isDarwin ''
        # Run after mitm-cache creates its CA. The Darwin sandbox cannot
        # access the system certificate store used by pip's truststore.
        configurePipReplayCA() {
          if [ ! -s "$MITM_CACHE_CA" ]; then
            echo "pip-configure: missing mitm-cache replay CA" >&2
            return 1
          fi
          export PIP_USE_DEPRECATED=legacy-certs
          export PIP_CERT="$MITM_CACHE_CA"
        }
        preConfigureHooks+=(configurePipReplayCA)
      '';
    }).packages.purifier-pip-configure;

  # The fixture builds the way a consumer's package does: through the
  # buildCMakeProject of the package overlay.
  basic = buildCMakeProject {
    src = ./fixtures/basic;
  };
  basicPackage = basic.packages.purifier-basic;

  bundlePrefix = buildCMakeProject {
    src = ./fixtures/bundle-prefix;
    # This producer defines absolute build-local destinations. Capture
    # normalizes their metadata; the producer still owns Nix relocation.
    postInstall = ''
      mkdir -p "$out"
      cp -a bundle/. "$out/"
    '';
  };

  # Downloads outside FetchContent_MakeAvailable(): file(DOWNLOAD) at
  # configure and build time, CPM.cmake, and ExternalProject_Add() with a
  # URL and with git.
  extras =
    (buildCMakeProject {
      src = ./fixtures/extras;
    }).packages.purifier-extras;

  # Checkouts from Subversion, Mercurial, git with submodules and CVS, of
  # repositories the checks build themselves. CVS has a fixture of its
  # own, which only x86_64-linux builds.
  vcsRepos = import ./vcs-repos.nix { inherit pkgs; };
  vcs =
    (buildCMakeProject {
      src = ./fixtures/vcs;
      inherit (vcsRepos) fetchers;
    }).packages.purifier-vcs;
  cvs =
    (buildCMakeProject {
      src = ./fixtures/cvs;
      inherit (vcsRepos) fetchers;
    }).packages.purifier-cvs;

  # The basic fixture's lockfile, and a lockfile made from it, with the
  # contentHash that `cmake-purifier lock` would write.
  basicLockFile = ./fixtures/basic/cmake-purifier.lock.json;
  basicLock = lib.importJSON basicLockFile;
  writeLock =
    name: body:
    let
      content = removeAttrs body [ "contentHash" ];
    in
    # builtins.toFile, since the builder reads the lockfile at evaluation,
    # where a build output would be import-from-derivation.
    builtins.toFile name (
      builtins.toJSON (
        content // { contentHash = "sha256:" + builtins.hashString "sha256" (builtins.toJSON content); }
      )
    );

  # A copy of the basic fixture with a shell command applied, as a
  # derivation, so that the build rather than the evaluation reads it.
  basicWith =
    name: edit:
    pkgs.runCommand name { } ''
      cp -r ${./fixtures/basic} $out
      chmod -R u+w $out
      ${edit}
    '';

  # A build of a copy of the basic fixture that must fail with output
  # that matches <pattern>.
  buildFails =
    name:
    {
      src,
      lockFile ? basicLockFile,
      pattern,
    }:
    pkgs.runCommand name
      {
        failed =
          pkgs.testers.testBuildFailure
            (buildCMakeProject { inherit src lockFile; }).packages.purifier-basic;
      }
      ''
        grep -q -- ${lib.escapeShellArg pattern} $failed/testBuildFailure.log || {
          echo "${name}: the build failed without '${pattern}':" >&2
          cat $failed/testBuildFailure.log >&2
          exit 1
        }
        touch $out
      '';

  # Reading <lockFile> for a copy of <src> with lib-overlays/default/lock.nix must fail
  # at evaluation, with an error that matches <pattern>: the evaluation
  # fails with the lock's problems, as the shared library's checkLock
  # does. It runs inside the sandbox, on a dummy store, from copies of the
  # library and of the source, since only builtins are needed.
  evalFails =
    name:
    {
      lockFile,
      src ? null,
      edit ? "",
      pattern,
    }:
    pkgs.runCommand name { nativeBuildInputs = [ pkgs.nix ]; } ''
      export HOME=$TMPDIR NIX_STATE_DIR=$TMPDIR/state NIX_CONF_DIR=$TMPDIR
      cp -r ${../lib-overlays/default} lib
      cp ${lockFile} lock.json
      ${lib.optionalString (src != null) ''
        cp -r ${src} project
        chmod -R u+w project
        ${edit}
      ''}
      if nix-instantiate --store dummy:// --eval --strict -E \
        "let lock = import $PWD/lib/lock.nix { lockFile = $PWD/lock.json; ${
          lib.optionalString (src != null) "src = $PWD/project;"
        } }; in if lock.problems == [ ] then lock.purifier else throw (builtins.concatStringsSep \"\n\" lock.problems)" > log 2>&1; then
        echo "${name}: the evaluation succeeded" >&2
        exit 1
      fi
      grep -q -- ${lib.escapeShellArg pattern} log || {
        echo "${name}: the evaluation failed without '${pattern}':" >&2
        cat log >&2
        exit 1
      }
      touch $out
    '';

  # The command that fixes a broken lockfile, as every error names it.
  relock = "cmake-purifier lock";

  # The command fixture's lockfile, of `cmake-purifier lock -- bash
  # fetch.sh out`, and the SHA-256 of each locked file by its name.
  commandLockFile = ./fixtures/command/cmake-purifier.lock.json;
  commandHashes = lib.listToAttrs (
    map (artifact: {
      name = baseNameOf artifact.path;
      value = builtins.convertHash {
        inherit (artifact) hash;
        toHashFormat = "base16";
      };
    }) (lib.importJSON commandLockFile).artifacts
  );
in
{
  thrift-ocaml-products = import ./thrift-ocaml-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
  };
  thrift-dart-products = import ./thrift-dart-products.nix {
    inherit pkgs purifier pubProjectorSource;
    build = buildCMakeProject;
  };
  thrift-php-products = import ./thrift-php-products.nix {
    inherit pkgs purifier composerPurifierSource;
    build = buildCMakeProject;
  };
  thrift-erlang-products = import ./thrift-erlang-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
  };
  thrift-ruby-products = import ./thrift-ruby-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
    dependencies = [ (import ./thrift-ruby/dependency.nix { inherit pkgs purifier; }) ];
  };
  thrift-python-products = import ./thrift-python-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
  };
  thrift-java-products = import ./thrift-java-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
    projector = gradleProjector;
  };
  thrift-javascript-products = import ./thrift-javascript-products.nix {
    inherit pkgs purifier;
    build = buildCMakeProject;
    npmBuilder = npmProjector;
  };
  thrift-go-products = import ./thrift-go-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
    projector = goProjector;
  };
  thrift-documentation-products = import ./thrift-documentation-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
  };
  thrift-c-glib-products = import ./thrift-c-glib-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
  };
  thrift-products = import ./thrift-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
  };
  capnproto-products = import ./capnproto-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
  };
  flatbuffers-java-products = import ./flatbuffers-java-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
  };
  flatbuffers-python-products = import ./flatbuffers-python-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
  };
  flatbuffers-typescript-products = import ./flatbuffers-typescript-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
  };
  flatbuffers-go-products = import ./flatbuffers-go-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
    projector = goProjector;
  };
  thrift-rust-products = import ./thrift-rust-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
    projector = cargoProjector;
  };
  flatbuffers-rust-products = import ./flatbuffers-rust-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
    projector = cargoProjector;
  };
  flatbuffers-products = import ./flatbuffers-products.nix {
    inherit pkgs;
    build = buildCMakeProject;
  };
  resource-schema = import ./resource-schema.nix {
    inherit pkgs;
    build = buildCMakeProject;
  };
  native-ffi = import ./native-ffi.nix { inherit pkgs buildCMakeProject; };
  basic = basicPackage;

  # ctest runs the doctest suite, which includes the header that the lock
  # records as a download FetchContent does not extract.
  basic-tests = basic.tests;

  bundle-prefix =
    assert
      bundlePrefix.tests.targets.bundle-probe.files == [ "${bundlePrefix.tests}/bin/bundle-probe" ];
    pkgs.runCommand "bundle-prefix-installed-control" { } ''
      test "$(${bundlePrefix.tests}/bin/bundle-probe)" = 'bundle probe'
      test "$(cat ${bundlePrefix.tests}/share/payload.txt)" = 'bundle payload'
      find ${bundlePrefix.tests} \( -type f -o -type l \) -printf '%P\n' | sort > actual
      printf 'bin/bundle-probe\nshare/payload.txt\n' > expected
      diff -u expected actual
      cp actual $out
    '';

  # The installed program runs, with fmt and argparse from the lockfile.
  basic-runs = pkgs.runCommand "basic-runs" { } ''
    out_text=$(${basicPackage}/bin/greet --name purifier)
    [ "$out_text" = "Hello, purifier!" ] || { echo "greet printed: $out_text" >&2; exit 1; }
    touch $out
  '';

  # The package name and version come from the lockfile's project().
  basic-name = pkgs.runCommand "basic-name" { } ''
    [ ${basicPackage.pname} = purifier-basic ] && [ ${basicPackage.version} = 1.2.3 ]
    touch $out
  '';

  # The outputs come from the lockfile at evaluation time: the target
  # greet and the file it installs, with no build needed to know them.
  # fmt installs itself as part of the fixture, so its static library is
  # an output too.
  basic-outputs =
    assert basicPackage.targets.greet.type == "EXECUTABLE";
    assert basicPackage.targets.greet.files == [ "${basicPackage}/bin/greet" ];
    assert basicPackage.targets.fmt.files == [ "${basicPackage}/lib/libfmt.a" ];
    assert builtins.elem "include/fmt/format.h" (builtins.attrNames basicPackage.installed);
    pkgs.runCommand "basic-outputs" { } ''
      [ "$(${builtins.head basicPackage.targets.greet.files} --name outputs)" = "Hello, outputs!" ]
      touch $out
    '';

  # The release is the installed project as one tarball, with the program
  # in it.
  basic-release = pkgs.runCommand "basic-release" { } ''
    tarball=${basic.release}/purifier-basic-1.2.3-${pkgs.stdenv.hostPlatform.system}.tar.gz
    tar -tzf $tarball > listing
    grep -qx './bin/greet' listing
    touch $out
  '';

  # `fetches` is the lockfile's artifacts, so an SBOM tool reads the
  # downloads without the lockfile's format.
  basic-fetches =
    assert basic.fetches == basicLock.artifacts;
    assert builtins.all (entry: entry ? hash) basic.fetches;
    pkgs.runCommand "basic-fetches" { } "touch $out";

  # readLock gives the lock in memory of the contract, which the shared
  # library's checkLock accepts, with the outputs under the project's name.
  read-lock =
    let
      lock = purifier.checkLock (readLock {
        src = ./fixtures/basic;
      });
    in
    assert lock.purifier == "cmake-purifier";
    assert lock.entries == basicLock.artifacts;
    assert builtins.attrNames lock.outputs == [ "purifier-basic" ];
    assert lock.problems == [ ];
    assert (readLock { lockFile = ./fixtures/basic/cmake-purifier.lock.json; }).problems == [ ];
    pkgs.runCommand "read-lock" { } "touch $out";

  inherit extras;

  # Every installed file of extras is an output, the license the build
  # downloaded included.
  extras-outputs =
    assert extras.targets.extras.files == [ "${extras}/bin/extras" ];
    assert
      builtins.attrNames extras.installed == [
        "bin/extras"
        "share/purifier-extras/fmt-LICENSE"
      ];
    pkgs.runCommand "extras-outputs" { } ''
      grep -q 'Victor Zverovich' ${extras.installed."share/purifier-extras/fmt-LICENSE"}
      touch $out
    '';

  # The program runs with argparse and cxxopts from CPM.cmake, zlib from
  # an ExternalProject archive and expected-lite from an ExternalProject
  # checkout, and the license the build downloaded is installed.
  extras-runs = pkgs.runCommand "extras-runs" { } ''
    out_text=$(${extras}/bin/extras --count 5)
    [ "$out_text" = "count 5, zlib 1.3.1" ] || { echo "extras printed: $out_text" >&2; exit 1; }
    grep -q 'Copyright (c) 2012 - present, Victor Zverovich' ${extras}/share/purifier-extras/fmt-LICENSE
    touch $out
  '';

  # The repositories of the vcs fixture, which tests/relock-fixtures.sh
  # builds to lock the fixture against.
  vcs-repos = vcsRepos.repos;

  inherit vcs;

  # The program runs with a header from each repository: the Subversion one
  # through FetchContent, the Mercurial and CVS ones through
  # ExternalProject_Add(), and one from each submodule that a
  # GIT_SUBMODULES list keeps. The fixture itself fails to configure or to
  # build when a checkout holds a submodule its list leaves out.
  vcs-runs = pkgs.runCommand "vcs-runs" { } ''
    out_text=$(${builtins.head vcs.targets.vcs.files})
    [ "$out_text" = "svn hg sub_a sub_b" ] || { echo "vcs printed: $out_text" >&2; exit 1; }
    touch $out
  '';

  # The URL rules of the lock run (lock/urls.py), the mapping of SSH URLs
  # to HTTPS ones included.
  lock-urls = pkgs.runCommand "lock-urls" { } ''
    ${pkgs.python3}/bin/python3 -I ${../lock/test_urls.py} ${../lock}
    touch $out
  '';

  # The reading of the lock run's records (lock/records.py), on sample
  # records of each kind.
  lock-records = pkgs.runCommand "lock-records" { } ''
    ${pkgs.python3}/bin/python3 -I ${../lock/test_records.py} ${../lock}
    touch $out
  '';

  # The git shim's clones that check out by themselves and its sparse
  # checkouts leave the files that real git leaves.
  sparse-checkout = pkgs.runCommand "sparse-checkout" { nativeBuildInputs = [ pkgs.git ]; } ''
    bash ${./sparse-checkout.sh} ${../pkgs/build-cmake-project}
    touch $out
  '';

  # The command fixture's downloads, by urllib and by file(DOWNLOAD) in a
  # `cmake -P` script, replayed by replayHook around a derivation of its
  # own, which has no configure phase, so that the hook starts before the
  # build phase. Each file has the bytes the lockfile locked, and the hook
  # leaves no proxy after the install.
  command-replay = pkgs.stdenv.mkDerivation {
    name = "command-replay";
    src = ./fixtures/command;
    nativeBuildInputs = [
      (replayHook { lockFile = commandLockFile; })
      pkgs.python3
      pkgs.cmake
    ];
    __darwinAllowLocalNetworking = true;
    dontConfigure = true;
    buildPhase = ''
      runHook preBuild
      bash fetch.sh "$out"
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      runHook postInstall
    '';
    postFixup = ''
      ${lib.concatStrings (
        lib.mapAttrsToList (name: hash: ''
          [ "$(sha256sum < "$out/${name}" | cut -d' ' -f1)" = ${hash} ] ||
            { echo "command-replay: ${name} differs from the lockfile" >&2; exit 1; }
        '') commandHashes
      )}
      [ -z "''${https_proxy:-}" ] || { echo "command-replay: the proxy is still set after the install" >&2; exit 1; }
    '';
  };

  # The pip-configure fixture, built from its lockfile: the configure's pip
  # install finds the page and the wheel that the lock run's PyPI handler
  # locked, and installs demo, whose VALUE the configure writes out.
  pip-configure = pkgs.runCommand "pip-configure" { } ''
    [ "$(cat ${pipConfigure}/share/purifier-pip-configure/value.txt)" = 42 ]
    touch $out
  '';

  # What tests/relock-fixtures.sh locks the pip-configure fixture with:
  # the command with pip-purifier's PyPI handler, and the build's Python.
  pip-configure-tools = pkgs.buildEnv {
    name = "cmake-purifier-pip-configure-tools";
    paths = [
      pypiLockCommand
      pkgs.cmake
      pkgs.gnumake
      pkgs.python3
    ];
  };

  # The HTTP handlers of the lock run (lock/handlers.py), with stand-in
  # handlers.
  lock-handlers = pkgs.runCommand "lock-handlers" { } ''
    mkdir scratch
    ${pkgs.python3}/bin/python3 -I ${../lock/test_handlers.py} ${../lock} "$PWD/scratch"
    touch $out
  '';

  lock-installed = pkgs.runCommand "lock-installed" { } ''
    ${pkgs.python3}/bin/python3 -I ${../lock/test_installed.py} ${../lock}
    touch $out
  '';

  # The shell and the Nix definition hash agree on every fixture, and
  # both match the lockfile, so that neither check fails a fixture that
  # did not change.
  definition-hash =
    let
      fixtures = {
        basic = ./fixtures/basic;
        extras = ./fixtures/extras;
        vcs = ./fixtures/vcs;
        cvs = ./fixtures/cvs;
        command = ./fixtures/command;
      };
    in
    pkgs.runCommand "definition-hash" { } (
      lib.concatStrings (
        lib.mapAttrsToList (name: src: ''
          [ "$(bash ${../pkgs/build-cmake-project/definition-hash.sh} ${src})" = ${import ../lib-overlays/default/definition-hash.nix src} ] ||
            { echo "${name}: the shell and the Nix definition hash differ" >&2; exit 1; }
          [ ${import ../lib-overlays/default/definition-hash.nix src} = ${
            (lib.importJSON (src + "/cmake-purifier.lock.json")).definitionHash
          } ] ||
            { echo "${name} hashes differently from its lockfile" >&2; exit 1; }
        '') fixtures
      )
      + "touch $out\n"
    );

  # A lockfile older than the project fails: at evaluation when `src` is a
  # path, and before the configure when it is a derivation.
  conformance-stale =
    let
      edit = "echo '# an edit' >> project/lib/CMakeLists.txt";
      atEvaluation = evalFails "conformance-stale-evaluation" {
        lockFile = basicLockFile;
        src = ./fixtures/basic;
        inherit edit;
        pattern = "is older than the project: a CMakeLists.txt or \\*.cmake file changed since it was written. Run `${relock}`";
      };
      atBuild = buildFails "conformance-stale-build" {
        src = basicWith "basic-stale" "echo '# an edit' >> $out/lib/CMakeLists.txt";
        pattern = "is older than the project: a CMakeLists.txt or \\*.cmake file changed since it was written. Run `${relock}`";
      };
    in
    pkgs.runCommand "conformance-stale" { inherit atEvaluation atBuild; } "touch $out";

  # A lockfile whose hash of a download was edited fails, since its
  # content no longer matches its contentHash.
  conformance-tampered = evalFails "conformance-tampered" {
    lockFile = pkgs.writeText "tampered.json" (
      builtins.toJSON (
        basicLock
        // {
          artifacts = map (
            a: a // { hash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="; }
          ) basicLock.artifacts;
        }
      )
    );
    pattern = "was edited: its content no longer matches its contentHash.";
  };

  # A lockfile without the dependency fmt, which the build declares,
  # fails at the configure.
  conformance-missing = buildFails "conformance-missing" {
    src = ./fixtures/basic;
    lockFile = writeLock "missing.json" (
      basicLock // { dependencies = builtins.filter (d: d.name != "fmt") basicLock.dependencies; }
    );
    # CMake wraps the message, so the check matches its first line.
    pattern = "cmake-purifier: the build declares the dependency fmt, which the lockfile";
  };

  # A lockfile that is not valid JSON fails, and so does valid JSON that
  # is not a cmake-purifier lockfile; both errors name the command.
  conformance-malformed =
    let
      invalid = evalFails "conformance-malformed-json" {
        lockFile = pkgs.writeText "invalid.json" ''{ "version": 3,'';
        pattern = "run `${relock}` to write it again";
      };
      incomplete = evalFails "conformance-malformed-keys" {
        lockFile = pkgs.writeText "incomplete.json" ''{ "version": 3 }'';
        pattern = "is not a cmake-purifier lockfile: it has no project, definitionHash";
      };
    in
    pkgs.runCommand "conformance-malformed" { inherit invalid incomplete; } "touch $out";

  # The basic fixture builds from its lockfile kept outside `src`, which
  # holds no lockfile of its own.
  conformance-external =
    let
      external = buildCMakeProject {
        src = lib.fileset.toSource {
          root = ./fixtures/basic;
          fileset = lib.fileset.difference ./fixtures/basic basicLockFile;
        };
        lockFile = basicLockFile;
      };
      package = external.packages.purifier-basic;
    in
    pkgs.runCommand "conformance-external" { } ''
      [ ! -e ${package.src}/cmake-purifier.lock.json ]
      [ "$(${package}/bin/greet --name external)" = "Hello, external!" ]
      touch $out
    '';

  # A real-world project: libcpr/cpr, built from a lockfile kept in
  # tests/real-world/cpr, with its test suites run. The lockfile records
  # the outputs of one platform, and cpr installs shared libraries, whose
  # names differ off Linux (libcpr.so on Linux, libcpr.dylib on macOS), so
  # it builds on Linux only.
  real-world-cpr =
    if pkgs.stdenv.hostPlatform.isLinux then
      (import ./real-world/cpr {
        inherit pkgs buildCMakeProject;
      }).tests
    else
      pkgs.runCommand "real-world-cpr-skipped" { } ''
        echo "cmake-purifier: real-world-cpr is skipped on ${pkgs.stdenv.hostPlatform.system}, where cpr's shared libraries have other names than the Linux ones its lockfile records" >&2
        touch $out
      '';

  # The source and the development shell that tests/relock-fixtures.sh
  # locks cpr with.
  real-world-cpr-src =
    (import ./real-world/cpr {
      inherit pkgs buildCMakeProject;
    }).src;
  real-world-cpr-shell =
    (import ./real-world/cpr {
      inherit pkgs buildCMakeProject cmake-purifier;
    }).shell;

  nix-library = import ./nix-library.nix { inherit pkgs purifier; };

  # The same lockfile at another place gives the same derivation, so a
  # change elsewhere in a flake, which moves every path inside it to a
  # new store copy, rebuilds nothing.
  lockfile-location =
    let
      moved = buildCMakeProject {
        src = ./fixtures/basic;
        lockFile = builtins.toFile "cmake-purifier.lock.json" (builtins.readFile basicLockFile);
      };
    in
    assert moved.packages.purifier-basic.drvPath == basicPackage.drvPath;
    pkgs.runCommand "lockfile-location" { } "touch $out";

  # The command builds, which runs shellcheck on it.
  inherit cmake-purifier;
}
// (import ./toolchains/checks.nix { inherit pkgs buildCMakeProject; })
// lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
  thrift-haxe-products = import ./thrift-haxe-products.nix {
    inherit pkgs purifier haxelibPurifierSource;
    build = buildCMakeProject;
  };
}
// lib.optionalAttrs pkgs.stdenv.buildPlatform.isDarwin {
  darwin-loopback-outbound =
    pkgs.runCommand "cmake-darwin-loopback-outbound"
      {
        __darwinAllowLocalNetworking = true;
        nativeBuildInputs = [ pkgs.python3 ];
      }
      ''
        python3 ${./network-probe.py}
        touch $out
      '';
}
// (
  if vcsRepos.cvsWorks then
    {
      inherit cvs;
      # The program runs with the header of the CVS checkout.
      cvs-runs = pkgs.runCommand "cvs-runs" { } ''
        [ "$(${builtins.head cvs.targets.cvs.files})" = cvs ]
        touch $out
      '';
    }
  else
    {
      # nixpkgs' cvs aborts on this system, in the 2006 gnulib vasnprintf
      # it bundles, so the CVS fixture builds on x86_64-linux only.
      cvs = pkgs.runCommand "cvs-skipped" { } ''
        echo "cmake-purifier: the CVS fixture is skipped on ${pkgs.stdenv.hostPlatform.system}, where nixpkgs' cvs aborts" >&2
        touch $out
      '';
    }
)
