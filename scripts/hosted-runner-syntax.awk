# Collector for scripts/check-hosted-runner-syntax.sh (#9388).
#   awk -v out=DIR -v table=scripts/hosted-runner-syntax.tsv -f scripts/hosted-runner-syntax.awk FILE...
# Inputs are tracked *.sh, *.cases and *.yml files. The shell text of each
# input is lexed (quotes, $(...) inside "...", heredocs, comments, commands):
#   *.sh     the whole file;
#   *.cases  each top-level `sh` step (one line each, run by sh) and each
#            `file` block whose first line is a sh shebang, or named *.sh
#            with no shebang;
#   *.yml    each `run:` block (shell: bash).
# A heredoc whose body starts with a shebang is lexed as a script too.
# Writes:
#   DIR/jq.tsv   file, line, kind, text: one row per word `jq` (grep -w
#                sense) or wrapper call, so every `grep -w jq` hit is
#                explained. kind filter: text is the filter, its shell
#                expansions replaced by `x`; forward: the filter is "$@" in
#                a wrapper; any kind named unclassified fails the gate.
#   DIR/words.tsv  file, line, count: the jq (and wrapper) words on that
#                line that the rows above account for, one per word, so a
#                line with two calls needs both placed.
#   DIR/sh.tsv   extracted text, origin, sh or bash: shell text that is not a
#                tracked file of its own, padded to the origin's line numbers.
# Lexing uses split(s, C, ""), which gawk, mawk and busybox awk support.
BEGIN {
    SHEBANG_SH = "^#![ \t]*(/usr)?/bin/(env[ \t]+)?sh([ \t\n]|$)"
    KEYWORD["if"] = KEYWORD["then"] = KEYWORD["do"] = KEYWORD["else"] = 1
    KEYWORD["elif"] = KEYWORD["while"] = KEYWORD["until"] = KEYWORD["!"] = 1
    KEYWORD["{"] = KEYWORD["}"] = KEYWORD["time"] = 1
    PREFIX["exec"] = PREFIX["command"] = PREFIX["xargs"] = PREFIX["env"] = 1
    PREFIX["timeout"] = PREFIX["nice"] = 1
    # jq options that take arguments; every other -x/--xx takes none.
    OPTARGS["--arg"] = OPTARGS["--argjson"] = OPTARGS["--slurpfile"] = 2
    OPTARGS["--rawfile"] = 2; OPTARGS["--indent"] = OPTARGS["-L"] = 1
    OPTARGS["-f"] = OPTARGS["--from-file"] = -1
    while ((getline wl < table) > 0)
        if (split(wl, wf, "\t") == 4 && wf[1] == "wrapper") { WRAPFILE[wf[2]] = 1; WRAP[wf[3]] = wf[4] }
    for (wl in WRAP) JQW = JQW "|" wl
    JQW = "(^|[^A-Za-z0-9_])(jq" JQW ")([^A-Za-z0-9_]|$)"
    if (list != "") while ((getline wl < list) > 0) ARGV[ARGC++] = wl
    nsh = 0
}
FNR == 1 { if (NR > 1) finish(); CUR = FILENAME }
{ sub(/\r$/, ""); text = text $0 "\n" }
END { if (NR > 0) finish() }

