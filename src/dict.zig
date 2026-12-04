//! Steps 2–6 of the dictionary pipeline: reads the kaikki JSONL (it.wiktionary), the wikitext,
//! the PT gloss sources and the NVdB, and writes `out/dict.db`. Fields in dictionary.md.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const base = @import("main.zig");
const Db = base.Db;

pub const version = "1.2.1";
const out_path = "out/dict.db";

pub fn build(io: Io, gpa: Allocator) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    std.debug.print("wikitext…\n", .{});
    const wiki = try readWikitext(io, arena);
    std.debug.print("  {d} pages with rel/alter/noconf\n", .{wiki.count()});

    std.debug.print("en.wiktionary (pivot)…\n", .{});
    const en = try readEnglishGlosses(io, gpa, arena);
    std.debug.print("  {d} lemmas with an English gloss\n", .{en.count()});

    std.debug.print("NVdB…\n", .{});
    const nvdb = try readNvdb(io, arena);

    const corrections = try readCorrections(io, arena);

    try Io.Dir.cwd().createDirPath(io, "out");
    Io.Dir.cwd().deleteFile(io, out_path) catch {};
    const db = try Db.open(out_path);
    defer db.close();
    try db.exec(schema);

    const glosses: Glosses = try .open(en);
    defer glosses.close();

    std.debug.print("kaikki it…\n", .{});
    try readEntries(io, gpa, db, wiki, glosses, nvdb, corrections);
    const joined = try mergeSections(gpa, db, corrections);
    std.debug.print("  {d} lemmas in sections joined ({d} rows)\n", .{ joined.lemmas, joined.rows });

    try writeMeta(io, db, arena);
    std.debug.print("indexes and VACUUM…\n", .{});
    try db.exec(indexes);
    try db.exec("VACUUM");
}

const schema =
    \\PRAGMA journal_mode = OFF;
    \\PRAGMA synchronous = OFF;
    \\CREATE TABLE meta  (key TEXT PRIMARY KEY, value TEXT NOT NULL);
    \\CREATE TABLE entry (id INTEGER PRIMARY KEY, word TEXT NOT NULL, word_norm TEXT NOT NULL,
    \\                    pos TEXT NOT NULL, band INTEGER NOT NULL, data TEXT NOT NULL);
    \\CREATE TABLE form  (form TEXT NOT NULL, form_norm TEXT NOT NULL, entry_id INTEGER NOT NULL);
;

const indexes =
    \\CREATE INDEX entry_word ON entry(word);
    \\CREATE INDEX entry_word_norm ON entry(word_norm);
    \\CREATE INDEX form_form ON form(form);
    \\CREATE INDEX form_form_norm ON form(form_norm);
;

// ---------------------------------------------------------------- kaikki JSONL (input)

const Str = []const u8;
const KForm = struct { form: Str = "", tags: []const Str = &.{}, raw_tags: []const Str = &.{}, source: Str = "" };
const KLink = struct { word: Str = "", tags: []const Str = &.{}, raw_tags: []const Str = &.{} };
const KWord = struct { word: Str = "" };
const KText = struct { text: Str = "" };
const KName = struct { name: Str = "" };
const KSense = struct {
    glosses: []const Str = &.{},
    tags: []const Str = &.{},
    raw_tags: []const Str = &.{},
    topics: []const Str = &.{},
    examples: []const KText = &.{},
    form_of: []const KWord = &.{},
    alt_of: []const KWord = &.{},
    categories: []const KName = &.{},
};
const KEntry = struct {
    word: Str = "",
    pos: Str = "",
    tags: []const Str = &.{},
    forms: []const KForm = &.{},
    senses: []const KSense = &.{},
    hyphenations: []const struct { parts: []const Str = &.{} } = &.{},
    sounds: []const struct { ipa: Str = "" } = &.{},
    etymology_texts: []const Str = &.{},
    synonyms: []const KLink = &.{},
    antonyms: []const KLink = &.{},
    derived: []const KLink = &.{},
    categories: []const KName = &.{},
    translations: []const struct { lang_code: Str = "", word: Str = "" } = &.{},
};

// ---------------------------------------------------------------- entry (output, entry.data)

const Link = struct { word: Str, note: ?Str = null };
const Altered = struct { word: Str, kind: Str };
/// `senses`: the numbers (from 1) of the senses the form holds for; null when it holds for all.
const Flex = struct { form: Str, tags: Str, senses: ?[]const u16 = null };
const Sense = struct { gloss: Str, labels: ?[]const Str = null, examples: ?[]const Str = null };
const Conj = struct { tense: u8, person: u8, forms: []const Str };

/// One `entry.data` row. An empty field is null and is not written.
const Data = struct {
    word: Str,
    pos: Str,
    tags: ?[]const Str = null,
    valency: ?Str = null,
    aux: ?Str = null,
    flex: ?[]const Flex = null,
    syll: ?[]const Str = null,
    ipa: ?Str = null,
    gloss: ?[]const Str = null,
    gloss_src: ?Str = null,
    senses: []const Sense,
    conj: ?[]const Conj = null,
    participle: ?Str = null,
    gerund: ?Str = null,
    etym: ?Str = null,
    syn: ?[]const Link = null,
    ant: ?[]const Link = null,
    derived: ?[]const Link = null,
    related: ?[]const Str = null,
    altered: ?[]const Altered = null,
    confusables: ?[]const Str = null,
};

fn orNull(comptime T: type, s: []const T) ?[]const T {
    return if (s.len == 0) null else s;
}

// ---------------------------------------------------------------- fixed tables

const Pair = struct { Str, Str };

/// kaikki `pos` → Italian word class. Outside the table, the entry is not kept.
const pos_names = std.StaticStringMap(Str).initComptime(.{
    .{ "noun", "sostantivo" },                 .{ "verb", "verbo" },
    .{ "adj", "aggettivo" },                   .{ "adv", "avverbio" },
    .{ "name", "nome proprio" },               .{ "phrase", "locuzione" },
    .{ "adv_phrase", "locuzione avverbiale" }, .{ "prep_phrase", "locuzione prepositiva" },
    .{ "abbrev", "abbreviazione" },            .{ "prefix", "prefisso" },
    .{ "suffix", "suffisso" },                 .{ "affix", "affisso" },
    .{ "intj", "interiezione" },               .{ "pron", "pronome" },
    .{ "conj", "congiunzione" },               .{ "prep", "preposizione" },
    .{ "article", "articolo" },                .{ "num", "numerale" },
    .{ "symbol", "simbolo" },                  .{ "character", "carattere" },
    .{ "particle", "particella" },
});

/// Entry tags shown on the word-class line.
const entry_tags = std.StaticStringMap(Str).initComptime(.{
    .{ "masculine", "maschile" }, .{ "feminine", "femminile" }, .{ "invariable", "invariabile" },
});

/// Verb valency, from the entry's categories.
const valency_cats = [_]Pair{
    .{ "Verbi intransitivi pronominali_in_italiano", "intransitivo pronominale" },
    .{ "Verbi riflessivi_in_italiano", "riflessivo" },
    .{ "Verbi transitivi_in_italiano", "transitivo" },
    .{ "Verbi intransitivi_in_italiano", "intransitivo" },
    .{ "Verbi ausiliari_in_italiano", "ausiliare" },
};

