# Shared checks for the production TCP, UDP and resolver artifact gates.

require_empty_network_link_plan() {
    jq -se --arg target "$1" '
        [.[] | select(.kind == "link-plan")] |
        length == 1 and .[0].target == $target and .[0].inputs == []
    ' >/dev/null || {
        echo "FAIL: expected one $1 link plan with zero declared native requirements" >&2
        return 1
    }
}

require_kernel32_network_imports() {
    # llvm-readobj prints Name for both ordinary and delay-loaded DLLs.
    awk '/^[[:space:]]*Name:/ {
        dll = tolower($0)
        sub(/^[[:space:]]*name: /, "", dll)
        sub(/\r$/, "", dll)
        if (dll == "kernel32.dll") kernel = 1
        else {
            print "FAIL: unexpected networking PE import", dll > "/dev/stderr"
            bad = 1
        }
    }
    END {
        if (!kernel) print "FAIL: missing Kernel32 networking PE import" > "/dev/stderr"
        exit bad || !kernel
    }'
}

check_network_artifact_rejections() {
    if require_empty_network_link_plan "$1" 2>/dev/null <<EOF
{"kind":"link-plan","target":"$1","inputs":[{"kind":"library","value":"unexpected"}]}
EOF
    then
        echo "FAIL: networking link-plan check accepted a native input" >&2
        return 1
    fi
    if require_kernel32_network_imports 2>/dev/null <<'EOF'
Import {
  Name: KERNEL32.dll
}
DelayImport {
  Name: ntdll.dll
}
EOF
    then
        echo "FAIL: networking PE import check accepted ntdll.dll" >&2
        return 1
    fi
}
