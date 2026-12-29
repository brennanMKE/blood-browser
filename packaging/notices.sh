#!/bin/sh
# Prints the licences that go with every built program: packaging/notices.sh >NOTICES.txt
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
cat "$here/LICENSE" "$here/THIRD-PARTY.md"
for file in UNICODE-LICENSE.txt pkg/fonts/OFL.txt pkg/avif/NOTICE pkg/webcrypto/LICENSE packaging/blood-notices.md; do
    printf '\n\n======== %s ========\n\n' "$file"
    cat "$here/$file"
done
