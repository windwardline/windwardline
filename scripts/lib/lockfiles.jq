include "lockfile-path";
[.tree[] | select(.type == "blob") | .path | select(is_lockfile)] | unique | sort
