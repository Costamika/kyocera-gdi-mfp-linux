#!/bin/bash
# Install Kyocera FS-10x0/11x0 GDI MFP print + scan support on Linux.
#
# The printer family (FS-1020MFP, FS-1025MFP, FS-1040, FS-1060DN,
# FS-1120MFP, FS-1125MFP, FS-1220MFP, FS-1320MFP, FS-1325MFP) speaks
# Kyocera's proprietary KPSL and needs the vendor's rastertokpsl filter.
# Kyocera no longer ships per-model Linux packages, so this script downloads
# the original archives from Kyocera's support portal and installs them
# locally.
#
# The vendor filter is closed source and its licence forbids redistribution,
# which is why it is downloaded rather than bundled in this repository.
#
# Usage:
#   sudo ./install.sh                 # install print + scan support
#   sudo ./install.sh --print-only    # skip the SANE scanner driver
#   sudo ./install.sh --yes           # non-interactive
#   sudo ./install.sh --uninstall     # remove everything this script added
#   sudo ./install.sh --check         # read-only pre-install verification
set -euo pipefail

PRINT_ZIP_URL="${PRINT_ZIP_URL:-https://www.kyoceradocumentsolutions.eu/content/dam/download-center-cf/eu/drivers/all/LinuxDrv_1_1203_FS_1x2xMFP_zip.download.zip}"
PRINT_ZIP_SHA256="${PRINT_ZIP_SHA256:-ee88eca053203d5ceec48f05ef7e99b45ca18afb72b91f0c94407ae5ee68f7c3}"
SCAN_ZIP_URL="${SCAN_ZIP_URL:-https://www.kyoceradocumentsolutions.eu/content/dam/download-center-cf/eu/drivers/all/Kyocera_SANE_v1_1_0228_zip.download.zip}"
SCAN_ZIP_SHA256="${SCAN_ZIP_SHA256:-c490dc01722065a56615d9e383331ec3521f3ef18123f9b63a98ab2f2e5f8759}"

# Root prefix; only useful for packaging/tests (e.g. STAGE_ROOT=/tmp/stage).
ROOT="${STAGE_ROOT:-}"
ROOT="${ROOT%/}"

# USB IDs of the MFP models whose scanner interface needs udev access.
MODEL_PIDS="0495 0496 0497 0498 04fd 04fe 04ff"
# sha256 of wrapper releases shipped earlier.  Replacing one of them needs no
# backup: it is our own file.
KNOWN_PREVIOUS_WRAPPER_SHA256="3360ee80d1c59a62257ec48a0faa8455e9c72ba6065292802e497da0a11dd24d dd4b3195590d4da990e7625a4e27fc48df54bdce04502ce99299947b418f50eb d6574e7a2466ee64b8c44260979bdfd50b9c5138e0a7e922766f431c60047474"
# sha256 of every file an earlier release (this installer or its predecessor
# script) wrote to the system.  Used only when no manifest exists: a file is
# removed only if its bytes are one of these, never because of its name.
KNOWN_PAYLOAD_SHA256="$KNOWN_PREVIOUS_WRAPPER_SHA256 \
4aaf98a62db15f960847df8e836a07e0c8ecce5115033f174b652157242e027a \
db60f9cc3522f06673d05e50a51d968d31c2d4bc3e249a38ef38115ff28532af \
8c0541d42aa17b3923bb0a764f5cb3ef730e23a13843dea5becfa1b8901f84c4 \
483a65d6b18e0d07456304d7d6582b46638ca2e44b177a6c822e90624b2526a7 \
3ffdacae3b65b616bcd60b4c30e4e2cfb796dfc07956fb872e11284716fcded5 \
cd71e02dce962e50ac93b11fa2665384cb3250f920d7530abb60f8a6c5ecd377 \
6e41448d7430652e3939e4aeab461003e793146c7ff2e376853bc71c8dde3fb8 \
e8f5c513a5e94595eb5ccd3b1524610395d4909da0cc4dddf9dd355aa4abafa5 \
3520fb5d457e5e45b4155e2a09722ace11abaa705dbc0bb7d2558f58f9b8ffdc \
0c935561d7773dacd0c9d6af1cafef45b4d770e10c68bbe2cfda5510712e6e6e \
26e3308ed925a3648e1e6ebcc11e61bed721a4501a7f8a9e4568bb5f0b1edf5f \
64cb6b100233f429dd373ffee211770da7ae7153d16a71a9e5fe8709671bdea5 \
ba44b6d316d3b63d3ba6b1a7550cdb82c2aa346bd7b0508267350b35c80e87be \
5f2f6583400d1b290be9726d5de5b859570885e87b028844d1f7d9d8d94ca0d7"
# Installer state lives apart from the scanner scratch directory, so leftover
# scans never affect how the installer behaves.
STATE_DIR="$ROOT/var/lib/kyocera-gdi-mfp"
MANIFEST="$STATE_DIR/manifest"
MANIFEST_HEADER='# kyocera-gdi-mfp manifest v3'
LPINFO="${LPINFO:-lpinfo}"
LPSTAT="${LPSTAT:-lpstat}"
LPADMIN="${LPADMIN:-lpadmin}"
BACKUP_NAME_RE='^backup-[0-9]{8}-[0-9]{6}-[0-9]{9}$'
SCANNER_DIR="$ROOT/usr/local/kyocera/scanner"
QUEUE=""
PPD_NAME=""

cleanup() { rm -rf "$TMP"; }

log() { printf '\n== %s\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }

# Paths in the manifest and backup index are relative to $ROOT, so a staged
# tree keeps working after it is moved.
rel() { printf '%s\n' "${1#"$ROOT"}"; }

# --------------------------------------------------------------------------
# Manifest and backups
# --------------------------------------------------------------------------
# Manifest v3: one tab-separated record per line after the header.
#   backup   NAME                    backup directory (under STATE_DIR)
#   file     PATH  ID                regular file created by the installer
#   link     PATH  TARGET            symbolic link created by the installer
#   replaced PATH  BNAME  BID  IID   pre-existing path replaced; BNAME is its
#                                    backup; BID/IID identify backup/installed
#   dir      PATH                    directory created by the installer
#   dll      kyocera                 line appended to /etc/sane.d/dll.conf
#   queue    NAME                    CUPS queue created by the installer
# ID/BID/IID is an object identity: a sha256 for a regular file, "->TARGET"
# for a symbolic link, "dir" for a directory, "?" when unknown (migrated).
# --------------------------------------------------------------------------
manifest_add() { printf '%s\n' "$(printf '%s\t' "$@" | sed 's/\t$//')" >>"$MANIFEST"; }

manifest_has_path() {
    [ -f "$MANIFEST" ] && awk -F'\t' -v p="$1" '($1 == "file" || $1 == "link" || $1 == "replaced" || $1 == "dir") && $2 == p { found = 1 } END { exit !found }' "$MANIFEST"
}

manifest_record_type() {
    awk -F'\t' -v p="$1" '($1 == "file" || $1 == "link" || $1 == "replaced" || $1 == "dir") && $2 == p { print $1; exit }' "$MANIFEST" 2>/dev/null || true
}

# Replace the record for PATH with the given line (same position in the file).
manifest_replace_path() {
    local p="$1" line="$2" tmp="$MANIFEST.tmp"
    awk -F'\t' -v p="$p" -v line="$line" '
        !done && ($1 == "file" || $1 == "link" || $1 == "replaced" || $1 == "dir") && $2 == p { print line; done = 1; next }
        { print }' "$MANIFEST" >"$tmp" && mv "$tmp" "$MANIFEST"
}

manifest_backup_name() {
    awk -F'\t' '$1 == "backup" { print $2; exit }' "$MANIFEST" 2>/dev/null || true
}

manifest_ensure_backup_name() {
    if [ -z "$(manifest_backup_name)" ]; then
        manifest_add backup "backup-$(date +%Y%m%d-%H%M%S-%N)"
    fi
}

# Identity of the object at PATH, without following a final symbolic link.
object_id() {
    local p="$1"
    if [ -L "$p" ]; then
        printf -- '->%s\n' "$(readlink "$p")"
    elif [ -f "$p" ]; then
        sha256sum "$p" | cut -d' ' -f1
    elif [ -d "$p" ]; then
        printf 'dir\n'
    else
        printf 'missing\n'
    fi
}

# Refresh the installed identity of a record after the installer wrote it.
manifest_refresh_identity() {
    local r="$1" p="$ROOT$1" t
    t="$(manifest_record_type "$r")"
    case "$t" in
    file) manifest_replace_path "$r" "$(printf 'file\t%s\t%s' "$r" "$(object_id "$p")")" ;;
    replaced)
        local bname bid
        bname="$(awk -F'\t' -v p="$r" '$1 == "replaced" && $2 == p { print $3 }' "$MANIFEST")"
        bid="$(awk -F'\t' -v p="$r" '$1 == "replaced" && $2 == p { print $4 }' "$MANIFEST")"
        manifest_replace_path "$r" "$(printf 'replaced\t%s\t%s\t%s\t%s' "$r" "$bname" "$bid" "$(object_id "$p")")"
        ;;
    esac
}

