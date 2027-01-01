namespace otl;

// The OpenType Layout engine: GSUB and GPOS lookups over a glyph buffer.
// Behavior follows HarfBuzz, down to how ligatures number their components
// and how marks and invisible characters are skipped. See SPEC.md.
//
// A plan learns each glyph once: which lookups can start at it, and where in
// them. After that a lookup costs nothing in runs it has no glyph for, and no
// table is searched twice for the same glyph.
import std;
import text.sfnt;
import text.vary;

// Glyph classes, as in GDEF lookup flags.
const BASE: i64 = 2;
const LIGATURE: i64 = 4;
const MARK: i64 = 8;

// Character traits kept while shaping.
const IGNORABLE: i64 = 1;       // draws nothing
const ZWNJ: i64 = 2;
const ZWJ: i64 = 4;
const HIDDEN: i64 = 8;          // ignorable, but substitution still sees it
const CONTINUES: i64 = 16;      // extends the grapheme before
const COMBINING: i64 = 32;      // a mark, by its character
const SUBSTITUTED: i64 = 64;
const LIGATED: i64 = 128;
const MULTIPLIED: i64 = 256;

const ATTACH_MARK: i64 = 1;
const ATTACH_CURSIVE: i64 = 2;

struct Glyph {
    id: i32 = 0,
    slot: i32 = 0,          // where the plan keeps what it knows of the glyph
    cp: i32 = 0,
    cluster: i32 = 0,
    mask: u32 = 0,          // features that apply here
    advance: i32 = 0,       // along the line, in font units
    x: i32 = 0,             // offset of the drawing
    y: i32 = 0,
    attach: i32 = 0,        // distance to the glyph this one hangs on
    traits: i32 = 0,
    attached: u8 = 0,
    kind: u8 = 0,           // BASE, LIGATURE or MARK
    mark_class: u8 = 0,
    ligature: u8 = 0,       // which ligature this belongs to, 1 to 7
    part: u8 = 0,           // component of it, or the count when whole
    whole: bool = false,
    order: u8 = 0,          // canonical combining class
    space: u8 = 0,          // width to give a space the font lacks
}

// While substituting, [0,done) is output and [at,len) is still input.
root struct Buffer {
    glyphs: Glyph[>..] = [],
    present: u64[>..] = [],     // a bit for each step that some glyph can start
    follows: u64[>..] = [],     // and for each that some glyph can go with
    kinds: i64 = 0,             // those of all glyphs, together
    needs: i64 = 0,             // what the characters ask of shaping
    faint: bool = false,        // some glyph may be invisible
    done: i64 = 0,
    at: i64 = 0,
    len: i64 = 0,
    serial: i64 = 0,
    budget: i64 = 0,        // lookups left before a hostile font is stopped
    work: i64 = 0,          // and subtables and rules left to try
    limit: i64 = 0,         // the most glyphs a run may grow to
    sums: i64[>..] = [],    // of the advances before each glyph, once needed
    last_base: i64 = -1,
    base_until: i64 = 0,
    hangs: bool = false,    // some glyph is attached to another
}

// One lookup being applied.
struct Pass {
    table: const u8[:],         // GSUB or GPOS
    placing: bool,              // GPOS
    backward: bool = false,
    coords: const i32[:],
    mask: i64 = 0,
    alternate: i64 = 1,
    skip_zwnj: bool = true,
    skip_zwj: bool = true,
    flags: i64 = 0,             // of the lookup, with its mark set above bit 16
    picky: bool = true,         // the flags may skip some glyph of the run
    depth: i64 = 0,
}

// ---- plans

// A lookup that a plan runs, for the features in `mask`.
struct Step {
    lookup: i32, stage: i32, mask: i32, value: i32, zwnj: bool, zwj: bool,
    kind: i32 = 0,
    flags: i32 = 0,
    first: i32 = 0,             // its subtables in Plan.parts
    count: i32 = 0,
    all: Filter = Filter {},
    with: Filter = Filter {},   // it does nothing without one of these
}
// A subtable of a step, by its offset in GSUB or GPOS.
struct Part { at: i32, starts: Filter }

// What is known of a glyph. The rows of its slot have a bit for each step
// that can start at it, and a cell for each of those bits in turn.
struct Known {
    id: i32,
    advance: i32 = -0x80000000,     // UNSET until it is asked for
    sets: u32 = 0,                  // the first 32 mark glyph sets it is in
    kind: u8 = 0,
    mark_class: u8 = 0,
    box: i32 = -1,                  // in Plan.boxes, once needed
}
struct Box { drawn: bool, left: i32, bottom: i32, right: i32, top: i32 }
struct Row { bits: u64 = 0, follows: u64 = 0, cells: i64 = 0 }
// The subtables of a lookup that cover a glyph.
struct Cell {
    first: i32, count: i32,         // in Plan.hits
    list: i32 = -1,                 // in Plan.lists once needed
}
struct Hit {
    at: i32,
    covered: i32,           // the place in its coverage, or for a single substitution the new glyph
}

// A contextual rule taken apart. Places are offsets in the layout table.
struct Rule {
    how: i32,
    left: i32 = 0, middle: i32 = 0, right: i32 = 0,     // where the values of each part lead
    back_at: i32 = 0, input_at: i32 = 0, ahead_at: i32 = 0, records_at: i32 = 0,
    back: i32 = 0, count: i32 = 1, ahead: i32 = 0, records: i32 = 0,
    result: i32 = 0,                // for reverse chains, the new glyph
}

// The rules of a cell in order. Those that go by glyph or class are also in a
// tree, whose branches are the glyphs after the first and then those before.
struct List { first: i32, size: i32, root: i32 = -1 }
struct Node { rule: i32 = -1, sides: i32 = 0 }

struct Memo { key: u64 = 0, value: u64 = 0 }

// Recent answers for a character. See shaper::look.
struct Char {
    cp: i32 = -1,
    id: i32 = 0,
    slot: i32 = 0,
    shown: i32 = 0,             // the character after mirroring
    mask: u32 = 0,
    traits: i32 = 0,
    needs: i32 = 0,             // which steps of shaping it cannot do without
    order: u8 = 0,
    kind: u8 = 0,
    mark_class: u8 = 0,
}

root struct Plan {
    script: i64 = 0,
    language: i64 = 0,
    rtl: bool = false,
    kind: i64 = 0,              // which shaper of shaper::
    found: i64 = 0,             // masks of the features the font has
    has_mark: bool = false,     // GPOS places marks
    use_gpos: bool = false,
    use_kern: bool = false,
    machine: bool = false,
    classes: bool = false,      // GDEF has glyph classes
    blank: i64 = 0,             // the glyph of a space

    steps: Step[>..] = [],      // of GSUB, then of GPOS
    substitutions: i64 = 0,
    parts: Part[>..] = [],
    width: i64 = 1,             // words in a row

    pages: i32[>..] = [],       // of each 256 glyphs, where their slots are
    slots: u16[>..] = [],       // of each glyph, 0 when it is not known yet
    known: Known[>..] = [],
    boxes: Box[>..] = [],
    rows: Row[>..] = [],
    cells: Cell[>..] = [],
    hits: Hit[>..] = [],
    rules: Rule[>..] = [],
    lists: List[>..] = [],
    nodes: Node[>..] = [],
    tested: i64 = 0,            // subtables, while learning
    index: Memo[>..] = [],      // finds cells and rules for good
    indexed: i64 = 0,
    memo: Memo[>..] = [],       // answers that may be forgotten
    shift: i64 = 0,
    clashes: i64 = 0,
    chars: Char[>..] = [],
    misses: i64 = 0,
}

const UNSET: i64 = -0x80000000;
// What a plan may learn. Fonts that are not hostile stay far below.
const MOST_PARTS: i64 = 1<<16;
const MOST_LEARNED: i64 = 1<<20;
const MOST_TESTED: i64 = 1<<28;
const MOST_SUMMED: i64 = 1<<12;     // rules read while making a plan, to know when they cannot apply

// ---- buffer

inline fn trait(g: const Glyph&, t: i64) -> bool { return g.traits&t != 0; }

fn physical(b: const Buffer&, at: i64) -> i64 { return if at < b.done { at } else { at-b.done+b.at }; }

fn next(b: Buffer&) {
    if b.done != b.at { b.glyphs[b.done] = b.glyphs[b.at]; }
    b.done += 1; b.at += 1;
}

// Make the gap between output and input hold n more glyphs.
fn reserve(b: Buffer&, n: i64) {
    if b.done+n <= b.at { return; }
    let extra = b.done+n-b.at+16+b.len/8;
    b.glyphs.resize(max(b.glyphs.len,b.len+extra),Glyph {});
    var i = b.len;
    while i > b.at { i -= 1; b.glyphs[i+extra] = b.glyphs[i]; }
    b.at += extra; b.len += extra;
}

// Stand at a position counted over output then input.
fn seek(b: Buffer&, to: i64) {
    while b.done < to && b.at < b.len { next(b); }
    if b.done <= to { return; }
    let n = b.done-to;
    if b.at < n { reserve(b,b.at-b.done+n); }
    var i: i64 = 0;
    while i < n {
        b.done -= 1; b.at -= 1; i += 1;
        if b.done != b.at { b.glyphs[b.at] = b.glyphs[b.done]; }
    }
}

// End a pass over the buffer: everything becomes input again.
fn rewind(b: Buffer&) {
    if b.done == b.at { b.done = 0; b.at = 0; return; }
    while b.at < b.len { next(b); }
    b.len = b.done;
    b.done = 0; b.at = 0;
}

fn merge(b: Buffer&, from: i64, to: i64) {
    if to-from < 2 { return; }
    var start = from; var end = to;
    var c = b.glyphs[from].cluster;
    for g in b.glyphs[from..to] { c = min(c,g.cluster); }
    if c != b.glyphs[end-1].cluster { while end < b.len && b.glyphs[end].cluster == b.glyphs[end-1].cluster { end += 1; } }
    if c != b.glyphs[start].cluster { while start > b.at && b.glyphs[start-1].cluster == b.glyphs[start].cluster { start -= 1; } }
    if start == b.at {
        let old = b.glyphs[start].cluster;
        var i = b.done;
        while i > 0 && b.glyphs[i-1].cluster == old && old != c { i -= 1; b.glyphs[i].cluster = c; }
    }
    for &g in b.glyphs[start..end] { g.cluster = c; }
}

