namespace otl;

// The OpenType Layout engine: GSUB and GPOS lookups over a glyph buffer.
// Behavior follows HarfBuzz, down to how ligatures number their components
// and how marks and invisible characters are skipped. See SPEC.md.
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
    cp: i32 = 0,
    cluster: i32 = 0,
    mask: u32 = 0,          // features that apply here
    advance: i32 = 0,       // along the line, in font units
    x: i32 = 0,             // offset of the drawing
    y: i32 = 0,
    rise: i32 = 0,          // vertical advance, for vertical text
    attach: i32 = 0,        // distance to the glyph this one hangs on
    attached: u8 = 0,
    kind: u8 = 0,           // BASE, LIGATURE or MARK
    mark_class: u8 = 0,
    ligature: u8 = 0,       // which ligature this belongs to, 1 to 7
    part: u8 = 0,           // component of it, or the count when whole
    whole: bool = false,
    order: u8 = 0,          // canonical combining class
    space: u8 = 0,          // width to give a space the font lacks
    traits: i32 = 0,
}

// While substituting, [0,done) is output and [at,len) is still input.
root struct Buffer {
    glyphs: Glyph[>..] = [],
    done: i64 = 0,
    at: i64 = 0,
    len: i64 = 0,
    serial: i64 = 0,
    budget: i64 = 0,        // lookups left before a hostile font is stopped
    work: i64 = 0,          // and rules left to compare
    limit: i64 = 0,         // the most glyphs a run may grow to
    last_base: i64 = -1,
    base_until: i64 = 0,
    present: Filter = Filter {},    // the glyphs, while known
    known: bool = false,
}

// One lookup being applied.
struct Pass {
    table: const u8[:],         // GSUB or GPOS
    placing: bool,              // GPOS
    vertical: bool = false,
    backward: bool = false,
    coords: const i32[:],
    mask: i64 = 0,
    alternate: i64 = 1,
    skip_zwnj: bool = true,
    skip_zwj: bool = true,
    flags: i64 = 0,             // of the lookup, with its mark set above bit 16
    depth: i64 = 0,
}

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

fn classify(f: const sfnt::Face&, g: Glyph&) {
    let c = class_of(at16(f.gdef,4),g.id);
    g.kind = (if c >= 1 && c <= 3 { 1<<c } else { 0 }) as! u8;
    g.mark_class = (if c == 3 { class_of(at16(f.gdef,10),g.id) } else { 0 }) as! u8;
}

fn substitute(f: const sfnt::Face&, g: Glyph&, id: i64, guess: i64) {
    g.id = id as! i32;
    g.traits |= SUBSTITUTED as! i32;
    if has_classes(f) { classify(f,g); } else if guess != 0 { g.kind = guess as! u8; }
}

inline fn part_count(g: const Glyph&) -> i64 { return if g.kind&LIGATURE != 0 && g.whole { g.part } else { 1 }; }
inline fn part_index(g: const Glyph&) -> i64 { return if g.whole { 0 } else { g.part }; }

// ---- matching

fn seen(f: const sfnt::Face&, p: const Pass&, g: const Glyph&) -> bool {
    if g.kind&p.flags&14 != 0 { return false; }
    if g.kind&MARK != 0 {
        if p.flags&16 != 0 {
            let sets = if sfnt::u16_at(f.gdef,2) >= 2 { at16(f.gdef,12) } else { f.gdef[..0] };
            let i = p.flags>>16;
            return i < sfnt::u16_at(sets,2) && coverage(sfnt::sub(sets,sfnt::u32_at(sets,4+4*i)),g.id) >= 0;
        }
        if p.flags&0xFF00 != 0 { return (p.flags>>8&255) == g.mark_class; }
    }
    return true;
}

const SKIP: i64 = 0;
const MISS: i64 = 1;
const HIT: i64 = 2;

const ANY: i64 = 0;
const BY_ID: i64 = 1;
const BY_CLASS: i64 = 2;
const BY_COVERAGE: i64 = 3;

fn fits(how: i64, t: const u8[:], want: i64, id: i64) -> bool {
    if how == BY_ID { return id == want; }
    if how == BY_CLASS { return class_of(t,id) == want; }
    if how == BY_COVERAGE { return coverage(sfnt::sub(t,want),id) >= 0; }
    return true;
}