/// Register and domain labels → Italian abbreviation (dictionary.md, Significati).
/// An unmapped value is counted in the report and left out.
const labels = std.StaticStringMap(Str).initComptime(.{
    // senses[].tags
    .{ "figuratively", "fig." },     .{ "broadly", "estens." },       .{ "rare", "raro" },
    .{ "archaic", "ant." },          .{ "obsolete", "obsol." },       .{ "slang", "gerg." },
    .{ "literary", "letter." },      .{ "pejorative", "spreg." },     .{ "regional", "region." },
    .{ "vulgar", "volg." },          .{ "neologism", "neol." },       .{ "literally", "lett." },
    .{ "colloquial", "colloq." },    .{ "offensive", "offens." },     .{ "informal", "inform." },
    .{ "formal", "form." },          .{ "diminutive", "dim." },       .{ "augmentative", "accr." },
    .{ "toponymic", "topon." },
    // senses[].raw_tags
    .{ "familiare", "fam." },        .{ "forestierismo", "forest." }, .{ "scherzoso", "scherz." },
    .{ "popolare", "pop." },         .{ "toscano", "tosc." },         .{ "diritto", "dir." },
    .{ "gastronomia", "gastr." },    .{ "professione", "profess." },  .{ "scuola", "scuola" },
    .{ "pittura", "pitt." },         .{ "enologia", "enol." },        .{ "burocrazia", "burocr." },
    .{ "metrica", "metr." },         .{ "giochi", "giochi" },         .{ "uso letterario", "letter." },
    .{ "ironico", "iron." },         .{ "arcaico", "ant." },          .{ "settentrionale", "sett." },
    .{ "cinema", "cine." },          .{ "dialettale", "dial." },      .{ "televisione", "tv" },
    .{ "poetico", "poet." },         .{ "nautica", "naut." },         .{ "estensione", "estens." },
    .{ "figurato", "fig." },         .{ "giornalismo", "giorn." },    .{ "romanesco", "roman." },
    .{ "cucina", "cucina" },         .{ "inglesismo", "ingl." },      .{ "eufemismo", "eufem." },
    .{ "disusato", "disus." },       .{ "dispregiativo", "spreg." },  .{ "meridionale", "merid." },
    .{ "estensivo", "estens." },     .{ "figurativo", "fig." },       .{ "letterale", "lett." },
    .{ "non comune", "raro" },
    // senses[].topics
    .{ "medicine", "med." },         .{ "chemistry", "chim." },       .{ "biology", "biol." },
    .{ "physics", "fis." },          .{ "economics", "econ." },       .{ "technology", "tecn." },
    .{ "zoology", "zool." },         .{ "engineering", "ingegn." },   .{ "history", "stor." },
    .{ "botany", "bot." },           .{ "geography", "geogr." },      .{ "mathematics", "mat." },
    .{ "heraldry", "arald." },       .{ "politics", "polit." },       .{ "architecture", "archit." },
    .{ "informatics", "inform." },   .{ "religion", "relig." },       .{ "philosophy", "filos." },
    .{ "mechanics", "mecc." },       .{ "electronics", "elettron." }, .{ "commerce", "comm." },
    .{ "linguistics", "ling." },     .{ "pharmacology", "farm." },    .{ "sports", "sport" },
    .{ "anatomy", "anat." },         .{ "music", "mus." },            .{ "biochemistry", "biochim." },
    .{ "finance", "fin." },          .{ "psychology", "psicol." },    .{ "sociology", "sociol." },
    .{ "ornithology", "ornit." },    .{ "physiology", "fisiol." },    .{ "arts", "arte" },
    .{ "military", "mil." },         .{ "Christianity", "crist." },   .{ "electrical-engineering", "elettr." },
    .{ "geology", "geol." },         .{ "navy", "mar." },             .{ "geometry", "geom." },
    .{ "literature", "lett." },      .{ "statistics", "stat." },      .{ "mammalogy", "zool." },
    .{ "astronomy", "astron." },     .{ "clothing", "abbigl." },      .{ "aeronautics", "aeron." },
    .{ "agriculture", "agr." },      .{ "anthropology", "antrop." },  .{ "construction", "edil." },
    .{ "entomology", "entom." },     .{ "metallurgy", "metall." },    .{ "sexuality", "sess." },
    .{ "color", "colore" },          .{ "surgery", "chir." },         .{ "mineralogy", "miner." },
    .{ "psychiatry", "psich." },     .{ "cinematography", "cine." },  .{ "grammar", "gramm." },
    .{ "theater", "teatro" },        .{ "psychoanalysis", "psicoan." }, .{ "textiles", "tess." },
    .{ "soccer", "calcio" },         .{ "mythology", "mitol." },      .{ "ichthyology", "ittiol." },
    .{ "arithmetic", "aritm." },     .{ "archaeology", "archeol." },  .{ "ecology", "ecol." },
    .{ "weaponry", "armi" },         .{ "meteorology", "meteor." },   .{ "typography", "tipogr." },
    .{ "herpetology", "zool." },     .{ "paleontology", "paleont." }, .{ "ethnology", "etnol." },
    .{ "photography", "fot." },      .{ "carpentry", "falegn." },     .{ "numismatics", "numism." },
    .{ "poetry", "poes." },          .{ "hydraulics", "idraul." },    .{ "dance", "danza" },
    .{ "card-games", "giochi" },     .{ "biotechnology", "biotecn." },
});

/// Imperative person, from the raw_tag (its tags carry no person).
const imper_person = std.StaticStringMap(u8).initComptime(.{
    .{ "tu", 2 }, .{ "lui/lei", 3 }, .{ "noi", 4 }, .{ "voi", 5 }, .{ "essi/esse", 6 },
});

const altered_kinds = [_]Pair{
    .{ "{{Dim", "diminutivo" },     .{ "{{Accr", "accrescitivo" },
    .{ "{{Vezz", "vezzeggiativo" }, .{ "{{Pegg", "peggiorativo" },
};

fn has(list: []const Str, s: Str) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

// ---------------------------------------------------------------- step 3: wikitext

const Wiki = struct { related: []const Str, altered: []const Altered, confusables: []const Str };
const WikiMap = std.StringHashMapUnmanaged(Wiki);

/// Reads `{{-rel-}}`, `{{-alter-}}` and `{{-noconf-}}` from each page's `{{-it-}}` section.
fn readWikitext(io: Io, arena: Allocator) !WikiMap {
    var map: WikiMap = .empty;
    const file = try Io.Dir.cwd().openFile(io, "data/itwiktionary-pages-articles.xml.bz2", .{});
    defer file.close(io);
    var fbuf: [1 << 16]u8 = undefined;
    var fr = file.reader(io, &fbuf);
    const bz = try arena.create(Bz2Reader);
    try bz.init(&fr.interface);
    defer bz.deinit();

    var page: std.ArrayList(u8) = .empty;
    var line: Io.Writer.Allocating = .init(arena);
    var in_page = false;
    while (true) {
        line.clearRetainingCapacity();
        _ = bz.reader.streamDelimiter(&line.writer, '\n') catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        bz.reader.toss(1);
        const l = line.written();
        const t = std.mem.trim(u8, l, " ");
        if (std.mem.eql(u8, t, "<page>")) {
            in_page = true;
            page.clearRetainingCapacity();
        } else if (std.mem.eql(u8, t, "</page>")) {
            in_page = false;
            try parsePage(arena, &map, page.items);
        } else if (in_page) {
            try page.appendSlice(arena, l);
            try page.append(arena, '\n');
        }
    }
    return map;
}

fn between(s: Str, a: Str, b: Str) ?Str {
    const i = std.mem.indexOf(u8, s, a) orelse return null;
    const rest = s[i + a.len ..];
    const j = std.mem.indexOf(u8, rest, b) orelse return null;
    return rest[0..j];
}

fn parsePage(arena: Allocator, map: *WikiMap, page: Str) !void {
    if (!std.mem.eql(u8, between(page, "<ns>", "</ns>") orelse return, "0")) return;
    const title = between(page, "<title>", "</title>") orelse return;
    const text_start = std.mem.indexOf(u8, page, "<text") orelse return;
    const body = page[text_start..];
    const it_at = std.mem.indexOf(u8, body, "== {{-it-}} ==") orelse return;
    var section = body[it_at + 14 ..];
    // The Italian section ends at the next language heading.
    if (std.mem.indexOf(u8, section, "\n== {{-")) |end| section = section[0..end];

    var related: std.ArrayList(Str) = .empty;
    var altered: std.ArrayList(Altered) = .empty;
    var confusables: std.ArrayList(Str) = .empty;
    const Kind = enum { none, rel, alter, noconf };
    var kind: Kind = .none;
    var lines = std.mem.splitScalar(u8, section, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, l, "{{-") and std.mem.indexOf(u8, l, "-}}") != null) {
            kind = if (std.mem.startsWith(u8, l, "{{-rel-}}")) .rel //
                else if (std.mem.startsWith(u8, l, "{{-alter-}}")) .alter //
                else if (std.mem.startsWith(u8, l, "{{-noconf-}}")) .noconf //
                else .none;
            continue;
        }
        if (kind == .none or !std.mem.startsWith(u8, l, "*")) continue;
        var alt_kind: Str = "";
        for (altered_kinds) |ak| if (std.mem.indexOf(u8, l, ak[0]) != null) {
            alt_kind = ak[1];
        };
        var rest = l;
        while (std.mem.indexOf(u8, rest, "[[")) |a| {
            rest = rest[a + 2 ..];
            const b = std.mem.indexOf(u8, rest, "]]") orelse break;
            var target = rest[0..b];
            rest = rest[b + 2 ..];
            if (std.mem.indexOfScalar(u8, target, '|')) |p| target = target[0..p];
            if (std.mem.indexOfScalar(u8, target, '#')) |p| target = target[0..p];
            if (target.len == 0 or std.mem.indexOfScalar(u8, target, ':') != null) continue;
            const w = try unescapeXml(arena, target);
            switch (kind) {
                .rel => try related.append(arena, w),
                .noconf => try confusables.append(arena, w),
                .alter => if (alt_kind.len > 0) try altered.append(arena, .{ .word = w, .kind = alt_kind }),
                .none => unreachable,
            }
        }
    }
    if (related.items.len + altered.items.len + confusables.items.len == 0) return;
    try map.put(arena, try unescapeXml(arena, title), .{
        .related = related.items,
        .altered = altered.items,
        .confusables = confusables.items,
    });
}

