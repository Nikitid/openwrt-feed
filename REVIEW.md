# Review

A breakage in the feed:

- A package in the index fails `apk verify` with the publisher key, or the index lists a package that is not there.
- `install.sh` leaves a router without the key or the feed list, writes a line twice, removes lines it did not add, or does not restore files after a failure.
- The key or the feed list stops surviving `sysupgrade`.
- `scripts/check-feed.sh` or `scripts/test-stand.sh` stops covering a step above.
- The release key or its path appears in the repository.

Skip: built packages under `dist/`, `.claude/`.
