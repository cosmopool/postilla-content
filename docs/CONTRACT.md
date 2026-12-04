# Package contract

What the Postilla app reads from the databases built here (ARQ-07). An incompatible change to this file bumps the package's major version (ARQ-12).

```
zig build run -- fetch             downloads the sources into data/, from their archive (Sources)
zig build run -- fetch upstream    downloads them from upstream instead, unchecked
zig build run -- dict              out/dict.db
zig build run -- stories           out/stories.db
zig build run -- pack [p]          out/<package>-<version>.db.gz and out/SHA256SUMS (only package p, if given)
zig build test
```

## Packages

| File | What it is |
|---|---|
| `dict-1.2.1.db.gz` | Dictionary, gzip -9 (v1; zstd comes back later) |
| `stories-2.0.0.db.gz` | Stories and translations, gzip -9 |
| `SHA256SUMS` | sha256 of each package's `.db` and `.db.gz` |

Each package's version is in `meta.version` and in the file name.

## Publishing

Only `dict` is published, to the public R2 bucket the stories live in (postilla-backend `docs/specification.md`); the app and the backend read only R2. This replaces the GitHub Releases manifest on Pages (ARQ-06, ARQ-20) for delivery. `tools/publish_dict.sh <dict-X.Y.Z.db.gz>` does it, in this order:

1. Uploads `dict/<sha256>.db.gz`, `sha256` being the `.db.gz`'s. A key is never overwritten: if it is already there with another size, the script fails.
2. Only then overwrites `dict/latest`: one ASCII line, the lowercase hex sha256, a space, the `.db.gz`'s size in bytes and `\n`.

```
3f2a…c9e1 22829235
```

Uploading the file before the pointer means a reader that sees a new `dict/latest` always finds its file. The `.gz` goes up with `Content-Type: application/gzip`, `Cache-Control: public, max-age=31536000, immutable` and no `Content-Encoding`; `dict/latest` with `Cache-Control: no-cache`.

The `release` workflow runs it: a `dict-vX.Y.Z` tag (its version must match `version` in `src/dict.zig`) builds, tests and packs the dictionary, keeps it in the tag's GitHub Release as an archive, and publishes it to staging's bucket; running the workflow by hand with the tag (`gh workflow run release -f tag=dict-vX.Y.Z`) publishes that same `.gz` to production after checking it against the Release's `SHA256SUMS`. Each GitHub environment (`staging`, `production`) holds `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY` and `R2_BUCKET`, from postilla-backend's `infra` (`tofu output -raw content_build_env_staging` and `content_build_env`). R2 tokens cover a whole bucket, not a prefix: the build writes only under `dict/` and never touches `stories/`, which is the backend's.

## Sources

`dict` reads the five files in `sources` (`src/main.zig`). kaikki and WikDict have no dated URL and replace their files about once a month, so builds do not read them from upstream. A GitHub Release of this repository, `sources-YYYY-MM-DD`, keeps a copy of each file. `archive` in `src/main.zig` names that Release, and each source's `sha256` pins its file. `fetch` downloads from the Release, keeps a file in `data/` whose sha256 already matches, and fails if a download does not match. Every build, local or in CI, therefore reads the same files until a commit changes them. `meta` records each file's URL and sha256.

To take newer data, run `gh workflow run sources`. It downloads every source from upstream (`fetch upstream`) and keeps them in a new Release, `sources-<today>`, whose notes list each file's sha256. Then, in one commit, point `archive` and each `sha256` in `src/main.zig` at the new Release.

## `dict`

```sql
CREATE TABLE meta  (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE entry (id INTEGER PRIMARY KEY, word TEXT NOT NULL, word_norm TEXT NOT NULL,
                    pos TEXT NOT NULL, band INTEGER NOT NULL, data TEXT NOT NULL);
CREATE TABLE form  (form TEXT NOT NULL, form_norm TEXT NOT NULL, entry_id INTEGER NOT NULL);
-- indexes: entry(word), entry(word_norm), form(form), form(form_norm)
```

- `entry`: one row per lemma and word class. Wiktionary splits some lemmas into sections (one per valency, gender, plural or meaning); since 1.2.0 they are joined into that one row, with the senses of the section with the most senses first (`corrections.tsv` can keep the Wiktionary order). `word` in its original spelling; `word_norm` lowercase with accents stripped (ARQ-63).
- `pos`: the word class in Italian (`sostantivo`, `verbo`, `aggettivo`, `avverbio`, `nome proprio`, `locuzione`…).
- `band`: NVdB band (ARQ-64): 0 outside · 1 fondamentale · 2 alto uso · 3 alta disponibilità. There is no rank within a band: the NVdB only publishes the bands.
- `form`: form → lemma, including the lemma itself ("legno" → *legno*), forms from the conjugation tables with a clitic ("si siede" → *sedersi*), the participle and the gerund. A form can lead to more than one lemma ("porta" → *portare*, *porgere*).
- `entry.id` changes on every build: the app never stores it (ARQ-35).
- `meta`: `version`, `wiktionary_dump` (dump date, YYYY-MM-DD), `build_date` (the day the build ran, UTC, YYYY-MM-DD; since 1.1.1), `license`, `attribution`, and one `source.<file>` row per source, with URL and sha256.

`entry.data` is JSON. Fields with no data are omitted.