fn unescapeXml(arena: Allocator, s: Str) !Str {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return arena.dupe(u8, s);
    const ents = [_]Pair{ .{ "&amp;", "&" }, .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&quot;", "\"" }, .{ "&#039;", "'" } };
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < s.len) {
        for (ents) |e| if (std.mem.startsWith(u8, s[i..], e[0])) {
            try out.appendSlice(arena, e[1]);
            i += e[0].len;
            continue :outer;
        };
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

/// bzip2 decompression as a `std.Io.Reader`, on top of libbz2. The dump has a single stream.
const Bz2Reader = struct {
    const c = @import("c");
    in: *Io.Reader,
    strm: c.bz_stream,
    buf: [1 << 18]u8,
    done: bool,
    reader: Io.Reader,

    fn init(self: *Bz2Reader, in: *Io.Reader) !void {
        self.in = in;
        self.done = false;
        self.strm = std.mem.zeroes(c.bz_stream);
        if (c.BZ2_bzDecompressInit(&self.strm, 0, 0) != c.BZ_OK) return error.Bzip2;
        self.reader = .{ .vtable = &.{ .stream = stream }, .buffer = &self.buf, .seek = 0, .end = 0 };
    }

    fn deinit(self: *Bz2Reader) void {
        _ = c.BZ2_bzDecompressEnd(&self.strm);
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *Bz2Reader = @alignCast(@fieldParentPtr("reader", r));
        if (self.done) return error.EndOfStream;
        const dest = limit.slice(try w.writableSliceGreedy(1));
        while (true) {
            if (self.in.bufferedLen() == 0) {
                self.in.fillMore() catch |e| switch (e) {
                    error.EndOfStream => {},
                    else => return error.ReadFailed,
                };
            }
            const avail = self.in.buffered();
            self.strm.next_in = @constCast(avail.ptr);
            self.strm.avail_in = @intCast(avail.len);
            self.strm.next_out = dest.ptr;
            self.strm.avail_out = @intCast(dest.len);
            const rc = c.BZ2_bzDecompress(&self.strm);
            self.in.toss(avail.len - self.strm.avail_in);
            const n = dest.len - self.strm.avail_out;
            if (rc == c.BZ_STREAM_END) self.done = true else if (rc != c.BZ_OK) return error.ReadFailed;
            if (n > 0) {
                w.advance(n);
                return n;
            }
            if (self.done or avail.len == 0) return error.EndOfStream;
        }
    }
};

// ---------------------------------------------------------------- step 4: PT gloss

const EnMap = std.StringHashMapUnmanaged([]const Str);

/// en.wiktionary: "lemma\x00class" → first gloss of the first two senses (only sost., verbo, agg., avv.).
fn readEnglishGlosses(io: Io, gpa: Allocator, arena: Allocator) !EnMap {
    var map: EnMap = .empty;
    const lines = try arena.create(base.GzLines);
    try lines.open(io, gpa, "data/kaikki-en-it.jsonl.gz");
    defer lines.close(io);
    const E = struct {
        word: Str = "",
        pos: Str = "",
        senses: []const struct { glosses: []const Str = &.{}, tags: []const Str = &.{} } = &.{},
    };
    var line_arena: std.heap.ArenaAllocator = .init(gpa);
    defer line_arena.deinit();
    while (try lines.next()) |line| {
        _ = line_arena.reset(.retain_capacity);
        const la = line_arena.allocator();
        const e = std.json.parseFromSliceLeaky(E, la, line, .{ .ignore_unknown_fields = true }) catch continue;
        const pos = enPos(e.pos) orelse continue;
        var gl: std.ArrayList(Str) = .empty;
        var taken: usize = 0;
        for (e.senses) |s| {
            if (taken == 2) break;
            if (has(s.tags, "form-of") or s.glosses.len == 0) continue;
            taken += 1;
            try gl.append(arena, try arena.dupe(u8, s.glosses[0]));
        }
        if (gl.items.len == 0) continue;
        const key = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ e.word, pos });
        const got = try map.getOrPut(arena, key);
        if (!got.found_existing) got.value_ptr.* = gl.items;
    }
    return map;
}

fn enPos(p: Str) ?Str {
    const m = std.StaticStringMap(Str).initComptime(.{
        .{ "noun", "sostantivo" }, .{ "verb", "verbo" }, .{ "adj", "aggettivo" }, .{ "adv", "avverbio" },
    });
    return m.get(p);
}

const Glosses = struct {
    itpt: Db,
    enpt: Db,
    q_itpt: base.Stmt,
    q_enpt: base.Stmt,
    en: EnMap,

    fn open(en: EnMap) !Glosses {
        // WikDict has no index: copy it into memory and index by `written_rep`.
        const itpt = try Db.open(":memory:");
        try itpt.exec(
            \\ATTACH 'file:data/wikdict-it-pt.sqlite3?mode=ro' AS src;
            \\CREATE TABLE translation AS SELECT lexentry, trans_list, score, importance, written_rep FROM src.translation;
            \\CREATE INDEX t_rep ON translation(written_rep);
            \\DETACH src;
        );
        const enpt = try Db.open(":memory:");
        try enpt.exec(
            \\ATTACH 'file:data/wikdict-en-pt.sqlite3?mode=ro' AS src;
            \\CREATE TABLE translation AS SELECT lexentry, trans_list, score, importance, written_rep, is_good FROM src.translation;
            \\CREATE INDEX t_rep ON translation(written_rep);
            \\DETACH src;
        );
        return .{
            .itpt = itpt,
            .enpt = enpt,
            .q_itpt = try itpt.prepare(
                \\SELECT lexentry, trans_list FROM translation
                \\WHERE written_rep = ?1 AND (score >= 10 OR lexentry IS NULL OR lexentry = '')
                \\ORDER BY score DESC, importance DESC
            ),
            .q_enpt = try enpt.prepare(
                \\SELECT trans_list FROM translation
                \\WHERE written_rep = ?1 AND is_good = 1 AND lexentry LIKE ?2
                \\ORDER BY score DESC, importance DESC LIMIT 1
            ),
            .en = en,
        };
    }

    fn close(g: Glosses) void {
        g.q_itpt.finalize();
        g.q_enpt.finalize();
        g.itpt.close();
        g.enpt.close();
    }

    /// Up to 3 translations in `out`, plus their source. `classes`: how many word classes the lemma has in the dictionary.
    fn find(g: Glosses, a: Allocator, e: KEntry, pos: Str, classes: usize, out: *std.ArrayList(Str)) !Str {
        // 1. the entry's own translations[]
        for (e.translations) |t| if (std.mem.eql(u8, t.lang_code, "pt")) try addGloss(a, out, t.word);
        if (out.items.len > 0) return "wikt";

        // 2. WikDict it-pt. Rows without a class (pt.wiktionary reverse only) only for single-class lemmas.
        const wd = wikdictPos(pos);
        g.q_itpt.text(1, e.word);
        while (try g.q_itpt.step()) {
            const lex = g.q_itpt.colText(0);
            if (lex.len == 0) {
                if (classes != 1) continue;
            } else if (wd.len == 0 or std.mem.indexOf(u8, lex, wd) == null) continue;
            var parts = std.mem.splitSequence(u8, g.q_itpt.colText(1), " | ");
            while (parts.next()) |p| try addGloss(a, out, p);
        }
        g.q_itpt.reset();
        if (out.items.len > 0) return "wikdict";

        // 3. pivot en.wiktionary → WikDict en-pt
        var key_buf: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}\x00{s}", .{ e.word, pos }) catch return "";
        const en = g.en.get(key) orelse return "";
        const like = enLexLike(pos);
        for (en) |gloss| {
            var cut = gloss;
            if (std.mem.indexOfScalar(u8, cut, '(')) |p| cut = cut[0..p];
            // The whole gloss, then each part split on comma or semicolon.
            if (try pivot(g, a, cut, pos, like, out)) return "pivo-en";
            var parts = std.mem.tokenizeAny(u8, cut, ",;");
            while (parts.next()) |p| if (try pivot(g, a, p, pos, like, out)) return "pivo-en";
        }
        return "";
    }

    fn pivot(g: Glosses, a: Allocator, raw: Str, pos: Str, like: Str, out: *std.ArrayList(Str)) !bool {
        var w = std.mem.trim(u8, raw, " .");
        if (std.mem.eql(u8, pos, "verbo") and std.mem.startsWith(u8, w, "to ")) w = w[3..];
        if (std.mem.eql(u8, pos, "sostantivo")) {
            for ([_]Str{ "a ", "an ", "the " }) |art| if (std.mem.startsWith(u8, w, art)) {
                w = w[art.len..];
            };
        }
        if (w.len == 0) return false;
        g.q_enpt.text(1, w);
        g.q_enpt.text(2, like);
        defer g.q_enpt.reset();
        if (!try g.q_enpt.step()) return false;
        var parts = std.mem.splitSequence(u8, g.q_enpt.colText(0), " | ");
        if (parts.next()) |p| try addGloss(a, out, p);
        return out.items.len > 0;
    }
};

fn addGloss(a: Allocator, out: *std.ArrayList(Str), raw: Str) !void {
    const w = std.mem.trim(u8, raw, " ");
    if (w.len == 0 or out.items.len >= 3) return;
    for (out.items) |x| if (std.mem.eql(u8, x, w)) return;
    try out.append(a, try a.dupe(u8, w));
}

fn wikdictPos(pos: Str) Str {
    if (std.mem.eql(u8, pos, "sostantivo")) return "__sost__";
    if (std.mem.eql(u8, pos, "verbo")) return "__verb__";
    if (std.mem.eql(u8, pos, "aggettivo")) return "__agg__";
    if (std.mem.eql(u8, pos, "avverbio")) return "__avv__";
    return "";
}

fn enLexLike(pos: Str) Str {
    if (std.mem.eql(u8, pos, "sostantivo")) return "%__Noun__%";
    if (std.mem.eql(u8, pos, "verbo")) return "%__Verb__%";
    if (std.mem.eql(u8, pos, "aggettivo")) return "%__Adjective__%";
    return "%__Adverb__%";
}

// ---------------------------------------------------------------- NVdB and corrections

/// "lemma\x00class" → band (1 fondamentale · 2 alto uso · 3 alta disponibilità).
/// The class comes from the list's abbreviations (`s.m.`, `v.tr.`, `agg.`…); "lemma\x00" matches
/// any class when none does.
const Nvdb = std.StringHashMapUnmanaged(u8);

fn readNvdb(io: Io, arena: Allocator) !Nvdb {
    var map: Nvdb = .empty;
    const text = try Io.Dir.cwd().readFileAlloc(io, "nvdb.tsv", arena, .unlimited);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        var cols = std.mem.splitScalar(u8, l, '\t');
        const word = cols.next() orelse continue;
        _ = cols.next(); // homograph
        const labels_col = cols.next() orelse continue;
        const band = std.fmt.parseInt(u8, cols.next() orelse continue, 10) catch continue;
        try putBand(arena, &map, word, "", band);
        var it = std.mem.tokenizeScalar(u8, labels_col, ' ');
        while (it.next()) |lab| if (nvdbPos(lab)) |pos| try putBand(arena, &map, word, pos, band);
    }
    return map;
}

fn putBand(arena: Allocator, map: *Nvdb, word: Str, pos: Str, band: u8) !void {
    const key = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ word, pos });
    const got = try map.getOrPut(arena, key);
    if (!got.found_existing or band < got.value_ptr.*) got.value_ptr.* = band;
}