function finish(   n, i, L, inb, insh, view, bview, ind, cind, t, e, bashrun) {
    n = split(text, L, "\n")
    if (CUR ~ /\.cases$/) {
        view = ""; inb = 0; bashrun = ""
        for (i = 1; i < n; i++) if (L[i] ~ /(^|[ \t])bash[ \t]/) bashrun = bashrun L[i] "\n"
        for (i = 1; i < n; i++) {
            if (inb) {
                if (L[i] == "end-file") { if (insh != "") { lex(bview, 1); shview(bview, insh) } inb = 0 }
                else {
                    if (inb++ == 1) insh = shell_of(L[i], BNAME ~ /\.sh$/ ? (bashrun ~ ("bash( +-[a-z]+)* +(\"?[^ \"]*/)?" re(BNAME)) ? "bash" : "sh") : "")
                    BLOCK[CUR, BNAME] = BLOCK[CUR, BNAME] L[i] "\n"
                    if (insh != "") bview = bview L[i] "\n"
                    else if (L[i] ~ JQW) occw(i, "cases-data", L[i])
                }
                view = view "\n"; continue
            }
            if (L[i] ~ /^file /) { BNAME = substr(L[i], 6); BLOCK[CUR, BNAME] = ""; if (L[i] ~ JQW) occw(i, "cases-data", L[i]) }
            if (L[i] ~ /^file /) { inb = 1; insh = ""; bview = pad(i + 1); view = view "\n"; continue }
            if (L[i] ~ /^sh /) view = view "   " substr(L[i], 4) "\n"
            else { view = view "\n"; if (L[i] ~ JQW) occw(i, "cases-data", L[i]) }
        }
        lex(view, 1); shview(view, "sh")
    } else if (CUR ~ /\.ya?ml$/) {
        # A block scalar (`|`, `>`, `|2-`, ...) is shell text; the continuation
        # lines of a plain or quoted scalar are not extracted, so a jq word on
        # one fails instead of passing as data.
        view = ""; ind = cind = -1
        for (i = 1; i < n; i++) {
            if (ind >= 0 || cind >= 0) {
                match(L[i], /^ */)
                if (L[i] ~ /^ *$/ || RLENGTH > (ind >= 0 ? ind : cind)) {
                    if (ind >= 0) view = view substr(L[i], ind + 1) "\n"
                    else { view = view "\n"; if (L[i] ~ JQW) occw(i, "unclassified-yaml-continuation", L[i]) }
                    continue
                }
                ind = cind = -1
            }
            if (match(L[i], /^ *(- )?run: */)) {
                t = substr(L[i], RLENGTH + 1); e = t; sub(/[ \t]+#.*$/, "", e)
                match(L[i], /^ *(- )?/)
                if (e ~ /^[|>]([-+]?[1-9]?|[1-9][-+])$/) ind = RLENGTH; else cind = RLENGTH
                view = view (t ~ /^[|>]/ ? "" : t) "\n"; continue
            }
            view = view "\n"
            if (L[i] ~ JQW) occw(i, "yaml-data", L[i])
        }
        lex(view, 1)
    } else lex(text, 1)
    text = ""
    resolve_vars()
    for (i in WC) printf "%s\t%d\t%d\n", CUR, i, WC[i] >> (out "/words.tsv")
    split("", WC)
}
function pad(l,   s) { s = ""; while (--l > 0) s = s "\n"; return s }
function re(s) { gsub(/[.\[\]()*+?^$|\\{}]/, "\\\\&", s); return s }
# shell_of(first line, default): "sh", "bash" or "" (not shell) for a text.
function shell_of(l, d) { return l ~ SHEBANG_SH ? "sh" : l ~ /^#!.*bash/ ? "bash" : l ~ /^#!/ ? "" : d }
function shview(v, kind,   p) {
    if (v ~ /^[ \t\n]*$/) return
    p = out "/sh/" (++nsh) ".sh"
    printf "%s", v > p; close(p)
    printf "%s\t%s\t%s\n", p, CUR, kind >> (out "/sh.tsv")
}
function esc(s) { gsub(/\\/, "\\\\", s); gsub(/\t/, "\\t", s); gsub(/\n/, "\\n", s); return s }
function occ(l, kind, t) { printf "%s\t%d\t%s\t%s\n", CUR, l, kind, esc(t) >> (out "/jq.tsv") }
# occw: occ for a row that accounts for the jq words of its text.
function occw(l, kind, t) { occ(l, kind, t); words(l, t) }
# words(l, s): count the jq words of s, whose first line is line l.
function words(l, s,   P, m, p, x) {
    m = split(s, P, "\n")
    for (p = 1; p <= m; p++) { x = P[p]; while (match(x, JQW)) { WC[l + p - 1]++; x = substr(x, RSTART + RLENGTH) } }
}

# Lex shell text s, whose first line is line l0, into commands; a heredoc
# body with a shell shebang is lexed and written as a text of its own.
function lex(s, l0,   C, n, i, c, l, inw, k, e, hdn, HD, HS, HQ, body, bl, hl, t) {
    n = split(s, C, ""); l = l0; WN = 0; inw = 0; hdn = 0
    for (i = 1; i <= n; i++) {
        c = C[i]
        if (c == "\n") {
            if (inw) { endword(); inw = 0 }
            endcmd(); l++
            for (k = 0; k < hdn; k++) {   # heredoc bodies follow this line
                body = ""; bl = l
                while (i < n) {
                    e = ""; i++
                    while (i <= n && C[i] != "\n") e = e C[i++]
                    hl = e; if (HS[k]) sub(/^\t+/, "", hl)
                    if (hl == HD[k]) { l++; break }
                    body = body e "\n"; l++
                }
                if (!HQ[k]) { gsub(/\\\$/, "$", body); gsub(/\\`/, "`", body); gsub(/\\\\/, "\\", body) }
                if ((t = shell_of(body, "")) != "") {
                    lex(pad(bl) body, 1); shview(pad(bl) body, t)
                } else {
                    split(body, HB, "\n")
                    for (e in HB) if (HB[e] ~ JQW) occw(bl + e - 1, "heredoc-text", HB[e])
                }
            }
            hdn = 0; continue
        }
        if (c == " " || c == "\t") { if (inw) { endword(); inw = 0 } continue }
        if (c == "\\" && C[i + 1] == "\n") { i++; l++; continue }
        if (c == "#" && !inw) {
            e = ""; while (i <= n && C[i] != "\n") e = e C[i++]
            i--; if (e ~ JQW) occw(l, "comment", e); continue
        }
        if (!inw && c !~ /[|;&()<>]/) { inw = 1; W[++WN] = ""; WD[WN] = 0; WQ[WN] = 0; WL[WN] = l }
        if (c == "\\") { if (C[i + 1] == "\n") l++; else W[WN] = W[WN] C[i + 1]; i++; continue }
        if (c == "'") {
            WQ[WN] = 1
            while (++i <= n && C[i] != "'") { W[WN] = W[WN] C[i]; if (C[i] == "\n") l++ }
            continue
        }
        if (c == "\"") {
            WQ[WN] = 1
            while (++i <= n && C[i] != "\"") {
                c = C[i]
                if (c == "\\" && C[i + 1] ~ /[$`"\\\n]/) { i++; if (C[i] == "\n") l++; else W[WN] = W[WN] C[i]; continue }
                if (c == "$" || c == "`") { i = xp(C, i, n, l); l += XNL; if (XNAME == "") W[WN] = W[WN] "$"; else { WD[WN] = 1; W[WN] = W[WN] "\001" XNAME "\002" } continue }
                if (c == "\n") l++
                W[WN] = W[WN] c
            }
            continue
        }
        if (c == "$" || c == "`") { i = xp(C, i, n, l); l += XNL; if (XNAME == "") W[WN] = W[WN] "$"; else { WD[WN] = 1; W[WN] = W[WN] "\001" XNAME "\002" } continue }
        if (c ~ /[|;&()<>]/) {
            if (inw) { endword(); inw = 0 }
            if (c == "<" && C[i + 1] == "<" && C[i + 2] != "<") {
                i += 2; HS[hdn] = 0
                if (C[i] == "-") { HS[hdn] = 1; i++ }
                while (C[i] == " " || C[i] == "\t") i++
                e = ""; while (i <= n && C[i] !~ /[ \t\n;|&<>()]/) e = e C[i++]
                HQ[hdn] = e ~ /['"\\]/; gsub(/['"\\]/, "", e); HD[hdn++] = e; i--; continue
            }
            if (c == "<" || c == ">") { REDIR = 1; if (C[i + 1] ~ /[>&|]/) i++; continue }
            if (c == "(" && C[i + 1] == ")") { FUNCDEF = 1; i++ }
            endcmd(); continue
        }
        W[WN] = W[WN] c
    }
    if (inw) endword()
    endcmd()
}
# xp: expansion() plus XNL, the newlines it spans, and XNAME, the parameter
# name ("" for a lone $, "()" for a substitution).
function xp(C, i, n, l,   j, k) {
    j = expansion(C, i, n, l); XNL = 0
    for (k = i; k <= j; k++) if (C[k] == "\n") XNL++
    XNAME = j == i ? "" : C[i] == "`" || C[i + 1] == "(" ? "()" : substr(XNAMES, 1)
    return j
}
# C[i] starts $..., ${...}, $(...), $((...)) or `...`; lex any command
# substitution as its own text and return the index of its last character.
function expansion(C, i, n, l,   j, depth, t, c) {
    if (C[i] == "`") {
        t = ""; for (j = i + 1; j <= n && C[j] != "`"; j++) t = t C[j]
        sub_lex(t, l); return j
    }
    XNAMES = "{}"
    if (C[i + 1] == "{") {   # nested braces count; quotes inside are rare
        depth = 1
        for (j = i + 2; j <= n; j++) {
            if (C[j] == "\\") j++
            else if (C[j] == "`" || (C[j] == "$" && C[j + 1] == "(")) { j = expansion(C, j, n, l); XNAMES = "{}" }
            else if (C[j] == "{") depth++
            else if (C[j] == "}" && --depth == 0) return j
        }
        return n
    }
    if (C[i + 1] != "(") {
        j = i + 1
        XNAMES = C[j]
        if (C[j] ~ /[@*#?$!0-9-]/) return j
        while (C[j + 1] ~ /[A-Za-z0-9_]/) XNAMES = XNAMES C[++j]
        return C[j] ~ /[A-Za-z_]/ ? j : i
    }
    depth = 0; t = ""
    for (j = i + 1; j <= n; j++) {
        c = C[j]
        if (c == "'" ) { do { t = t C[j++] } while (j <= n && C[j] != "'") }
        else if (c == "\\") { t = t c; j++ }
        else if (c == "(") depth++
        else if (c == ")" && --depth == 0) break
        t = t C[j]
    }
    sub_lex(substr(t, 2), l); return j
}
# A nested lex must not disturb the enclosing command's words.
function sub_lex(t, l,   k, sW, sWD, sWQ, sWL, sRW, sWN, sR, sF) {
    sWN = WN; sR = REDIR; sF = FUNCDEF
    for (k = 1; k <= WN; k++) { sW[k] = W[k]; sRW[k] = RW[k]; sWD[k] = WD[k]; sWQ[k] = WQ[k]; sWL[k] = WL[k] }
    REDIR = FUNCDEF = 0; lex(t, l)
    WN = sWN; REDIR = sR; FUNCDEF = sF
    for (k = 1; k <= WN; k++) { W[k] = sW[k]; RW[k] = sRW[k]; WD[k] = sWD[k]; WQ[k] = sWQ[k]; WL[k] = sWL[k] }
}
function endword() {
    if (REDIR) { REDIR = 0; RW[WN] = 1 } else RW[WN] = 0
    if (W[WN] ~ /^[0-9]+$/) RW[WN] = 1
}

# Classify every jq word of the finished command W[1..WN].
function endcmd(   k, j, cmd, w, kind, f, skip, t) {
    if (WN == 0) { FUNCDEF = 0; return }
    k = 1
    while (k <= WN && (RW[k] || W[k] in KEYWORD || W[k] ~ /^[A-Za-z_][A-Za-z0-9_]*=/)) k++
    while (k <= WN && W[k] in PREFIX && !(W[k] == "command" && W[k + 1] ~ /^-[vV]$/)) {
        k++
        while (k <= WN && (W[k] ~ /^-/ || W[k] ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || (W[k - 1] == "timeout" && W[k] ~ /^[0-9]/))) k++
    }
    if (k <= WN && W[k] == "sh" && W[k + 1] == "jq") k++
    cmd = k <= WN ? W[k] : ""
    for (j = 1; j <= WN; j++)   # literal assignments resolve "$var" filters
        if (match(W[j], /^[A-Za-z_][A-Za-z0-9_]*=./)) {
            t = substr(W[j], 1, RLENGTH - 2); ASG[t] = ASG[t] "\003" WL[j] "\004" substr(W[j], RLENGTH)
        }
    for (j = 1; j <= WN; j++) {
        w = W[j]
        if (j == k && (w == "jq" || w in WRAP)) {
            if (FUNCDEF) { occw(WL[j], "wrapper-def", w); continue }
            if (w == "jq" && W[j + 1] ~ /^(--version|-V|-h|--help)$/) { occw(WL[j], "probe", w); continue }
            skip = w == "jq" ? 0 : WRAP[w]
            f = filter(j + 1, skip)
            for (t = j; t <= FEND && t <= WN; t++) words(WL[t], W[t])   # the call's own words
            kind = f == "" ? "unclassified-no-filter" : "filter"
            if (f == "\001@\002") { kind = CUR in WRAPFILE ? "forward" : "unclassified-forward"; f = "" }
            else if (f ~ /^\001[^\002]*\002$/) { VARUSE[++NVU] = substr(f, 2, length(f) - 2); VARLINE[NVU] = WL[j]; j = FEND; continue }
            if (f ~ /^\001file /) { sub(/^\001file /, "", f); if ((CUR, f) in BLOCK) f = BLOCK[CUR, f]; else kind = "unclassified-from-file" }
            if (kind == "filter" && f ~ /\001/) { PEND[++NPEND] = f; PENDLINE[NPEND] = WL[j] } else occ(WL[j], kind, f)
            j = FEND; continue
        }
        if (w !~ JQW) continue
        if (cmd == "command" && W[k + 1] ~ /^-[vV]$/) kind = "probe"
        else if (cmd == "for" && !WQ[j]) kind = "tool-list"
        else if (cmd ~ /^(\[|\[\[|test)$/) kind = "test-operand"
        else if (W[j - 1] == "--jq" || w ~ /(^|[ \t])--jq([ \t]|$)/) kind = "gh-jq"
        else if (WQ[j] && w ~ /[ \t]/ && (cmd ~ /^(echo|printf|say)$|(^|_)(die|fail|log|warn|error)$/)) kind = "text"
        else if (w != "jq" && w !~ /(^|[ \t])jq[ \t]/) kind = "name"
        else kind = "unclassified"
        t = split(w, P, "\n")   # one row per line of the word that grep hits
        for (f = 1; f <= t; f++) if (P[f] ~ JQW) occw(WL[j] + f - 1, kind, P[f])
    }
    WN = 0; FUNCDEF = 0
}
# Return the filter word of a jq call whose arguments start at W[j], after
# skipping `skip` leading wrapper arguments; FEND is its index.
function filter(j, skip,   n) {
    for (; skip > 0 && j <= WN; skip--) j++
    for (; j <= WN; j++) {
        if (RW[j]) continue
        if (W[j] == "\001@\002" && j < WN && W[j + 1] ~ /^-/) continue   # "$@" options
        if (W[j] == "--") { j++; break }
        if (W[j] !~ /^-./ || WQ[j]) break
        n = OPTARGS[W[j]]
        if (n < 0) { FEND = j + 1; return "\001file " W[j + 1] }
        j += n
    }
    FEND = j
    return j > WN ? "" : W[j]
}
# Each "$var" filter of the file is checked as every literal value the file
# assigns to var (shell expansions in a value become x).
function resolve_vars(   u, a, A, p, v, f) {
    for (u = 1; u <= NVU; u++) {
        if (!(VARUSE[u] in ASG)) { occ(VARLINE[u], "unclassified-variable", "$" VARUSE[u]); continue }
        occ(VARLINE[u], "variable", "$" VARUSE[u])
        if (VARUSE[u] in DONE) continue
        DONE[VARUSE[u]] = 1
        split(ASG[VARUSE[u]], A, "\003")
        for (a in A) {
            if ((p = index(A[a], "\004")) == 0) continue
            v = substr(A[a], p + 1); gsub(/\001[^\002]*\002/, "x", v)
            if (v != "") occ(substr(A[a], 1, p - 1), "filter", v)
        }
    }
    for (u = 1; u <= NPEND; u++) {   # one literal assignment, else x
        v = PEND[u]; f = ""
        while (match(v, /\001[^\002]*\002/)) {
            a = substr(v, RSTART + 1, RLENGTH - 2); p = ASG[a]
            f = f substr(v, 1, RSTART - 1) (p ~ /^\003[^\003]*$/ && p !~ /\001/ ? substr(p, index(p, "\004") + 1) : "x")
            v = substr(v, RSTART + RLENGTH)
        }
        occ(PENDLINE[u], "filter", f v)
    }
    NVU = NPEND = 0; split("", ASG); split("", DONE)
}
