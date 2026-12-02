# Source with the UWVPN root followed by relative files to exclude.
uwvpn_swift_sources() {
    local root=$1 file excluded
    shift
    uwvpn_sources=()
    for file in "$root"/**/*.swift(N); do
        for excluded in "$@"; do
            [[ "$file" == "$root/$excluded" ]] && continue 2
        done
        uwvpn_sources+=("$file")
    done
}
