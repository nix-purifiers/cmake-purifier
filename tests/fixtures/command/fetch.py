# SPDX-License-Identifier: MIT
#
# Downloads the URL $1 to the file $2 with urllib, which takes the proxy
# from https_proxy and the certificate authority from SSL_CERT_FILE.
import sys
import urllib.request

with urllib.request.urlopen(sys.argv[1]) as response, open(sys.argv[2], "wb") as out:
    out.write(response.read())