fn merge_done(b: Buffer&, from: i64, to: i64) {
    if to-from < 2 { return; }
    var start = from; var end = to;
    var c = b.glyphs[from].cluster;
    for g in b.glyphs[from..to] { c = min(c,g.cluster); }
    while start > 0 && b.glyphs[start-1].cluster == b.glyphs[start].cluster { start -= 1; }
    while end < b.done && b.glyphs[end].cluster == b.glyphs[end-1].cluster { end += 1; }
    if end == b.done {
        let old = b.glyphs[end-1].cluster;
        var i = b.at;
        while i < b.len && b.glyphs[i].cluster == old { b.glyphs[i].cluster = c; i += 1; }
    }
    for &g in b.glyphs[start..end] { g.cluster = c; }
}

// Drop the current glyph, handing its cluster to a neighbor.
fn drop(b: Buffer&) {
    let c = b.glyphs[b.at].cluster;
    if (b.at+1 < b.len && b.glyphs[b.at+1].cluster == c) || (b.done > 0 && b.glyphs[b.done-1].cluster == c) { b.at += 1; return; }
    if b.done > 0 {
        if c < b.glyphs[b.done-1].cluster {
            let old = b.glyphs[b.done-1].cluster;
            var i = b.done;
            while i > 0 && b.glyphs[i-1].cluster == old { i -= 1; b.glyphs[i].cluster = c; }
        }
    } else if b.at+1 < b.len { merge(b,b.at,b.at+2); }
    b.at += 1;
}

// ---- common tables

fn coverage(t: const u8[:], g: i64) -> i64 {
    let format = sfnt::u16_at(t,0);
    var lo: i64 = 0;
    var hi = sfnt::u16_at(t,2);
    if format == 1 {
        while lo < hi {
            let mid = (lo+hi)>>1;
            let v = sfnt::u16_at(t,4+2*mid);
            if v == g { return mid; }
            if v < g { lo = mid+1; } else { hi = mid; }
        }
    } else if format == 2 {
        while lo < hi {
            let mid = (lo+hi)>>1;
            let e = 4+6*mid;
            let first = sfnt::u16_at(t,e);
            if g < first { hi = mid; } else if g > sfnt::u16_at(t,e+2) { lo = mid+1; }
            else { return sfnt::u16_at(t,e+4)+g-first; }
        }
    }
    return -1;
}

fn class_of(t: const u8[:], g: i64) -> i64 {
    let format = sfnt::u16_at(t,0);
    if format == 1 {
        let i = g-sfnt::u16_at(t,2);
        return if i >= 0 && i < sfnt::u16_at(t,4) { sfnt::u16_at(t,6+2*i) } else { 0 };
    }
    if format != 2 { return 0; }
    var lo: i64 = 0;
    var hi = sfnt::u16_at(t,2);
    while lo < hi {
        let mid = (lo+hi)>>1;
        let e = 4+6*mid;
        if g < sfnt::u16_at(t,e) { hi = mid; } else if g > sfnt::u16_at(t,e+2) { lo = mid+1; }
        else { return sfnt::u16_at(t,e+4); }
    }
    return 0;
}

inline fn at16(t: const u8[:], at: i64) -> const u8[:] { return sfnt::sub(t,sfnt::u16_at(t,at)); }

fn has_classes(f: const sfnt::Face&) -> bool { return sfnt::u16_at(f.gdef,4) != 0; }

inline fn part_count(g: const Glyph&) -> i64 { return if g.kind&LIGATURE != 0 && g.whole { g.part } else { 1 }; }
inline fn part_index(g: const Glyph&) -> i64 { return if g.whole { 0 } else { g.part }; }

// ---- absolute offsets, where 0 is a table that is not there

inline fn read(t: const u8[:], base: i64, at: i64) -> i64 { return if base == 0 { 0 } else { sfnt::u16_at(t,base+at) }; }
inline fn follow(t: const u8[:], base: i64, at: i64) -> i64 {
    let o = read(t,base,at);
    return if o == 0 || base+o >= t.len { 0 } else { base+o };
}
inline fn view(t: const u8[:], base: i64) -> const u8[:] { return if base <= 0 || base >= t.len { t[..0] } else { t[base..] }; }

// ---- memory

const PAIR: i64 = 1;            // the pair adjustment of a hit and the next glyph
const LIGATURES: i64 = 2;       // the first ligature of a hit that the next glyph allows
const NEXT: i64 = 3;            // the rules that the next glyph allows
const PREVIOUS: i64 = 4;
const CLASS: i64 = 5;           // the class of a glyph in a table
const COVERED: i64 = 6;         // its place in a coverage table, plus one
const CELL: i64 = 7;            // the cell of a lookup and a glyph
const LIST: i64 = 8;            // the rules of a subtable for a class or glyph
const BRANCH: i64 = 9;          // the node that follows one for a class or glyph
const COMPOSED: i64 = 10;       // the character that two make, plus one
const MARKED: i64 = 11;         // the place of the mark of a hit on another glyph
const NAMED: i64 = 12;          // the kind and flags of a lookup

// `a` is below 2^43 and `slot` below 2^17.
inline fn key_of(kind: i64, a: i64, slot: i64) -> u64 { return (a<<21 | slot<<4 | kind) as u64; }
inline fn spot(p: const Plan&, key: u64) -> i64 { return ((key*0x9E3779B97F4A7C15)>>p.shift) as i64; }

fn remember(p: Plan&, key: u64, value: u64) {
    let m .= p.memo[spot(p,key)];
    if m.key != 0 {
        p.clashes += 1;
        if p.clashes > p.memo.len && p.memo.len < 1<<16 { widen_memo(p,4*p.memo.len); remember_there(p,key,value); return; }
    }
    m.key = key; m.value = value;
}
fn remember_there(p: Plan&, key: u64, value: u64) { p.memo[spot(p,key)] = Memo {key:key,value:value}; }
fn widen_memo(p: Plan&, n: i64) {
    p.memo.clear();
    p.memo.resize(n,Memo {});
    p.shift = 64-ctz(n as u64);
    p.clashes = 0;
}

// The index keeps everything, in open addressing.
inline fn home(p: const Plan&, key: u64) -> i64 { return (((key*0x9E3779B97F4A7C15)>>32) as i64)&(p.index.len-1); }
fn find(p: const Plan&, key: u64) -> i64 {
    var i = home(p,key);
    while p.index[i].key != 0 {
        if p.index[i].key == key { return p.index[i].value as i64; }
        i = (i+1)&(p.index.len-1);
    }
    return -1;
}
fn keep(p: Plan&, key: u64, value: i64) {
    if 2*p.indexed >= p.index.len {
        var old: Memo[>..] = [];
        old.append(p.index[..]);
        p.index.clear();
        p.index.resize(4*old.len,Memo {});
        for m in old { if m.key != 0 { insert(p,m); } }
    }
    insert(p,Memo {key:key,value:value as u64});
    p.indexed += 1;
}
fn insert(p: Plan&, m: Memo) {
    var i = home(p,m.key);
    while p.index[i].key != 0 { i = (i+1)&(p.index.len-1); }
    p.index[i] = m;
}

fn class_in(p: Plan&, pass: const Pass&, table: i64, g: const Glyph&) -> i64 {
    let key = key_of(CLASS,2*table+pass.placing as i64,g.slot);
    let m .= p.memo[spot(p,key)];
    if m.key == key { return m.value as i64; }
    let c = class_of(view(pass.table,table),g.id);
    remember(p,key,c as u64);
    return c;
}
fn covered_in(p: Plan&, pass: const Pass&, table: i64, g: const Glyph&) -> i64 {
    let key = key_of(COVERED,2*table+pass.placing as i64,g.slot);
    let m .= p.memo[spot(p,key)];
    if m.key == key { return m.value as i64-1; }
    let c = coverage(view(pass.table,table),g.id);
    remember(p,key,(c+1) as u64);
    return c;
}

// ---- learning

// A small summary of a set of glyphs. It may claim glyphs that the set does
// not have, and never misses one that it does.
struct Filter { a: u64 = 0, b: u64 = 0, c: u64 = 0 }

inline fn holds(s: const Filter&, g: i64) -> bool {
    return s.a>>(g&63)&1 != 0 && s.b>>(g>>4&63)&1 != 0 && s.c>>(g>>9&63)&1 != 0;
}
inline fn admit(s: Filter&, g: i64) {
    s.a |= 1 as u64<<(g&63); s.b |= 1 as u64<<(g>>4&63); s.c |= 1 as u64<<(g>>9&63);
}
fn bits(from: i64, to: i64) -> u64 {
    var v: u64 = 0;
    for i in min(64,to-from+1) { v |= 1 as u64<<(from+i&63); }
    return v;
}
fn admit_all(s: Filter&, coverage: const u8[:]) {
    let format = sfnt::u16_at(coverage,0);
    if format == 1 { for i in sfnt::u16_at(coverage,2) { admit(s,sfnt::u16_at(coverage,4+2*i)); } }
    if format != 2 { return; }
    for i in sfnt::u16_at(coverage,2) {
        admit_range(s,sfnt::u16_at(coverage,4+6*i),sfnt::u16_at(coverage,6+6*i));
    }
}
fn admit_range(s: Filter&, from: i64, to: i64) {
    if to >= from { s.a |= bits(from,to); s.b |= bits(from>>4,to>>4); s.c |= bits(from>>9,to>>9); }
}

// Where a lookup is, its kind and its flags, with the mark set above bit 16.
struct Lookup { at: i64, kind: i64, flags: i64, far: bool, count: i64 }