fn nvdbPos(lab: Str) ?Str {
    const pre = [_]Pair{
        .{ "s.", "sostantivo" },    .{ "v.", "verbo" },           .{ "agg", "aggettivo" },
        .{ "avv", "avverbio" },     .{ "prep", "preposizione" },  .{ "cong", "congiunzione" },
        .{ "pron", "pronome" },     .{ "inter", "interiezione" }, .{ "art", "articolo" },
        .{ "p.pass", "aggettivo" }, .{ "p.pres", "aggettivo" },
    };
    for (pre) |p| if (std.mem.startsWith(u8, lab, p[0])) return p[1];
    return null;
}

fn bandOf(nvdb: Nvdb, buf: []u8, word: Str, pos: Str) u8 {
    const k1 = std.fmt.bufPrint(buf, "{s}\x00{s}", .{ word, pos }) catch return 0;
    if (nvdb.get(k1)) |b| return b;
    const k2 = std.fmt.bufPrint(buf, "{s}\x00", .{word}) catch return 0;
    return nvdb.get(k2) orelse 0;
}

/// corrections.tsv: lemma, class, field, value. `gloss` field: translations separated by " | ".
/// `band` field: the NVdB band of an entry the NVdB lists under another lemma ("della" → di).
/// `order` field: `wiktionary` keeps the order of the lemma's Wiktionary sections (mergeSections).
const Corrections = std.StringHashMapUnmanaged(Str);

fn readCorrections(io: Io, arena: Allocator) !Corrections {
    var map: Corrections = .empty;
    const text = Io.Dir.cwd().readFileAlloc(io, "corrections.tsv", arena, .unlimited) catch return map;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (l.len == 0 or l[0] == '#') continue;
        var cols = std.mem.splitScalar(u8, l, '\t');
        const word = cols.next() orelse continue;
        const pos = cols.next() orelse continue;
        const field = cols.next() orelse continue;
        const value = cols.next() orelse continue;
        try map.put(arena, try std.fmt.allocPrint(arena, "{s}\x00{s}\x00{s}", .{ word, pos, field }), value);
    }
    return map;
}

// ---------------------------------------------------------------- steps 2, 5 and 6: entries and forms

const FormRow = struct { form: Str, lemma: Str, pos: Str };

fn readEntries(io: Io, gpa: Allocator, db: Db, wiki: WikiMap, glosses: Glosses, nvdb: Nvdb, corrections: Corrections) !void {
    var keep_state: std.heap.ArenaAllocator = .init(gpa);
    defer keep_state.deinit();
    const keep = keep_state.allocator();
    var la_state: std.heap.ArenaAllocator = .init(gpa);
    defer la_state.deinit();
    const lines = try keep.create(base.GzLines);

    // 1st pass: how many classes each lemma has (filter for WikDict rows without a class).
    var classes: std.StringHashMapUnmanaged(u8) = .empty;
    try lines.open(io, gpa, "data/kaikki-it.jsonl.gz");
    while (try lines.next()) |line| {
        _ = la_state.reset(.retain_capacity);
        const e = std.json.parseFromSliceLeaky(KEntry, la_state.allocator(), line, .{ .ignore_unknown_fields = true }) catch continue;
        if (!isLemma(e) or pos_names.get(e.pos) == null) continue;
        const got = try classes.getOrPut(keep, e.word);
        if (!got.found_existing) {
            got.key_ptr.* = try keep.dupe(u8, e.word);
            got.value_ptr.* = 0;
        }
        got.value_ptr.* += 1;
    }
    lines.close(io);

    const ins_entry = try db.prepare("INSERT INTO entry (id, word, word_norm, pos, band, data) VALUES (?1, ?2, ?3, ?4, ?5, ?6)");
    defer ins_entry.finalize();
    var forms: std.ArrayList(FormRow) = .empty;
    // "lemma\x00class" → id, and "lemma" → first id, to resolve the forms.
    var ids: std.StringHashMapUnmanaged(i64) = .empty;
    var json: Io.Writer.Allocating = .init(gpa);
    defer json.deinit();
    var report = Report{};
    var next_id: i64 = 1;
    var norm_buf: [1024]u8 = undefined;
    var key_buf: [1024]u8 = undefined;

    try lines.open(io, gpa, "data/kaikki-it.jsonl.gz");
    defer lines.close(io);
    try db.exec("BEGIN");
    while (try lines.next()) |line| {
        _ = la_state.reset(.retain_capacity);
        const a = la_state.allocator();
        const e = std.json.parseFromSliceLeaky(KEntry, a, line, .{ .ignore_unknown_fields = true }) catch {
            report.bad_json += 1;
            continue;
        };
        // form_of senses feed `form`, even in an entry that is also a lemma.
        for (e.senses) |s| for (s.form_of) |f| {
            try forms.append(keep, .{ .form = try keep.dupe(u8, e.word), .lemma = try keep.dupe(u8, f.word), .pos = pos_names.get(e.pos) orelse "" });
        };
        if (!isLemma(e)) continue;
        const pos = pos_names.get(e.pos) orelse {
            report.skipped_pos += 1;
            continue;
        };

        var data = try toData(a, e, pos, wiki, corrections, &report);
        var gl: std.ArrayList(Str) = .empty;
        const corr_key = std.fmt.bufPrint(&key_buf, "{s}\x00{s}\x00gloss", .{ e.word, pos }) catch "";
        if (corrections.get(corr_key)) |v| {
            var parts = std.mem.splitSequence(u8, v, " | ");
            while (parts.next()) |p| try addGloss(a, &gl, p);
            data.gloss_src = "correzione";
        } else {
            const src = try glosses.find(a, e, pos, classes.get(e.word) orelse 1, &gl);
            data.gloss_src = if (src.len > 0) src else null;
        }
        data.gloss = orNull(Str, gl.items);
        if (data.gloss != null) report.with_gloss += 1;

        // The lemma leads to itself: lookups only search `form` (tilla.md, Looking a word up).
        try forms.append(keep, .{ .form = try keep.dupe(u8, e.word), .lemma = try keep.dupe(u8, e.word), .pos = pos });
        // Flessione and Coniugazione forms (including with a clitic) also lead to the lemma.
        if (data.flex) |fl| for (fl) |f| try forms.append(keep, .{ .form = try keep.dupe(u8, f.form), .lemma = try keep.dupe(u8, e.word), .pos = pos });
        if (data.conj) |cj| for (cj) |cc| for (cc.forms) |f| {
            try forms.append(keep, .{ .form = try keep.dupe(u8, f), .lemma = try keep.dupe(u8, e.word), .pos = pos });
        };
        if (data.participle) |f| try forms.append(keep, .{ .form = try keep.dupe(u8, f), .lemma = try keep.dupe(u8, e.word), .pos = pos });
        if (data.gerund) |f| try forms.append(keep, .{ .form = try keep.dupe(u8, f), .lemma = try keep.dupe(u8, e.word), .pos = pos });

        json.clearRetainingCapacity();
        try std.json.Stringify.value(data, .{ .emit_null_optional_fields = false }, &json.writer);

        const id = next_id;
        next_id += 1;
        ins_entry.int(1, id);
        ins_entry.text(2, e.word);
        ins_entry.text(3, base.normalize(&norm_buf, e.word));
        ins_entry.text(4, pos);
        const band_key = std.fmt.bufPrint(&key_buf, "{s}\x00{s}\x00band", .{ e.word, pos }) catch "";
        const band_fix = if (corrections.get(band_key)) |v| std.fmt.parseInt(u8, v, 10) catch null else null;
        ins_entry.int(5, band_fix orelse bandOf(nvdb, &key_buf, e.word, pos));
        ins_entry.text(6, json.written());
        try ins_entry.run();

        try ids.put(keep, try std.fmt.allocPrint(keep, "{s}\x00{s}", .{ e.word, pos }), id);
        const kw = try keep.dupe(u8, e.word);
        if (!ids.contains(kw)) try ids.put(keep, kw, id);
        report.entries += 1;
    }

    const ins_form = try db.prepare("INSERT INTO form (form, form_norm, entry_id) VALUES (?1, ?2, ?3)");
    defer ins_form.finalize();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (forms.items) |f| {
        const k = std.fmt.bufPrint(&key_buf, "{s}\x00{s}", .{ f.lemma, f.pos }) catch continue;
        const id = ids.get(k) orelse ids.get(f.lemma) orelse {
            report.forms_without_lemma += 1;
            continue;
        };
        const dedup = try std.fmt.allocPrint(keep, "{s}\x00{d}", .{ f.form, id });
        if ((try seen.getOrPut(keep, dedup)).found_existing) continue;
        ins_form.text(1, f.form);
        ins_form.text(2, base.normalize(&norm_buf, f.form));
        ins_form.int(3, id);
        try ins_form.run();
        report.forms += 1;
    }
    try db.exec("COMMIT");
    report.print();
}

const Report = struct {
    entries: usize = 0,
    forms: usize = 0,
    with_gloss: usize = 0,
    bad_json: usize = 0,
    skipped_pos: usize = 0,
    forms_without_lemma: usize = 0,
    unmapped_labels: usize = 0,

    fn print(r: Report) void {
        std.debug.print(
            \\  entries {d} (with PT gloss {d})
            \\  forms {d} (without lemma {d})
            \\  invalid JSON {d} · class not in table {d} · unmapped labels {d}
            \\
        , .{ r.entries, r.with_gloss, r.forms, r.forms_without_lemma, r.bad_json, r.skipped_pos, r.unmapped_labels });
    }
};

/// Lemma: has at least one sense that is not just a form of another word.
fn isLemma(e: KEntry) bool {
    for (e.senses) |s| if (s.form_of.len == 0 and s.alt_of.len == 0 and !has(s.tags, "form-of")) return true;
    return false;
}

