#!/bin/bash
# Runs the tests on a Raku compiler that isn't Rakudo:
#
#     .github/other-compilers.sh <binary> <known-failures>
#
# It only fails if a file that isn't on the list of the known failures does. A line of the
# list is the name of a test file and why it fails.
compiler=$1
known=$2
failed=0

for file in t/*.rakutest; do
    name=$(basename "$file" .rakutest)
    if output=$(timeout 60 "$compiler" -Ilib "$file" 2>&1); then
        if grep -q "^$name " "$known"
            then echo "ok      $name (known failure, it may be fixed)"
            else echo "ok      $name"
        fi
    elif reason=$(grep "^$name " "$known"); then
        echo "known   $reason"
    else
        failed=1
        echo "FAILED  $name"
        echo "$output" | tail -n 30 | sed "s/^/        /"
    fi
done
exit $failed