# Sanity check for identities written by this installer or migrated.
identity_ok() {
    [[ "$1" =~ ^([0-9a-f]{64}|->[^[:cntrl:]]+|dir|missing|\?)$ ]]
}

managed_file_path() {
    case "$1" in
    /usr/lib/cups/filter/rastertokpsl | /usr/lib/cups/filter/rastertokpsl_amd64 | \
        /etc/sane.d/kyocera.conf | /etc/udev/rules.d/60-kyocera-gdi-mfp.rules | \
        /etc/tmpfiles.d/kyocera-scanner.conf)
        return 0
        ;;
    esac
    [[ "$1" =~ ^/usr/share/cups/model/Kyocera/Kyocera_FS-[0-9]{4}[A-Z]*GDI\.ppd$ ]] && return 0
    [[ "$1" =~ ^/usr/lib/(x86_64|i386)-linux-gnu/(libkmip\.so\.1(\.0\.705)?|sane/libsane-kyocera\.so\.1(\.0\.24)?)$ ]] && return 0
    return 1
}

managed_dir_path() {
    case "$1" in
    /usr | /usr/share | /usr/lib | /etc | /usr/local | /usr/share/cups | /usr/share/cups/model | \
        /usr/share/cups/model/Kyocera | /usr/lib/cups | /usr/lib/cups/filter | /etc/udev | \
        /etc/udev/rules.d | /etc/tmpfiles.d | /etc/sane.d | /usr/local/kyocera | \
        /usr/local/kyocera/scanner)
        return 0
        ;;
    esac
    [[ "$1" =~ ^/usr/lib/(x86_64|i386)-linux-gnu(/sane)?$ ]] && return 0
    return 1
}

# Refuse to create or write anything at PATH if a symbolic link sits in its
# parent chain (below $ROOT), so nothing lands outside the staging tree.
ensure_writable_path() {
    local p="$1"
    ancestors_are_plain "$p" || die "refusing to write $p: a parent directory is a symbolic link"
}

# Refuse any path whose parent chain (below $ROOT) contains a symbolic link.
ancestors_are_plain() {
    local cur="${1%/*}"
    while [ -n "$cur" ] && [ "$cur" != "$ROOT" ] && [ "$cur" != "/" ]; do
        if [ -L "$cur" ]; then
            return 1
        fi
        cur="${cur%/*}"
    done
    return 0
}

# Identity of PATH if it is one of the bytes an earlier release shipped, else
# "?".  Used when migrating a manifest that did not record identities.
known_identity() {
    local p="$1" sum
    if [ -f "$p" ] && [ ! -L "$p" ]; then
        sum="$(sha256sum "$p" | cut -d' ' -f1)"
        if [[ " $KNOWN_PAYLOAD_SHA256 " == *" $sum "* ]]; then
            printf '%s\n' "$sum"
            return 0
        fi
    fi
    printf '?\n'
}

# Convert a manifest written by an earlier release (v1: no header, plain paths;
# v2: typed records without identities) to v3.  The state as it was is copied
# to STATE_DIR/migration-<time> first.  Nothing changes if the old manifest
# names a path this installer does not manage.
# A backup file name: a plain component, no separators, no control characters,
# not "." or "..".  Anything else could point outside the backup directory.
backup_name_ok() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && [[ "$1" != *..* ]]
}