fn toData(a: Allocator, e: KEntry, pos: Str, wiki: WikiMap, corrections: Corrections, report: *Report) !Data {
    var tags: std.ArrayList(Str) = .empty;
    for (e.tags) |t| if (entry_tags.get(t)) |v| try tags.append(a, v);

    var valency: ?Str = null;
    if (std.mem.eql(u8, pos, "verbo")) {
        outer: for (valency_cats) |vc| for (e.categories) |cat| if (std.mem.eql(u8, cat.name, vc[0])) {
            valency = vc[1];
            break :outer;
        };
    }

    var flex: std.ArrayList(Flex) = .empty;
    var conj: std.ArrayList(Conj) = .empty;
    var aux: ?Str = null;
    var participle: ?Str = null;
    var gerund: ?Str = null;
    for (e.forms) |f| {
        if (f.source.len == 0) {
            // Flessione: plurale, femminile…
            var ft: std.ArrayList(u8) = .empty;
            for ([_]Pair{ .{ "feminine", "femminile" }, .{ "masculine", "maschile" }, .{ "plural", "plurale" }, .{ "singular", "singolare" } }) |p|
                if (has(f.tags, p[0])) {
                    if (ft.items.len > 0) try ft.append(a, ' ');
                    try ft.appendSlice(a, p[1]);
                };
            if (ft.items.len > 0 and !std.mem.eql(u8, f.form, e.word)) try flex.append(a, .{ .form = f.form, .tags = ft.items });
            continue;
        }
        if (!std.mem.startsWith(u8, f.source, "Appendice:Coniugazioni")) continue;
        if (has(f.tags, "auxiliary")) {
            aux = f.form;
            continue;
        }
        if (has(f.tags, "gerund")) {
            gerund = gerund orelse f.form;
            continue;
        }
        if (has(f.tags, "participle")) {
            if (has(f.tags, "past")) participle = participle orelse f.form;
            continue;
        }
        const tense = tenseOf(f.tags) orelse continue;
        const person: u8 = if (tense == 5)
            (if (f.raw_tags.len > 0) imper_person.get(f.raw_tags[0]) orelse 0 else 0)
        else
            personOf(f.tags);
        if (person == 0) continue;
        try addConj(a, &conj, tense, person, f.form);
    }

    var senses: std.ArrayList(Sense) = .empty;
    for (e.senses) |s| {
        if (s.form_of.len > 0 or s.alt_of.len > 0 or has(s.tags, "no-gloss") or has(s.tags, "form-of") or s.glosses.len == 0) continue;
        var empty = false;
        for (s.categories) |cat| if (std.mem.startsWith(u8, cat.name, "Pagine senza definizione")) {
            empty = true;
        };
        if (empty) continue;
        var labs: std.ArrayList(Str) = .empty;
        for ([_][]const Str{ s.tags, s.raw_tags, s.topics }) |list| for (list) |t| {
            if (labels.get(std.mem.trim(u8, t, " "))) |abbr| {
                if (!has(labs.items, abbr)) try labs.append(a, abbr);
            } else report.unmapped_labels += 1;
        };
        var ex: std.ArrayList(Str) = .empty;
        for (s.examples) |x| if (x.text.len > 0) try ex.append(a, x.text);
        try senses.append(a, .{
            .gloss = s.glosses[s.glosses.len - 1],
            .labels = orNull(Str, labs.items),
            .examples = orNull(Str, ex.items),
        });
    }

    var syll: []const Str = &.{};
    if (e.hyphenations.len > 0) syll = e.hyphenations[0].parts;
    var ipa: ?Str = null;
    for (e.sounds) |s| if (s.ipa.len > 0) {
        ipa = s.ipa;
        break;
    };

    const w = wiki.get(e.word);
    return .{
        .word = e.word,
        .pos = pos,
        .tags = orNull(Str, tags.items),
        .valency = valency,
        .aux = aux,
        .flex = orNull(Flex, flex.items),
        .syll = orNull(Str, syll),
        .ipa = ipa,
        .senses = senses.items,
        .conj = orNull(Conj, conj.items),
        .participle = participle,
        .gerund = gerund,
        .etym = if (e.etymology_texts.len > 0) e.etymology_texts[0] else null,
        .syn = orNull(Link, try links(a, e.synonyms, e.word, pos, corrections, "syn")),
        .ant = orNull(Link, try links(a, e.antonyms, e.word, pos, corrections, "ant")),
        .derived = orNull(Link, try links(a, e.derived, e.word, pos, corrections, "derived")),
        .related = if (w) |x| orNull(Str, x.related) else null,
        .altered = if (w) |x| orNull(Altered, x.altered) else null,
        .confusables = if (w) |x| orNull(Str, x.confusables) else null,
    };
}

/// tense: 1 presente · 2 passato prossimo · 3 imperfetto · 4 futuro · 5 imperativo.
/// Condizionale and congiuntivo come without a person in the tags and are left out (DIC-05).
fn tenseOf(tags: []const Str) ?u8 {
    if (has(tags, "imperative")) return 5;
    if (personOf(tags) == 0) return null;
    if (has(tags, "pluperfect") or has(tags, "historic") or has(tags, "past-remote")) return null;
    if (has(tags, "future")) return if (has(tags, "perfect")) null else 4;
    if (has(tags, "past") and has(tags, "perfect")) return 2;
    if (has(tags, "imperfect")) return 3;
    if (has(tags, "present")) return 1;
    return null;
}

fn personOf(tags: []const Str) u8 {
    const n: u8 = if (has(tags, "first-person")) 1 else if (has(tags, "second-person")) 2 else if (has(tags, "third-person")) 3 else return 0;
    if (has(tags, "plural")) return n + 3;
    if (has(tags, "singular")) return n;
    return 0;
}

fn addConj(a: Allocator, conj: *std.ArrayList(Conj), tense: u8, person: u8, form: Str) !void {
    for (conj.items) |*cc| if (cc.tense == tense and cc.person == person) {
        if (has(cc.forms, form)) return;
        const more = try a.alloc(Str, cc.forms.len + 1);
        @memcpy(more[0..cc.forms.len], cc.forms);
        more[cc.forms.len] = form;
        cc.forms = more;
        return;
    };
    const one = try a.alloc(Str, 1);
    one[0] = form;
    try conj.append(a, .{ .tense = tense, .person = person, .forms = one });
}

/// The words around a link, which kaikki keeps as items of their own: "il [[singolo]]" gives "il" and
/// "singolo", "si [[trastulla]]" gives "si" and "trastulla".
const function_words = std.StaticStringMap(void).initComptime(.{
    .{"il"},    .{"lo"},    .{"la"},    .{"i"},     .{"gli"},   .{"le"},    .{"l"},     .{"l'"},
    .{"un"},    .{"uno"},   .{"una"},   .{"un'"},   .{"di"},    .{"a"},     .{"da"},    .{"in"},
    .{"con"},   .{"su"},    .{"per"},   .{"tra"},   .{"fra"},   .{"del"},   .{"dello"}, .{"della"},
    .{"dei"},   .{"degli"}, .{"delle"}, .{"al"},    .{"allo"},  .{"alla"},  .{"ai"},    .{"agli"},
    .{"alle"},  .{"dal"},   .{"dallo"}, .{"dalla"}, .{"dai"},   .{"dagli"}, .{"dalle"}, .{"nel"},
    .{"nello"}, .{"nella"}, .{"nei"},   .{"negli"}, .{"nelle"}, .{"sul"},   .{"sullo"}, .{"sulla"},
    .{"sui"},   .{"sugli"}, .{"sulle"}, .{"col"},   .{"coi"},   .{"e"},     .{"ed"},    .{"o"},
    .{"od"},    .{"ma"},    .{"se"},    .{"che"},   .{"mi"},    .{"ti"},    .{"si"},    .{"ci"},
    .{"vi"},    .{"ne"},    .{"non"},   .{"anche"},
    .{"l’"},
    .{"un’"},
    .{"né"},
    .{"è"},
    .{"più"},
});

/// Classes whose links can be a function word or a letter: "tra" → "fra", "sotto" ↔ "su", "ke" → "k".
const short_classes = [_]Str{ "preposizione", "congiunzione", "articolo", "pronome", "avverbio", "locuzione prepositiva", "particella", "abbreviazione", "carattere", "simbolo" };

/// Sinonimi, Contrari, Parole derivate: the word and the note in parentheses ("oblò (fig.)"), each word once.
/// kaikki splits a section's free text and keeps every piece as an item. Left out: what is not a word
/// (";", "2:", "☿", "(per es. palazzo d'abitazione", "Vedi:"), the function words around a link, a letter
/// on its own and definitions (7 words or more). Taken apart: a broken link ("[maestro]]") and a note in
/// parentheses ("stare (di casa)"). `corrections.tsv` can name the only words that stay in a list.
fn links(a: Allocator, in: []const KLink, lemma: Str, pos: Str, corrections: Corrections, field: Str) ![]const Link {
    const keep = corrections.get(try std.fmt.allocPrint(a, "{s}\x00{s}\x00{s}", .{ lemma, pos, field }));
    const short = has(&short_classes, pos);
    var out: std.ArrayList(Link) = .empty;
    next: for (in) |l| {
        var note: ?Str = null;
        for ([_][]const Str{ l.tags, l.raw_tags }) |list| for (list) |t| {
            if (note == null) note = labels.get(t) orelse t;
        };
        var word = l.word;
        if (std.mem.indexOfAny(u8, word, "[]{}") != null) {
            var w: std.ArrayList(u8) = .empty;
            for (word) |c| if (std.mem.indexOfScalar(u8, "[]{}", c) == null) try w.append(a, c);
            word = w.items;
        }
        word = std.mem.trim(u8, word, " ");
        if (std.mem.count(u8, word, "(") == 1 and std.mem.count(u8, word, ")") == 1) {
            const open = std.mem.indexOfScalar(u8, word, '(').?;
            const close = std.mem.indexOfScalar(u8, word, ')').?;
            if (open < close and (open == 0 or close == word.len - 1)) {
                const inside = std.mem.trim(u8, word[open + 1 .. close], " ");
                word = std.mem.trim(u8, if (open == 0) word[close + 1 ..] else word[0..open], " ");
                if (isWord(inside)) note = if (note) |n| try std.fmt.allocPrint(a, "{s}; {s}", .{ n, inside }) else inside;
            }
        }
        if (!isWord(word)) continue;
        if (!short) {
            if (function_words.has(word)) continue;
            const n = std.unicode.utf8CountCodepoints(word) catch 0;
            if (n == 1 or (n == 2 and word[word.len - 1] == '.')) continue;
        }
        var words = std.mem.tokenizeScalar(u8, word, ' ');
        var n_words: usize = 0;
        while (words.next()) |_| n_words += 1;
        if (n_words >= 7) continue;
        if (keep) |k| {
            var kept = std.mem.splitSequence(u8, k, " | ");
            while (kept.next()) |w| {
                if (std.mem.eql(u8, w, word)) break;
            } else continue :next;
        }
        for (out.items) |x| if (std.mem.eql(u8, x.word, word)) continue :next;
        try out.append(a, .{ .word = word, .note = note });
    }
    return out.items;
}