// `context` is for backtrack and lookahead, which see every feature's glyphs.
fn test(f: const sfnt::Face&, p: const Pass&, g: const Glyph&, context: bool, how: i64, t: const u8[:], want: i64) -> i64 {
    if !seen(f,p,g) { return SKIP; }
    let invisible = trait(g,IGNORABLE) && !trait(g,SUBSTITUTED) &&
        (p.placing || !trait(g,ZWNJ) || (context && p.skip_zwnj)) &&
        (!trait(g,ZWJ) || context || p.skip_zwj) && (p.placing || !trait(g,HIDDEN));
    let masked = !context && g.mask&p.mask == 0;
    if !masked && (if how == ANY { !invisible } else { fits(how,t,want,g.id) }) { return HIT; }
    return if invisible { SKIP } else { MISS };
}

// The next glyph after a position in the input, or -1.
fn after(f: const sfnt::Face&, p: const Pass&, b: const Buffer&, from: i64, context: bool, how: i64, t: const u8[:], want: i64) -> i64 {
    var i = from+1;
    while i < b.len {
        let r = test(f,p,b.glyphs[i],context,how,t,want);
        if r != SKIP { return if r == HIT { i } else { -1 }; }
        i += 1;
    }
    return -1;
}
fn before(f: const sfnt::Face&, p: const Pass&, b: const Buffer&, from: i64, context: bool, how: i64, t: const u8[:], want: i64) -> i64 {
    var i = from;
    while i > 0 {
        i -= 1;
        let r = test(f,p,b.glyphs[i],context,how,t,want);
        if r != SKIP { return if r == HIT { i } else { -1 }; }
    }
    return -1;
}

const LONGEST: i64 = 64;

struct Match { places: i32[64] = [0;64], count: i64 = 0, end: i64 = 0, parts: i64 = 0 }

// Match the glyphs after the current one against values at rules[at..].
fn input(f: const sfnt::Face&, p: const Pass&, b: const Buffer&, count: i64, how: i64, t: const u8[:],
         rules: const u8[:], at: i64, m: Match&) -> bool {
    if count < 1 || count > LONGEST { return false; }
    let first .= b.glyphs[b.at];
    m.count = count;
    m.places[0] = b.at as! i32;
    m.parts = part_count(first);
    let lig = first.ligature; let part = part_index(first);
    var lenient: i64 = -1;
    var i = b.at;
    for k in 1..count {
        i = after(f,p,b,i,false,how,t,sfnt::u16_at(rules,at+2*(k-1)));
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
                        if part_index(b.glyphs[j]) == 0 { if !seen(f,p,b.glyphs[j]) { lenient = 1; } break; }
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

fn backtrack(f: const sfnt::Face&, p: const Pass&, b: const Buffer&, count: i64, how: i64, t: const u8[:], rules: const u8[:], at: i64) -> bool {
    var i = b.done;
    for k in count {
        i = before(f,p,b,i,true,how,t,sfnt::u16_at(rules,at+2*k));
        if i < 0 { return false; }
    }
    return true;
}
fn lookahead(f: const sfnt::Face&, p: const Pass&, b: const Buffer&, end: i64, count: i64, how: i64, t: const u8[:], rules: const u8[:], at: i64) -> bool {
    var i = end-1;
    for k in count {
        i = after(f,p,b,i,true,how,t,sfnt::u16_at(rules,at+2*k));
        if i < 0 { return false; }
    }
    return true;
}

// ---- filters

// A small summary of a set of glyphs. It may claim glyphs that the set does
// not have, and never misses one that it does.
struct Filter { a: u64 = 0, b: u64 = 0, c: u64 = 0 }

inline fn holds(s: const Filter&, g: i64) -> bool {
    return s.a>>(g&63)&1 != 0 && s.b>>(g>>4&63)&1 != 0 && s.c>>(g>>9&63)&1 != 0;
}
inline fn crosses(x: const Filter&, y: const Filter&) -> bool { return x.a&y.a != 0 && x.b&y.b != 0 && x.c&y.c != 0; }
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
        let from = sfnt::u16_at(coverage,4+6*i); let to = sfnt::u16_at(coverage,6+6*i);
        if to < from { continue; }
        s.a |= bits(from,to); s.b |= bits(from>>4,to>>4); s.c |= bits(from>>9,to>>9);
    }
}

