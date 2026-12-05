# shellcheck shell=bash
# SPDX-License-Identifier: MIT
#
# The setup hook of replayHook (default.nix), which documents what it
# does.

cmakePurifierReplayVariables=(
  http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy no_proxy NO_PROXY
  SSL_CERT_FILE NIX_SSL_CERT_FILE CURL_CA_BUNDLE REQUESTS_CA_BUNDLE
)

cmakePurifierReplayStart() {
  [ -z "${cmakePurifierReplayPid:-}" ] || return 0
  local dir=$NIX_BUILD_TOP/cmake-purifier-replay var port _
  mkdir -p "$dir"
  # The variables as they were, for cmakePurifierReplayStop.
  : > "$dir/saved"
  for var in "${cmakePurifierReplayVariables[@]}"; do
    if [ -n "${!var+set}" ]; then
      printf 'export %s=%q\n' "$var" "${!var}" >> "$dir/saved"
    else
      printf 'unset %s\n' "$var" >> "$dir/saved"
    fi
  done
  @openssl@ genrsa -out "$dir/ca.key" 2048 2> /dev/null
  # The strict X.509 checks of Python 3.13 and later require a CA
  # certificate with key usages.
  @openssl@ req -x509 -new -nodes -key "$dir/ca.key" -sha256 -days 1 \
    -out "$dir/ca.cer" -subj "/CN=cmake-purifier" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" 2> /dev/null
  port=$(@portReserve@ 127.0.0.1)
  @mitmCache@ -l "127.0.0.1:$port" -k "$dir/ca.key" -c "$dir/ca.cer" replay @tree@/http > /dev/null 2>&1 &
  cmakePurifierReplayPid=$!
  for _ in $(seq 100); do
    if (exec 3<> "/dev/tcp/127.0.0.1/$port") 2> /dev/null; then
      break
    fi
    sleep 0.1
  done
  (exec 3<> "/dev/tcp/127.0.0.1/$port") 2> /dev/null || {
    echo "cmake-purifier: the replay proxy on port $port did not start" >&2
    return 1
  }
  export http_proxy="http://127.0.0.1:$port" https_proxy="http://127.0.0.1:$port"
  export HTTP_PROXY="$http_proxy" HTTPS_PROXY="$https_proxy"
  unset ALL_PROXY all_proxy
  # Requests to the machine itself, such as a server that a test starts,
  # are no downloads, and go around the proxy.
  export no_proxy="localhost,127.0.0.1,::1" NO_PROXY="localhost,127.0.0.1,::1"
  export SSL_CERT_FILE="$dir/ca.cer" NIX_SSL_CERT_FILE="$dir/ca.cer"
  export CURL_CA_BUNDLE="$dir/ca.cer" REQUESTS_CA_BUNDLE="$dir/ca.cer"
  # The shims of the locked checkouts. write-cache.sh writes a git shim in
  # any case, which goes when the lockfile has no git checkouts.
  bash @writeCache@ @tree@ "$dir/sources" "$dir/shims/cache.cmake" @provider@ @nixlib@ \
    "@realGit@" "@realHg@" "@realSvn@" "@realCvs@"
  [ -n "@realGit@" ] || rm "$dir/shims/git"
  export PATH="$dir/shims:$PATH"
}

cmakePurifierReplayStop() {
  [ -n "${cmakePurifierReplayPid:-}" ] || return 0
  local dir=$NIX_BUILD_TOP/cmake-purifier-replay
  kill "$cmakePurifierReplayPid" 2> /dev/null || true
  wait "$cmakePurifierReplayPid" 2> /dev/null || true
  cmakePurifierReplayPid=
  # shellcheck disable=SC1091
  source "$dir/saved"
  PATH=${PATH//"$dir/shims:"/}
}

preConfigureHooks+=(cmakePurifierReplayStart)
preBuildHooks+=(cmakePurifierReplayStart)
postInstallHooks+=(cmakePurifierReplayStop)