/// A word: a Latin letter, with or without an accent (`isWordChar`'s ranges in stories.zig, without the
/// digits), and none of the punctuation that free text leaves in kaikki's items.
fn isWord(s: Str) bool {
    var letter = false;
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        'a'...'z', 'A'...'Z', 0xC0...0xD6, 0xD8...0xF6, 0xF8...0x24F => letter = true,
        '(', ')', ':', ';', '"', '“', '”', '«', '»', '=', '|', '*' => return false,
        else => {},
    };
    return letter;
}

// ---------------------------------------------------------------- step 7: one entry per lemma and class

const valency_abbr = std.StaticStringMap(Str).initComptime(.{
    .{ "transitivo", "tr." },   .{ "intransitivo", "intr." }, .{ "intransitivo pronominale", "intr. pron." },
    .{ "riflessivo", "rifl." }, .{ "ausiliare", "aus." },
});

/// Wiktionary splits a lemma into sections (valency, auxiliary use, gender, homographs), one kaikki
/// entry each. Each (word, pos) group becomes its lowest row, and its forms point there.
fn mergeSections(gpa: Allocator, db: Db, corrections: Corrections) !struct { lemmas: usize, rows: usize } {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const Row = struct { id: i64, word: Str, pos: Str, data: Data };
    var rows: std.ArrayList(Row) = .empty;
    const sel = try db.prepare(
        \\SELECT id, word, pos, data FROM entry
        \\WHERE (word, pos) IN (SELECT word, pos FROM entry GROUP BY word, pos HAVING count(*) > 1)
        \\ORDER BY word, pos, id
    );
    while (try sel.step()) {
        const text = try a.dupe(u8, sel.colText(3));
        try rows.append(a, .{
            .id = sel.colInt(0),
            .word = try a.dupe(u8, sel.colText(1)),
            .pos = try a.dupe(u8, sel.colText(2)),
            .data = try std.json.parseFromSliceLeaky(Data, a, text, .{ .ignore_unknown_fields = true }),
        });
    }
    sel.finalize();

    try db.exec("BEGIN; CREATE TEMP TABLE merged (old INTEGER PRIMARY KEY, new INTEGER NOT NULL)");
    const upd = try db.prepare("UPDATE entry SET data = ?1 WHERE id = ?2");
    const ins = try db.prepare("INSERT INTO merged (old, new) VALUES (?1, ?2)");
    var json: Io.Writer.Allocating = .init(gpa);
    defer json.deinit();
    var key_buf: [1024]u8 = undefined;
    var groups: usize = 0;
    var i: usize = 0;
    while (i < rows.items.len) : (groups += 1) {
        const first = rows.items[i];
        var j = i + 1;
        while (j < rows.items.len and std.mem.eql(u8, rows.items[j].word, first.word) and std.mem.eql(u8, rows.items[j].pos, first.pos)) j += 1;
        const sections = try a.alloc(Data, j - i);
        for (rows.items[i..j], sections) |r, *s| s.* = r.data;
        const key = std.fmt.bufPrint(&key_buf, "{s}\x00{s}\x00order", .{ first.word, first.pos }) catch "";
        const keep_order = if (corrections.get(key)) |v| std.mem.eql(u8, v, "wiktionary") else false;

        json.clearRetainingCapacity();
        try std.json.Stringify.value(try mergeData(a, sections, keep_order), .{ .emit_null_optional_fields = false }, &json.writer);
        upd.text(1, json.written());
        upd.int(2, first.id);
        try upd.run();
        for (rows.items[i + 1 .. j]) |r| {
            ins.int(1, r.id);
            ins.int(2, first.id);
            try ins.run();
        }
        i = j;
    }
    upd.finalize();
    ins.finalize();
    try db.exec(
        \\UPDATE form SET entry_id = (SELECT new FROM merged WHERE old = form.entry_id)
        \\  WHERE entry_id IN (SELECT old FROM merged);
        \\DELETE FROM entry WHERE id IN (SELECT old FROM merged);
        \\DELETE FROM form WHERE rowid NOT IN (SELECT min(rowid) FROM form GROUP BY form, entry_id);
        \\DROP TABLE merged;
        \\COMMIT;
    );
    return .{ .lemmas = groups, .rows = rows.items.len };
}

/// The senses of every section in one list, the section with the most senses first (ties, and
/// `keep_order`, keep the Wiktionary order). Where the sections differ in valency, gender or plural,
/// each sense starts with its section's label, the class line keeps what they share (and lists the
/// valencies), and each form of `flex` says which senses it holds for. What they share appears once.
/// A section with no senses only counts when no section has any.
fn mergeData(a: Allocator, sections: []const Data, keep_order: bool) !Data {
    const order = try a.alloc(usize, sections.len);
    for (order, 0..) |*o, k| o.* = k;
    if (!keep_order) std.sort.insertion(usize, order, sections, struct {
        fn more(s: []const Data, x: usize, y: usize) bool {
            return s[x].senses.len > s[y].senses.len;
        }
    }.more);
    var any_senses = false;
    for (sections) |s| any_senses = any_senses or s.senses.len > 0;

    // The labels: "intr.", "f.", "inv." or "pl. bracci". Empty: the section says nothing.
    const Pills = struct { valency: Str, gender: Str, plural: Str };
    const pills = try a.alloc(Pills, sections.len);
    var gendered_plural = false;
    for (sections, pills) |s, *p| {
        const tags = s.tags orelse &.{};
        const m = has(tags, "maschile");
        const f = has(tags, "femminile");
        var plural: std.ArrayList(u8) = .empty;
        for (s.flex orelse &.{}) |fl| {
            if ((!any_senses or s.senses.len > 0) and isPlural(fl.tags) and !std.mem.eql(u8, fl.tags, "plurale")) gendered_plural = true;
            if (!std.mem.eql(u8, fl.tags, "plurale") and !std.mem.eql(u8, fl.tags, "maschile plurale")) continue;
            try plural.appendSlice(a, if (plural.items.len == 0) "pl. " else ", ");
            try plural.appendSlice(a, fl.form);
        }
        p.* = .{
            .valency = if (s.valency) |v| valency_abbr.get(v) orelse v else "",
            .gender = if (m and f) "m. e f." else if (m) "m." else if (f) "f." else "",
            .plural = if (has(tags, "invariabile")) "inv." else plural.items,
        };
    }
    var differs = [3]bool{ false, false, false };
    inline for (.{ "valency", "gender", "plural" }, 0..) |name, d| {
        var seen: Str = "";
        for (sections, pills) |s, p| {
            const v = @field(p, name);
            if ((any_senses and s.senses.len == 0) or v.len == 0) continue;
            if (seen.len == 0) seen = v else if (!std.mem.eql(u8, seen, v)) differs[d] = true;
        }
    }

    var senses: std.ArrayList(Sense) = .empty;
    const start = try a.alloc(usize, sections.len);
    for (order) |k| {
        start[k] = senses.items.len;
        var lead: std.ArrayList(Str) = .empty;
        inline for (.{ "valency", "gender", "plural" }, 0..) |name, d| {
            if (differs[d] and @field(pills[k], name).len > 0) try lead.append(a, @field(pills[k], name));
        }
        for (sections[k].senses) |s| {
            var labs: std.ArrayList(Str) = .empty;
            try labs.appendSlice(a, lead.items);
            for (s.labels orelse &.{}) |l| {
                if (!has(labs.items, l)) try labs.append(a, l);
            }
            try senses.append(a, .{ .gloss = s.gloss, .labels = orNull(Str, labs.items), .examples = s.examples });
        }
    }

    // One form per spelling and number (all flex tags say singolare or plurale); an invariable section gives the word as its plural when
    // another section's plural differs, tagged like the other plurals so the class line reads the same.
    const Form = struct { form: Str, tags: Str, senses: std.ArrayList(u16) };
    var forms: std.ArrayList(Form) = .empty;
    for (order) |k| {
        if (any_senses and sections[k].senses.len == 0) continue;
        var list: std.ArrayList(Flex) = .empty;
        try list.appendSlice(a, sections[k].flex orelse &.{});
        if (differs[2] and std.mem.eql(u8, pills[k].plural, "inv.")) {
            const g = pills[k].gender;
            const tags = if (!gendered_plural) "plurale" else if (std.mem.eql(u8, g, "m.")) "maschile plurale" else if (std.mem.eql(u8, g, "f.")) "femminile plurale" else "femminile maschile plurale";
            try list.append(a, .{ .form = sections[k].word, .tags = tags });
        }
        for (list.items) |f| {
            const form = for (forms.items) |*h| {
                if (std.mem.eql(u8, h.form, f.form) and isPlural(h.tags) == isPlural(f.tags)) break h;
            } else blk: {
                try forms.append(a, .{ .form = f.form, .tags = f.tags, .senses = .empty });
                break :blk &forms.items[forms.items.len - 1];
            };
            if (f.tags.len > form.tags.len) form.tags = f.tags;
            for (start[k] + 1..start[k] + sections[k].senses.len + 1) |n| {
                const last = if (form.senses.items.len == 0) 0 else form.senses.items[form.senses.items.len - 1];
                if (n > last) try form.senses.append(a, @intCast(n));
            }
        }
    }
    const flex = try a.alloc(Flex, forms.items.len);
    for (forms.items, flex) |g, *f| f.* = .{
        .form = g.form,
        .tags = g.tags,
        .senses = if (g.senses.items.len == 0 or g.senses.items.len == senses.items.len) null else g.senses.items,
    };

    var tags: std.ArrayList(Str) = .empty;
    var valencies: std.ArrayList(Str) = .empty;
    for (order) |k| {
        const s = sections[k];
        if (any_senses and s.senses.len == 0) continue;
        for (s.tags orelse &.{}) |t| {
            if (std.mem.eql(u8, t, "invariabile") and differs[2]) continue;
            if (std.mem.eql(u8, t, "maschile") or std.mem.eql(u8, t, "femminile")) {
                // A gender stays when every section that gives one gives it.
                const shared = for (sections) |o| {
                    const ot = o.tags orelse &.{};
                    if ((any_senses and o.senses.len == 0) or !(has(ot, "maschile") or has(ot, "femminile"))) continue;
                    if (!has(ot, t)) break false;
                } else true;
                if (!shared) continue;
            }
            if (!has(tags.items, t)) try tags.append(a, t);
        }
        if (s.valency) |v| {
            if (!has(valencies.items, v)) try valencies.append(a, v);
        }
    }

    var valency: ?Str = if (valencies.items.len > 0) valencies.items[0] else null;
    if (differs[0]) {
        const last = valencies.items.len - 1;
        valency = try std.fmt.allocPrint(a, "{s} e {s}", .{ try std.mem.join(a, ", ", valencies.items[0..last]), valencies.items[last] });
    }
    var out: Data = .{
        .word = sections[0].word,
        .pos = sections[0].pos,
        .tags = orNull(Str, tags.items),
        .valency = valency,
        .flex = orNull(Flex, flex),
        .senses = senses.items,
    };
    inline for (.{ "aux", "syll", "ipa", "conj", "participle", "gerund", "related", "altered", "confusables" }) |name| {
        for (order) |k| if (@field(sections[k], name)) |v| {
            @field(out, name) = v;
            break;
        };
    }
    for (order) |k| if (sections[k].gloss) |g| {
        out.gloss = g;
        out.gloss_src = sections[k].gloss_src;
        break;
    };
    var etyms: std.ArrayList(Str) = .empty;
    for (order) |k| if (sections[k].etym) |e| {
        if (!has(etyms.items, e)) try etyms.append(a, e);
    };
    if (etyms.items.len > 0) out.etym = try std.mem.join(a, "\n\n", etyms.items);
    inline for (.{ "syn", "ant", "derived" }) |name| {
        var list: std.ArrayList(Link) = .empty;
        for (order) |k| for (@field(sections[k], name) orelse &.{}) |l| {
            for (list.items) |x| {
                if (std.mem.eql(u8, x.word, l.word)) break;
            } else try list.append(a, l);
        };
        @field(out, name) = orNull(Link, list.items);
    }
    return out;
}

