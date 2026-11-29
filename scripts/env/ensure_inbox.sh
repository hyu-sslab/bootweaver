#!/bin/sh
# ensure_inbox.sh - creates bootweaver/inbox/ (with README.txt) in the project directory. Silent, always exits 0.
ensure_inbox() {
    project_dir=${CLAUDE_PROJECT_DIR:-$PWD}
    inbox="$project_dir/bootweaver/inbox"
    [ -d "$inbox" ] || mkdir -p "$inbox" || return 0
    readme_source="${CLAUDE_PLUGIN_ROOT:-$(dirname "$0")/../..}/templates/inbox_readme.txt"
    if [ ! -e "$inbox/README.txt" ] && [ -f "$readme_source" ]; then
        cp "$readme_source" "$inbox/README.txt"
    fi
    return 0
}
ensure_inbox >/dev/null 2>&1
exit 0
