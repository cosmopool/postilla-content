# `.tilla` story file

One story in a single standalone file: its metadata, every paragraph in Italian and Portuguese, the spans and the narration's sentence times. The app downloads it and writes it into its database, replacing that story's rows. The narration is a separate `.opus` file (Opus, 16 kbps, mono); this file only holds the times into it.

The file is shipped gzip-compressed (`.tilla.gz`, RFC 1952). Everything below describes the decompressed bytes.

The same layout is in machine-readable form in [tilla.ksy](tilla.ksy) (Kaitai Struct).

## Encoding

- Big-endian (network byte order) throughout.
- `u8`, `u16`, `u32`: unsigned integers of 1, 2 and 4 bytes.
- `str`: `u32` byte length, then that many bytes of UTF-8. No terminator.
- `blob`: `u32` byte length, then that many raw bytes.
- No padding, no alignment, no field names, no separators. Fields follow each other in the order given.

## Layout

### Header

| Offset | Size | Field | Type | Value |
|---|---|---|---|---|
| 0 | 5 | `magic` | bytes | ASCII `TILLA` (`54 49 4C 4C 41`) |
| 5 | 1 | `version` | `u8` | Format version. This document describes `1` |

### Story

Starts at offset 6.

| Field | Type | Meaning (same as `story` in [CONTRACT.md](CONTRACT.md)) |
|---|---|---|
| `id` | 16 bytes | The story UUID, its 32 hex digits as 16 bytes in written order (`d0159518-99cc-…` → `D0 15 95 18 99 CC …`) |
| `title` | `str` | Title |
| `subtitle` | `str` | Subtitle |
| `level` | `u8` | 1 A1 · 2 A2 · 3 B1 · 4 B2 |
| `genre` | `str` | A `genre.id` |
| `work` | `str` | Work name; `''` outside a work |
| `part` | `u16` | Part of the work; 0 outside a work |
| `words` | `u16` | Italian words in the story |
| `minutes` | `u16` | Reading time |
| `paragraph_count` | `u16` | Number of paragraph records that follow |

### Paragraph

Repeated `paragraph_count` times, in reading order. A paragraph's `pos` is its index in this list, starting at 0.

| Field | Type | Meaning (same as `paragraph` in [CONTRACT.md](CONTRACT.md)) |
|---|---|---|
| `it` | `str` | Italian text |
| `pt` | `str` | Portuguese text |
| `words` | `u16` | Italian words in the paragraph |
| `it_words` | `blob` | Italian word spans |
| `it_sents` | `blob` | Italian sentence spans |
| `pt_sents` | `blob` | Portuguese sentence spans |
| `it_sent_times` | `blob` | When each Italian sentence is spoken in the story's `.opus` |

- Spans: `(start, end)` pairs of `u16`, 4 bytes per pair, in UTF-16 units of the paragraph text, `end` exclusive. The same bytes as the `paragraph` columns of the same name.
- `it_sent_times`: `(start_ms, end_ms)` pairs of `u32`, 8 bytes per pair, milliseconds from the start of the story's `.opus`, `end_ms` exclusive. Pair *i* belongs to sentence *i* of `it_sents`.

The file ends right after the last paragraph.

## Reader rules

A reader rejects the whole file, and writes nothing, when any of these fail:

1. The first 5 bytes are `TILLA`.
2. `version` is one it knows. An unknown version is never read "best effort".
3. Every length fits in the bytes left in the file, and no bytes are left after the last paragraph.
4. Every `str` is valid UTF-8.
5. `level` is 1 to 4.
6. Span blob lengths are multiples of 4; `it_sent_times` lengths are multiples of 8.
7. `it_sents` and `pt_sents` have the same number of pairs, and `it_sent_times` has as many pairs as `it_sents`.
8. Every span has `start <= end <= ` the text's length in UTF-16 units. Every time pair has `start_ms <= end_ms`.

Past these checks the file is trusted: the app writes the story and its paragraphs in one transaction, replacing any rows with the same `story.id`.

## Versions

Any change to the layout (a field added, removed, reordered or retyped) bumps `version` and is recorded here. A reader keeps reading every version it shipped with. `version` is a `u8`, so the format has room for 255 versions (`0` is never used).

| Version | Change |
|---|---|
| 1 | First version |

## Example

The start of a file for a one-paragraph story, sizes in brackets:

```
54 49 4C 4C 41             magic "TILLA"
01                         version 1
D0 15 95 18 99 CC 46 F0    id d0159518-99cc-46f0-
BE F2 B5 B6 F6 F9 A7 6D       bef2-b5b6f6f9a76d
00 00 00 14                title length 20
49 6C 20 74 72 65 6E 6F …  "Il treno per Bologna"
…                          subtitle, level, genre, work, part, words, minutes
00 01                      paragraph_count 1
00 00 00 1C                it length 28 (UTF-8 bytes; "è" takes 2)
53 6F 6E 6F 20 6C 65 20 …  "Sono le otto. Ana è a Roma."
…                          pt, words, it_words
00 00 00 08                it_sents: 2 pairs
00 00 00 0D                  (0, 13)  "Sono le otto."
00 0E 00 1B                  (14, 27) "Ana è a Roma."
…                          pt_sents
00 00 00 10                it_sent_times: 2 pairs
00 00 00 00 00 00 05 DC      (0 ms, 1500 ms)
00 00 06 40 …                (1600 ms, …) second sentence
```
