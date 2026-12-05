# SPDX-License-Identifier: MIT
#
# Downloads URL to OUT.
file(DOWNLOAD "${URL}" "${OUT}" STATUS status)
list(GET status 0 code)
if(code)
  message(FATAL_ERROR "the download of ${URL} failed: ${status}")
endif()
