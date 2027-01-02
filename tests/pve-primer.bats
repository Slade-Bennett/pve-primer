#!/usr/bin/env bats
# Tests for the parts of pve-primer.sh that decide what to change: options, boot settings, file
# writes, ISO records and updates. They work in temporary folders, so they need no root and no
# Proxmox host, and download nothing. Run with:
#   bats tests/

setup() {
    SCRIPT="$BATS_TEST_DIRNAME/../pve-primer.sh"
    DIR="$(mktemp -d)"
    export SCRIPT DIR
    mkdir -p "$DIR/state/local" "$DIR/iso"
}

teardown() {
    rm -rf "$DIR"
}

# Runs code with every function of the script loaded, but without starting it. The last line of
# the script is the one that starts it.
with_script() {
    run bash -c '
        source <(sed "\$d" "$SCRIPT")
        STATE_DIR="$DIR/state" ISO_DIR="$DIR/iso" STORAGE=local LOG="$DIR/log" BACKUP_DIR="$DIR/backup"
        '"$1"
}

@test "the last line starts the script, which these tests rely on" {
    [ "$(tail -n 1 "$SCRIPT")" = 'main "$@"' ]
}

# ------------------------------------------------------------- options ----

@test "--help shows the version and the options" {
    run bash "$SCRIPT" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"pve-primer "[0-9]*"--dry-run"* ]]
}

@test "--list shows the image ids" {
    run bash "$SCRIPT" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"win11 "*"rhel10 "*"opnsense "*"pfsense "* ]]
}

@test "refuses unknown options, host tasks and images" {
    run bash "$SCRIPT" --nope
    [ "$status" -eq 2 ]
    run bash "$SCRIPT" --host repos,nope
    [ "$status" -eq 2 ]
    [[ "$output" == *"Unknown host task: nope"* ]]
    run bash "$SCRIPT" --iso nope
    [ "$status" -eq 2 ]
    [[ "$output" == *"Unknown image id: nope"* ]]
}

@test "refuses an option without its value" {
    run bash "$SCRIPT" --iso
    [ "$status" -eq 2 ]
}

@test "stops on a machine that is not a Proxmox node" {
    command -v pveversion >/dev/null && skip "this is a Proxmox node"
    run bash "$SCRIPT" --all --dry-run
    [ "$status" -eq 1 ]
}

# ------------------------------------------------------- boot settings ----

@test "adds kernel options once and keeps the others" {
    with_script 'edit_words add "quiet splash" "intel_iommu=on iommu=pt"'
    [ "$output" = "quiet splash intel_iommu=on iommu=pt" ]
    with_script 'edit_words add "quiet intel_iommu=on iommu=pt" "intel_iommu=on iommu=pt"'
    [ "$output" = "quiet intel_iommu=on iommu=pt" ]
}

@test "removes only the kernel options it added" {
    with_script 'edit_words del "quiet iommu=pt my_iommu=pt" "intel_iommu=on iommu=pt"'
    [ "$output" = "quiet my_iommu=pt" ]
}

@test "tells all options present from some" {
    with_script 'has_words "a b" "a b" all && ! has_words "a" "a b" all && has_words "a" "a b" any && ! has_words "c" "a b" any'
    [ "$status" -eq 0 ]
}

# --------------------------------------------------------- file writes ----

@test "backs up a file before changing it" {
    echo old > "$DIR/f"
    with_script 'echo new | write_file "$DIR/f" 600'
    [ "$status" -eq 0 ]
    [ "$(cat "$DIR/f")" = new ]
    [ "$(cat "$DIR/backup$DIR/f")" = old ]
    [ "$(stat -c %a "$DIR/f")" = 600 ]
}

@test "leaves a file alone when nothing changes" {
    echo same > "$DIR/f"
    with_script 'echo same | write_file "$DIR/f"'
    [ "$status" -eq 0 ]
    [ ! -e "$DIR/backup" ]
}