# Convert a manifest written by an earlier release (v1: no header, plain paths,
# restore.list; v2: typed records without identities) to v3.
#
# Order matters for an interrupted run:
#   1. validate everything, change nothing;
#   2. copy the whole previous state to STATE_DIR/migration-<time> (kept);
#   3. copy the v1 backups into a NEW backup directory and verify each copy;
#   4. write the new manifest to a temporary file and rename it over the old
#      one (atomic on one filesystem).
# The original backups are never moved or renamed.  If the run stops before
# step 4 the old manifest is still the one in use.
migrate_manifest() {
    local header kind line type a b c d snap bdir bname newbdir newbname n rec newm f src dst
    local -A seen_path=() seen_name=()
    [ -f "$MANIFEST" ] || return 0
    header="$(head -n 1 "$MANIFEST")"
    [ "$header" = "$MANIFEST_HEADER" ] && return 0
    if [ "$header" = '# kyocera-gdi-mfp manifest v2' ]; then
        kind=v2
    else
        kind=v1
    fi

    # 1. Validate.  Nothing is written in this step.
    bname=""
    if [ "$kind" = v1 ]; then
        if [ -f "$STATE_DIR/last-backup" ]; then
            bname="$(basename "$(cat "$STATE_DIR/last-backup")")"
        fi
    else
        bname="$(awk -F'\t' '$1 == "backup" { print $2; exit }' "$MANIFEST")"
    fi
    if [ -n "$bname" ] && ! [[ "$bname" =~ $BACKUP_NAME_RE ]]; then
        die "old manifest names an invalid backup directory ($bname); nothing was changed"
    fi
    bdir="$STATE_DIR/$bname"

    while IFS= read -r line; do
        [ -z "$line" ] && die "old manifest has an empty line; nothing was changed"
        if [ "$kind" = v1 ]; then
            [ "$line" = '@dll.conf-line kyocera' ] && continue
            managed_file_path "$line" || managed_dir_path "$line" ||
                die "old manifest names an unmanaged path ($line); nothing was changed"
            [ -n "${seen_path[$line]:-}" ] && die "old manifest repeats $line; nothing was changed"
            seen_path[$line]=1
        else
            IFS=$'\t' read -r type a b c <<<"$line"
            case "$type" in
            backup | dll | queue) ;;
            dir) managed_dir_path "$a" || die "old manifest names an unmanaged directory ($a); nothing was changed" ;;
            file | link | replaced) managed_file_path "$a" ||
                die "old manifest names an unmanaged path ($a); nothing was changed" ;;
            *) die "old manifest has an unknown record ($type); nothing was changed" ;;
            esac
            if [ "$type" = replaced ]; then
                [[ "$b" =~ ^b[0-9]{4}$ ]] || die "old manifest has an invalid backup name ($b); nothing was changed"
                [ -n "${seen_name[$b]:-}" ] && die "old manifest repeats backup name $b; nothing was changed"
                seen_name[$b]=1
                { [ -e "$bdir/$b" ] || [ -L "$bdir/$b" ]; } || die "backup of $a is missing; nothing was changed"
            fi
        fi
    done < <(if [ "$kind" = v2 ]; then tail -n +2 "$MANIFEST"; else cat "$MANIFEST"; fi)

    seen_path=()
    seen_name=()
    if [ "$kind" = v1 ] && [ -n "$bname" ] && [ -f "$bdir/restore.list" ]; then
        while IFS=$'\t' read -r a b; do
            [ -n "$a" ] || die "old restore list has an empty path; nothing was changed"
            managed_file_path "$a" || die "old restore list names an unmanaged path ($a); nothing was changed"
            backup_name_ok "$b" || die "old restore list has an invalid backup name for $a ($b); nothing was changed"
            [ -n "${seen_path[$a]:-}" ] && die "old restore list repeats $a; nothing was changed"
            [ -n "${seen_name[$b]:-}" ] && die "old restore list repeats backup name $b; nothing was changed"
            seen_path[$a]=1
            seen_name[$b]=1
            { [ -e "$bdir/$b" ] || [ -L "$bdir/$b" ]; } || die "backup of $a is missing; nothing was changed"
        done <"$bdir/restore.list"
    fi

    # 2. Keep the previous state.
    snap="$STATE_DIR/migration-$(date +%Y%m%d-%H%M%S-%N)"
    mkdir -m 0700 "$snap"
    for f in "$STATE_DIR"/*; do
        [ "$f" = "$snap" ] && continue
        cp -a "$f" "$snap/"
    done
    log "migrating manifest from $kind; previous state saved in $snap"

    # 3. v1 backups go into a new directory; each copy is verified.
    newbname="$bname"
    newbdir="$bdir"
    newm="$MANIFEST.new"
    rm -f "$newm"
    n=0
    if [ "$kind" = v1 ] && [ -n "$bname" ] && [ -f "$bdir/restore.list" ]; then
        newbname="backup-$(date +%Y%m%d-%H%M%S-%N)"
        newbdir="$STATE_DIR/$newbname"
        mkdir -m 0700 "$newbdir" || die "could not create $newbdir; nothing was changed"
        while IFS=$'\t' read -r a b; do
            n=$((n + 1))
            rec="$(printf 'b%04d' "$n")"
            src="$bdir/$b"
            dst="$newbdir/$rec"
            if ! cp -a "$src" "$dst" 2>/dev/null || [ "$(object_id "$src")" != "$(object_id "$dst")" ]; then
                rm -rf "$newbdir" "$newm.map"
                die "could not copy the backup of $a; nothing was changed"
            fi
            printf '%s\t%s\n' "$a" "$rec" >>"$newm.map"
        done <"$bdir/restore.list"
    fi

    # 4. Build the new manifest and switch to it in one rename.
    printf '%s\n' "$MANIFEST_HEADER" >"$newm"
    if [ -n "$newbname" ]; then
        printf 'backup\t%s\n' "$newbname" >>"$newm"
    fi
    if [ "$kind" = v1 ]; then
        if [ -f "$newm.map" ]; then
            while IFS=$'\t' read -r a rec; do
                printf 'replaced\t%s\t%s\t%s\t%s\n' "$a" "$rec" "$(object_id "$newbdir/$rec")" \
                    "$(known_identity "$ROOT$a")" >>"$newm"
            done <"$newm.map"
        fi
        while IFS= read -r line; do
            if [ "$line" = '@dll.conf-line kyocera' ]; then
                printf 'dll\tkyocera\n' >>"$newm"
            elif [ -f "$newm.map" ] && awk -F'\t' -v p="$line" '$1 == p { f = 1 } END { exit !f }' "$newm.map"; then
                :
            elif [ -L "$ROOT$line" ]; then
                printf 'link\t%s\t%s\n' "$line" "$(readlink "$ROOT$line")" >>"$newm"
            else
                printf 'file\t%s\t%s\n' "$line" "$(known_identity "$ROOT$line")" >>"$newm"
            fi
        done <"$MANIFEST"
    else
        while IFS=$'\t' read -r type a b c; do
            case "$type" in
            backup) ;;
            file) printf 'file\t%s\t%s\n' "$a" "$(known_identity "$ROOT$a")" >>"$newm" ;;
            replaced)
                printf 'replaced\t%s\t%s\t%s\t%s\n' "$a" "$b" "$(object_id "$bdir/$b")" \
                    "$(known_identity "$ROOT$a")" >>"$newm"
                ;;
            *) printf '%s\n' "$(printf '%s\t%s' "$type" "$a")${b:+$(printf '\t%s' "$b")}${c:+$(printf '\t%s' "$c")}" >>"$newm" ;;
            esac
        done < <(tail -n +2 "$MANIFEST")
    fi
    rm -f "$newm.map"
    mv -f "$newm" "$MANIFEST"
    rm -f "$STATE_DIR/last-backup"
    echo "note: manifest converted to v3; unverified identities are '?'" >&2
}


# Validate the whole manifest before any deletion.  Any problem aborts the
# uninstall with a diagnostic and nothing is removed.
manifest_validate() {
    local line n=0 type a b c d nfields seen_names=" " backup_count=0
    local -A seen_paths=()
    [ -f "$MANIFEST" ] || return 1
    if [ "$(head -n 1 "$MANIFEST")" != "$MANIFEST_HEADER" ]; then
        echo "corrupt manifest: $MANIFEST has no v3 header; refusing to remove anything" >&2
        return 1
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        [ "$n" -eq 1 ] && continue
        nfields="$(printf '%s\n' "$line" | awk -F'\t' '{print NF}')"
        IFS=$'\t' read -r type a b c d <<<"$line" || true
        local bad=""
        case "$type" in
        backup)
            [ "$nfields" = 2 ] || bad="invalid backup record"
            [ -z "$c" ] && [ -z "$d" ] && [[ "$a" =~ $BACKUP_NAME_RE ]] && [ -z "$b" ] ||
                bad="invalid backup record"
            backup_count=$((backup_count + 1))
            ;;
        file)
            [ "$nfields" = 3 ] || bad="invalid or unmanaged file record"
            [ -z "$c" ] && managed_file_path "$a" && identity_ok "$b" || bad="invalid or unmanaged file record"
            ;;
        link)
            [ "$nfields" = 3 ] || bad="invalid or unmanaged link record"
            managed_file_path "$a" && [[ "$b" =~ ^[^/[:cntrl:]]+$ ]] && [ "$b" != "." ] && [ "$b" != ".." ] &&
                [ -z "$c" ] || bad="invalid or unmanaged link record"
            ;;
        replaced)
            [ "$nfields" = 5 ] || bad="invalid or unmanaged replaced record"
            managed_file_path "$a" && [[ "$b" =~ ^b[0-9]{4}$ ]] && identity_ok "$c" && identity_ok "$d" ||
                bad="invalid or unmanaged replaced record"
            ;;
        dll)
            [ "$nfields" = 2 ] || bad="invalid dll record"
            [ "$a" = kyocera ] && [ -z "$b" ] || bad="invalid dll record"
            ;;
        queue)
            [ "$nfields" = 2 ] || bad="invalid queue record"
            [ -z "$b" ] && [[ "$a" =~ ^Kyocera_[A-Za-z0-9_.-]+$ ]] || bad="invalid queue record"
            ;;
        dir)
            [ "$nfields" = 2 ] || bad="invalid or unmanaged dir record"
            managed_dir_path "$a" && [ -z "$b" ] || bad="invalid or unmanaged dir record"
            ;;
        *)
            bad="unknown record type '$type'"
            ;;
        esac
        if [ -z "$bad" ] && [ "$type" != backup ] && [ "$type" != dll ] && [ "$type" != queue ]; then
            if [ -n "${seen_paths[$a]:-}" ]; then
                bad="duplicate path"
            fi
            seen_paths[$a]=1
        fi
        if [ -z "$bad" ] && [ "$type" = replaced ]; then
            case "$seen_names" in
            *" $b "*) bad="duplicate backup name" ;;
            esac
            seen_names="$seen_names$b "
        fi
        if [ -n "$bad" ]; then
            echo "corrupt manifest: line $n: $bad; refusing to remove anything" >&2
            return 1
        fi
    done <"$MANIFEST"
    if [ "$backup_count" -gt 1 ]; then
        echo "corrupt manifest: more than one backup record; refusing to remove anything" >&2
        return 1
    fi
    return 0
}

# Save a pre-existing path (regular file or symlink) before it is replaced.
# The installed identity is filled in after the new file is written.
save_replaced() {
    local dest="$1" r n bname bdir bid
    r="$(rel "$dest")"
    if [ -d "$dest" ] && [ ! -L "$dest" ]; then
        die "refusing to replace directory $dest"
    fi
    manifest_ensure_backup_name
    bdir="$STATE_DIR/$(manifest_backup_name)"
    n=$(awk -F'\t' '$1 == "replaced" { c++ } END { print c + 0 }' "$MANIFEST")
    bname="$(printf 'b%04d' $((n + 1)))"
    install -d -m 0700 "$bdir"
    cp -a "$dest" "$bdir/$bname"
    bid="$(object_id "$bdir/$bname")"
    manifest_add replaced "$r" "$bname" "$bid" "-"
}

ensure_dir() {
    local mode="$1" p="$2" d m i=0 n
    local -a missing=()
    ensure_writable_path "$p"
    if [ -L "$p" ]; then
        die "refusing to use $p: it is a symbolic link"
    fi
    managed_dir_path "$(rel "$p")" || die "refusing to create unmanaged directory $p"
    d="$p"
    while [ -n "$d" ] && [ "$d" != "$ROOT" ] && [ "$d" != "/" ] && [ ! -e "$d" ] && [ ! -L "$d" ]; do
        missing=("$d" "${missing[@]}")
        d="${d%/*}"
    done
    n=${#missing[@]}
    for d in "${missing[@]}"; do
        i=$((i + 1))
        m=0755
        if [ "$i" -eq "$n" ]; then m="$mode"; fi
        mkdir -m "$m" "$d"
        # A directory already recorded (for example after migration, or when
        # it was removed by hand) must not get a second record.
        if ! manifest_has_path "$(rel "$d")"; then
            manifest_add dir "$(rel "$d")"
        fi
    done
    [ -d "$p" ] || die "could not create directory $p"
}

KNOWN_PREVIOUS_WRAPPER_SHA256_LIST=" $KNOWN_PREVIOUS_WRAPPER_SHA256 "

install_file() {
    local src="$1" dest="$2" mode="$3" r sum
    ensure_writable_path "$dest"
    r="$(rel "$dest")"
    managed_file_path "$r" || die "refusing to install unmanaged path $r"
    if manifest_has_path "$r"; then
        : # already ours: refresh below
    elif [ -f "$dest" ] && [ ! -L "$dest" ]; then
        if cmp -s "$dest" "$src"; then
            return 0
        fi
        sum="$(sha256sum "$dest" | cut -d' ' -f1)"
        if [[ "$KNOWN_PREVIOUS_WRAPPER_SHA256_LIST" == *" $sum "* ]]; then
            manifest_add file "$r" "?"
        else
            save_replaced "$dest"
        fi
    elif [ -e "$dest" ] || [ -L "$dest" ]; then
        save_replaced "$dest"
    else
        manifest_add file "$r" "?"
    fi
    # Never write through a symbolic link: replace the link itself.
    if [ -L "$dest" ]; then rm -f "$dest"; fi
    install -m "$mode" "$src" "$dest"
    manifest_refresh_identity "$r"
}

install_link() {
    local target="$1" link="$2" r
    ensure_writable_path "$link"
    r="$(rel "$link")"
    managed_file_path "$r" || die "refusing to link unmanaged path $r"
    if manifest_has_path "$r"; then
        ln -sfn "$target" "$link"
        return 0
    fi
    if [ -L "$link" ] && [ "$(readlink "$link")" = "$target" ]; then
        return 0
    fi
    if [ -e "$link" ] || [ -L "$link" ]; then
        save_replaced "$link"
    else
        manifest_add link "$r" "$target"
    fi
    ln -sfn "$target" "$link"
    manifest_refresh_identity "$r"
}

# --------------------------------------------------------------------------
# Device and queue
# --------------------------------------------------------------------------
detect_device() {
    local lines count
    lines="$("$LPINFO" -v 2>/dev/null | sed 's/^direct //' | grep 'usb://Kyocera/' || true)"
    if [ -z "$lines" ]; then
        echo "Kyocera USB printer not found. Connect the MFP, power it on and retry." >&2
        echo "Detected devices:" >&2
        "$LPINFO" -v 2>/dev/null | sed 's/^/  /' >&2 || true
        exit 1
    fi
    count="$(printf '%s\n' "$lines" | wc -l)"
    if [ "$count" -gt 1 ]; then
        echo "more than one Kyocera USB device found; unplug all but one:" >&2
        printf '%s\n' "$lines" | sed 's/^/  /' >&2
        exit 1
    fi
    DEVICE_URI="$lines"
    DEVICE_MODEL="$(printf '%s\n' "$DEVICE_URI" | sed -n 's#^usb://[^/]*/\([^?]*\).*#\1#p')"
    QUEUE="Kyocera_${DEVICE_MODEL//[^A-Za-z0-9_.-]/_}"
    log "device: $DEVICE_URI"
    log "queue:  $QUEUE"
}