fn lookup(t: const u8[:], placing: bool, index: i64) -> Lookup {
    let list = sfnt::u16_at(t,8);
    let at = if index < read(t,list,0) { follow(t,list,2+2*index) } else { 0 };
    var l = Lookup {at:at,kind:read(t,at,0),flags:read(t,at,2),far:false,count:read(t,at,4)};
    if l.flags&16 != 0 { l.flags |= read(t,at,6+2*l.count)<<16; }
    if l.kind == (if placing { 9 } else { 7 }) { l.far = true; l.kind = read(t,follow(t,at,6),2); }
    return l;
}

// The kind of a lookup that a rule names, with its flags above bit 16.
fn named_lookup(p: Plan&, pass: const Pass&, index: i64) -> i64 {
    let key = key_of(NAMED,2*index+pass.placing as i64,0);
    let m .= p.memo[spot(p,key)];
    if m.key == key { return m.value as i64; }
    let l = lookup(pass.table,pass.placing,index);
    let v = l.flags<<16 | l.kind;
    remember(p,key,v as u64);
    return v;
}

fn subtable(t: const u8[:], l: const Lookup&, i: i64) -> i64 {
    let at = follow(t,l.at,6+2*i);
    if !l.far || at == 0 { return at; }
    let o = sfnt::u32_at(t,at+4);
    return if o == 0 || at+o >= t.len || at+o > 0x7FFFFFFF { 0 } else { at+o };
}

// The coverage table for the glyphs a subtable can start at.
fn starts(t: const u8[:], placing: bool, kind: i64, at: i64) -> i64 {
    let context = if placing { 7 } else { 5 };
    var where: i64 = 2;
    if read(t,at,0) == 3 {
        if kind == context { where = 6; }
        if kind == context+1 { where = 6+2*read(t,at,2); }
    }
    return follow(t,at,where);
}

// Take on a step's lookup, once its features are settled.
fn enlist(p: Plan&, t: const u8[:], placing: bool, s: Step) {
    let l = lookup(t,placing,s.lookup);
    var step = s;
    step.kind = l.kind as! i32; step.flags = l.flags as! i32;
    step.first = p.parts.len as! i32;
    for i in l.count {
        let at = subtable(t,l,i);
        if at == 0 { continue; }
        if p.parts.len >= MOST_PARTS { break; }
        var part = Part {at:at as! i32,starts:Filter {}};
        admit_all(part.starts,view(t,starts(t,placing,l.kind,at)));
        step.all.a |= part.starts.a; step.all.b |= part.starts.b; step.all.c |= part.starts.c;
        p.parts.push(part);
        need(step.with,t,placing,l.kind,at,p);
    }
    step.count = (p.parts.len-step.first) as! i32;
    p.steps.push(step);
}

// Add the glyphs of which a subtable needs one next to the glyph it starts at.
// Most text has no accents to join, so this rules out many lookups at once.
fn need(s: Filter&, t: const u8[:], placing: bool, kind: i64, at: i64, p: Plan&) {
    let format = read(t,at,0);
    if !placing && kind == 4 && format == 1 {
        for i in read(t,at,4) {
            let set = follow(t,at,6+2*i);
            let n = read(t,set,0);
            p.tested += n;
            if p.tested > 1<<16 { break; }
            for k in n {
                let r = follow(t,set,2+2*k);
                if read(t,r,2) == 1 { s.a = ~0; s.b = ~0; s.c = ~0; return; }
                admit(s,read(t,r,4));
            }
        }
        if p.tested <= 1<<16 { return; }
    }
    if format == 3 && kind == (if placing { 8 } else { 6 }) {
        let back = read(t,at,2);
        let n = read(t,at,4+2*back);
        let ahead = read(t,at,6+2*back+2*n);
        let one = if n > 1 { follow(t,at,8+2*back) } else if ahead > 0 { follow(t,at,8+2*back+2*n) } else if back > 0 { follow(t,at,4) } else { -1 };
        if one >= 0 { admit_all(s,view(t,one)); return; }
    }
    let chained = kind == (if placing { 8 } else { 6 });
    if (format == 1 || format == 2) && (chained || kind == (if placing { 7 } else { 5 })) && need_rules(s,t,at,format,chained,p) { return; }
    s.a = ~0; s.b = ~0; s.c = ~0;
}

// The same for rules by glyph or class. False when some rule needs none.
fn need_rules(s: Filter&, t: const u8[:], at: i64, format: i64, chained: bool, p: Plan&) -> bool {
    let kind = rules_by(t,at,format,chained);
    let sets: i64 = if format == 1 { 4 } else if chained { 10 } else { 6 };
    var classes: u64[3] = [0,0,0];      // wanted of each table, together with those 64 higher
    for i in read(t,at,sets) {
        let set = follow(t,at,sets+2+2*i);
        p.tested += read(t,set,0)+1;
        if p.tested > MOST_SUMMED { return false; }
        for k in read(t,set,0) {
            let rule = follow(t,set,2+2*k);
            if rule == 0 { continue; }
            p.rules.clear();
            add_rule(p,t,kind,rule,chained,false);
            for q in p.rules {
                let side: i64 = if q.count > 1 { 0 } else if q.ahead > 0 { 1 } else { 2 };
                if side == 2 && q.back == 0 { return false; }
                let want = sfnt::u16_at(t,[q.input_at,q.ahead_at,q.back_at][side]);
                if format == 1 { admit(s,want); continue; }
                if want == 0 { return false; }
                classes[side] |= 1 as u64<<(want&63);
            }
        }
    }
    for tables,i in [kind.middle,kind.right,kind.left] { if classes[i] != 0 { admit_classes(s,view(t,tables),classes[i]); } }
    return true;
}

fn admit_classes(s: Filter&, t: const u8[:], classes: u64) {
    let format = sfnt::u16_at(t,0);
    if format == 1 {
        let first = sfnt::u16_at(t,2);
        for i in sfnt::u16_at(t,4) { if classes>>(sfnt::u16_at(t,6+2*i)&63)&1 != 0 { admit(s,first+i); } }
    } else if format == 2 {
        for i in sfnt::u16_at(t,2) {
            if classes>>(sfnt::u16_at(t,8+6*i)&63)&1 != 0 { admit_range(s,sfnt::u16_at(t,4+6*i),sfnt::u16_at(t,6+6*i)); }
        }
    }
}

fn forget(f: const sfnt::Face&, p: Plan&) {
    p.classes = sfnt::u16_at(f.gdef,4) != 0;
    p.width = max(1,(p.steps.len+63)>>6);
    p.pages.clear(); p.pages.resize(256,0);
    p.slots.clear(); p.slots.resize(256,0);         // for pages without a known glyph
    p.boxes.clear(); p.known.clear(); p.known.push(Known {id:-1});
    p.rows.clear(); p.rows.resize(p.width,Row {});
    p.cells.clear(); p.hits.clear(); p.rules.clear(); p.lists.clear(); p.nodes.clear();
    p.tested = 0;
    p.index.clear(); p.index.resize(256,Memo {}); p.indexed = 0;
    widen_memo(p,256);
    p.chars.clear(); p.chars.resize(128,Char {});
    p.misses = 0;
}

fn too_much(p: const Plan&) -> bool {
    return p.known.len > 0xF000 || p.hits.len > MOST_LEARNED/2 || p.rules.len > MOST_LEARNED/2 || p.cells.len > MOST_LEARNED/2 || p.nodes.len > MOST_LEARNED/2 ||
        p.rows.len > MOST_LEARNED/2 || p.indexed > MOST_LEARNED/2 || p.tested > MOST_TESTED/2;
}

inline fn learn(f: const sfnt::Face&, p: Plan&, id: i64) -> i64 {
    let s = p.slots[p.pages[id>>8&255]+(id&255)] as i64;
    return if s != 0 { s } else { learn_new(f,p,id) };
}

fn learn_new(f: const sfnt::Face&, p: Plan&, id: i64) -> i64 {
    if p.known.len > 0xFFFF { return 0xFFFF; }
    let slot = p.known.len;
    let page = id>>8&255;
    if p.pages[page] == 0 { p.pages[page] = p.slots.len as! i32; p.slots.resize(p.slots.len+256,0); }
    p.slots[p.pages[page]+(id&255)] = slot as! u16;
    var k = Known {id:id as! i32};
    let c = class_of(at16(f.gdef,4),id);
    k.kind = (if c >= 1 && c <= 3 { 1<<c } else { 0 }) as! u8;
    if c == 3 {
        k.mark_class = class_of(at16(f.gdef,10),id) as! u8;
        for i in 32 { if in_set(f,i,id) { k.sets |= 1 as u32<<i; } }
    }
    p.known.push(k);
    let full = p.hits.len > MOST_LEARNED || p.rows.len > MOST_LEARNED || p.tested > MOST_TESTED;
    for w in p.width {
        var row = Row {cells:p.cells.len};
        if !full { for s in 64*w..min(64*w+64,p.steps.len) {
            let step .= p.steps[s];
            if holds(step.with,id) { row.follows |= 1 as u64<<(s&63); }
            if !holds(step.all,id) { continue; }
            let cell = gather(p,if s < p.substitutions { f.gsub } else { f.gpos },s >= p.substitutions,step.kind,step.first,step.count,id);
            if cell.count == 0 { continue; }
            row.bits |= 1 as u64<<(s&63);
            p.cells.push(cell);
        } }
        p.rows.push(row);
    }
    return slot;
}

// Note that a subtable covers a glyph, if it does. True when none after it can
// matter.
fn strike(p: Plan&, t: const u8[:], placing: bool, kind: i64, at: i64, id: i64) -> bool {
    var c = coverage(view(t,starts(t,placing,kind,at)),id);
    if c < 0 { return false; }
    let single = !placing && kind == 1;
    if single {
        if read(t,at,0) == 1 { c = (id+read(t,at,4))&0xFFFF; }
        else if c < read(t,at,4) { c = read(t,at,6+2*c); }
        else { return false; }
    }
    p.hits.push(Hit {at:at as! i32,covered:c as! i32});
    return single;
}

fn gather(p: Plan&, t: const u8[:], placing: bool, kind: i64, first: i64, count: i64, id: i64) -> Cell {
    let from = p.hits.len;
    p.tested += count;
    for part in p.parts[first..first+count] {
        if !holds(part.starts,id) { continue; }
        if strike(p,t,placing,kind,part.at,id) { break; }
    }
    return Cell {first:from as! i32,count:(p.hits.len-from) as! i32};
}

