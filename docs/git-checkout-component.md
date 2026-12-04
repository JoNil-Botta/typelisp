# Portable Git checkout components

`git_checkout_component_core.admit(text, limits)` takes one borrowed,
length-delimited Git tree-entry name. It returns `Admitted(Component)` or
`Rejected(AdmissionError)`. The planner represents the root separately.

The admitted value owns the exact UTF-8 bytes, an opaque Unicode 17 comparison
key, and escaped diagnostic context in the caller's active arena. Its shared
accessors expose `original`, `original-size`, `utf16-size`, `key`, `key-size`,
and `context`. Materialize from `original`. Compare length and bytes of the key
within the planner's component framing. Empty keys and keys containing
punctuation or device-like spellings are valid comparison values.

## Portable v1 profile

`v1-limits()` allows 255 original bytes, 255 original UTF-16 code units, and
16,384 key bytes. A caller may set each limit anywhere from zero through its
v1 ceiling. Supplementary scalars contribute two UTF-16 units. The Unicode
transform also uses an internal limit of 16,384 decomposed scalars. The
Unicode key's exhaustive assigned-scalar check bounds canonical decomposition
at six scalars per original UTF-8 byte. Expansion is additive before canonical
ordering, and NFC composition cannot increase that scalar count. A v1 input
therefore needs at most 1,530 intermediate scalars and 6,120 key bytes even at
four UTF-8 bytes per resulting scalar. UTF-16 units are at most the original
byte count. The native fixtures reach both 255 input ceilings together and
exercise independent UTF-16 and key failures with tightened profiles.

## Admission rules and error offsets

1. Validate the profile before reading input, then reject an empty name or a
   name over the input-byte cap. An input-cap error points at the first byte
   beyond the cap.
2. Merge the first local scalar error with the Unicode key operation's error
   by original byte offset. The local scan forbids U+0000 through U+001F and
   the ASCII characters `< > : " / \ | ? *`, and counts UTF-16 units.
   Malformed UTF-8 retains both the sequence start and the failure offset.
   Other scalar errors point at the scalar start, including the UTF-16 limit
   and Unicode key budget errors. At equal offsets, prefer malformed UTF-8,
   noncharacter, unassigned scalar, forbidden scalar, budget, then overflow.
   A tied UTF-16 budget error precedes a key budget error. The key builder
   charges final NFC bytes in original scalar order. An earlier output-budget
   error can therefore precede a later decoding error.
3. Reject exact `.` and `..`, then a trailing ASCII space or dot, then
   reserved device bases, then Git control aliases. The trailing error points
   at the final byte. The other whole-name errors use offset zero.

A device base ends at the first ASCII dot with any immediately preceding
ASCII spaces removed. Fold ASCII letters in that base and reject `CON`,
`PRN`, `AUX`, `NUL`, `CONIN$`, `CONOUT$`, and `COM` or `LPT` followed by
one of `1`–`9`, `¹`, `²`, or `³`. For example, `CON .txt` and
`conout$.log` fail. `COM0`, `CONOUT`, and the fullwidth `ＣＯＮ` can pass.
[Windows filename rules](https://learn.microsoft.com/en-us/windows/win32/fileio/naming-a-file)
and [DOS device names](https://learn.microsoft.com/en-us/windows/win32/devnotes/rtlisdosdevicename_u).

Reject the complete comparison keys `.git` and `git~1`. The Unicode key
removes the default-ignorable scalars that Git's HFS protection skips.
The punctuation and trailing rules cover the backslash, alternate stream,
and trailing-dot or space forms. Ordinary `.gitignore`, `.gitattributes`,
`.gitmodules`, and `.mailmap` are admissible.
[Git protection fixtures](https://github.com/git/git/blob/3cb9185f65410273787f74333cc027d2ea5daada/t/t1014-read-tree-confusing.sh).

Context uses byte-oriented String Debug escaping, including quotes around
the entire display and lowercase hexadecimal escapes for high bytes. A name
of at most 255 bytes has complete context of at most 1,022 bytes. A larger
input gets an escaped 255-byte prefix and an explicit omitted-byte count.
An invalid profile has no context. These values depend only on the supplied
bytes and limits.
