# UnRAR source (RARLAB)

- Version: **UnRAR 7.23** (`version.hpp`: 7.23, beta 0, 2026-06-27)
- Tarball: `unrarsrc-7.2.7.tar.gz` from https://www.rarlab.com/rar/unrarsrc-7.2.7.tar.gz
  (the latest *stable* source on 2026-11-30; `rar_add.htm` linked `unrarsrc-7.3.2.tar.gz`, which is 7.30 beta 2)
- SHA-256: `01d903a7dcf413cb2925696d7796e48e38d471f79bfe7ef3ad2aebf6c12dbefd`
- All files of the tarball are here unchanged (the tarball itself is not committed), except the local change below.

## License

`license.txt` (unRAR license, **not MIT**). Paragraph 2, reproduced as the license requires:

> UnRAR source code may be used in any software to handle RAR archives without limitations free of charge, but
> cannot be used to develop RAR (WinRAR) compatible archiver and to re-create RAR compression algorithm, which is
> proprietary. Distribution of modified UnRAR source code in separate form or as a part of other software is
> permitted, provided that full text of this paragraph, starting from "UnRAR source code" words, is included in
> license, or in documentation if license is not available, and in source code comments of resulting package.

This code may not be used to develop a RAR (WinRAR) compatible archiver. `acknow.txt` lists third-party parts
(Intel Slicing-by-8 CRC under the BSD license, whose notice is shown in the app's Licenses tab).

## Local change (Jjokview)

`../patches/unrar-apple-oem-names.patch` — `strfn.cpp` `ArcCharToWide`, macOS + `RARDLL` only:
on macOS unrar decodes old RAR 4.x names (no Unicode name, code page bytes such as CP949/Shift_JIS) as UTF-8 and
stops at the first invalid byte, so such names came out empty. With the patch the raw bytes are kept
(U+FFFE mark + bytes 0x80–0xFF mapped to U+E080–U+E0FF, the same scheme unrar uses on other Unix systems);
`Jjokview/CUnrar/jv_unrar.cpp` turns them back into bytes and the app detects the code page.
Re-apply after updating: `cd ThirdParty && patch -p1 < patches/unrar-apple-oem-names.patch`.

## Build

Static library target `unrar` in `project.yml`: the files of the makefile's `lib` target (`OBJECTS` + `LIB_OBJ`),
`-DRARDLL -DSILENT -D_FILE_OFFSET_BITS=64 -D_LARGEFILE_SOURCE -DRAR_SMP`, `-O2`, C++11, warnings off (`-w`) for these
files only. Our wrapper `Jjokview/CUnrar/jv_unrar.cpp` is built into the same library.

## Updating (check at every release)

Check https://www.rarlab.com/rar_add.htm for a newer stable `unrarsrc` before each release. UnRAR has had security
fixes (e.g. 2022 CVE-2022-30333 path traversal on Unix, 2023 CVE-2023-40477 RAR4 recovery volume buffer overflow).
To update: download into an empty folder, check the version in `version.hpp` and the makefile `lib` file list,
replace the files here, re-apply the patch, update this file (version, SHA-256), run the tests (`UnrarTests`).