inline fn cell_at(row: const Row&, bit: u64) -> i64 { return row.cells+popcount(row.bits&(bit-1)); }

// The cell of a lookup that a rule names, or -1 when it does not start here.
fn cell_of(p: Plan&, t: const u8[:], placing: bool, index: i64, g: const Glyph&) -> i64 {
    let key = key_of(CELL,2*index+placing as i64,g.slot);
    let old = find(p,key);
    if old >= 0 { return old-1; }
    var cell: i64 = -1;
    if p.hits.len < MOST_LEARNED && p.indexed < MOST_LEARNED && p.tested < MOST_TESTED {
        let from = p.hits.len;
        let l = lookup(t,placing,index);
        p.tested += l.count;
        for i in l.count {
            let at = subtable(t,l,i);
            if strike(p,t,placing,l.kind,at,g.id) { break; }
        }
        if p.hits.len > from {
            cell = p.cells.len;
            p.cells.push(Cell {first:from as! i32,count:(p.hits.len-from) as! i32});
        }
        keep(p,key,cell+1);
    }
    return cell;
}

fn in_set(f: const sfnt::Face&, i: i64, id: i64) -> bool {
    if sfnt::u16_at(f.gdef,2) < 2 { return false; }
    let sets = at16(f.gdef,12);
    return i < sfnt::u16_at(sets,2) && coverage(sfnt::sub(sets,sfnt::u32_at(sets,4+4*i)),id) >= 0;
}

// Give a place in the buffer another glyph.
fn substitute(f: const sfnt::Face&, p: Plan&, b: Buffer&, g: Glyph&, id: i64, guess: i64) {
    let slot = learn(f,p,id);
    g.id = id as! i32;
    g.slot = slot as! i32;
    g.traits |= SUBSTITUTED as! i32;
    if p.classes { g.kind = p.known[slot].kind; g.mark_class = p.known[slot].mark_class; }
    else if guess != 0 { g.kind = guess as! u8; }
    b.kinds |= g.kind;
    b.work -= p.width;
    for w in p.width {
        let row .= p.rows[slot*p.width+w];
        b.present[w] |= row.bits; b.follows[w] |= row.follows;
    }
}

// ---- matching

inline fn seen(f: const sfnt::Face&, p: const Plan&, pass: const Pass&, g: const Glyph&) -> bool {
    return !pass.picky || !passed(f,p,pass.flags,g);
}
fn heed(pass: Pass&, b: const Buffer&, flags: i64) {
    pass.flags = flags;
    pass.picky = flags&14&b.kinds != 0 || (b.kinds&MARK != 0 && flags&0xFF10 != 0);
}
fn passed(f: const sfnt::Face&, p: const Plan&, flags: i64, g: const Glyph&) -> bool {
    if g.kind&flags&14 != 0 { return true; }
    if g.kind&MARK != 0 {
        if flags&16 != 0 {
            let i = flags>>16;
            return if i < 32 { p.known[g.slot].sets>>i&1 == 0 } else { !in_set(f,i,g.id) };
        }
        if flags&0xFF00 != 0 { return (flags>>8&255) != g.mark_class; }
    }
    return false;
}

const SKIP: i64 = 0;
const MISS: i64 = 1;
const HIT: i64 = 2;

const ANY: i64 = 0;
const BY_ID: i64 = 1;
const BY_CLASS: i64 = 2;
const BY_COVERAGE: i64 = 3;

fn fits(p: Plan&, pass: const Pass&, how: i64, table: i64, want: i64, g: const Glyph&) -> bool {
    if how == BY_ID { return g.id == want; }
    if how == BY_CLASS { return class_in(p,pass,table,g) == want; }
    if how == BY_COVERAGE { return want != 0 && table+want < pass.table.len && covered_in(p,pass,table+want,g) >= 0; }
    return true;
}

inline fn invisible(g: const Glyph&) -> bool { return g.traits&(IGNORABLE | SUBSTITUTED) == IGNORABLE; }

// `context` is for backtrack and lookahead, which see every feature's glyphs.
fn test(f: const sfnt::Face&, p: Plan&, pass: const Pass&, g: const Glyph&, context: bool, how: i64, table: i64, want: i64) -> i64 {
    if !seen(f,p,pass,g) { return SKIP; }
    let faint = invisible(g) &&
        (pass.placing || !trait(g,ZWNJ) || (context && pass.skip_zwnj)) &&
        (!trait(g,ZWJ) || context || pass.skip_zwj) && (pass.placing || !trait(g,HIDDEN));
    let masked = !context && g.mask&pass.mask == 0;
    if !masked && (if how == ANY { !faint } else { fits(p,pass,how,table,want,g) }) { return HIT; }
    return if faint { SKIP } else { MISS };
}

// The next glyph after a position in the input, or -1.
fn after(f: const sfnt::Face&, p: Plan&, pass: const Pass&, b: const Buffer&, from: i64, context: bool, how: i64, table: i64, want: i64) -> i64 {
    var i = from+1;
    while i < b.len {
        let r = test(f,p,pass,b.glyphs[i],context,how,table,want);
        if r != SKIP { return if r == HIT { i } else { -1 }; }
        i += 1;
    }
    return -1;
}
fn before(f: const sfnt::Face&, p: Plan&, pass: const Pass&, b: const Buffer&, from: i64, context: bool, how: i64, table: i64, want: i64) -> i64 {
    var i = from;
    while i > 0 {
        i -= 1;
        let r = test(f,p,pass,b.glyphs[i],context,how,table,want);
        if r != SKIP { return if r == HIT { i } else { -1 }; }
    }
    return -1;
}

// The place of the glyph that comes next whatever is asked of it. It is the
// end of the run without one, and -1 if an invisible glyph makes that depend.
fn next_at(f: const sfnt::Face&, p: const Plan&, pass: const Pass&, b: const Buffer&) -> i64 {
    var i = b.at+1;
    if !pass.picky && !b.faint { return i; }
    while i < b.len {
        let g .= b.glyphs[i];
        if seen(f,p,pass,g) { return if invisible(g) { -1 } else { i }; }
        i += 1;
    }
    return i;
}
// The same before the current glyph, as a slot: 0 without one.
fn previous_slot(f: const sfnt::Face&, p: const Plan&, pass: const Pass&, b: const Buffer&) -> i64 {
    var i = b.done;
    while i > 0 {
        i -= 1;
        let g .= b.glyphs[i];
        if seen(f,p,pass,g) { return if invisible(g) { -1 } else { g.slot }; }
    }
    return 0;
}
inline fn next_slot(f: const sfnt::Face&, p: const Plan&, pass: const Pass&, b: const Buffer&) -> i64 {
    let i = next_at(f,p,pass,b);
    return if i < 0 { -1 } else if i < b.len { b.glyphs[i].slot } else { 0 };
}

const LONGEST: i64 = 64;

struct Match { places: i32[64] = [0;64], count: i64 = 0, end: i64 = 0, parts: i64 = 0 }

// Match the glyphs after the current one against values at `at` in the table.
fn input(f: const sfnt::Face&, p: Plan&, pass: const Pass&, b: const Buffer&, count: i64, how: i64, table: i64, at: i64, m: Match&) -> bool {
    if count < 1 || count > LONGEST { return false; }
    let first .= b.glyphs[b.at];
    m.count = count;
    m.places[0] = b.at as! i32;
    m.parts = part_count(first);
    let lig = first.ligature; let part = part_index(first);
    var lenient: i64 = -1;
    var i = b.at;
    for k in 1..count {
        i = after(f,p,pass,b,i,false,how,table,sfnt::u16_at(pass.table,at+2*(k-1)));
        if i < 0 { return false; }
        m.places[k] = i as! i32;
        let g .= b.glyphs[i];
        let glig = g.ligature; let gpart = part_index(g);
        // Marks on different components of a ligature do not combine,
        // unless the lookup ignores that ligature.
        if lig != 0 && part != 0 {
            if lig != glig || part != gpart {
                if lenient < 0 {
                    var j = b.done;
                    lenient = 0;
                    while j > 0 && b.glyphs[j-1].ligature == lig {
                        j -= 1;
                        if part_index(b.glyphs[j]) == 0 { if !seen(f,p,pass,b.glyphs[j]) { lenient = 1; } break; }
                    }
                }
                if lenient == 0 { return false; }
            }
        } else if glig != 0 && gpart != 0 && glig != lig { return false; }
        m.parts += part_count(g);
    }
    m.end = i+1;
    return true;
}

fn backtrack(f: const sfnt::Face&, p: Plan&, pass: const Pass&, b: const Buffer&, r: const Rule&) -> bool {
    var i = b.done;
    for k in r.back {
        i = before(f,p,pass,b,i,true,r.how,r.left,sfnt::u16_at(pass.table,r.back_at+2*k));
        if i < 0 { return false; }
    }
    return true;
}
fn lookahead(f: const sfnt::Face&, p: Plan&, pass: const Pass&, b: const Buffer&, end: i64, r: const Rule&) -> bool {
    var i = end-1;
    for k in r.ahead {
        i = after(f,p,pass,b,i,true,r.how,r.right,sfnt::u16_at(pass.table,r.ahead_at+2*k));
        if i < 0 { return false; }
    }
    return true;
}

// ---- lookups

// Note which steps can apply somewhere in the run, before the first does.
fn survey(p: const Plan&, b: Buffer&) {
    b.present.clear(); b.present.resize(p.width,0);
    b.follows.clear(); b.follows.resize(p.width,0);
    var kinds: i64 = 0;
    var all: u64 = 0;
    var follows: u64 = 0;
    for g in b.glyphs[..b.len] {
        let row .= p.rows[g.slot*p.width];
        all |= row.bits; follows |= row.follows; kinds |= g.kind;
    }
    b.kinds = kinds;
    b.present[0] = all; b.follows[0] = follows;
    if p.width == 1 { return; }
    for g in b.glyphs[..b.len] {
        for w in 1..p.width { let row .= p.rows[g.slot*p.width+w]; b.present[w] |= row.bits; b.follows[w] |= row.follows; }
    }
}

