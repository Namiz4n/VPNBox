# shellcheck shell=bash
# VPNBox shared library -- backups and rollback.
#
# Every file we touch is backed up exactly once before its first edit
# (pristine copy, reusable) plus a timestamped copy on every edit. A
# rollback restores the exact path that was saved, so nothing is guessed.

# backup_file PATH -> prints the backup path.
backup_file() {
    local path="$1" ts dest
    [[ -e "$path" ]] || return 0
    ensure_dir "$VPNBOX_BACKUP_DIR" 0700
    ts="$(date +%Y%m%d-%H%M%S)"
    dest="${VPNBOX_BACKUP_DIR}/$(printf '%s' "$path" | tr '/' '_').${ts}"
    cp -a -- "$path" "$dest"
    printf '%s' "$dest"
}

# pristine_backup PATH -- keep the first-ever copy at PATH.pristine.
pristine_backup() {
    local path="$1" keep
    [[ -e "$path" ]] || return 0
    keep="$VPNBOX_BACKUP_DIR/$(printf '%s' "$path" | tr '/' '_').pristine"
    ensure_dir "$VPNBOX_BACKUP_DIR" 0700
    [[ -e "$keep" ]] || cp -a -- "$path" "$keep"
    printf '%s' "$keep"
}

# Backup stack used by the install flows. Entries are "path<TAB>backup".
VPNBOX_BACKUPS=()

# remember_file PATH -- back up now and register for rollback. Prints the
# backup path; the backup directory is created once.
remember_file() {
    local path="$1" dest
    dest="$(backup_file "$path")"
    [[ -n "$dest" ]] && VPNBOX_BACKUPS+=("${path}"$'\t'"${dest}")
    [[ -n "$dest" ]] && printf '%s' "$dest"
    return 0
}

# remember_absent PATH -- for files that did not exist; rollback deletes.
remember_absent() {
    VPNBOX_BACKUPS+=("$1"$'\t'"-")
    return 0
}

# rollback -- restore every remembered file exactly; remove ones that were
# newly created. Safe to call twice, and never aborts the shell.
rollback() {
    local entry path dest
    for entry in ${VPNBOX_BACKUPS[@]+"${VPNBOX_BACKUPS[@]}"}; do
        path="${entry%%$'\t'*}"
        dest="${entry#*$'\t'}"
        if [[ "$dest" == "-" ]]; then
            if [[ -e "$path" ]]; then
                rm -f -- "$path" || warn "rollback: could not remove ${path}"
            fi
            continue
        fi
        if [[ -e "$dest" ]]; then
            if cmp -s "$path" "$dest" 2>/dev/null; then
                : # unchanged
            else
                warn "Rolling back ${path} from ${dest}"
                # cp -a keeps the original mode: a 0600 private key must
                # not come back world-readable.
                cp -a -- "$dest" "$path" \
                    || warn "rollback: could not restore ${path}"
            fi
        fi
    done
    VPNBOX_BACKUPS=()
    return 0
}