fn isPlural(tags: Str) bool {
    return std.mem.indexOf(u8, tags, "plurale") != null;
}

// ---------------------------------------------------------------- meta

fn writeMeta(io: Io, db: Db, arena: Allocator) !void {
    const ins = try db.prepare("INSERT INTO meta (key, value) VALUES (?1, ?2)");
    defer ins.finalize();
    const rows = [_]Pair{
        .{ "version", version },
        .{ "wiktionary_dump", "2026-10-01" },
        .{ "license", "CC BY-SA 4.0" },
        .{ "attribution", "Wikizionario (it.wiktionary), Wiktionary (en), WikDict/DBnary, wiktextract (kaikki.org), NVdB (De Mauro, 2016)" },
    };
    for (rows) |r| {
        ins.text(1, r[0]);
        ins.text(2, r[1]);
        try ins.run();
    }
    // The day this build ran, UTC: unlike the dump date, it changes with every build.
    const secs: std.time.epoch.EpochSeconds = .{ .secs = @intCast(Io.Clock.real.now(io).toSeconds()) };
    const day = secs.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    ins.text(1, "build_date");
    ins.text(2, try std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ day.year, md.month.numeric(), md.day_index + 1 }));
    try ins.run();
    // URL and sha256 of each source (step 1).
    for (base.sources) |s| {
        var path_buf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "data/{s}", .{s.file});
        const sum = try base.sha256File(io, path);
        ins.text(1, try std.fmt.allocPrint(arena, "source.{s}", .{s.file}));
        ins.text(2, try std.fmt.allocPrint(arena, "{s} sha256:{s}", .{ s.url, &sum }));
        try ins.run();
    }
    const nvdb_sum = try base.sha256File(io, "nvdb.tsv");
    ins.text(1, "source.nvdb.tsv");
    ins.text(2, try std.fmt.allocPrint(arena, "Internazionale 2016-12-23, PDF sha256:eef743fbc8a71d5588f6aa746501e7b5bfba624c5ce4c0c01a6f6bdd83ed5d44, tsv sha256:{s}", .{&nvdb_sum}));
    try ins.run();
}

test "conjugation tenses and persons" {
    try std.testing.expectEqual(@as(?u8, 1), tenseOf(&.{ "first-person", "present", "singular" }));
    try std.testing.expectEqual(@as(?u8, 2), tenseOf(&.{ "past", "perfect", "plural", "third-person" }));
    try std.testing.expectEqual(@as(?u8, null), tenseOf(&.{ "past", "perfect", "pluperfect", "plural", "third-person" }));
    try std.testing.expectEqual(@as(?u8, 4), tenseOf(&.{ "future", "second-person", "singular" }));
    try std.testing.expectEqual(@as(?u8, null), tenseOf(&.{"present"})); // condizionale
    try std.testing.expectEqual(@as(?u8, 5), tenseOf(&.{"imperative"}));
}

test "word links keep only words" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var corrections: Corrections = .empty;
    try corrections.put(a, "beone\x00sostantivo\x00ant", "astemio");
    const cases = [_]struct { pos: Str, kaikki: Str, links: Str }{
        // kaikki splits a section's free text and keeps every piece as an item: punctuation, sense
        // numbers, symbols, fragments, the words around a link ("il [[focolare]]") and broken links.
        .{
            .pos = "sostantivo",
            .kaikki =
            \\{"word":"casa","pos":"noun","senses":[{"glosses":["edificio"]}],
            \\ "synonyms":[{"word":"edificio"},{"word":"(per es. palazzo d'abitazione"},{"word":";"},{"word":"il"},{"word":"focolare"},
            \\  {"word":"[dimora]]"},{"word":"nido (domestico)","tags":["figuratively"]},{"word":"Vedi:"},{"word":"2:"},{"word":"☿"},
            \\  {"word":"113"},{"word":"m"},{"word":"mura domestiche"},{"word":"casa in cui si abita in senso generico"},
            \\  {"word":"edificio","tags":["broadly"]}],
            \\ "antonyms":[{"word":"[[]]"},{"word":"\""},{"word":"飲兵衛"}],
            \\ "derived":[{"word":"(="},{"word":"«"},{"word":"casale"},{"word":"(diminutivo) casetta"}]}
            ,
            .links =
            \\{"syn":[{"word":"edificio"},{"word":"focolare"},{"word":"dimora"},{"word":"nido","note":"fig.; domestico"},{"word":"mura domestiche"}],"derived":[{"word":"casale"},{"word":"casetta","note":"diminutivo"}]}
            ,
        },
        // In the classes of short words, a function word or a letter is a link of its own.
        .{
            .pos = "preposizione",
            .kaikki =
            \\{"word":"tra","pos":"prep","senses":[{"glosses":["in mezzo a"]}],"synonyms":[{"word":"fra"},{"word":"da"},{"word":"con"}]}
            ,
            .links =
            \\{"syn":[{"word":"fra"},{"word":"da"},{"word":"con"}]}
            ,
        },
        .{
            .pos = "abbreviazione",
            .kaikki =
            \\{"word":"ke","pos":"abbrev","senses":[{"glosses":["che"]}],"synonyms":[{"word":"k"},{"word":"che"}]}
            ,
            .links =
            \\{"syn":[{"word":"k"},{"word":"che"}]}
            ,
        },
        // corrections.tsv keeps only its words: beone's antonyms swallowed a translation table.
        .{
            .pos = "sostantivo",
            .kaikki =
            \\{"word":"beone","pos":"noun","senses":[{"glosses":["chi beve molto"]}],
            \\ "synonyms":[{"word":"ubriacone"},{"word":"spugna","tags":["figuratively"]}],
            \\ "antonyms":[{"word":"astemio"},{"word":":"},{"word":"juoppo"},{"word":":"},{"word":"drunkard"},{"word":"astemio"}]}
            ,
            .links =
            \\{"syn":[{"word":"ubriacone"},{"word":"spugna","note":"fig."}],"ant":[{"word":"astemio"}]}
            ,
        },
    };
    for (cases) |c| {
        const e = try std.json.parseFromSliceLeaky(KEntry, a, c.kaikki, .{ .ignore_unknown_fields = true });
        var report: Report = .{};
        const d = try toData(a, e, c.pos, .empty, corrections, &report);
        var out: Io.Writer.Allocating = .init(a);
        try std.json.Stringify.value(.{ .syn = d.syn, .ant = d.ant, .derived = d.derived }, .{ .emit_null_optional_fields = false }, &out.writer);
        try std.testing.expectEqualStrings(c.links, out.written());
    }
}