// Append a filter for the glyphs each subtable of a lookup can start at.
fn summarize(table: const u8[:], placing: bool, index: i64, out: Filter[>..]&) {
    let none: i32[1] = [0];
    var p = Pass {table:table,placing:placing,coords:none[..0]};
    let look = lookup(p,index);
    let kind = kind_of(p,look);
    let far = sfnt::u16_at(look,0) == extension(p);
    for i in sfnt::u16_at(look,4) {
        var t = at16(look,6+2*i);
        if far { t = sfnt::sub(t,sfnt::u32_at(t,4)); }
        var at: i64 = 2;
        if sfnt::u16_at(t,0) == 3 {
            if kind == (if placing { 7 } else { 5 }) { at = 6; }
            if kind == (if placing { 8 } else { 6 }) { at = 6+2*sfnt::u16_at(t,2); }
        }
        var s = Filter {};
        if t.len > 0 { admit_all(s,at16(t,at)); }
        out.push(s);
    }
}

// ---- lookups

// Apply lookup `index` across the whole buffer. `filters` has one for each of
// its subtables, or none.
fn apply(f: const sfnt::Face&, p: Pass&, b: Buffer&, index: i64, filters: const Filter[:]) {
    let look = lookup(p,index);
    if look.len == 0 || b.len == 0 { return; }
    var all = Filter {};
    for s in filters { all.a |= s.a; all.b |= s.b; all.c |= s.c; }
    if filters.len == 0 { all = Filter {a:~0,b:~0,c:~0}; }
    if !b.known {
        b.present = Filter {};
        for g in b.glyphs[..b.len] { admit(b.present,g.id); }
        b.known = true;
    }
    if !crosses(all,b.present) { return; }
    p.depth = 0;
    b.last_base = -1; b.base_until = 0;
    let kind = kind_of(p,look);
    if !p.placing && kind == 8 {
        var i = b.len;
        while i > 0 {
            i -= 1;
            b.at = i; b.done = i;
            if b.glyphs[i].mask&p.mask != 0 && holds(all,b.glyphs[i].id) && seen(f,p,b.glyphs[i]) { reverse_chain(f,p,b,look); }
        }
        b.at = 0; b.done = 0; b.known = false;
        return;
    }
    while b.at < b.len {
        let g .= b.glyphs[b.at];
        if g.mask&p.mask == 0 || !holds(all,g.id) || !seen(f,p,g) || !once(f,p,b,look,filters) { next(b); }
        else if !p.placing { b.known = false; }
    }
    rewind(b);
}

// Find a lookup and take on its flags.
fn lookup(p: Pass&, index: i64) -> const u8[:] {
    let list = at16(p.table,8);
    if index >= sfnt::u16_at(list,0) { return list[..0]; }
    let look = at16(list,2+2*index);
    p.flags = sfnt::u16_at(look,2);
    if p.flags&16 != 0 { p.flags |= sfnt::u16_at(look,6+2*sfnt::u16_at(look,4))<<16; }
    return look;
}

inline fn extension(p: const Pass&) -> i64 { return if p.placing { 9 } else { 7 }; }
fn kind_of(p: const Pass&, look: const u8[:]) -> i64 {
    let kind = sfnt::u16_at(look,0);
    return if kind == extension(p) { sfnt::u16_at(at16(look,6),2) } else { kind };
}

// Try each subtable at the current glyph until one applies.
recursive fn once(f: const sfnt::Face&, p: Pass&, b: Buffer&, look: const u8[:], filters: const Filter[:]) -> bool {
    b.budget -= 1;
    if b.budget < 0 { return false; }
    let kind = kind_of(p,look);
    let far = sfnt::u16_at(look,0) == extension(p);
    let id = b.glyphs[b.at].id as i64;
    for i in sfnt::u16_at(look,4) {
        if i < filters.len && !holds(filters[i],id) { continue; }
        var t = at16(look,6+2*i);
        if far { t = sfnt::sub(t,sfnt::u32_at(t,4)); }
        if t.len == 0 { continue; }
        if p.placing {
            if kind == 7 || kind == 8 { if context(f,p,b,t,kind == 8) { return true; } }
            else if position(f,p,b,t,kind) { return true; }
        } else if kind == 5 || kind == 6 { if context(f,p,b,t,kind == 6) { return true; } }
        else if replace(f,p,b,t,kind) { return true; }
    }
    return false;
}