@test "a dry run writes nothing" {
    echo old > "$DIR/f"
    with_script 'DRY_RUN=1; echo new | write_file "$DIR/f"; run touch "$DIR/g"'
    [ "$(cat "$DIR/f")" = old ]
    [ ! -e "$DIR/g" ]
    [ ! -e "$DIR/log" ]
    [[ "$output" == *"[dry run]"* ]]
}

# --------------------------------------------------------------- images ----

@test "accepts a matching checksum in any case and refuses a wrong one" {
    printf abc > "$DIR/f"
    with_script 'verify_sum "$DIR/f" sha1:A9993E364706816ABA3E25717850C26C9CD0D89D'
    [ "$status" -eq 0 ]
    with_script 'verify_sum "$DIR/f" sha1:0000'
    [ "$status" -ne 0 ]
}

@test "tells an ISO from an error page" {
    { head -c 32769 /dev/zero; printf CD001; } > "$DIR/good"
    echo '<html>Not found</html>' > "$DIR/bad"
    with_script 'looks_like_iso "$DIR/good" && ! looks_like_iso "$DIR/bad"'
    [ "$status" -eq 0 ]
}

@test "picks the 64-bit Pro image in the right language from Microsoft's list" {
    entry() { printf '<File id="">\n<LanguageCode>%s</LanguageCode>\n<Edition>%s</Edition>\n<Architecture>%s</Architecture>\n<Size>%s</Size>\n<Sha1>%s</Sha1>\n<FilePath>%s</FilePath>\n</File>\n' "$@"; }
    {
        entry en-us Professional ARM64 1 aaa http://x/arm
        entry en-us Core x64 2 bbb http://x/home
        entry de-de Professional x64 3 ccc http://x/german
        entry en-us Professional x64 4 ddd http://x/right
    } > "$DIR/products.xml"
    with_script 'parse_products "$DIR/products.xml" en-us; echo "$R_URL $R_SIZE $R_SUM"'
    [ "$output" = "http://x/right 4 sha1:ddd" ]
}

# OPNsense's real folder and checksum file, with an older release added
opnsense='
    fetch() {
        case "${*: -1}" in
            */mirror/) printf "%s\n" "<a href=\"OPNsense-26.1-checksums-amd64.sha256\">" "<a href=\"OPNsense-26.7-checksums-amd64.sha256\">" "<a href=\"OPNsense-26.7-checksums-amd64.sha256.sig\">" ;;
            */OPNsense-26.7-checksums-amd64.sha256) printf "SHA256 (OPNsense-26.7-%s-amd64.%s.bz2) = %s\n" dvd iso "$SUM" nano img "${SUM//[0-9]/0}" vga img "${SUM//[0-9]/1}" ;;
            *) return 22 ;;
        esac
    }
    head_url() { return 1; }
    need_pkgs() { :; }
    SUM=95cafedda6d5b22ce832e249dc2309110fbee19f813ad78cf28bb3d387186bfb
'

@test "picks the newest OPNsense ISO and its checksum" {
    with_script "$opnsense"'resolve_opnsense && echo "$R_URL $R_NAME $R_SUM $R_KIND"'
    [ "$output" = "https://pkg.opnsense.org/releases/mirror/OPNsense-26.7-dvd-amd64.iso.bz2 OPNsense-26.7-dvd-amd64.iso sha256:95cafedda6d5b22ce832e249dc2309110fbee19f813ad78cf28bb3d387186bfb bz2" ]
}

@test "unpacks the OPNsense ISO, remembers it and cleans up" {
    { head -c 32769 /dev/zero; printf CD001; } > "$DIR/opn.iso"
    bzip2 -k "$DIR/opn.iso"
    with_script "$opnsense"'download() { cp "$DIR/opn.iso.bz2" "$2"; }; get_iso opnsense && get_iso opnsense'
    [ "$status" -eq 0 ]
    [[ "$output" == *"already current"* ]]
    cmp "$DIR/opn.iso" "$DIR/iso/OPNsense-26.7-dvd-amd64.iso"
    [ "$(ls -A "$DIR/iso")" = OPNsense-26.7-dvd-amd64.iso ]
}