// Run the steps in from..to that have something to start at.
fn sweep(f: const sfnt::Face&, p: Plan&, pass: Pass&, b: Buffer&, from: i64, to: i64) {
    var s = from;
    while s < to {
        let left = (b.present[s>>6]&b.follows[s>>6])>>(s&63);
        if left == 0 { s = ((s>>6)+1)<<6; continue; }
        s += ctz(left);
        if s >= to { return; }
        apply(f,p,pass,b,s);
        s += 1;
    }
}

fn apply(f: const sfnt::Face&, p: Plan&, pass: Pass&, b: Buffer&, s: i64) {
    let step .= p.steps[s];
    let kind = step.kind as i64;
    pass.mask = step.mask; pass.alternate = step.value;
    pass.skip_zwnj = step.zwnj; pass.skip_zwj = step.zwj;
    heed(pass,b,step.flags); pass.depth = 0;
    let bit = 1 as u64<<(s&63);
    let w = s>>6;
    if !pass.placing && kind == 8 {
        var i = b.len;
        while i > 0 {
            i -= 1;
            let g .= b.glyphs[i];
            let row .= p.rows[g.slot*p.width+w];
            if row.bits&bit == 0 || g.mask&pass.mask == 0 || !seen(f,p,pass,g) { continue; }
            b.at = i; b.done = i;
            if context(f,p,pass,b,cell_at(row,bit),kind) { heed(pass,b,pass.flags); }
        }
        b.at = 0; b.done = 0;
        return;
    }
    b.last_base = -1; b.base_until = 0;
    if pass.placing && kind == 2 && !pass.picky && !b.faint { kern(f,p,pass,b,w,bit); return; }
    if !pass.placing && kind == 1 { single(f,p,pass,b,w,bit); return; }
    let ligatures = !pass.placing && kind == 4 && !pass.picky && !b.faint && step.with.a != ~0;
    let mask = pass.mask;
    var i: i64 = 0;
    while i < b.len {
        let g .= b.glyphs[i];
        let row .= p.rows[g.slot*p.width+w];
        i += 1;
        if row.bits&bit == 0 || g.mask&mask == 0 || !seen(f,p,pass,g) { continue; }
        if ligatures && (i == b.len || p.rows[b.glyphs[i].slot*p.width+w].follows&bit == 0) { continue; }
        if b.done == b.at { b.done = i-1; b.at = i-1; } else { while b.at < i-1 { next(b); } }
        if !once(f,p,pass,b,cell_at(row,bit),kind) { continue; }
        i = b.at;
        if !pass.placing { heed(pass,b,pass.flags); }       // there may be marks now
    }
    rewind(b);
}

// Replace glyphs one for one.
fn single(f: const sfnt::Face&, p: Plan&, pass: Pass&, b: Buffer&, w: i64, bit: u64) {
    let mask = pass.mask;
    for &g in b.glyphs[..b.len] {
        let row .= p.rows[g.slot*p.width+w];
        if row.bits&bit == 0 || g.mask&mask == 0 || !seen(f,p,pass,g) { continue; }
        let c = p.cells[cell_at(row,bit)].first as i64;
        let id = p.hits[c].covered as i64;
        substitute(f,p,b,g,id,0);
        if b.work < 0 { return; }
        heed(pass,b,pass.flags);
    }
}

// Pair adjustment when no glyph is skipped, which is most kerning.
fn kern(f: const sfnt::Face&, p: Plan&, pass: const Pass&, b: Buffer&, w: i64, bit: u64) {
    var i: i64 = 0;
    while i+1 < b.len {
        let g .= b.glyphs[i];
        let row .= p.rows[g.slot*p.width+w];
        let z .= b.glyphs[i+1];
        i += 1;
        if row.bits&bit == 0 || g.mask&pass.mask == 0 || z.mask&pass.mask == 0 { continue; }
        let c .= p.cells[cell_at(row,bit)];
        b.work -= c.count;
        if b.work < 0 { break; }
        for hit in c.first..c.first+c.count {
            let key = key_of(PAIR,hit,z.slot);
            let m .= p.memo[spot(p,key)];
            var known = m.value;
            if m.key != key { known = find_pair(f,pass,p.hits[hit],g,z); remember(p,key,known); }
            if known&1 == 0 { continue; }
            if known&2 != 0 {
                let v = known as i64;
                g.x += (v<<32>>48) as! i32;
                g.advance += (v>>32) as! i32;
            } else {
                b.at = i-1; b.done = i-1;
                add_pair(f,pass,b,p.hits[hit],known,i);
                i = max(i,b.at);
            }
            break;
        }
    }
    b.at = 0; b.done = 0;
}

// Try each subtable that covers the current glyph until one applies.
recursive fn once(f: const sfnt::Face&, p: Plan&, pass: Pass&, b: Buffer&, cell: i64, kind: i64) -> bool {
    b.budget -= 1;
    if b.budget < 0 { return false; }
    if kind == (if pass.placing { 7 } else { 5 }) || kind == (if pass.placing { 8 } else { 6 }) || (!pass.placing && kind == 8) {
        return context(f,p,pass,b,cell,kind);
    }
    let c = p.cells[cell];
    b.work -= c.count;
    if b.work < 0 { return false; }
    for i in c.first..c.first+c.count {
        let h = p.hits[i];
        if if pass.placing { position(f,p,pass,b,i,h,kind) } else { replace(f,p,pass,b,i,h,kind) } { return true; }
    }
    return false;
}

// ---- contextual rules

// Take apart the rules that a subtable has for the current glyph.
fn take_apart(p: Plan&, pass: const Pass&, h: Hit, kind: i64, g: const Glyph&) {
    let t = pass.table;
    let at = h.at as i64;
    let format = read(t,at,0);
    if !pass.placing && kind == 8 {
        let back = read(t,at,4);
        let ahead = read(t,at,6+2*back);
        let glyphs = at+8+2*back+2*ahead;
        if h.covered >= read(t,glyphs,0) { return; }
        p.rules.push(Rule {how:BY_COVERAGE as! i32,left:h.at,right:h.at,back_at:(at+6) as! i32,ahead_at:(at+8+2*back) as! i32,
                           back:back as! i32,ahead:ahead as! i32,result:read(t,glyphs,2+2*h.covered) as! i32});
        return;
    }
    let chained = kind == (if pass.placing { 8 } else { 6 });
    if format == 3 {
        add_rule(p,t,Rule {how:BY_COVERAGE as! i32,left:h.at,middle:h.at,right:h.at},at+2,chained,true);
        return;
    }
    if format != 1 && format != 2 { return; }
    let r = rules_by(t,at,format,chained);
    let sets: i64 = if format == 1 { 4 } else if chained { 10 } else { 6 };
    let which = if format == 1 { h.covered } else { class_of(view(t,r.middle),g.id) };
    if which >= read(t,at,sets) { return; }
    let set = follow(t,at,sets+2+2*which);
    for i in read(t,set,0) {
        let rule = follow(t,set,2+2*i);
        if rule != 0 { add_rule(p,t,r,rule,chained,false); }
    }
}

// What the rules of a subtable by glyph or class have in common.
fn rules_by(t: const u8[:], at: i64, format: i64, chained: bool) -> Rule {
    var r = Rule {how:(if format == 1 { BY_ID } else { BY_CLASS }) as! i32};
    if format == 2 {
        r.middle = follow(t,at,if chained { 6 } else { 4 }) as! i32;
        if chained { r.left = follow(t,at,4) as! i32; r.right = follow(t,at,8) as! i32; }
    }
    return r;
}

// Rules by coverage list that of the first glyph too, and the others don't.
fn add_rule(p: Plan&, t: const u8[:], kind: Rule, at: i64, chained: bool, first: bool) {
    var r = kind;
    let extra = if first { 1 } else { 0 };
    if chained {
        r.back = read(t,at,0) as! i32;
        r.back_at = (at+2) as! i32;
        let input_at = at+2+2*r.back;
        r.count = read(t,input_at,0) as! i32;
        r.input_at = (input_at+2+2*extra) as! i32;
        let ahead_at = input_at+2*r.count+2*extra;
        r.ahead = read(t,ahead_at,0) as! i32;
        r.ahead_at = (ahead_at+2) as! i32;
        let records_at = ahead_at+2+2*r.ahead;
        r.records = read(t,records_at,0) as! i32;
        r.records_at = (records_at+2) as! i32;
    } else {
        r.count = read(t,at,0) as! i32;
        r.records = read(t,at,2) as! i32;
        r.input_at = (at+4+2*extra) as! i32;
        r.records_at = (at+2+2*r.count+2*extra) as! i32;
    }
    if r.count >= 1 && r.count <= LONGEST { p.rules.push(r); }
}

// The rules of a cell, taken apart when first needed.
fn rules_of(p: Plan&, pass: const Pass&, cell: i64, kind: i64, g: const Glyph&) -> i64 {
    let c .= p.cells[cell];
    if c.list >= 0 { return c.list; }
    // Glyphs of one class share their rules.
    var key: u64 = 0;
    let h = p.hits[c.first];
    let format = read(pass.table,h.at,0);
    let tree = c.count == 1 && format != 3 && (pass.placing || kind != 8);
    if tree && format == 2 {
        let chained = kind == (if pass.placing { 8 } else { 6 });
        let class = class_of(view(pass.table,follow(pass.table,h.at,if chained { 6 } else { 4 })),g.id);
        key = key_of(LIST,2*(h.at as i64)+pass.placing as i64,class);
        let old = find(p,key);
        if old >= 0 { c.list = old as! i32; return old; }
    }
    let from = p.rules.len;
    for i in c.first..c.first+c.count {
        if p.rules.len > MOST_LEARNED { break; }
        take_apart(p,pass,p.hits[i],kind,g);
    }
    c.list = p.lists.len as! i32;
    p.lists.push(List {first:from as! i32,size:(p.rules.len-from) as! i32});
    if key != 0 { keep(p,key,c.list); }
    if tree && p.rules.len-from > 2 { plant(p,pass.table,p.lists[c.list]); }
    return c.list;
}

