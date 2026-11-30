# SPDX-License-Identifier: MIT
#
# Runs the HTTP handlers of the lock run on its HTTP record (record.py),
# for assemble.py, and test_handlers.py checks it with stand-in handlers.
# A handler follows the handler protocol of the purifier library
# (tools/http_records.py there): it reads the record as JSON lines and
# prints the URLs it claims and the download entries that replace them.
#
# A handler runs in the environment of the lock run, with two more
# variables, as the pre-configure command has them.
# CMAKE_PURIFIER_SOURCE_DIR is the project's source directory.
# CMAKE_PURIFIER_BUILD_DIR is the build directory of the lock run. A
# handler reads files of the build there, such as the Cargo.lock of a
# cargo build.
import json
import os
import subprocess


class HandlerError(Exception):
    pass


def apply_handlers(responses, programs, directories=None):
    """The responses no handler claimed, and the entries of the handlers.

    Each program sees the responses that the programs before it left
    unclaimed. Its entries are download entries of the purifier library,
    at the paths the replay serves: files with a `url`, and inline
    entries with their `contents`. `directories` maps
    CMAKE_PURIFIER_SOURCE_DIR and CMAKE_PURIFIER_BUILD_DIR to the
    directories of the lock run."""
    environment = {**os.environ, **(directories or {})}
    entries = []
    for program in programs:
        stdin = "".join(json.dumps(response, sort_keys=True) + "\n" for response in responses)
        result = subprocess.run([program], input=stdin, capture_output=True, text=True, check=False, env=environment)
        if result.returncode != 0:
            raise HandlerError(f"the HTTP handler {program} failed: {result.stderr.strip()}")
        try:
            output = json.loads(result.stdout)
            claimed = set(output["claimed"])
            handled = output["entries"]
        except (ValueError, KeyError, TypeError) as error:
            raise HandlerError(f"the HTTP handler {program} printed no claimed URLs and entries: {error}") from error
        for entry in handled:
            if "path" not in entry or ("url" in entry) == ("contents" in entry):
                raise HandlerError(f"the HTTP handler {program} printed an entry that is neither a file nor inline: {entry}")
        responses = [response for response in responses if response["url"] not in claimed]
        entries.extend(handled)
    return responses, entries