select_ppd() {
    case "$DEVICE_MODEL" in
    *FS-1020MFP*) PPD_NAME=Kyocera_FS-1020MFPGDI.ppd ;;
    *FS-1025MFP*) PPD_NAME=Kyocera_FS-1025MFPGDI.ppd ;;
    *FS-1040*) PPD_NAME=Kyocera_FS-1040GDI.ppd ;;
    *FS-1060DN*) PPD_NAME=Kyocera_FS-1060DNGDI.ppd ;;
    *FS-1120MFP*) PPD_NAME=Kyocera_FS-1120MFPGDI.ppd ;;
    *FS-1125MFP*) PPD_NAME=Kyocera_FS-1125MFPGDI.ppd ;;
    *FS-1220MFP* | *FS-1320MFP* | *FS-1325MFP*)
        PPD_NAME=Kyocera_FS-1120MFPGDI.ppd
        echo "warning: no dedicated PPD for $DEVICE_MODEL, using the FS-1120MFP PPD" >&2
        ;;
    *) die "unsupported model: $DEVICE_MODEL" ;;
    esac
    log "ppd:    $PPD_NAME"
}

# CUPS helpers.  A queue is only ever removed if the manifest says we created it.
queue_exists() { "$LPSTAT" -p "$1" >/dev/null 2>&1; }

