# SPDX-License-Identifier: MIT
#
# replayHook: a setup hook that replays the downloads of a cmake-purifier
# lockfile around the build of any derivation, for a build that is not a
# CMake project buildCMakeProject can drive, such as a pip build whose
# setup.py runs CMake or downloads with urllib. The lockfile is usually
# one of `cmake-purifier lock -- <command>...`. It is a package for
# callPackage in the scope `pkgs.cmake-purifier`:
#
#   { cmake-purifier, ... }:
#   stdenv.mkDerivation {
#     nativeBuildInputs = [ (cmake-purifier.replayHook { lockFile = ./downloads.lock.json; }) ];
#     ...
#   }
#
# The arguments:
#
# - `lockFile`: the lockfile.
# - `fetchers`: fetchers that replace the default ones by name, as
#   buildCMakeProject's `fetchers` do.
#
# Before the configure phase, or before the build phase of a derivation
# that has no configure phase, the hook starts mitm-cache as the HTTP and
# HTTPS proxy. It replays the locked files, the `tree` of sources.nix,
# with a certificate authority that the hook generates. The hook exports
# http_proxy, https_proxy, HTTP_PROXY and HTTPS_PROXY, no_proxy and
# NO_PROXY for the machine itself, and the authority's certificate in
# SSL_CERT_FILE, NIX_SSL_CERT_FILE, CURL_CA_BUNDLE and REQUESTS_CA_BUNDLE.
# When the lockfile has checkouts, the shims of write-cache.sh that answer
# them come first on PATH. After the install phase, the hook stops
# mitm-cache and restores the variables. On darwin the derivation needs
# `__darwinAllowLocalNetworking = true` to reach the proxy on loopback.
#
# The hook's passthru has `sources`, the sources of sources.nix.
{
  lib,
  makeSetupHook,
  callPackage,
  mitm-cache,
  openssl,
  python3Packages,
  git,
  mercurial,
  subversion,
  cvs,
  # The shared library's functions (lib.purifier of the purifier flake),
  # which the package overlay passes.
  purifier,
}:
{
  lockFile,
  fetchers ? { },
}:
let
  sources = callPackage ../build-cmake-project/sources.nix {
    inherit lockFile fetchers purifier;
  };
  inherit (sources) lock;
  # A tool of the lockfile's checkouts, or nothing when it has none, so
  # that the derivation's git, hg, svn or cvs stays first on PATH.
  realTool =
    tool: package: name:
    if (lock."${tool}Checkouts" or [ ]) != [ ] then "${package}/bin/${name}" else "";
in
makeSetupHook {
  name = "cmake-purifier-replay-hook";
  substitutions = {
    mitmCache = lib.getExe' mitm-cache "mitm-cache";
    openssl = lib.getExe openssl;
    portReserve = lib.getExe' python3Packages.ephemeral-port-reserve "ephemeral-port-reserve";
    tree = sources.tree;
    writeCache = ../build-cmake-project/write-cache.sh;
    provider = ../../cmake/CMakePurifierLocked.cmake;
    nixlib = ../build-cmake-project;
    realGit = realTool "git" git "git";
    realHg = realTool "hg" mercurial "hg";
    realSvn = realTool "svn" subversion "svn";
    realCvs = realTool "cvs" cvs "cvs";
  };
  passthru = { inherit sources; };
} ./replay-hook.sh
