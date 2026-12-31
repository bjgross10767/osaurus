#!/bin/bash
# launchd starts bash and bash starts Python as a child, never with exec: macOS
# ties the permission to replace an app (App Management) to what launchd started.
/usr/bin/python3 -I "$(dirname "${BASH_SOURCE[0]}")/start_guard.py" pass
code=$?
exit $code