cups_running() { "$LPSTAT" -r 2>/dev/null | grep -qiE 'running|запущен'; }

manifest_has_queue() {
    [ -f "$MANIFEST" ] && awk -F'\t' -v q="$1" '$1 == "queue" && $2 == q { found = 1 } END { exit !found }' "$MANIFEST"
}

check_cups_tools() {
    local bin
    for bin in "$LPINFO" "$LPADMIN" "$LPSTAT"; do
        command -v "$bin" >/dev/null 2>&1 || {
            echo "missing required command: $bin (install cups-client)" >&2
            exit 1
        }
    done
}

preflight_queue() {
    cups_running || die "CUPS scheduler is not running; start cups and retry"
    if queue_exists "$QUEUE" && ! manifest_has_queue "$QUEUE"; then
        die "queue $QUEUE already exists and was not created by this installer.
Nothing was changed. If it is yours to replace, remove it and re-run:
  sudo lpadmin -x $QUEUE"
    fi
}

# Create the queue, or update the one this installer already owns.
configure_queue() {
    if queue_exists "$QUEUE"; then
        "$LPADMIN" -p "$QUEUE" -E -v "$DEVICE_URI" -P "$PPD"
    else
        "$LPADMIN" -p "$QUEUE" -E -v "$DEVICE_URI" -P "$PPD" \
            -D "Kyocera $DEVICE_MODEL (USB)" -L "USB"
        manifest_add queue "$QUEUE"
    fi
    # A single failed job must not block everything queued behind it.
    "$LPADMIN" -p "$QUEUE" -o printer-error-policy=abort-job
}

# Remove only queues listed in the manifest.  If CUPS cannot be reached the
# manifest is kept, so the removal can be retried.
uninstall_queues() {
    local type a b
    while IFS=$'\t' read -r type a b c d; do
        [ "$type" = queue ] || continue
        cups_running || die "CUPS is not running; cannot remove queue $a; manifest kept"
        if queue_exists "$a"; then
            "$LPADMIN" -x "$a" || die "could not remove queue $a; manifest kept"
        fi
    done < <(tail -n +2 "$MANIFEST")
}

# --------------------------------------------------------------------------
# --check: read-only pre-install verification.  Nothing is downloaded,
# created, modified or removed.  Prints a ready / warnings / errors summary
# and exits with a non-zero status on critical errors.
# --------------------------------------------------------------------------
do_check() {
    local errors=0 warnings=0 osrel machine pretty version bin d dp mf q
    osrel="${ROOT:-}/etc/os-release"

    echo "== install.sh --check: read-only pre-install verification"
    echo

    # --- OS / distro version ----------------------------------------------
    if [ -f "$osrel" ]; then
        pretty="$(sed -n 's/^PRETTY_NAME="\(.*\)"$/\1/p' "$osrel" | head -1)"
        version="$(sed -n 's/^VERSION_ID="\(.*\)"$/\1/p' "$osrel" | head -1)"
        case "${version}${pretty}" in
            *24.04*|*22.3*)
                echo "  [ok] OS: ${pretty:-$(cat "$osrel" | head -1)}"
                ;;
            *)
                echo "  [warn] OS: ${pretty:-unknown} (untested; expected Ubuntu 24.04 or Linux Mint 22.3)"
                warnings=$((warnings + 1))
                ;;
        esac
    else
        echo "  [warn] cannot read $osrel: OS version unknown"
        warnings=$((warnings + 1))
    fi

    # --- Architecture ------------------------------------------------------
    machine="$(uname -m)"
    case "$machine" in
    i386 | i486 | i586 | i686 | x86_64)
        echo "  [ok] architecture: $machine (x86)"
        ;;
    *)
        echo "  [error] unsupported architecture: $machine (the Kyocera vendor drivers are x86 only)"
        errors=$((errors + 1))
        ;;
    esac

    # --- Required commands -------------------------------------------------
    for bin in curl unzip sha256sum dpkg-deb tar gs; do
        if command -v "$bin" >/dev/null 2>&1; then
            echo "  [ok] command: $bin"
        else
            echo "  [error] missing command: $bin"
            errors=$((errors + 1))
        fi
    done

    # --- CUPS filters (PDF -> CUPS Raster) -----------------------------------
    for bin in pdftopdf pdftops; do
        if command -v "$bin" >/dev/null 2>&1; then
            echo "  [ok] CUPS filter: $bin"
        else
            echo "  [warn] CUPS filter not found: $bin (install cups-filters for PDF printing)"
            warnings=$((warnings + 1))
        fi
    done

    # --- CUPS tools --------------------------------------------------------
    for bin in lpstat lpadmin lpinfo; do
        if command -v "$bin" >/dev/null 2>&1; then
            echo "  [ok] CUPS command: $bin"
        else
            echo "  [error] missing CUPS command: $bin (install cups-client)"
            errors=$((errors + 1))
        fi
    done

    # --- CUPS scheduler ----------------------------------------------------
    if command -v lpstat >/dev/null 2>&1; then
        if lpstat -r 2>/dev/null | grep -qiE 'running|запущен'; then
            echo "  [ok] CUPS scheduler is running"
        else
            echo "  [warn] CUPS scheduler is not running (queues cannot be created)"
            warnings=$((warnings + 1))
        fi
    fi

    # --- SANE --------------------------------------------------------------
    if command -v scanimage >/dev/null 2>&1; then
        echo "  [ok] command: scanimage"
    else
        echo "  [warn] scanimage not found (install sane-utils; needed for scanning)"
        warnings=$((warnings + 1))
    fi
    if [ -f "${ROOT:-}/etc/sane.d/dll.conf" ]; then
        if grep -qx 'kyocera' "${ROOT:-}/etc/sane.d/dll.conf" 2>/dev/null; then
            echo "  [ok] dll.conf enables kyocera backend"
        else
            echo "  [warn] dll.conf does not list kyocera (scanner may not be detected)"
            warnings=$((warnings + 1))
        fi
    else
        echo "  [warn] ${ROOT:-}/etc/sane.d/dll.conf not found (install sane-utils)"
        warnings=$((warnings + 1))
    fi

    # --- Directories -------------------------------------------------------
    for d in /usr/local/kyocera /usr/local/kyocera/scanner /var/lib/kyocera-gdi-mfp; do
        dp="${ROOT:-}$d"
        if [ -d "$dp" ]; then
            echo "  [ok] directory: $d"
        else
            echo "  [warn] directory missing: $d (will be created during install)"
            warnings=$((warnings + 1))
        fi
    done

    # --- Conflicts: existing manifest --------------------------------------
    mf="${ROOT:-}/var/lib/kyocera-gdi-mfp/manifest"
    if [ -f "$mf" ]; then
        echo "  [warn] manifest already exists at $mf (re-installation; run --uninstall first if needed)"
        warnings=$((warnings + 1))
    fi

    # --- Conflicts: existing CUPS queues -----------------------------------
    if command -v lpstat >/dev/null 2>&1; then
        while IFS= read -r q; do
            [ -n "$q" ] || continue
            echo "  [warn] CUPS queue already exists: $q (may conflict with installation)"
            warnings=$((warnings + 1))
        done < <(lpstat -p 2>/dev/null | awk '/^printer Kyocera_/ {print $2}' || true)
    fi

    # --- Summary -----------------------------------------------------------
    echo
    if [ "$errors" -gt 0 ]; then
        echo "RESULT: NOT READY ($errors error(s), $warnings warning(s))"
        return 1
    elif [ "$warnings" -gt 0 ]; then
        echo "RESULT: READY WITH WARNINGS ($warnings warning(s))"
        return 0
    else
        echo "RESULT: READY"
        return 0
    fi
}