@test "leaves nothing behind when the OPNsense download is damaged" {
    with_script "$opnsense"'download() { echo broken > "$2"; }; get_iso opnsense'
    [ "$status" -eq 1 ]
    [[ "$output" == *"Could not unpack"* ]]
    [ -z "$(ls -A "$DIR/iso")" ]
}

@test "says what to do when Netgate's server is down" {
    with_script 'fetch() { echo "curl: (28) Connection timed out" >&2; return 28; }; get_iso pfsense'
    [ "$status" -eq 1 ]
    [[ "$output" == *"not answering"*"pfsense.org/download"* ]]
    [[ "$output" != *"curl:"* ]]
}

@test "says what to do when Netgate has no pfSense ISO" {
    with_script 'fetch() { echo "<html>empty</html>"; }; get_iso pfsense'
    [ "$status" -eq 1 ]
    [[ "$output" == *"has no pfSense CE ISO"* ]]
}

@test "still finds the newest pfSense ISO when the server works" {
    with_script 'head_url() { return 1; }
        fetch() { case "${*: -1}" in *.sha256) echo "SHA256 (x) = 95cafedda6d5b22ce832e249dc2309110fbee19f813ad78cf28bb3d387186bfb" ;; *) echo "pfSense-CE-2.7.2-RELEASE-amd64.iso.gz pfSense-CE-2.9.0-RELEASE-amd64.iso.gz" ;; esac; }
        resolve_pfsense && echo "$R_NAME $R_KIND"'
    [ "$output" = "pfSense-CE-2.9.0-RELEASE-amd64.iso gz" ]
}

@test "forgets an image that was deleted by hand" {
    touch "$DIR/iso/keep.iso"
    with_script 'state_set debian keep.iso k; state_set rocky9 gone.iso k; forget_deleted'
    [ -f "$DIR/state/local/debian" ]
    [ ! -f "$DIR/state/local/rocky9" ]
}

@test "keeps an old image that a guest still uses" {
    touch "$DIR/iso/old.iso"
    with_script 'iso_in_use() { echo 101; }; remove_old old.iso'
    [ -f "$DIR/iso/old.iso" ]
    [[ "$output" == *"still attached to guest 101"* ]]
}

@test "removes an unused old image, but nothing outside the ISO folder" {
    touch "$DIR/iso/old.iso" "$DIR/precious.iso"
    with_script 'iso_in_use() { :; }; remove_old old.iso; remove_old ../precious.iso'
    [ ! -f "$DIR/iso/old.iso" ]
    [ -f "$DIR/precious.iso" ]
}

# -------------------------------------------------------------- updates ----

@test "compares versions by number, not by text" {
    with_script 'VERSION=1.9.0; NEW_VERSION=1.10.0; update_state; VERSION=1.10.0; NEW_VERSION=1.9.0; update_state'
    [ "$output" = $'newer\nolder' ]
}

@test "reads the version from a downloaded copy" {
    with_script 'script_version "$SCRIPT"'
    [[ "$output" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

@test "only accepts owner/name as an update source" {
    with_script 'valid_repo a/b && valid_repo a/b@main && ! valid_repo a && ! valid_repo a/../b && ! valid_repo "a/b;id"'
    [ "$status" -eq 0 ]
}

@test "moves old settings without overwriting newer ones" {
    mkdir -p "$DIR/old" "$DIR/new"
    echo old > "$DIR/old/both"; echo old > "$DIR/old/only-old"; echo new > "$DIR/new/both"
    with_script 'move_dir "$DIR/old" "$DIR/new"'
    [ "$status" -eq 0 ]
    [ "$(cat "$DIR/new/both")" = new ]
    [ "$(cat "$DIR/new/only-old")" = old ]
    [ ! -e "$DIR/old" ]
}
