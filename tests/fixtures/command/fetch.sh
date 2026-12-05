# SPDX-License-Identifier: MIT
#
# Downloads two files into the directory $1, as a build that is not a
# CMake project does. Python's urllib downloads zlib's README, as the
# setup.py of triton downloads LLVM. A `cmake -P` script downloads fmt's
# license with file(DOWNLOAD), as the CMake of PyTorch downloads aotriton.
set -eu
mkdir -p "$1"
python3 fetch.py https://raw.githubusercontent.com/madler/zlib/v1.3.1/README "$1/README"
cmake -DURL=https://raw.githubusercontent.com/fmtlib/fmt/11.1.4/LICENSE -DOUT="$1/LICENSE" -P fetch.cmake