# --------------------------------------------------------------------------
# Download helper: archives are fetched and checked before the system is
# modified, so a failed check leaves nothing half-installed.
# --------------------------------------------------------------------------
fetch() {
    local url="$1" out="$2" sha="$3" got
    log "downloading $(basename "$out")"
    curl -fL --retry 3 --connect-timeout 20 -o "$out" "$url"
    got="$(sha256sum "$out" | cut -d' ' -f1)"
    if [ "$got" != "$sha" ]; then
        echo "checksum mismatch for $(basename "$out")" >&2
        echo "  expected $sha" >&2
        echo "  got      $got" >&2
        echo "Kyocera may have replaced the file; verify it yourself before installing." >&2
        echo "Set PRINT_ZIP_SHA256 / SCAN_ZIP_SHA256 to the trusted hash and retry." >&2
        exit 1
    fi
}

# --------------------------------------------------------------------------
# Uninstall
# --------------------------------------------------------------------------
legacy_remove() {
    local f l sum
    echo "note: no manifest found; removing only files whose content matches earlier releases" >&2
    for f in "$ROOT"/usr/lib/cups/filter/rastertokpsl "$ROOT"/usr/lib/cups/filter/rastertokpsl_amd64 \
        "$ROOT"/usr/share/cups/model/Kyocera/Kyocera_FS-*GDI.ppd \
        "$ROOT"/usr/lib/*/libkmip.so.1.0.705 "$ROOT"/usr/lib/*/sane/libsane-kyocera.so.1.0.24 \
        "$ROOT"/etc/sane.d/kyocera.conf "$ROOT"/etc/udev/rules.d/60-kyocera-gdi-mfp.rules \
        "$ROOT"/etc/udev/rules.d/60-kyocera-fs1120mfp.rules "$ROOT"/etc/tmpfiles.d/kyocera-scanner.conf; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        sum="$(sha256sum "$f" | cut -d' ' -f1)"
        if [[ " $KNOWN_PAYLOAD_SHA256 " == *" $sum "* ]]; then
            rm -f "$f"
        else
            echo "kept (not a file of an earlier release): $f" >&2
        fi
    done
    for l in "$ROOT"/usr/lib/*/libkmip.so.1 "$ROOT"/usr/lib/*/sane/libsane-kyocera.so.1; do
        [ -L "$l" ] || continue
        case "$(readlink "$l")" in
        libkmip.so.1.0.705 | libsane-kyocera.so.1.0.24) rm -f "$l" ;;
        esac
    done
    if [ -f "$ROOT/etc/sane.d/dll.conf" ] && grep -qx 'kyocera' "$ROOT/etc/sane.d/dll.conf"; then
        echo "note: $ROOT/etc/sane.d/dll.conf still lists 'kyocera'; remove that line if an earlier installer added it" >&2
    fi
}

# Remove a path the manifest says we created.  Anything that is no longer the
# object we created is left alone and reported.
# Copy a path that changed since install to the conflicts directory before
# leaving it alone.  Returns the copy's location.
preserve_conflict() {
    local p="$1" dest
    install -d -m 0700 "$STATE_DIR/conflicts"
    dest="$STATE_DIR/conflicts/$(printf '%s' "$p" | sed 's#/#__#g')-$(date +%Y%m%d-%H%M%S-%N)"
    cp -a "$p" "$dest"
    printf '%s\n' "$dest"
}

# Restore a replaced path from its backup.  Only called when the installed
# object is still exactly what we wrote, so nothing the user changed is lost.
restore_replaced() {
    local bname="$2" p="$ROOT$1" bdir src
    bdir="$STATE_DIR/$(manifest_backup_name)"
    src="$bdir/$bname"
    if [ -d "$p" ] && [ ! -L "$p" ]; then
        die "refusing to overwrite directory $p while restoring"
    fi
    mkdir -p "$(dirname "$p")"
    rm -f "$p"
    cp -a "$src" "$p"
}

# Every backup a restore needs must exist and match its recorded identity.
# Checked before anything is removed, so a damaged backup stops the uninstall
# while the queues and installed files are still in place.
verify_backups() {
    local type a b c d bdir f
    bdir="$STATE_DIR/$(manifest_backup_name)"
    while IFS=$'\t' read -r type a b c d; do
        [ "$type" = replaced ] || continue
        f="$bdir/$b"
        if [ ! -e "$f" ] && [ ! -L "$f" ]; then
            die "backup of $a is missing ($f); nothing was removed"
        fi
        if [ "$c" != "?" ] && [ "$(object_id "$f")" != "$c" ]; then
            die "backup of $a is damaged ($f does not match its record); nothing was removed"
        fi
    done < <(tail -n +2 "$MANIFEST")
}

# Uninstall the manifest records.  A path whose object no longer matches what
# was recorded is not touched: it is copied to the conflicts directory, its
# record is kept, and the uninstall finishes with exit status 3.
remove_installed_objects() {
    local type a b c d cur exp keep="$1" copy
    local -a dirs=()
    CONFLICTS=0
    : >"$keep"
    while IFS=$'\t' read -r type a b c d; do
        case "$type" in
        file)
            cur="$(object_id "$ROOT$a")"
            if [ "$cur" = missing ] || [ "$cur" = "$b" ]; then
                [ "$cur" = missing ] || rm -f "$ROOT$a"
            else
                copy="$(preserve_conflict "$ROOT$a")"
                printf 'conflict: %s was changed after install; left in place (copy: %s)\n' "$a" "$copy" >&2
                printf 'file\t%s\t%s\n' "$a" "$b" >>"$keep"
                CONFLICTS=$((CONFLICTS + 1))
            fi
            ;;
        link)
            exp="->$b"
            cur="$(object_id "$ROOT$a")"
            if [ "$cur" = missing ] || [ "$cur" = "$exp" ]; then
                [ "$cur" = missing ] || rm -f "$ROOT$a"
            else
                printf 'conflict: %s is no longer our symbolic link; left in place\n' "$a" >&2
                printf 'link\t%s\t%s\n' "$a" "$b" >>"$keep"
                CONFLICTS=$((CONFLICTS + 1))
            fi
            ;;
        replaced)
            cur="$(object_id "$ROOT$a")"
            if [ "$cur" = missing ] || [ "$cur" = "$d" ]; then
                [ "$cur" = missing ] || rm -f "$ROOT$a"
                restore_replaced "$a" "$b"
            else
                copy="$(preserve_conflict "$ROOT$a")"
                printf 'conflict: %s was changed after install; original not restored (copy: %s)\n' "$a" "$copy" >&2
                printf 'replaced\t%s\t%s\t%s\t%s\n' "$a" "$b" "$c" "$d" >>"$keep"
                CONFLICTS=$((CONFLICTS + 1))
            fi
            ;;
        dir) dirs=("$a" "${dirs[@]}") ;;
        dll)
            if [ -f "$ROOT/etc/sane.d/dll.conf" ]; then
                sed -i '/^kyocera$/d' "$ROOT/etc/sane.d/dll.conf"
            fi
            ;;
        esac
    done < <(tail -n +2 "$MANIFEST")

    for a in "${dirs[@]}"; do
        rmdir "$ROOT$a" 2>/dev/null || echo "note: kept non-empty directory $ROOT$a" >&2
    done
}