test "Italian section of the wikitext" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var map: WikiMap = .empty;
    try parsePage(a, &map,
        \\<title>casa</title>
        \\<ns>0</ns>
        \\<text bytes="1">== {{-it-}} ==
        \\{{-alter-}}
        \\* {{Dim}} [[casina]]
        \\* {{Vezz}} [[casetta]]
        \\{{-rel-}}
        \\* ''(sostantivo)'' [[soglia]], [[w:Soglia|x]], [[stipite]]
        \\{{-noconf-}}
        \\* [[cassa]]
        \\== {{-es-}} ==
        \\{{-rel-}}
        \\* [[hogar]]
    );
    const w = map.get("casa").?;
    try std.testing.expectEqual(2, w.altered.len);
    try std.testing.expectEqualStrings("vezzeggiativo", w.altered[1].kind);
    try std.testing.expectEqual(2, w.related.len);
    try std.testing.expectEqualStrings("cassa", w.confusables[0]);
}

test "sections that share lemma and class become one entry" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const db = try Db.open(":memory:");
    defer db.close();
    try db.exec(schema);
    try db.exec(
        \\INSERT INTO entry (id, word, word_norm, pos, band, data) VALUES
        \\ (1, 'essere', 'essere', 'verbo', 1, '{"word":"essere","pos":"verbo","valency":"ausiliare","senses":[{"gloss":"aus 1"},{"gloss":"aus 2"}],"etym":"dal latino esse"}'),
        \\ (2, 'essere', 'essere', 'verbo', 1, '{"word":"essere","pos":"verbo","valency":"intransitivo","aux":"essere","senses":[{"gloss":"int 1"},{"gloss":"int 2"},{"gloss":"int 3","labels":["fig."]}],"etym":"dal latino esse"}'),
        \\ (3, 'braccio', 'braccio', 'sostantivo', 1, '{"word":"braccio","pos":"sostantivo","tags":["maschile"],"flex":[{"form":"braccia","tags":"plurale"}],"senses":[{"gloss":"arto"}]}'),
        \\ (4, 'braccio', 'braccio', 'sostantivo', 1, '{"word":"braccio","pos":"sostantivo","tags":["maschile"],"flex":[{"form":"bracci","tags":"plurale"}],"senses":[{"gloss":"lampadario"},{"gloss":"congegno","labels":["estens."]}]}'),
        \\ (5, 'riso', 'riso', 'sostantivo', 1, '{"word":"riso","pos":"sostantivo","tags":["invariabile","maschile"],"senses":[{"gloss":"chicco"},{"gloss":"farina"}]}'),
        \\ (6, 'riso', 'riso', 'sostantivo', 1, '{"word":"riso","pos":"sostantivo","tags":["maschile"],"flex":[{"form":"risa","tags":"plurale"}],"senses":[{"gloss":"ridere"}],"etym":"dal latino risus"}'),
        \\ (7, 'casa', 'casa', 'sostantivo', 1, '{"word":"casa","pos":"sostantivo","tags":["femminile"],"senses":[{"gloss":"edificio"}]}'),
        \\ (8, 'letto', 'letto', 'aggettivo', 1, '{"word":"letto","pos":"aggettivo","tags":["maschile"],"flex":[{"form":"letti","tags":"maschile plurale"}],"senses":[]}'),
        \\ (9, 'letto', 'letto', 'aggettivo', 1, '{"word":"letto","pos":"aggettivo","tags":["invariabile"],"senses":[{"gloss":"per dormire"}]}'),
        \\ (10, 'fine', 'fine', 'sostantivo', 1, '{"word":"fine","pos":"sostantivo","tags":["maschile"],"senses":[{"gloss":"pezzo"}]}'),
        \\ (11, 'fine', 'fine', 'sostantivo', 1, '{"word":"fine","pos":"sostantivo","tags":["femminile","maschile"],"flex":[{"form":"fini","tags":"plurale"}],"senses":[{"gloss":"motivo"},{"gloss":"termine"}]}'),
        \\ (12, 'cambiare', 'cambiare', 'verbo', 1, '{"word":"cambiare","pos":"verbo","valency":"intransitivo","senses":[{"gloss":"diventare"}]}'),
        \\ (13, 'cambiare', 'cambiare', 'verbo', 1, '{"word":"cambiare","pos":"verbo","valency":"transitivo","senses":[{"gloss":"sostituire"},{"gloss":"scambiare"}]}'),
        \\ (14, 'cambiare', 'cambiare', 'verbo', 1, '{"word":"cambiare","pos":"verbo","valency":"intransitivo pronominale","senses":[{"gloss":"vestirsi"}]}');
        \\INSERT INTO form (form, form_norm, entry_id) VALUES
        \\ ('è', 'e', 1), ('è', 'e', 2), ('braccia', 'braccia', 3), ('braccia', 'braccia', 4),
        \\ ('risa', 'risa', 6), ('case', 'case', 7);
    );
    var corrections: Corrections = .empty;
    try corrections.put(a, "braccio\x00sostantivo\x00order", "wiktionary");

    _ = try mergeSections(std.testing.allocator, db, corrections);

    const one = struct {
        fn text(al: Allocator, d: Db, sql: [:0]const u8) !Str {
            const st = try d.prepare(sql);
            defer st.finalize();
            _ = try st.step();
            return al.dupe(u8, st.colText(0));
        }
    }.text;
    const senses = "SELECT group_concat(json_extract(s.value, '$.gloss') || ' ' || json_extract(s.value, '$.labels'), ' | ') FROM entry, json_each(entry.data, '$.senses') s WHERE ";
    const flex = "SELECT group_concat(json_extract(f.value, '$.form') || ' ' || coalesce(json_extract(f.value, '$.senses'), 'all'), ' | ') FROM entry, json_each(entry.data, '$.flex') f WHERE ";

    try std.testing.expectEqualStrings("1 3 5 7 8 10 12", try one(a, db, "SELECT group_concat(id, ' ') FROM (SELECT id FROM entry ORDER BY id)"));
    // The section with most senses first; the class line joins the valencies.
    try std.testing.expectEqualStrings("intransitivo e ausiliare", try one(a, db, "SELECT json_extract(data, '$.valency') FROM entry WHERE id = 1"));
    try std.testing.expectEqualStrings(
        \\int 1 ["intr."] | int 2 ["intr."] | int 3 ["intr.","fig."] | aus 1 ["aus."] | aus 2 ["aus."]
    , try one(a, db, senses ++ "entry.id = 1"));
    try std.testing.expectEqualStrings("essere|dal latino esse", try one(a, db, "SELECT json_extract(data, '$.aux') || '|' || json_extract(data, '$.etym') FROM entry WHERE id = 1"));
    // `order` keeps the Wiktionary order; each plural says which senses it holds for.
    try std.testing.expectEqualStrings(
        \\arto ["pl. braccia"] | lampadario ["pl. bracci"] | congegno ["pl. bracci","estens."]
    , try one(a, db, senses ++ "entry.id = 3"));
    try std.testing.expectEqualStrings("braccia [1] | bracci [2,3]", try one(a, db, flex ++ "entry.id = 3"));
    // An invariable section gives the word as its plural; the class line drops "invariabile".
    try std.testing.expectEqualStrings("[\"maschile\"]", try one(a, db, "SELECT json_extract(data, '$.tags') FROM entry WHERE id = 5"));
    try std.testing.expectEqualStrings(
        \\chicco ["inv."] | farina ["inv."] | ridere ["pl. risa"]
    , try one(a, db, senses ++ "entry.id = 5"));
    try std.testing.expectEqualStrings("riso [1,2] | risa [3]", try one(a, db, flex ++ "entry.id = 5"));
    try std.testing.expectEqualStrings("dal latino risus", try one(a, db, "SELECT json_extract(data, '$.etym') FROM entry WHERE id = 5"));
    // The class line keeps the gender the sections share; three valencies read as a list.
    try std.testing.expectEqualStrings("[\"maschile\"]", try one(a, db, "SELECT json_extract(data, '$.tags') FROM entry WHERE id = 10"));
    try std.testing.expectEqualStrings(
        \\motivo ["m. e f."] | termine ["m. e f."] | pezzo ["m."]
    , try one(a, db, senses ++ "entry.id = 10"));
    try std.testing.expectEqualStrings("transitivo, intransitivo e intransitivo pronominale", try one(a, db, "SELECT json_extract(data, '$.valency') FROM entry WHERE id = 12"));
    // A section with no senses gives no labels and no forms.
    try std.testing.expectEqualStrings("[\"invariabile\"] none", try one(a, db, "SELECT json_extract(data, '$.tags') || ' ' || coalesce(json_extract(data, '$.flex'), 'none') FROM entry WHERE id = 8"));
    // Forms lead to the joined entry, once each; a lemma with one section is untouched.
    try std.testing.expectEqualStrings("braccia 3 | case 7 | risa 5 | è 1", try one(a, db, "SELECT group_concat(form || ' ' || entry_id, ' | ') FROM (SELECT * FROM form ORDER BY form)"));
    try std.testing.expectEqualStrings(
        \\{"word":"casa","pos":"sostantivo","tags":["femminile"],"senses":[{"gloss":"edificio"}]}
    , try one(a, db, "SELECT data FROM entry WHERE id = 7"));
}