| Field | Type | Entry section |
|---|---|---|
| `word`, `pos` | text | Lemma and Classe |
| `tags` | list: `maschile`, `femminile`, `invariabile`; in a joined entry, only what its sections agree on | Classe |
| `valency` | `transitivo` · `intransitivo` · `intransitivo pronominale` · `riflessivo` · `ausiliare`; when a joined entry's sections differ, their values joined with ` e ` ("intransitivo e ausiliare") | Classe (verb) |
| `aux` | `avere` · `essere` | Classe (verb) |
| `flex` | list of `{form, tags, senses?}`; `tags` such as "plurale", "femminile singolare"; `senses` (since 1.2.0): the numbers of the senses the form holds for, from 1, omitted when it holds for all. An invariable section of a joined entry gives the word itself as its plural | Flessione |
| `syll` | list of syllables, with the stress accent | Sillabazione |
| `ipa` | text | Pronuncia |
| `gloss` | up to 3 Portuguese translations | Glosa PT |
| `gloss_src` | `wikt` · `wikdict` · `pivo-en` · `correzione` | (credit) |
| `senses` | list of `{gloss, labels?, examples?}`; `labels` are abbreviations (`fig.`, `med.`). Where a joined entry's sections differ, each sense's labels start with its section's: valency (`tr.`, `intr.`, `intr. pron.`, `rifl.`, `aus.`), gender (`m.`, `f.`, `m. e f.`), plural (`inv.`, `pl. bracci`) | Significati |
| `conj` | list of `{tense, person, forms}`; `tense` 1 presente · 2 passato prossimo · 3 imperfetto · 4 futuro · 5 imperativo; `person` 1 io … 6 loro; in the imperative, the `forms` of `person` 2 include the negative ("non parlare") | Coniugazione |
| `participle`, `gerund` | text | Coniugazione |
| `etym` | text; a joined entry's different etymologies are separated by a blank line | Etimologia |
| `syn`, `ant`, `derived` | list of `{word, note?}` | Sinonimi, Contrari, Parole derivate |
| `related`, `confusables` | list of words | Termini correlati, Da non confondere con |
| `altered` | list of `{word, kind}`; `kind` `diminutivo` · `accrescitivo` · `vezzeggiativo` · `peggiorativo` | Alterati |

## `stories`

```sql
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE genre (id TEXT PRIMARY KEY, name_pt TEXT NOT NULL, name_it TEXT NOT NULL);
CREATE TABLE story (id TEXT PRIMARY KEY, title TEXT NOT NULL, subtitle TEXT NOT NULL,
  level INTEGER NOT NULL, genre TEXT NOT NULL, work TEXT NOT NULL, part INTEGER NOT NULL,
  words INTEGER NOT NULL, minutes INTEGER NOT NULL);
CREATE TABLE paragraph (story_id TEXT NOT NULL, pos INTEGER NOT NULL,
  it TEXT NOT NULL, pt TEXT NOT NULL, words INTEGER NOT NULL,
  it_words BLOB NOT NULL, it_sents BLOB NOT NULL, pt_sents BLOB NOT NULL,
  PRIMARY KEY (story_id, pos)) WITHOUT ROWID;
```

- `story.id`: fixed UUID, written in the source (ARQ-36). `level`: 1 A1 · 2 A2 · 3 B1 · 4 B2.
- `work` and `part`: a work split into parts ("Pinocchio", 1). Outside a work: `''` and 0 (LEI-10).
- `minutes`: words ÷ the level's reading speed (A1 60, A2 80, B1 100, B2 120 words/min), rounded up.
- `paragraph.pos`: the paragraph's position, starting at 0.
- Spans (ARQ-50): `(start, end)` pairs as big-endian (network byte order) u16, 4 bytes per pair, in **UTF-16 units** of the paragraph text (the way Dart indexes a `String`). `it_words`: Italian words; `it_sents` and `pt_sents`: sentences, aligned 1:1 (TRA-08). There are no Portuguese word spans: nothing in the app taps a Portuguese word (TRA-04).
- Word: letters and digits; an apostrophe or hyphen between letters joins (*l'aria*, *c'è*, *porta-finestra*); a trailing apostrophe stays in truncations (*po'*, *va'*). Punctuation is never a word. `words` counts these words.

## Story files (`.tilla`)

Each story is also published on its own, as `.tilla.gz` (text, translation, spans and sentence times) plus `.opus` (narration). The app downloads them and writes the story into its database, replacing that story's rows. The same build writes both these files and `stories.db` from the same sources, so a story's rows are the same whichever one the app got them from. Format in [TILLA.md](TILLA.md).

## Story source format

`stories/<slug>.txt`:

```
uuid: d0159518-99cc-46f0-bef2-b5b6f6f9a76d
title: Il treno per Bologna
subtitle: Marta va a trovare la nonna dopo due anni.
level: A2
genre: viaggio
work: Pinocchio        (optional, together with part)
part: 1

Italian sentence.
Another sentence.
--
Portuguese sentence.
Another sentence.

(next paragraph)
```

One sentence per line; each paragraph must have as many Italian lines as Portuguese lines, or the build fails. `stories/genres.txt`: `id | PT name | IT name`.

## Hand-written source files

| File | What it is |
|---|---|
| `nvdb.tsv` | NVdB (De Mauro, 2016): lemma, homograph, classes, band. Extracted once from the Internazionale PDF by `tools/nvdb_extract.py` (band from the font: bold, regular, italic) |
| `corrections.tsv` | lemma, class, field, value. `gloss` field: translations separated by ` \| `. `order` field: `wiktionary` keeps the Wiktionary order of a split lemma's sections. `syn`, `ant`, `derived` fields: the only words that stay in that list, separated by ` \| ` |