const AFTER: i64 = 0;           // sides of a branch: input, lookahead and backtrack
const AHEAD: i64 = 1;
const BEHIND: i64 = 2;

fn plant(p: Plan&, t: const u8[:], list: List&) {
    for r in p.rules[list.first..list.first+list.size] { if r.back+r.ahead > LONGEST { return; } }
    let root = p.nodes.len;
    p.nodes.push(Node {});
    for i in list.size {
        if p.nodes.len > MOST_LEARNED { return; }
        let r = p.rules[list.first+i];
        var n = root;
        for k in r.count-1 { n = branch(p,n,AFTER,sfnt::u16_at(t,r.input_at+2*k)); }
        for k in r.ahead { n = branch(p,n,AHEAD,sfnt::u16_at(t,r.ahead_at+2*k)); }
        for k in r.back { n = branch(p,n,BEHIND,sfnt::u16_at(t,r.back_at+2*k)); }
        if p.nodes[n].rule < 0 { p.nodes[n].rule = i; }
    }
    list.root = root as! i32;
}
fn branch(p: Plan&, from: i64, side: i64, want: i64) -> i64 {
    let key = key_of(BRANCH,4*from+side,want);
    let old = find(p,key);
    if old >= 0 { return old; }
    p.nodes[from].sides |= (1<<side) as! i32;
    p.nodes.push(Node {});
    keep(p,key,p.nodes.len-1);
    return p.nodes.len-1;
}

// The first rule of a tree that the glyphs around the current one match. It
// is `size` when none does, and -1 when an invisible glyph makes that hard.
fn search(f: const sfnt::Face&, p: Plan&, pass: const Pass&, b: Buffer&, list: const List&) -> i64 {
    let r = p.rules[list.first];
    var best: i64 = list.size;
    var trunk: i64 = list.root;
    var i = b.at;
    loop {
        // Look ahead from each length of input, and behind from each of those.
        var n = trunk;
        var j = i;
        loop {
            b.work -= 1;
            if b.work < 0 { return list.size; }
            let node = p.nodes[n];
            if node.rule >= 0 { best = min(best,node.rule); }
            if node.sides&(1<<BEHIND) != 0 {
                let found = search_behind(f,p,pass,b,r,n);
                if found < 0 { return -1; }
                best = min(best,found);
            }
            if node.sides&(1<<AHEAD) == 0 { break; }
            j += 1;
            while j < b.len && !seen(f,p,pass,b.glyphs[j]) { j += 1; }
            if j >= b.len { break; }
            let g .= b.glyphs[j];
            if invisible(g) { return -1; }
            n = find(p,key_of(BRANCH,4*n+AHEAD,if r.how == BY_ID { g.id } else { class_in(p,pass,r.right,g) }));
            if n < 0 { break; }
        }
        if p.nodes[trunk].sides&(1<<AFTER) == 0 { break; }
        i += 1;
        while i < b.len && !seen(f,p,pass,b.glyphs[i]) { i += 1; }
        if i >= b.len { break; }
        let g .= b.glyphs[i];
        if invisible(g) { return -1; }
        if g.mask&pass.mask == 0 { break; }
        trunk = find(p,key_of(BRANCH,4*trunk+AFTER,if r.how == BY_ID { g.id } else { class_in(p,pass,r.middle,g) }));
        if trunk < 0 { break; }
    }
    return best;
}

fn search_behind(f: const sfnt::Face&, p: Plan&, pass: const Pass&, b: Buffer&, r: const Rule&, from: i64) -> i64 {
    var best = 1<<32;
    var n = from;
    var i = b.done;
    while p.nodes[n].sides&(1<<BEHIND) != 0 {
        b.work -= 1;
        i -= 1;
        while i >= 0 && !seen(f,p,pass,b.glyphs[i]) { i -= 1; }
        if i < 0 { break; }
        let g .= b.glyphs[i];
        if invisible(g) { return -1; }
        n = find(p,key_of(BRANCH,4*n+BEHIND,if r.how == BY_ID { g.id } else { class_in(p,pass,r.left,g) }));
        if n < 0 { break; }
        if p.nodes[n].rule >= 0 { best = min(best,p.nodes[n].rule); }
    }
    return best;
}

// A bit for each of up to 64 rules that the neighbor in a slot allows.
fn allowed(p: Plan&, pass: const Pass&, from: i64, n: i64, side: i64, slot: i64) -> u64 {
    let key = key_of(side,2*from+pass.placing as i64,slot);
    let m .= p.memo[spot(p,key)];
    if m.key == key { return m.value; }
    var bits: u64 = 0;
    let id: i64 = p.known[slot].id;
    var last: i64 = -1;             // consecutive rules tend to share a class table
    var class: i64 = 0;
    for i in n {
        let r .= p.rules[from+i];
        var table: i64 = r.left; var at: i64 = r.back_at; var asks = r.back > 0;
        if side == NEXT {
            asks = r.count > 1 || r.ahead > 0;
            if r.count > 1 { table = r.middle; at = r.input_at; } else { table = r.right; at = r.ahead_at; }
        }
        var ok = !asks;
        if asks && slot != 0 {
            let want = sfnt::u16_at(pass.table,at);
            if r.how == BY_ID { ok = id == want; }
            else if r.how == BY_CLASS {
                if table != last { last = table; class = class_of(view(pass.table,table),id); }
                ok = class == want;
            } else { ok = want != 0 && coverage(view(pass.table,table+want),id) >= 0; }
        }
        if ok { bits |= 1 as u64<<i; }
    }
    remember(p,key,bits);
    return bits;
}

// Apply the first rule that matches at the current glyph.
recursive fn context(f: const sfnt::Face&, p: Plan&, pass: Pass&, b: Buffer&, cell: i64, kind: i64) -> bool {
    let at = rules_of(p,pass,cell,kind,b.glyphs[b.at]);
    let list = p.lists[at];
    let from = list.first as i64;
    let size = list.size as i64;
    if size == 0 { return false; }
    let reverse = !pass.placing && kind == 8;
    if reverse && pass.depth > 0 { return false; }
    var i: i64 = 0;
    if list.root >= 0 {
        i = search(f,p,pass,b,list);
        if i == size { return false; }
        // Only the components of ligatures can still rule it out.
        if i >= 0 { let r = p.rules[from+i]; if rule(f,p,pass,b,r) { return true; } }
        i += 1;
    }
    let ahead = next_slot(f,p,pass,b);
    let behind = previous_slot(f,p,pass,b);
    while i < size {
        let n = min(64,size-i);
        var left: u64 = ~0>>(64-n);
        if ahead >= 0 { left &= allowed(p,pass,from+i,n,NEXT,ahead); }
        if behind >= 0 && left != 0 { left &= allowed(p,pass,from+i,n,PREVIOUS,behind); }
        b.work -= 1;
        while left != 0 {
            b.work -= 1;
            if b.work < 0 { return false; }
            let r = p.rules[from+i+ctz(left)];
            left &= left-1;
            if reverse {
                if !backtrack(f,p,pass,b,r) || !lookahead(f,p,pass,b,b.at+1,r) { continue; }
                substitute(f,p,b,b.glyphs[b.at],r.result,0);
                return true;
            }
            if rule(f,p,pass,b,r) { return true; }
        }
        i += n;
    }
    return false;
}

// Match a contextual rule and run the lookups it names.
recursive fn rule(f: const sfnt::Face&, p: Plan&, pass: Pass&, b: Buffer&, r: const Rule&) -> bool {
    b.work -= r.back+r.count+r.ahead;
    if !backtrack(f,p,pass,b,r) { return false; }
    var m = Match {};
    if !input(f,p,pass,b,r.count,r.how,r.middle,r.input_at,m) || !lookahead(f,p,pass,b,m.end,r) { return false; }
    // Count positions over output then input from here on.
    let shift = b.done-b.at;
    var end = m.end+shift;
    var count = m.count;
    for &q in m.places[..count] { q += shift as! i32; }
    for k in r.records {
        let which = sfnt::u16_at(pass.table,r.records_at+4*k);
        if which >= count { continue; }
        let length = b.done+b.len-b.at;
        let place = m.places[which] as i64;
        if place >= length { continue; }
        seek(b,place);
        if b.budget <= 0 || pass.depth >= 8 { break; }
        let index = sfnt::u16_at(pass.table,r.records_at+4*k+2);
        if b.at >= b.len { continue; }
        let cell = cell_of(p,pass.table,pass.placing,index,b.glyphs[b.at]);
        if cell < 0 { continue; }
        let named = named_lookup(p,pass,index);
        let flags = pass.flags;
        heed(pass,b,named>>16);
        pass.depth += 1;
        let applied = once(f,p,pass,b,cell,named&0xFFFF);
        pass.depth -= 1;
        heed(pass,b,flags);
        if !applied { continue; }
        var delta = b.done+b.len-b.at-length;
        if delta == 0 { continue; }
        end += delta;
        if end < place { delta += place-end; end = place; }
        var from = which+1;
        if delta > 0 { if delta+count > LONGEST { break; } }
        else { delta = max(delta,from-count); from -= delta; }
        if delta > 0 {
            var j = count;
            while j > from { j -= 1; m.places[j+delta] = m.places[j]; }
        } else { for j in from..count { m.places[j+delta] = m.places[j]; } }
        from += delta;
        count += delta;
        for j in which+1..from { m.places[j] = m.places[j-1]+1; }
        for j in from..count { m.places[j] += delta as! i32; }
    }
    seek(b,end);
    return true;
}

// ---- substitution