do_uninstall() {
    if [ ! -f "$MANIFEST" ]; then
        legacy_remove
        if [ -z "$ROOT" ]; then
            ldconfig
            echo "note: CUPS queues were not touched (no manifest lists them)." >&2
            echo "      If a queue named Kyocera_* is yours to remove: sudo lpadmin -x NAME" >&2
        fi
        log "done"
        return 0
    fi

    migrate_manifest
    manifest_validate || die "manifest is damaged; nothing was removed"

    local type a b c d
    while IFS=$'\t' read -r type a b c d; do
        case "$type" in
        file | link | replaced | dir)
            ancestors_are_plain "$ROOT$a" ||
                die "refusing: symbolic link in the path of $a; nothing was removed"
            ;;
        esac
    done < <(tail -n +2 "$MANIFEST")

    verify_backups
    uninstall_queues

    log "removing installed files"
    local keep="$TMP/keep.manifest"
    remove_installed_objects "$keep"

    if [ "$CONFLICTS" -gt 0 ]; then
        local bline
        bline="$(awk -F'\t' '$1 == "backup"' "$MANIFEST")"
        {
            printf '%s\n' "$MANIFEST_HEADER"
            [ -n "$bline" ] && printf '%s\n' "$bline"
            cat "$keep"
        } >"$MANIFEST.tmp" && mv "$MANIFEST.tmp" "$MANIFEST"
        echo "error: $CONFLICTS path(s) changed since install; the rest was removed." >&2
        echo "       Review the copies in $STATE_DIR/conflicts, fix or delete the paths," >&2
        echo "       then run --uninstall again." >&2
        return 3
    fi

    local bdir
    bdir="$STATE_DIR/$(manifest_backup_name)"
    if [ -n "$(manifest_backup_name)" ] && [ -d "$bdir" ] && [ ! -L "$bdir" ]; then
        rm -rf "$bdir"
    fi
    rm -f "$MANIFEST"
    rmdir "$STATE_DIR/conflicts" 2>/dev/null || true
    rmdir "$STATE_DIR" 2>/dev/null || true

    if [ -z "$ROOT" ]; then
        ldconfig
        udevadm control --reload-rules || true
    fi
    if [ -d "$SCANNER_DIR" ]; then
        log "done (scanner scratch files in $SCANNER_DIR were left in place)"
    else
        log "done"
    fi
}

main() {
    PRINT_ONLY=0
    ASSUME_YES=0
    UNINSTALL=0
    CHECK_MODE=0
    for arg in "$@"; do
        case "$arg" in
        --print-only) PRINT_ONLY=1 ;;
        --yes | -y) ASSUME_YES=1 ;;
        --uninstall) UNINSTALL=1 ;;
        --check) CHECK_MODE=1 ;;
        -h | --help)
            sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "unknown option: $arg" >&2
            exit 2
            ;;
        esac
    done

    if [ "$CHECK_MODE" = 1 ]; then
        do_check
        exit $?
    fi

    if [ "$(id -u)" -ne 0 ] && [ -z "$ROOT" ]; then
        echo "run as root: sudo $0 $*" >&2
        exit 1
    fi

    SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
    TMP="$(mktemp -d)"
    trap cleanup EXIT

    if [ "$UNINSTALL" = 1 ]; then
        rc=0
        do_uninstall || rc=$?
        exit "$rc"
    fi

    # --------------------------------------------------------------------------
    # Architecture guard.  Both vendor payloads are 32/64-bit x86 only.
    # --------------------------------------------------------------------------
    machine="$(uname -m)"
    case "$machine" in
    i386 | i486 | i586 | i686)
        PRINT_BITS=32bit
        SCAN_ARCH=i386
        MULTIARCH=i386-linux-gnu
        ;;
    x86_64)
        PRINT_BITS=64bit
        SCAN_ARCH=amd64
        MULTIARCH=x86_64-linux-gnu
        ;;
    *)
        die "unsupported architecture: $machine (the Kyocera vendor drivers are x86 only)"
        ;;
    esac

    # --------------------------------------------------------------------------
    # Preconditions and device
    # --------------------------------------------------------------------------
    for bin in curl unzip dpkg-deb tar sha256sum; do
        command -v "$bin" >/dev/null 2>&1 || {
            echo "missing required command: $bin" >&2
            echo "install with: apt install cups cups-client unzip curl" >&2
            exit 1
        }
    done

    if [ -z "$ROOT" ]; then
        check_cups_tools
        detect_device
    else
        DEVICE_URI="${DEVICE_URI:-usb://Kyocera/FS-1120MFP?serial=TEST}"
        DEVICE_MODEL="$(printf '%s\n' "$DEVICE_URI" | sed -n 's#^usb://[^/]*/\([^?]*\).*#\1#p')"
        QUEUE="Kyocera_${DEVICE_MODEL//[^A-Za-z0-9_.-]/_}"
    fi
    select_ppd
    if [ -z "$ROOT" ]; then
        preflight_queue
    fi

    if [ "$ASSUME_YES" = 0 ] && [ -z "$ROOT" ] && [ -t 0 ]; then
        printf 'Install Kyocera driver for %s? [Y/n] ' "$DEVICE_MODEL"
        read -r answer
        case "$answer" in
        "" | y | Y | yes | YES) ;;
        *) echo "aborted" >&2; exit 1 ;;
        esac
    fi

    # --------------------------------------------------------------------------
    # Stage 1: download and verify everything; nothing in the system is touched.
    # --------------------------------------------------------------------------
    log "print driver"
    fetch "$PRINT_ZIP_URL" "$TMP/print.zip" "$PRINT_ZIP_SHA256"
    unzip -q -o "$TMP/print.zip" -d "$TMP/print"
    mkdir -p "$TMP/print-extract"
    tar -xzf "$TMP/print/Linux/$PRINT_BITS/Global/English.tar.gz" -C "$TMP/print-extract"

    FILTER_SRC="$(find "$TMP/print-extract" -name rastertokpsl -type f -print -quit)"
    [ -n "$FILTER_SRC" ] || die "unexpected archive layout: rastertokpsl not found"
    PPD_SRC="$(find "$TMP/print-extract" -name "$PPD_NAME" -type f -print -quit)"
    [ -n "$PPD_SRC" ] || die "unexpected archive layout: $PPD_NAME not found"
    PPD_ALL="$(find "$TMP/print-extract" -name 'Kyocera_FS-*GDI.ppd' -type f)"

    if [ "$PRINT_ONLY" = 0 ]; then
        log "scanner driver (SANE)"
        fetch "$SCAN_ZIP_URL" "$TMP/scan.zip" "$SCAN_ZIP_SHA256"
        unzip -q -o "$TMP/scan.zip" -d "$TMP/scan"
        DEB="$(find "$TMP/scan" -name "kyocera-sane_*_${SCAN_ARCH}.deb" -print -quit)"
        [ -n "$DEB" ] || die "SANE package for $SCAN_ARCH not found in archive"
        dpkg-deb -x "$DEB" "$TMP/sane"
        LIBKMIP_SRC="$TMP/sane/usr/lib/libkmip.so.1.0.705"
        SANE_SRC="$TMP/sane/usr/lib/sane/libsane-kyocera.so.1.0.24"
        SANE_CONF_SRC="$TMP/sane/etc/sane.d/kyocera.conf"
        for f in "$LIBKMIP_SRC" "$SANE_SRC" "$SANE_CONF_SRC"; do
            [ -f "$f" ] || die "unexpected SANE package layout: missing ${f#"$TMP"/sane/}"
        done
    fi

    # --------------------------------------------------------------------------
    # Stage 2: write to the system.
    # --------------------------------------------------------------------------
    install -d -m 0755 "$STATE_DIR"
    migrate_manifest
    if [ ! -f "$MANIFEST" ]; then
        printf '%s\n' "$MANIFEST_HEADER" >"$MANIFEST"
    fi
    manifest_ensure_backup_name

    ensure_dir 0755 "$ROOT/usr/share/cups/model/Kyocera"
    while IFS= read -r ppd; do
        install_file "$ppd" "$ROOT/usr/share/cups/model/Kyocera/$(basename "$ppd")" 0644
    done <<<"$PPD_ALL"

    ensure_dir 0755 "$ROOT/usr/lib/cups/filter"
    install_file "$FILTER_SRC" "$ROOT/usr/lib/cups/filter/rastertokpsl_amd64" 0755
    install_file "$SCRIPT_DIR/files/rastertokpsl" "$ROOT/usr/lib/cups/filter/rastertokpsl" 0755

    if [ "$PRINT_ONLY" = 0 ]; then
        log "scanner files (SANE)"
        ARCH_DIR="$ROOT/usr/lib/$MULTIARCH"
        ensure_dir 0755 "$ARCH_DIR/sane"
        install_file "$LIBKMIP_SRC" "$ARCH_DIR/libkmip.so.1.0.705" 0644
        install_link libkmip.so.1.0.705 "$ARCH_DIR/libkmip.so.1"
        install_file "$SANE_SRC" "$ARCH_DIR/sane/libsane-kyocera.so.1.0.24" 0644
        install_link libsane-kyocera.so.1.0.24 "$ARCH_DIR/sane/libsane-kyocera.so.1"

        ensure_dir 0755 "$ROOT/etc/sane.d"
        install_file "$SANE_CONF_SRC" "$ROOT/etc/sane.d/kyocera.conf" 0644
        if [ -f "$ROOT/etc/sane.d/dll.conf" ]; then
            if ! grep -qx 'kyocera' "$ROOT/etc/sane.d/dll.conf"; then
                printf 'kyocera\n' >>"$ROOT/etc/sane.d/dll.conf"
                manifest_add dll kyocera
            fi
        else
            echo "warning: $ROOT/etc/sane.d/dll.conf not found; install sane-utils and re-run" >&2
        fi

