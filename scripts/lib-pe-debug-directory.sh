# Read the RSDS GUID from `llvm-readobj --coff-debug-directory` output in the
# canonical spelling that `llvm-pdbutil dump -summary` prints. Current LLVM
# prints it as {XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}. LLVM 18, as installed on
# the Ubuntu 24.04 CI runners, prints the 16 record bytes in file order, as
# (29 C5 C9 2A ...), so the first three fields appear byte-swapped.
pe_debug_guid() {
    awk '
        $1 == "PDBGUID:" {
            sub(/\r$/, "")
            if ($2 ~ /^\{/) { print toupper($2); found = 1; exit }
            bytes = $0
            sub(/^[^(]*\(/, "", bytes)
            sub(/\).*$/, "", bytes)
            if (split(bytes, b, " ") != 16) exit
            guid = sprintf("{%s%s%s%s-%s%s-%s%s-%s%s-%s%s%s%s%s%s}", b[4], b[3], b[2], b[1], b[6], b[5], \
                b[8], b[7], b[9], b[10], b[11], b[12], b[13], b[14], b[15], b[16])
            print toupper(guid)
            found = 1
            exit
        }
        END { exit !found }
    ' "$1"
}
