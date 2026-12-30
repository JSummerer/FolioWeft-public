#!/bin/zsh -f
set -euo pipefail

fail() {
    print -u2 -r -- "$*"
    exit 1
}

cd -P -- "${0:A:h}/.."
checkout="$PWD"
build="$checkout/.build"
if [[ -n "${FOLIOWEFT_DELIVERY:-}" ]]; then
    [[ "$FOLIOWEFT_DELIVERY" =~ ^[a-zA-Z0-9-]+$ && ! -L "$build" ]] || fail 'Invalid local build name or directory.'
    build="$build/$FOLIOWEFT_DELIVERY"
fi
bundle="$build/FolioWeft.app"
executable="$bundle/Contents/MacOS/FolioWeft"
source_vault="$checkout/Examples/Reading Vault"
demo_name='Reading Demo'
writing=()
launch_args=()
open_args=()
graph_fixture=''
if (( $# == 1 )) && [[ "$1" == --writing ]]; then
    demo_name='Writing Demo'
    writing=("$checkout/Examples/Writing/Field journal.md" "$checkout/Examples/Writing/Field log.md")
elif (( $# == 1 )) && [[ "$1" == --concepts ]]; then
    demo_name='Concept Demo'
    source_vault="$checkout/Examples/Concepts"
elif (( $# <= 3 )) && [[ "${1:-}" == --graph-3d ]]; then
    [[ $# -lt 3 || ( "$3" == --fresh && "$2" != --fresh ) ]] || fail 'Use --fresh after the example name.'
    case "${2:-}" in
        ''|--fresh) demo_name='3D Graph Demo' ;;
        deep) demo_name='3D Atlas Demo'; graph_fixture=deep ;;
        cloud) demo_name='3D Cloud Demo'; graph_fixture=50000 ;;
        2000|50000) demo_name="3D Graph $2 Demo"; graph_fixture="$2" ;;
        *) fail 'Choose --graph-3d, --graph-3d deep, --graph-3d cloud, --graph-3d 2000 or --graph-3d 50000.' ;;
    esac
    # A previous build can still be running on the usual example. Never
    # give two processes the same writable vault when comparing builds.
    if [[ "${2:-}" == --fresh || "${3:-}" == --fresh ]]; then
        base_name="$demo_name"
        number=1
        while [[ -e "$build/$demo_name" || -L "$build/$demo_name" ]]; do
            (( ++number ))
            demo_name="$base_name $number"
        done
    fi
    launch_args=(--graph-3d)
    # A running reader would otherwise receive only an activation and
    # LaunchServices would discard both the vault and the requested view.
    open_args=(-n)
    if [[ -n "${CFFIXED_USER_HOME:-}" ]]; then
        open_args+=(--env "CFFIXED_USER_HOME=$CFFIXED_USER_HOME")
    fi
elif (( $# == 1 )) && [[ "$1" == --graph || "$1" == --graph-large ]]; then
    demo_name='Graph Demo'
    graph_fixture=2000
    if [[ "$1" == --graph-large ]]; then
        demo_name='Large Graph Demo'
        graph_fixture=50000
    fi
    launch_args=(--global-graph)
elif (( $# != 0 )); then
    fail 'Usage: ./scripts/open-example.sh [--writing | --concepts | --graph | --graph-large | --graph-3d [deep|cloud|2000|50000] [--fresh]]'
fi
vault="$build/$demo_name"
metadata="$vault/.folioweft"
marker="$metadata/disposable"

# Match the app's protected locations before creating a writable copy.
account_home="$(/usr/bin/dscacheutil -q user -a uid "$(/usr/bin/id -u)" | /usr/bin/sed -n 's/^dir: //p')"
[[ "$account_home" == /* ]] || fail 'Could not locate the Mac account’s home folder.'
for location in Documents Desktop 'Library/Mobile Documents' 'Library/CloudStorage/iCloudDrive'; do
    protected="$account_home/$location"
    protected="${protected:A:l}"
    for candidate in "$build" "$vault"; do
        [[ "${candidate:l}" != "$protected" && "${candidate:l}" != "$protected/"* ]] ||
            fail "Use a checkout outside Documents, Desktop and iCloud: $checkout"
    done
done

[[ ! -L "$build" && ! -L "$bundle" ]] || fail "Use a local build directory and app bundle: $bundle"
[[ -f "$executable" && -x "$executable" && "${executable:A}" == "$executable" ]] ||
    fail 'Build FolioWeft with scripts/build-app.sh first.'
cd -P -- "$build"
[[ "$PWD" == "$build" ]] || fail "The build directory changed: $build"
[[ ! -L "$vault" ]] || fail "The demo vault path is a symbolic link: $vault"

if [[ ! -e "$vault" ]]; then
    [[ -d "$source_vault" && "${source_vault:A}" == "$source_vault" &&
       ( -d "$source_vault/.folioweft" || "$demo_name" == 'Concept Demo' ) ]] ||
        fail "The example vault is missing or redirected: $source_vault"
    unexpected="$(/usr/bin/find -P "$source_vault" ! -type d ! -type f -print)"
    [[ -z "$unexpected" && ! -e "$source_vault/.folioweft/disposable" ]] ||
        fail "The example vault must contain ordinary files and have no disposable marker: $source_vault"
    for note in "${writing[@]}"; do
        [[ -f "$note" && "${note:A}" == "$note" && ! -e "$source_vault/${note:t}" ]] ||
            fail "Missing, redirected or duplicate writing example: $note"
    done

    # mkdir reserves this path. An interrupted or concurrent copy cannot publish the marker early.
    if /bin/mkdir -m 700 "$demo_name"; then
        (
            cd -P -- "./$demo_name"
            [[ "$PWD" == "$vault" ]] || fail "The demo vault path changed: $vault"
            /bin/cp -RP "$source_vault/." .
            if [[ "$demo_name" == 'Concept Demo' ]]; then
                /bin/mkdir -m 700 .folioweft
            fi
            for note in "${writing[@]}"; do
                /bin/cp -P "$note" .
            done
            cd -P -- ./.folioweft
            [[ "$PWD" == "$metadata" ]] || fail "The demo metadata path changed: $metadata"
            set -C
            : > disposable
            if [[ -n "$graph_fixture" ]]; then
                python3 -B "$checkout/scripts/graph_example.py" "$vault" "$graph_fixture"
                : > graph-example-ready
            fi
        )
    fi
fi

[[ "${vault:A}" == "$vault" && -d "$vault" && ! -L "$vault" &&
   -d "$metadata" && ! -L "$metadata" && -f "$marker" && ! -L "$marker" ]] ||
    fail "The demo vault does not have a safe disposable marker. Move this path aside before retrying: $vault"
[[ -z "$graph_fixture" || ( -f "$metadata/graph-example-ready" && ! -L "$metadata/graph-example-ready" ) ]] ||
    fail "The graph example is incomplete. Move this path aside before retrying: $vault"

if [[ "$demo_name" == '3D '* ]] &&
    /bin/ps -ww -axo command= | /usr/bin/grep -Fx "$executable --vault $vault --graph-3d" >/dev/null; then
    print 'The 3D demo is already open. Choose Vault → 3D Graph (⌥⌘G) in that window.'
    exit 0
fi
exec /usr/bin/open "${open_args[@]}" "$bundle" --args --vault "$vault" "${launch_args[@]}"