recursive fn context(f: const sfnt::Face&, p: Pass&, b: Buffer&, t: const u8[:], chained: bool) -> bool {
    let format = sfnt::u16_at(t,0);
    let id = b.glyphs[b.at].id as i64;
    if format == 3 {
        if !chained {
            let n = sfnt::u16_at(t,2);
            if coverage(at16(t,6),id) < 0 { return false; }
            return rule(f,p,b,BY_COVERAGE,t,t,t,t,0,0,n,8,0,0,sfnt::u16_at(t,4),6+2*n);
        }
        let back = sfnt::u16_at(t,2);
        let first = 4+2*back;
        let n = sfnt::u16_at(t,first);
        let ahead_at = first+2+2*n;
        let ahead = sfnt::u16_at(t,ahead_at);
        let records = ahead_at+2+2*ahead;
        if coverage(at16(t,first+2),id) < 0 { return false; }
        return rule(f,p,b,BY_COVERAGE,t,t,t,t,back,4,n,first+4,ahead,ahead_at+2,sfnt::u16_at(t,records),records+2);
    }
    if format != 1 && format != 2 { return false; }
    let covered = coverage(at16(t,2),id);
    if covered < 0 { return false; }
    let how = if format == 1 { BY_ID } else { BY_CLASS };
    let middle = if format == 1 { t } else { at16(t,if chained { 6 } else { 4 }) };
    let left = if format == 1 || !chained { t } else { at16(t,4) };
    let right = if format == 1 || !chained { t } else { at16(t,8) };
    let sets: i64 = if format == 1 { 4 } else if chained { 10 } else { 6 };
    let which = if format == 1 { covered } else { class_of(middle,id) };
    if which >= sfnt::u16_at(t,sets) { return false; }
    let set = at16(t,sets+2+2*which);
    for i in sfnt::u16_at(set,0) {
        if b.work <= 0 { return false; }
        let r = at16(set,2+2*i);
        if !chained {
            let n = sfnt::u16_at(r,0);
            if rule(f,p,b,how,left,middle,right,r,0,0,n,4,0,0,sfnt::u16_at(r,2),2+2*n) { return true; }
            continue;
        }
        let back = sfnt::u16_at(r,0);
        let first = 2+2*back;
        let n = sfnt::u16_at(r,first);
        let ahead_at = first+2*n;
        let ahead = sfnt::u16_at(r,ahead_at);
        let records = ahead_at+2+2*ahead;
        if rule(f,p,b,how,left,middle,right,r,back,2,n,first+2,ahead,ahead_at+2,sfnt::u16_at(r,records),records+2) { return true; }
    }
    return false;
}