fn replace(f: const sfnt::Face&, p: Plan&, pass: const Pass&, b: Buffer&, hit: i64, h: Hit, kind: i64) -> bool {
    let t = view(pass.table,h.at);
    let covered = h.covered as i64;
    let format = sfnt::u16_at(t,0);
    let g .= b.glyphs[b.at];
    if kind == 1 { substitute(f,p,b,g,covered,0); next(b); return true; }
    if format != 1 || covered >= sfnt::u16_at(t,4) { return false; }
    let set = at16(t,6+2*covered);
    let n = sfnt::u16_at(set,0);
    if kind == 2 {
        if n == 0 { drop(b); return true; }
        if n == 1 { substitute(f,p,b,g,sfnt::u16_at(set,2),0); next(b); return true; }
        if b.done+b.len-b.at+n > b.limit { return false; }
        reserve(b,n);
        let from = b.glyphs[b.at];
        let guess = if from.kind&LIGATURE != 0 { BASE } else { 0 };
        for i in n {
            var part = from;
            if from.ligature == 0 { part.part = min(i,15) as! u8; part.whole = false; }
            part.traits = (part.traits&~LIGATED | MULTIPLIED) as! i32;
            if i > 0 { part.traits |= CONTINUES as! i32; }
            substitute(f,p,b,part,sfnt::u16_at(set,2+2*i),guess);
            b.glyphs[b.done] = part;
            b.done += 1;
        }
        b.at += 1;
        return true;
    }
    if kind == 3 {
        if pass.alternate < 1 || pass.alternate > n { return false; }
        substitute(f,p,b,g,sfnt::u16_at(set,2*pass.alternate),0);
        next(b);
        return true;
    }
    if kind != 4 { return false; }
    // Most sets have nothing for the next glyph.
    let ahead = next_slot(f,p,pass,b);
    var i: i64 = 0;
    if ahead >= 0 {
        i = first_ligature(p,b,set,n,hit,ahead);
        if i == n { return false; }
    }
    while i < n {
        b.work -= 1;
        if b.work < 0 { return false; }
        let r = at16(set,2+2*i);
        i += 1;
        let count = sfnt::u16_at(r,2);
        if count == 1 { substitute(f,p,b,g,sfnt::u16_at(r,0),0); next(b); return true; }
        let at = pass.table.len-r.len+4;
        if count == 0 || after(f,p,pass,b,b.at,false,BY_ID,0,sfnt::u16_at(r,4)) < 0 { continue; }
        var m = Match {};
        if input(f,p,pass,b,count,BY_ID,0,at,m) { ligate(f,p,b,m,sfnt::u16_at(r,0)); return true; }
    }
    return false;
}

fn first_ligature(p: Plan&, b: Buffer&, set: const u8[:], n: i64, hit: i64, slot: i64) -> i64 {
    let key = key_of(LIGATURES,hit,slot);
    let m .= p.memo[spot(p,key)];
    if m.key == key { return m.value as i64; }
    let id: i64 = p.known[slot].id;
    var i: i64 = 0;
    while i < n {
        let r = at16(set,2+2*i);
        let count = sfnt::u16_at(r,2);
        if count == 1 || (count > 1 && sfnt::u16_at(r,4) == id) { break; }
        i += 1;
    }
    b.work -= i;
    remember(p,key,i as u64);
    return i;
}

fn ligate(f: const sfnt::Face&, p: Plan&, b: Buffer&, m: const Match&, id: i64) {
    merge(b,b.at,m.end);
    // Marks that join a base leave it a base. Marks alone stay a mark.
    let first = b.glyphs[b.at].kind as i64;
    var whole = first != BASE && first&MARK == 0;
    for i in m.places[1..m.count] { if b.glyphs[i].kind&MARK == 0 { whole = true; } }
    let marks = !whole && first&MARK != 0;
    if whole { b.serial = b.serial%7+1; }
    let lig = if whole { b.serial as! u8 } else { 0 };
    let g .= b.glyphs[b.at];
    var last_lig = g.ligature;
    var last_parts = part_count(g);
    var so_far = last_parts;
    if whole { g.ligature = lig; g.part = min(m.parts,15) as! u8; g.whole = true; g.traits &= ~COMBINING as! i32; }
    g.traits = (g.traits&~MULTIPLIED | LIGATED) as! i32;
    substitute(f,p,b,g,id,if whole { LIGATURE } else { 0 });
    next(b);
    for i in m.places[1..m.count] {
        while b.at < i {
            if whole { renumber(b.glyphs[b.at],lig,so_far,last_parts); }
            next(b);
        }
        last_lig = b.glyphs[b.at].ligature;
        last_parts = part_count(b.glyphs[b.at]);
        so_far += last_parts;
        b.at += 1;
    }
    if !marks && last_lig != 0 {
        // Marks that followed the last component now follow the ligature.
        for i in b.at..b.len {
            let after .= b.glyphs[i];
            if after.ligature != last_lig || part_index(after) == 0 { break; }
            renumber(after,lig,so_far,last_parts);
        }
    }
}

fn renumber(g: Glyph&, lig: u8, so_far: i64, last: i64) {
    let own = part_index(g);
    g.part = min(15,so_far-last+min(if own == 0 { last } else { own },last)) as! u8;
    g.ligature = lig;
    g.whole = false;
}

// ---- positioning

// A change of an anchor or value from a VariationIndex table at `at`.
fn offset_device(f: const sfnt::Face&, pass: const Pass&, base: const u8[:], at: i64) -> f64 {
    if sfnt::u16_at(base,at+4) != 0x8000 || sfnt::u32_at(f.gdef,0) < 0x00010003 { return 0.0; }
    return vary::delta(sfnt::sub(f.gdef,sfnt::u32_at(f.gdef,14)),sfnt::u16_at(base,at),sfnt::u16_at(base,at+2),pass.coords);
}
fn device(f: const sfnt::Face&, pass: const Pass&, t: const u8[:], at: i64) -> f64 {
    if pass.coords.len == 0 || sfnt::u16_at(t,at) == 0 { return 0.0; }
    return offset_device(f,pass,at16(t,at),0);
}

inline fn value_size(format: i64) -> i64 { return 2*popcount((format&0xFF) as u64); }

// What a value record adds. Offsets to devices are from `base`.
struct Value { x: i64 = 0, y: i64 = 0, advance: i64 = 0 }
fn value(f: const sfnt::Face&, pass: const Pass&, base: const u8[:], t: const u8[:], at: i64, format: i64) -> Value {
    var v = Value {};
    var q = at;
    for bit in 8 {
        if format&(1<<bit) == 0 { continue; }
        var n: i64 = 0;
        if bit < 4 { n = sfnt::i16_at(t,q); }
        else if pass.coords.len > 0 {
            let d = sfnt::u16_at(t,q);
            if d != 0 { n = vary::rounded(offset_device(f,pass,base,d)); }
        }
        q += 2;
        // The fourth is for vertical text.
        if bit&3 == 0 { v.x += n; } else if bit&3 == 1 { v.y += n; } else if bit&3 == 2 { v.advance += n; }
    }
    return v;
}
fn adjust(g: Glyph&, v: Value) { g.x += v.x as! i32; g.y += v.y as! i32; g.advance += v.advance as! i32; }

fn anchor(f: const sfnt::Face&, pass: const Pass&, a: const u8[:]) -> f64, f64 {
    var x = sfnt::i16_at(a,2) as f64;
    var y = sfnt::i16_at(a,4) as f64;
    if sfnt::u16_at(a,0) == 3 { x += device(f,pass,a,6); y += device(f,pass,a,8); }
    return x, y;
}

fn position(f: const sfnt::Face&, p: Plan&, pass: Pass&, b: Buffer&, hit: i64, h: Hit, kind: i64) -> bool {
    if kind == 2 { return pair(f,p,pass,b,hit,h); }
    let t = view(pass.table,h.at);
    let covered = h.covered as i64;
    if kind == 1 {
        let values = sfnt::u16_at(t,4);
        var at: i64 = 6;
        if sfnt::u16_at(t,0) != 1 {
            if covered >= sfnt::u16_at(t,6) { return false; }
            at = 8+covered*value_size(values);
        }
        adjust(b.glyphs[b.at],value(f,pass,t,t,at,values));
        next(b);
        return true;
    }
    if kind == 3 { return cursive(f,p,pass,b,h); }
    if kind >= 4 && kind <= 6 { return mark(f,p,pass,b,hit,h,kind); }
    return false;
}

// What is remembered of a pair: bit 0 when the font has it, bit 1 when it only
// moves along the line, by an amount in bits 16 to 31 and an advance above.
// Otherwise bits 2 up hold the place of its values from the start of GPOS.
fn pair(f: const sfnt::Face&, p: Plan&, pass: const Pass&, b: Buffer&, hit: i64, h: Hit) -> bool {
    var j = next_at(f,p,pass,b);
    if j == b.len { return false; }
    if j < 0 {
        j = after(f,p,pass,b,b.at,false,ANY,0,0);
        if j < 0 { return false; }
    } else if b.glyphs[j].mask&pass.mask == 0 { return false; }
    let key = key_of(PAIR,hit,b.glyphs[j].slot);
    let m .= p.memo[spot(p,key)];
    var known = m.value;
    if m.key != key { known = find_pair(f,pass,h,b.glyphs[b.at],b.glyphs[j]); remember(p,key,known); }
    if known&1 == 0 { return false; }
    let g .= b.glyphs[b.at];
    if known&2 != 0 {
        let v = known as i64;
        g.x += (v<<32>>48) as! i32;
        g.advance += (v>>32) as! i32;
        seek(b,j);
        return true;
    }
    add_pair(f,pass,b,h,known,j);
    return true;
}

fn add_pair(f: const sfnt::Face&, pass: const Pass&, b: Buffer&, h: Hit, known: u64, j: i64) {
    let t = view(pass.table,h.at);
    let row = if sfnt::u16_at(t,0) == 1 { at16(t,10+2*h.covered) } else { t };
    let at = (known>>2) as i64;
    let first = sfnt::u16_at(t,4);
    let second = sfnt::u16_at(t,6);
    adjust(b.glyphs[b.at],value(f,pass,row,pass.table,at,first));
    adjust(b.glyphs[j],value(f,pass,row,pass.table,at+value_size(first),second));
    seek(b,if second != 0 { j+1 } else { j });
}

