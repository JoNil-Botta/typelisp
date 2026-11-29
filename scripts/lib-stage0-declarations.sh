# Batch declaration inventory and payload reporting. Each case is independent
# and uses the same lexer, scanner counts and file accounting as the CLI report.
stage0_payload_reports() {
    STAGE0_REPORT_DIR=$4 STAGE0_ANALYZER_ROOT=$ROOT LC_ALL=C \
        awk -F '\t' -v BINMODE=3 '
BEGIN {
    apostrophe = sprintf("%c", 39)
    report_dir = ENVIRON["STAGE0_REPORT_DIR"]
    checkout = ENVIRON["STAGE0_ANALYZER_ROOT"]
}
function fail(message) {
    print "stage0 declaration inventory: " source_name ":" source_row ": " message > "/dev/stderr"
    exit 1
}
function relevant() {
    return head == "include-str-lzss" || (from_manifest && head == "include-bin")
}
function token(kind, value, escaped) {
    if (depth != 1) return
    fields++
    if (fields == 1) head = (kind == "atom" ? value : "")
    if (!relevant()) return
    if (fields == 2 && kind != "atom") fail("include name must be a symbol")
    if (fields == 3) {
        if (kind != "string") fail("include path must be a string")
        # These layouts cannot be represented in the tabular path inventory.
        # Fail explicitly instead of silently dropping or misreading a form.
        if (escaped || value ~ /[\t\r\n]/) fail("escaped or multiline include path is unsupported")
        path = value
    }
}
function flush_atom() {
    if (atom != "") { token("atom", atom, 0); atom = "" }
}
function emit_input(    directory, resolved, category) {
    if (fields != 3 || path == "") fail("include requires a name and nonempty path")
    resolved = path
    if (resolved ~ /^\.\.\/stdlib\//) {
        sub(/^\.\.\/stdlib\//, "", resolved)
        resolved = "stdlib/" resolved
    } else {
        directory = source_name
        sub(/[^\/]*$/, "", directory)
        if (head == "include-bin") sub(/\.tlch$/, "", resolved)
        resolved = directory resolved
    }
    category = (from_manifest ? "embedded_stdlib_manifest" : "other_compiler_owned")
    declarations++
    input_paths[declarations] = resolved
    if (head == "include-str-lzss") {
        lzss_count++
        lzss_rows[lzss_count] = category "\t" source_name "\t" resolved
        if (from_manifest) manifest_count++
        else other_count++
        if (!from_manifest) other_owned[resolved] = 1
    } else {
        tlch_count++
    }
}
function parse_line(line,    i, c) {
    line = line "\n"
    for (i = 1; i <= length(line); i++) {
        c = substr(line, i, 1)
        if (in_string) {
            if (escape) { escape = 0; string_escaped = 1 }
            else if (c == "\\") { escape = 1; continue }
            else if (c == "\"") {
                in_string = 0
                token("string", string_value, string_escaped)
                continue
            }
            if (capture_string) string_value = string_value c
            continue
        }
        if (c == ";") { flush_atom(); break }
        if (c == "\"") {
            flush_atom()
            in_string = 1
            string_value = ""
            string_escaped = escape = 0
            capture_string = depth == 1 && relevant() && fields == 2
        } else if (c == apostrophe) {
            flush_atom()
            # The lexer accepts one character, or a backslash escape, between
            # apostrophes. A remaining apostrophe is the quote token.
            if (substr(line, i + 1, 1) == "\\" && substr(line, i + 3, 1) == apostrophe) i += 3
            else if (substr(line, i + 2, 1) == apostrophe) i += 2
            token("quote-or-char", "", 0)
        } else if (c == "(" || c == "[") {
            flush_atom()
            if (depth == 1 && relevant()) fail("nested include operand is unsupported")
            depth++
            opener[depth] = c
            if (depth == 1) { fields = 0; head = path = "" }
        } else if (c == ")" || c == "]") {
            flush_atom()
            if (depth == 0 || (c == ")" ? opener[depth] != "(" : opener[depth] != "["))
                fail("unmatched source delimiter")
            if (depth == 1 && relevant()) emit_input()
            if (--depth < 0) fail("unmatched source delimiter")
        } else if (c ~ /[ \t\r\n]/) flush_atom()
        else atom = atom c
    }
}

function inventory(source, category,    line, outcome, relevant_source) {
    if (seen_source[source]++) return
    source_name = source
    from_manifest = (category == "manifest")

    # Most compiler modules contain no payload declarations. The presence of
    # a possible form name selects a file, but only its top-level tokens count.
    while ((outcome = (getline line < source)) > 0) {
        if (line ~ /include-str-lzss/ || (from_manifest && line ~ /include-bin/)) {
            relevant_source = 1
            break
        }
    }
    close(source)
    source_row = 0
    if (outcome < 0) fail("could not read payload declaration source")
    if (!relevant_source) return

    atom = ""
    while ((outcome = (getline line < source)) > 0) {
        source_row++
        parse_line(line)
    }
    close(source)
    if (outcome < 0) fail("could not read payload declaration source")
    if (depth || in_string) fail("unfinished source form")
}

function sort_rows(rows, count,    i, j, row) {
    for (i = 2; i <= count; i++) {
        row = rows[i]
        j = i - 1
        while (j > 0 && rows[j] > row) {
            rows[j + 1] = rows[j]
            j--
        }
        rows[j + 1] = row
    }
}

function normalize(path,    parts, stack, n, depth, i, result) {
    n = split(path, parts, "/")
    for (i = 1; i <= n; i++) {
        if (parts[i] == "" || parts[i] == ".") continue
        if (parts[i] == ".." && depth && stack[depth] != "..") depth--
        else stack[++depth] = parts[i]
    }
    if (substr(path, 1, 1) == "/") result = "/"
    for (i = 1; i <= depth; i++) result = result (i > 1 ? "/" : "") stack[i]
    return result
}

function file_bytes(path,    previous_rs, status, text) {
    previous_rs = RS
    RS = "^$"
    status = (getline text < path)
    RS = previous_rs
    close(path)
    return status < 0 ? -1 : length(text)
}

function report_error(id, message,    file) {
    file = report_dir "/" id ".err"
    print message > file
    close(file)
    file = report_dir "/" id ".status"
    print 1 > file
    close(file)
}

function report(id, manifest, sources,    i, scan, path, bytes, normalized, bucket,
                file, bytes_by_bucket, files_by_bucket, payloads, total, buckets) {
    declarations = lzss_count = manifest_count = other_count = tlch_count = 0
    split("", seen_source)
    split("", other_owned)
    for (i = 1; i <= source_count[id]; i++)
        inventory(source_path[id, i], source_category[id, i])

    if (!declarations) {
        report_error(id, "embedded stdlib build-input declaration list is empty")
        return
    }
    if (!lzss_count) {
        report_error(id, "compiler-owned LZSS declaration inventory is empty")
        return
    }
    if (scan_status[id] == "error") {
        report_error(id, scan_payload[id])
        return
    }
    if (scan_status[id] != "ok" || split(scan_payload[id], scan, " ") != 9 ||
        scan_payload[id] !~ /^[0-9]+( [0-9]+)+$/) {
        print "missing or malformed scanner result for " id > "/dev/stderr"
        exit 1
    }
    if (scan[1] + 0 != lzss_count) {
        report_error(id, "expected " lzss_count " compiler-owned LZSS payloads from source declarations (" \
            manifest_count " embedded stdlib, " other_count " other), found " scan[1] \
            "\nbinary and source declaration sets must match; use the source checkout that built the binary")
        return
    }
    if (scan[6] + 0 != tlch_count) {
        report_error(id, "expected " tlch_count " embedded stdlib TLCH payloads in binary, found " scan[6])
        return
    }

    sort_rows(input_paths, declarations)
    sort_rows(lzss_rows, lzss_count)
    for (i = 1; i <= declarations; i++) {
        path = input_paths[i]
        bytes = file_bytes(path)
        if (bytes < 0) {
            normalized = normalize(path)
            if (normalized !~ /^target\// && index(normalized, checkout "/target/") != 1) {
                report_error(id, "embedded stdlib payload not found: " path)
                return
            }
            bytes = 0
            bucket = "generated_unavailable"
        } else if (path in other_owned) bucket = "other_compiler_owned"
        else if (path ~ /^stdlib\/tests\//) bucket = "stdlib_tests"
        else if (path ~ /^stdlib\/.*[.]tl$/) bucket = "stdlib_top_level_modules"
        else if (path ~ /^stdlib\//) bucket = "stdlib_other"
        else if (path ~ /(^|\/)target\//) bucket = "generated_images"
        else bucket = "other"

        bytes_by_bucket[bucket] += bytes
        files_by_bucket[bucket]++
        total += bytes
        payloads[i] = bytes "\t" bucket "\t" path
    }

    file = report_dir "/" id ".out"
    print "all_compiler_owned_payloads" > file
    print "source_manifest\t" manifest > file
    print "compiler_source_inventory\t" sources > file
    print "embedded_stdlib_manifest_lzss_declarations\t" manifest_count > file
    print "other_compiler_owned_lzss_declarations\t" other_count > file
    print "total_files\t" declarations > file
    print "expanded_source_bytes\t" total + 0 > file
    print "lzss_payload_streams\t" scan[1] > file
    print "lzss_v3_streams\t" scan[4] > file
    print "lzss_raw_bytes\t" scan[5] > file
    print "compressed_token_bytes\t" scan[2] > file
    print "tlci_envelope_raw_bytes\t" scan[7] > file
    print "tlci_envelope_bitstream_bytes\t" scan[8] > file
    print "tlci_envelope_static_bytes\t" scan[9] > file
    print "static_payload_bytes\t" scan[3] + scan[9] > file
    print "encoded_payload_bytes\t0" > file
    print "bucket\tfiles\tbytes" > file
    split("stdlib_top_level_modules stdlib_tests stdlib_other generated_images generated_unavailable other other_compiler_owned", buckets, " ")
    for (i = 1; i <= 7; i++) {
        bucket = buckets[i]
        printf "%s\t%d\t%d\n", bucket, files_by_bucket[bucket], bytes_by_bucket[bucket] > file
    }
    print "\ncompiler_owned_lzss_declarations\ncategory\tdeclaration_source\tinput_path" > file
    for (i = 1; i <= lzss_count; i++) print lzss_rows[i] > file
    print "\ncompiler_owned_payload_files\nbytes\tbucket\tpath" > file
    for (i = 1; i <= declarations; i++) print payloads[i] > file
    close(file)
    file = report_dir "/" id ".status"
    print 0 > file
    close(file)
}

FILENAME == ARGV[1] {
    sub(/\r$/, "")
    if (NF != 3 || $1 in scan_status) exit 1
    scan_status[$1] = $2
    scan_payload[$1] = $3
    next
}
FILENAME == ARGV[2] {
    if (NF != 3) exit 1
    source_count[$1]++
    source_category[$1, source_count[$1]] = $2
    source_path[$1, source_count[$1]] = $3
    next
}
FILENAME == ARGV[3] {
    if (NF != 3 || $1 !~ /^[A-Za-z0-9_-]+$/ || seen_case[$1]++) exit 1
    report($1, $2, $3)
}
' "$1" "$2" "$3"
}