ensure_dir 1770 "$SCANNER_DIR"
chown root:lp "$SCANNER_DIR" 2>/dev/null || true
# Grant the invoking user write access to the scanner directory so the
# vendor SANE backend (running as that user) can store scanned pages.
# The directory stays 1770 root:lp for security; we add the user to the
# lp group and set an ACL for immediate access without re-login.
if [ -z "$ROOT" ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    usermod -aG lp "$SUDO_USER" 2>/dev/null || true
    if command -v setfacl >/dev/null 2>&1; then
        setfacl -m "u:$SUDO_USER:rwX" "$SCANNER_DIR" 2>/dev/null || true
    fi
fi
        # The vendor backend writes each scanned page under SCANNER_DIR and does
        # not always delete it.  Purge leftovers daily.  Access is restricted to
        # the lp group, matching the udev rule for the scanner device.
        printf 'd %s 1770 root lp 1d\n' "$SCANNER_DIR" >"$TMP/kyocera-scanner.conf"
        ensure_dir 0755 "$ROOT/etc/tmpfiles.d"
        install_file "$TMP/kyocera-scanner.conf" "$ROOT/etc/tmpfiles.d/kyocera-scanner.conf" 0644

        if [ -z "$ROOT" ]; then
            ldconfig
            systemd-tmpfiles --create /etc/tmpfiles.d/kyocera-scanner.conf 2>/dev/null || true
        fi
    fi

    # The udev rule grants the logged-in user access to the scanner interface, so
    # it is only installed together with the SANE driver.
    if [ "$PRINT_ONLY" = 0 ]; then
        log "udev rules"
        ensure_dir 0755 "$ROOT/etc/udev/rules.d"
        {
            echo '# Kyocera FS-10x0/11x0 GDI MFP: allow the active session to use the scanner.'
            for pid in $MODEL_PIDS; do
                echo "SUBSYSTEM==\"usb\", ATTR{idVendor}==\"0482\", ATTR{idProduct}==\"$pid\", MODE=\"0660\", GROUP=\"lp\", TAG+=\"uaccess\", ENV{libsane_matched}=\"yes\""
            done
            # Prevent the kernel usblp driver from claiming the USB interface so
            # the SANE backend (libusb) can access the scanner without conflict.
            echo "ACTION==\"add|change\", SUBSYSTEM==\"usb\", ATTR{idVendor}==\"0482\", RUN+=\"/usr/share/kyocera-gdi-mfp/unbind-usblp.sh\""
        } >"$TMP/60-kyocera-gdi-mfp.rules"
        install_file "$TMP/60-kyocera-gdi-mfp.rules" "$ROOT/etc/udev/rules.d/60-kyocera-gdi-mfp.rules" 0644
        if [ -z "$ROOT" ]; then
            udevadm control --reload-rules
            for pid in $MODEL_PIDS; do
                udevadm trigger --subsystem-match=usb --attr-match=idProduct="$pid" 2>/dev/null || true
            done
        fi
    fi

    # --------------------------------------------------------------------------
    # CUPS queue
    # --------------------------------------------------------------------------
    PPD="$ROOT/usr/share/cups/model/Kyocera/$PPD_NAME"
    [ -f "$PPD" ] || die "PPD not installed: $PPD"

    if [ -z "$ROOT" ]; then
        log "CUPS queue"
        configure_queue

        log "verifying"
        "$LPSTAT" -p "$QUEUE" -v
        if [ "$PRINT_ONLY" = 0 ] && command -v scanimage >/dev/null 2>&1; then
            scanimage -L | grep -i kyocera || echo "  scanner not listed yet; replug the USB cable"
        fi
    else
        log "STAGE_ROOT set: skipping CUPS queue and service calls"
    fi

    printf '\nInstalled.\n  print:  lp -d %s file.pdf\n  scan:   scanimage -L                 # find the kyocera:... device name\n          scanimage -d '"'"'kyocera:libusb:NNN:NNN'"'"' -o scan.png\n  remove: sudo %s --uninstall\n' "$QUEUE" "$0"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