fn find_pair(f: const sfnt::Face&, pass: const Pass&, h: Hit, a: const Glyph&, z: const Glyph&) -> u64 {
    let t = view(pass.table,h.at);
    let format = sfnt::u16_at(t,0);
    let first = sfnt::u16_at(t,4);
    let second = sfnt::u16_at(t,6);
    let size = value_size(first)+value_size(second);
    // Device offsets are from the pair set in the first format.
    var row = t;
    var at: i64 = -1;
    if format == 1 {
        if h.covered >= sfnt::u16_at(t,8) { return 0; }
        row = at16(t,10+2*h.covered);
        var lo: i64 = 0;
        var hi = sfnt::u16_at(row,0);
        while lo < hi {
            let mid = (lo+hi)>>1;
            let e = 2+mid*(2+size);
            let v = sfnt::u16_at(row,e);
            if v == z.id { at = e+2; break; }
            if v < z.id { lo = mid+1; } else { hi = mid; }
        }
    } else if format == 2 {
        let left = class_of(at16(t,8),a.id);
        let right = class_of(at16(t,10),z.id);
        let columns = sfnt::u16_at(t,14);
        if left < sfnt::u16_at(t,12) && right < columns { at = 16+size*(left*columns+right); }
    }
    if at < 0 { return 0; }
    if second == 0 {
        let v = value(f,pass,row,row,at,first);
        if v.y == 0 && v.x >= -0x8000 && v.x < 0x8000 && v.advance >= -0x40000000 && v.advance < 0x40000000 {
            return (v.advance<<32 | (v.x&0xFFFF)<<16 | 3) as u64;
        }
    }
    return ((pass.table.len-row.len+at)<<2 | 1) as u64;
}

fn cursive(f: const sfnt::Face&, p: Plan&, pass: const Pass&, b: Buffer&, h: Hit) -> bool {
    let t = view(pass.table,h.at);
    let entry = at16(t,6+4*h.covered);
    if entry.len == 0 { return false; }
    let i = before(f,p,pass,b,b.at,false,ANY,0,0);
    if i < 0 { return false; }
    let previous = covered_in(p,pass,follow(pass.table,h.at,2),b.glyphs[i]);
    if previous < 0 { return false; }
    let exit = at16(t,8+4*previous);
    if exit.len == 0 { return false; }
    let j = b.at;
    let ex,ey = anchor(f,pass,exit);
    let nx,ny = anchor(f,pass,entry);
    let a .= b.glyphs[i];
    let z .= b.glyphs[j];
    if !pass.backward {
        a.advance = (vary::rounded(ex)+a.x) as! i32;
        let d = (vary::rounded(nx)+z.x) as! i32;
        z.advance -= d; z.x -= d;
    } else {
        let d = (vary::rounded(ex)+a.x) as! i32;
        a.advance -= d; a.x -= d;
        z.advance = (vary::rounded(nx)+z.x) as! i32;
    }
    // The lookup's direction flag says which end of the chain stays put.
    let leftward = pass.flags&1 != 0;
    let child = if leftward { i } else { j };
    let parent = if leftward { j } else { i };
    turn_chain(b,child,parent);
    let c .= b.glyphs[child];
    c.attached = ATTACH_CURSIVE as! u8;
    c.attach = (parent-child) as! i32;
    c.y = vary::rounded(if leftward { ny-ey } else { ey-ny }) as! i32;
    let q .= b.glyphs[parent];
    if q.attach == -c.attach { q.attach = 0; q.y = 0; }
    b.hangs = true;
    next(b);
    return true;
}

// Reverse the links from a glyph that is about to get a new parent.
fn turn_chain(b: Buffer&, start: i64, parent: i64) {
    var i = start;
    var link = b.glyphs[i].attach;
    if link == 0 || b.glyphs[i].attached != ATTACH_CURSIVE { return; }
    var offset = b.glyphs[i].y;
    b.glyphs[i].attach = 0;
    while link != 0 {
        let j = i+link;
        if j == parent || j < 0 || j >= b.len { return; }
        let g .= b.glyphs[j];
        let more = if g.attached == ATTACH_CURSIVE { g.attach } else { 0 };
        let old = g.y;
        g.y = -offset;
        g.attach = -link;
        g.attached = ATTACH_CURSIVE as! u8;
        i = j; link = more; offset = old;
    }
}

fn mark(f: const sfnt::Face&, p: Plan&, pass: Pass&, b: Buffer&, hit: i64, h: Hit, kind: i64) -> bool {
    let g .= b.glyphs[b.at];
    let j = base_for(f,p,pass,b,h,kind);
    if j < 0 { return false; }
    let o .= b.glyphs[j];
    if kind == 6 {
        if o.kind&MARK == 0 { return false; }
        let same = if g.ligature == o.ligature { g.ligature == 0 || part_index(g) == part_index(o) }
            else { (g.ligature > 0 && part_index(g) == 0) || (o.ligature > 0 && part_index(o) == 0) };
        if !same { return false; }
    }
    var part: i64 = 0;
    if kind == 5 && o.ligature != 0 && o.ligature == g.ligature { part = part_index(g); }
    let key = key_of(MARKED,16*hit+part,o.slot);
    let m .= p.memo[spot(p,key)];
    var known = m.value;
    if m.key != key { known = place_mark(f,pass,h,kind,o,part); remember(p,key,known); }
    if known == 0 { return false; }
    let v = known as i64;
    g.x = (v>>32) as! i32;
    g.y = ((v<<32>>33)+height(b,j)) as! i32;
    g.attached = ATTACH_MARK as! u8;
    g.attach = (j-b.at) as! i32;
    b.hangs = true;
    next(b);
    return true;
}

// The offset of a mark from another glyph, across in the upper half and up in
// the 31 bits above the lowest, which is set. It is 0 when they don't attach.
fn place_mark(f: const sfnt::Face&, pass: const Pass&, h: Hit, kind: i64, o: const Glyph&, part: i64) -> u64 {
    let t = view(pass.table,h.at);
    let base = coverage(at16(t,4),o.id);
    if base < 0 { return 0; }
    let classes = sfnt::u16_at(t,6);
    let marks = at16(t,8);
    var rows = at16(t,10);
    var r = base;
    if base >= sfnt::u16_at(rows,0) || h.covered >= sfnt::u16_at(marks,0) { return 0; }
    if kind == 5 {
        rows = at16(rows,2+2*base);
        let parts = sfnt::u16_at(rows,0);
        if parts == 0 { return 0; }
        r = if part > 0 { min(parts,part)-1 } else { parts-1 };
    }
    let class = sfnt::u16_at(marks,2+4*h.covered);
    if class >= classes { return 0; }
    let to = at16(rows,2+2*(r*classes+class));
    if to.len == 0 { return 0; }
    let mx,my = anchor(f,pass,at16(marks,4+4*h.covered));
    let bx,by = anchor(f,pass,to);
    return (vary::rounded(bx-mx)<<32 | (vary::rounded(by-my)&0x7FFFFFFF)<<1 | 1) as u64;
}

// How far a glyph is above the line, along the chain it joins so far.
fn height(b: const Buffer&, from: i64) -> i64 {
    var i = from;
    var y: i64 = b.glyphs[i].y;
    for _ in b.len {
        let g .= b.glyphs[i];
        if g.attached != ATTACH_CURSIVE || g.attach == 0 { break; }
        i += g.attach;
        if i < 0 || i >= b.len { break; }
        y += b.glyphs[i].y;
    }
    return y;
}

// The glyph that a mark goes on, or -1.
fn base_for(f: const sfnt::Face&, p: Plan&, pass: Pass&, b: Buffer&, h: Hit, kind: i64) -> i64 {
    let flags = pass.flags;
    if kind == 6 {
        heed(pass,b,flags&~14);
        let j = before(f,p,pass,b,b.at,false,ANY,0,0);
        heed(pass,b,flags);
        return j;
    }
    heed(pass,b,MARK);
    if b.base_until > b.at { b.base_until = 0; b.last_base = -1; }
    var i = b.at;
    while i > b.base_until {
        i -= 1;
        if test(f,p,pass,b.glyphs[i],false,ANY,0,0) != HIT { continue; }
        if kind == 4 && !leads(b,i) && covered_in(p,pass,follow(pass.table,h.at,4),b.glyphs[i]) < 0 { continue; }
        b.last_base = i;
        break;
    }
    b.base_until = b.at;
    heed(pass,b,flags);
    return b.last_base;
}

// Of the glyphs one was split into, marks go on the first.
fn leads(b: const Buffer&, i: i64) -> bool {
    let g .= b.glyphs[i];
    if !trait(g,MULTIPLIED) || part_index(g) == 0 || i == 0 { return true; }
    let o .= b.glyphs[i-1];
    return o.kind&MARK != 0 || !trait(o,MULTIPLIED) || g.ligature != o.ligature || part_index(g) != part_index(o)+1;
}

// Turn attachments into offsets once all advances are known.
fn settle(b: Buffer&, backward: bool) {
    b.sums.clear();
    for k in b.len {
        let i = if backward { b.len-1-k } else { k };
        if b.glyphs[i].attach != 0 { settle_one(b,backward,i,0); }
    }
}

recursive fn settle_one(b: Buffer&, backward: bool, i: i64, depth: i64) {
    let g .= b.glyphs[i];
    let j = i+g.attach;
    let kind = g.attached as i64;
    g.attach = 0;
    if j < 0 || j >= b.len || depth > 63 { return; }
    if b.glyphs[j].attach != 0 { settle_one(b,backward,j,depth+1); }
    let o .= b.glyphs[j];
    if kind == ATTACH_CURSIVE { g.y += o.y; return; }
    g.x += (o.x+(if backward { gap(b,j+1,i+1) } else { gap(b,i,j) })) as! i32;
}

// How far it is from one glyph to another, forward or back.
fn gap(b: Buffer&, from: i64, to: i64) -> i64 {
    if from > to { return -advances(b,to,from); }
    return advances(b,from,to);
}
fn advances(b: Buffer&, from: i64, to: i64) -> i64 {
    var sum: i64 = 0;
    if to-from <= 32 { for g in b.glyphs[from..to] { sum += g.advance; } return sum; }
    if b.sums.len == 0 {
        for g in b.glyphs[..b.len] { b.sums.push(sum); sum += g.advance; }
        b.sums.push(sum);
    }
    return b.sums[to]-b.sums[from];
}