// Match one contextual rule and run the lookups it names.
recursive fn rule(f: const sfnt::Face&, p: Pass&, b: Buffer&, how: i64, left: const u8[:], middle: const u8[:], right: const u8[:],
                  r: const u8[:], back: i64, back_at: i64, n: i64, input_at: i64, ahead: i64, ahead_at: i64, records: i64, records_at: i64) -> bool {
    b.work -= 1;
    if b.work < 0 { return false; }
    // Most rules fail on the next glyph, so look at that before the rest.
    if n > 1 { if after(f,p,b,b.at,false,how,middle,sfnt::u16_at(r,input_at)) < 0 { return false; } }
    else if ahead > 0 && after(f,p,b,b.at,true,how,right,sfnt::u16_at(r,ahead_at)) < 0 { return false; }
    if !backtrack(f,p,b,back,how,left,r,back_at) { return false; }
    var m = Match {};
    if !input(f,p,b,n,how,middle,r,input_at,m) || !lookahead(f,p,b,m.end,ahead,how,right,r,ahead_at) { return false; }
    // Count positions over output then input from here on.
    let shift = b.done-b.at;
    var end = m.end+shift;
    var count = m.count;
    for &q in m.places[..count] { q += shift as! i32; }
    for k in records {
        let which = sfnt::u16_at(r,records_at+4*k);
        if which >= count { continue; }
        let length = b.done+b.len-b.at;
        let place = m.places[which] as i64;
        if place >= length { continue; }
        seek(b,place);
        if b.budget <= 0 || p.depth >= 8 { break; }
        let flags = p.flags;
        p.depth += 1;
        let look = lookup(p,sfnt::u16_at(r,records_at+4*k+2));
        let applied = look.len > 0 && b.at < b.len && once(f,p,b,look,[]);
        p.depth -= 1;
        p.flags = flags;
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

fn replace(f: const sfnt::Face&, p: const Pass&, b: Buffer&, t: const u8[:], kind: i64) -> bool {
    if kind == 8 { return reverse_one(f,p,b,t); }
    let format = sfnt::u16_at(t,0);
    let g .= b.glyphs[b.at];
    let covered = coverage(at16(t,2),g.id);
    if covered < 0 { return false; }
    if kind == 1 {
        var id: i64 = 0;
        if format == 1 { id = (g.id+sfnt::u16_at(t,4))&0xFFFF; }
        else if covered < sfnt::u16_at(t,4) { id = sfnt::u16_at(t,6+2*covered); }
        else { return false; }
        substitute(f,g,id,0);
        next(b);
        return true;
    }
    if format != 1 || covered >= sfnt::u16_at(t,4) { return false; }
    let set = at16(t,6+2*covered);
    let n = sfnt::u16_at(set,0);
    if kind == 2 {
        if n == 0 { drop(b); return true; }
        if n == 1 { substitute(f,g,sfnt::u16_at(set,2),0); next(b); return true; }
        if b.done+b.len-b.at+n > b.limit { return false; }
        reserve(b,n);
        let from = b.glyphs[b.at];
        let guess = if from.kind&LIGATURE != 0 { BASE } else { 0 };
        for i in n {
            var part = from;
            if from.ligature == 0 { part.part = min(i,15) as! u8; part.whole = false; }
            part.traits = (part.traits&~LIGATED | MULTIPLIED) as! i32;
            if i > 0 { part.traits |= CONTINUES as! i32; }
            substitute(f,part,sfnt::u16_at(set,2+2*i),guess);
            b.glyphs[b.done] = part;
            b.done += 1;
        }
        b.at += 1;
        return true;
    }
    if kind == 3 {
        if p.alternate < 1 || p.alternate > n { return false; }
        substitute(f,g,sfnt::u16_at(set,2*p.alternate),0);
        next(b);
        return true;
    }
    if kind != 4 { return false; }
    for i in n {
        b.work -= 1;
        if b.work < 0 { return false; }
        let r = at16(set,2+2*i);
        let count = sfnt::u16_at(r,2);
        if count == 1 { substitute(f,g,sfnt::u16_at(r,0),0); next(b); return true; }
        if after(f,p,b,b.at,false,BY_ID,r,sfnt::u16_at(r,4)) < 0 { continue; }
        var m = Match {};
        if input(f,p,b,count,BY_ID,r,r,4,m) { ligate(f,b,m,sfnt::u16_at(r,0)); return true; }
    }
    return false;
}

fn ligate(f: const sfnt::Face&, b: Buffer&, m: const Match&, id: i64) {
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
    substitute(f,g,id,if whole { LIGATURE } else { 0 });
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

fn reverse_chain(f: const sfnt::Face&, p: const Pass&, b: Buffer&, look: const u8[:]) {
    let far = sfnt::u16_at(look,0) == 7;
    for i in sfnt::u16_at(look,4) {
        var t = at16(look,6+2*i);
        if far { t = sfnt::sub(t,sfnt::u32_at(t,4)); }
        if reverse_one(f,p,b,t) { return; }
    }
}
fn reverse_one(f: const sfnt::Face&, p: const Pass&, b: Buffer&, t: const u8[:]) -> bool {
    if p.depth > 0 { return false; }
    let covered = coverage(at16(t,2),b.glyphs[b.at].id);
    let back = sfnt::u16_at(t,4);
    let ahead = sfnt::u16_at(t,6+2*back);
    let glyphs = 8+2*back+2*ahead;
    if covered < 0 || covered >= sfnt::u16_at(t,glyphs) || !backtrack(f,p,b,back,BY_COVERAGE,t,t,6) ||
       !lookahead(f,p,b,b.at+1,ahead,BY_COVERAGE,t,t,8+2*back) { return false; }
    substitute(f,b.glyphs[b.at],sfnt::u16_at(t,glyphs+2+2*covered),0);
    return true;
}

// ---- positioning

// The variation part of a Device or VariationIndex table.
fn device(f: const sfnt::Face&, p: const Pass&, t: const u8[:], at: i64) -> f64 {
    if p.coords.len == 0 || sfnt::u16_at(t,at) == 0 { return 0.0; }
    let d = at16(t,at);
    if sfnt::u16_at(d,4) != 0x8000 || sfnt::u32_at(f.gdef,0) < 0x00010003 { return 0.0; }
    return vary::delta(sfnt::sub(f.gdef,sfnt::u32_at(f.gdef,14)),sfnt::u16_at(d,0),sfnt::u16_at(d,2),p.coords);
}

fn value_size(format: i64) -> i64 { return 2*popcount((format&0xFF) as u64); }

fn adjust(f: const sfnt::Face&, p: const Pass&, g: Glyph&, base: const u8[:], t: const u8[:], at: i64, format: i64) {
    var q = at;
    for bit in 4 {
        if format&(1<<bit) == 0 { continue; }
        let v = sfnt::i16_at(t,q) as! i32;
        q += 2;
        if bit == 0 { g.x += v; } else if bit == 1 { g.y += v; }
        else if bit == 2 { if !p.vertical { g.advance += v; } } else if p.vertical { g.rise -= v; }
    }
    for bit in 4 {
        if format&(16<<bit) == 0 { continue; }
        // Offsets to devices are from the start of the subtable.
        let d = sfnt::u16_at(t,q);
        q += 2;
        if d == 0 || p.coords.len == 0 { continue; }
        let v = vary::rounded(offset_device(f,p,base,d)) as! i32;
        if bit == 0 { g.x += v; } else if bit == 1 { g.y += v; }
        else if bit == 2 { if !p.vertical { g.advance += v; } } else if p.vertical { g.rise -= v; }
    }
}

fn offset_device(f: const sfnt::Face&, p: const Pass&, base: const u8[:], at: i64) -> f64 {
    if sfnt::u16_at(base,at+4) != 0x8000 || sfnt::u32_at(f.gdef,0) < 0x00010003 { return 0.0; }
    return vary::delta(sfnt::sub(f.gdef,sfnt::u32_at(f.gdef,14)),sfnt::u16_at(base,at),sfnt::u16_at(base,at+2),p.coords);
}

fn anchor(f: const sfnt::Face&, p: const Pass&, a: const u8[:]) -> f64, f64 {
    var x = sfnt::i16_at(a,2) as f64;
    var y = sfnt::i16_at(a,4) as f64;
    if sfnt::u16_at(a,0) == 3 { x += device(f,p,a,6); y += device(f,p,a,8); }
    return x, y;
}

fn position(f: const sfnt::Face&, p: const Pass&, b: Buffer&, t: const u8[:], kind: i64) -> bool {
    let format = sfnt::u16_at(t,0);
    let g .= b.glyphs[b.at];
    let covered = coverage(at16(t,2),g.id);
    if covered < 0 { return false; }
    if kind == 1 {
        let values = sfnt::u16_at(t,4);
        if format == 1 { adjust(f,p,g,t,t,6,values); }
        else if covered < sfnt::u16_at(t,6) { adjust(f,p,g,t,t,8+covered*value_size(values),values); }
        else { return false; }
        next(b);
        return true;
    }
    if kind == 2 { return pair(f,p,b,t,format,covered); }
    if kind == 3 { return cursive(f,p,b,t,covered); }
    if kind >= 4 && kind <= 6 { return mark(f,p,b,t,kind,covered); }
    return false;
}

fn pair(f: const sfnt::Face&, p: const Pass&, b: Buffer&, t: const u8[:], format: i64, covered: i64) -> bool {
    let first = sfnt::u16_at(t,4);
    let second = sfnt::u16_at(t,6);
    let head = value_size(first);
    let size = head+value_size(second);
    if format == 1 && covered >= sfnt::u16_at(t,8) { return false; }
    let j = after(f,p,b,b.at,false,ANY,t,0);
    if j < 0 { return false; }
    let id = b.glyphs[j].id as i64;
    var row = t;
    var at: i64 = -1;
    if format == 1 {
        row = at16(t,10+2*covered);
        var lo: i64 = 0;
        var hi = sfnt::u16_at(row,0);
        while lo < hi {
            let mid = (lo+hi)>>1;
            let e = 2+mid*(2+size);
            let v = sfnt::u16_at(row,e);
            if v == id { at = e+2; break; }
            if v < id { lo = mid+1; } else { hi = mid; }
        }
    } else if format == 2 {
        let a = class_of(at16(t,8),b.glyphs[b.at].id);
        let z = class_of(at16(t,10),id);
        let columns = sfnt::u16_at(t,14);
        if a < sfnt::u16_at(t,12) && z < columns { at = 16+size*(a*columns+z); }
    }
    if at < 0 { return false; }
    // Device offsets are from the pair set in the first format.
    adjust(f,p,b.glyphs[b.at],row,row,at,first);
    adjust(f,p,b.glyphs[j],row,row,at+head,second);
    seek(b,if second != 0 { j+1 } else { j });
    return true;
}

fn cursive(f: const sfnt::Face&, p: const Pass&, b: Buffer&, t: const u8[:], covered: i64) -> bool {
    let entry = at16(t,6+4*covered);
    if entry.len == 0 { return false; }
    let i = before(f,p,b,b.at,false,ANY,t,0);
    if i < 0 { return false; }
    let previous = coverage(at16(t,2),b.glyphs[i].id);
    if previous < 0 { return false; }
    let exit = at16(t,8+4*previous);
    if exit.len == 0 { return false; }
    let j = b.at;
    let ex,ey = anchor(f,p,exit);
    let nx,ny = anchor(f,p,entry);
    let a .= b.glyphs[i];
    let z .= b.glyphs[j];
    if p.vertical {
        if !p.backward {
            a.rise = (vary::rounded(ey)+a.y) as! i32;
            let d = (vary::rounded(ny)+z.y) as! i32;
            z.rise -= d; z.y -= d;
        } else {
            let d = (vary::rounded(ey)+a.y) as! i32;
            a.rise -= d; a.y -= d;
            z.rise = (vary::rounded(ny)+z.y) as! i32;
        }
    } else if !p.backward {
        a.advance = (vary::rounded(ex)+a.x) as! i32;
        let d = (vary::rounded(nx)+z.x) as! i32;
        z.advance -= d; z.x -= d;
    } else {
        let d = (vary::rounded(ex)+a.x) as! i32;
        a.advance -= d; a.x -= d;
        z.advance = (vary::rounded(nx)+z.x) as! i32;
    }
    // The lookup's direction flag says which end of the chain stays put.
    let leftward = p.flags&1 != 0;
    let child = if leftward { i } else { j };
    let parent = if leftward { j } else { i };
    let dx = vary::rounded(if leftward { nx-ex } else { ex-nx }) as! i32;
    let dy = vary::rounded(if leftward { ny-ey } else { ey-ny }) as! i32;
    turn_chain(b,child,parent,p.vertical);
    let c .= b.glyphs[child];
    c.attached = ATTACH_CURSIVE as! u8;
    c.attach = (parent-child) as! i32;
    if p.vertical { c.x = dx; } else { c.y = dy; }
    let q .= b.glyphs[parent];
    if q.attach == -c.attach { q.attach = 0; if p.vertical { q.x = 0; } else { q.y = 0; } }
    next(b);
    return true;
}

// Reverse the links from a glyph that is about to get a new parent.
fn turn_chain(b: Buffer&, start: i64, parent: i64, vertical: bool) {
    var i = start;
    var link = b.glyphs[i].attach;
    if link == 0 || b.glyphs[i].attached != ATTACH_CURSIVE { return; }
    var offset = if vertical { b.glyphs[i].x } else { b.glyphs[i].y };
    b.glyphs[i].attach = 0;
    while link != 0 {
        let j = i+link;
        if j == parent || j < 0 || j >= b.len { return; }
        let g .= b.glyphs[j];
        let more = if g.attached == ATTACH_CURSIVE { g.attach } else { 0 };
        let old = if vertical { g.x } else { g.y };
        if vertical { g.x = -offset; } else { g.y = -offset; }
        g.attach = -link;
        g.attached = ATTACH_CURSIVE as! u8;
        i = j; link = more; offset = old;
    }
}

fn mark(f: const sfnt::Face&, p: const Pass&, b: Buffer&, t: const u8[:], kind: i64, covered: i64) -> bool {
    var j: i64 = -1;
    var q = p;
    let g .= b.glyphs[b.at];
    if kind == 6 {
        q.flags = p.flags&~14;
        j = before(f,q,b,b.at,false,ANY,t,0);
        if j < 0 || b.glyphs[j].kind&MARK == 0 { return false; }
        let o .= b.glyphs[j];
        let same = if g.ligature == o.ligature { g.ligature == 0 || part_index(g) == part_index(o) }
            else { (g.ligature > 0 && part_index(g) == 0) || (o.ligature > 0 && part_index(o) == 0) };
        if !same { return false; }
    } else {
        q.flags = MARK;
        if b.base_until > b.at { b.base_until = 0; b.last_base = -1; }
        var i = b.at;
        while i > b.base_until {
            i -= 1;
            if test(f,q,b.glyphs[i],false,ANY,t,0) != HIT { continue; }
            if kind == 4 && !leads(b,i) && coverage(at16(t,4),b.glyphs[i].id) < 0 { continue; }
            b.last_base = i;
            break;
        }
        b.base_until = b.at;
        j = b.last_base;
        if j < 0 { return false; }
    }
    let base = coverage(at16(t,4),b.glyphs[j].id);
    if base < 0 { return false; }
    let classes = sfnt::u16_at(t,6);
    let marks = at16(t,8);
    var rows = at16(t,10);
    var r = base;
    if base >= sfnt::u16_at(rows,0) || covered >= sfnt::u16_at(marks,0) { return false; }
    if kind == 5 {
        rows = at16(rows,2+2*base);
        let parts = sfnt::u16_at(rows,0);
        if parts == 0 { return false; }
        let o .= b.glyphs[j];
        r = if o.ligature != 0 && o.ligature == g.ligature && part_index(g) > 0 { min(parts,part_index(g))-1 } else { parts-1 };
    }
    let class = sfnt::u16_at(marks,2+4*covered);
    if class >= classes { return false; }
    let to = at16(rows,2+2*(r*classes+class));
    if to.len == 0 { return false; }
    let mx,my = anchor(f,p,at16(marks,4+4*covered));
    let bx,by = anchor(f,p,to);
    g.x = vary::rounded(bx-mx) as! i32;
    g.y = vary::rounded(by-my) as! i32;
    g.attached = ATTACH_MARK as! u8;
    g.attach = (j-b.at) as! i32;
    next(b);
    return true;
}

// Of the glyphs one was split into, marks go on the first.
fn leads(b: const Buffer&, i: i64) -> bool {
    let g .= b.glyphs[i];
    if !trait(g,MULTIPLIED) || part_index(g) == 0 || i == 0 { return true; }
    let o .= b.glyphs[i-1];
    return o.kind&MARK != 0 || !trait(o,MULTIPLIED) || g.ligature != o.ligature || part_index(g) != part_index(o)+1;
}

// Turn attachments into offsets once all advances are known.
fn settle(b: Buffer&, p: const Pass&) {
    var sums: i64[>..] = [0];
    for g in b.glyphs[..b.len] { sums.push(sums[sums.len-1]+(if p.vertical { g.rise } else { g.advance })); }
    for i in b.len { if b.glyphs[i].attach != 0 { settle_one(b,p,sums,i,0); } }
}

recursive fn settle_one(b: Buffer&, p: const Pass&, sums: const i64[:], i: i64, depth: i64) {
    let g .= b.glyphs[i];
    let j = i+g.attach;
    let kind = g.attached as i64;
    g.attach = 0;
    if j < 0 || j >= b.len || depth > 63 { return; }
    if b.glyphs[j].attach != 0 { settle_one(b,p,sums,j,depth+1); }
    let o .= b.glyphs[j];
    if kind == ATTACH_CURSIVE { if p.vertical { g.x += o.x; } else { g.y += o.y; } return; }
    g.x += o.x; g.y += o.y;
    let d = if p.backward { sums[i+1]-sums[j+1] } else { sums[j]-sums[i] };
    if p.vertical { g.y += d as! i32; } else { g.x += d as! i32; }
}
