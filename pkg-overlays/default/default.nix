# SPDX-License-Identifier: MIT
#
# The default package overlay. It adds one attribute to the package set,
# the scope `pkgs.cmake-purifier`, made with lib.makeScope. The scope holds
# the command `cmake-purifier` (pkgs/cmake-purifier), the builder
# `buildCMakeProject` (pkgs/build-cmake-project/default.nix) and
# `replayHook` (pkgs/replay-hook), the setup hook that replays a lockfile
# around the build of any derivation, each a callPackage package of the
# scope, so a package written for callPackage
# takes the scope by name:
#
#   { cmake-purifier }: (cmake-purifier.buildCMakeProject { src = ./.; }).packages.<name>
#
# `pkgs.cmake-purifier.overrideScope` replaces what the scope shares, and
# `.override` on the builder or the command replaces the packages it
# takes. A consumer that lists this flake in `projects` holds the overlay
# as `cmake-purifier/default`, which its package sets apply by default.
#
# Both use the shared library of the nix-purifiers: the builder its
# functions, and the command its source, which the command's own
# nix-build calls import. Both replay downloads with the library's
# replay server, the scope's `mitm-cache`, which serves a directory URL
# from its index.html, as an HTTP handler of the lock run lays out a page
# of a package index. The scope's `httpHandlers`, empty unless a project
# sets it, are the handlers the command's lock run applies.
{
  closure-lib,
  closure-inputs,
  ...
}:
{
  overlay = final: prev: {
    cmake-purifier = final.lib.makeScope final.newScope (self: {
      # The replay server of buildCMakeProject, whose clients are CMake's
      # curl and the tools a CMake build runs.
      mitm-cache = closure-lib.purifier.replayServer { inherit (final) mitm-cache; };
      # The replay server of the command lock and replay, whose clients
      # include Python's urllib. Its certificates for each host carry an
      # Authority Key Identifier, which the strict X.509 checks of Python
      # 3.13 and later require. mitm-cache makes them with hudsucker's
      # RcgenAuthority, which leaves the extension out; rcgen fills it from
      # the Subject Key Identifier of the CA certificate.
      mitm-cache-with-authority-key-id = self.mitm-cache.overrideAttrs (old: {
        postPatch = (old.postPatch or "") + ''
          substituteInPlace "$cargoDepsCopy"/source-registry-0/hudsucker-*/src/certificate_authority/rcgen_authority.rs \
            --replace-fail 'params.serial_number = ' 'params.use_authority_key_identifier_extension = true;
                  params.serial_number = '
        '';
      });
      httpHandlers = [ ];
      cmake-purifier = self.callPackage ../../pkgs/cmake-purifier {
        purifier = closure-inputs.purifier;
        # Keep local CMake on PATH unless the scope explicitly selects an SDK.
        cmake = self.cmake or null;
        mitm-cache = self.mitm-cache-with-authority-key-id;
      };
      buildCMakeProject = self.callPackage ../../pkgs/build-cmake-project/default.nix {
        inherit (closure-lib) purifier;
        composerPurifierSource = closure-inputs.composer-purifier;
        haxelibPurifierSource = closure-inputs.haxelib-purifier;
      };
      replayHook = self.callPackage ../../pkgs/replay-hook {
        inherit (closure-lib) purifier;
        mitm-cache = self.mitm-cache-with-authority-key-id;
      };
    });
  };
}
