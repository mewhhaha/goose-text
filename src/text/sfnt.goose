namespace sfnt;

// OpenType and TrueType files: tables, character maps, metrics and names.
// Reads outside a table give 0, so a damaged font yields wrong glyphs but
// never an out-of-range access.
import std;

inline fn u8_at(t: const u8[:], at: i64) -> i64 { return if at < 0 || at >= t.len { 0 } else { t[at] }; }
inline fn u16_at(t: const u8[:], at: i64) -> i64 {
    if at < 0 || at+2 > t.len { return 0; }
    return (t[at] as i64)<<8 | t[at+1];
}
inline fn i16_at(t: const u8[:], at: i64) -> i64 {
    let v = u16_at(t,at);
    return if v >= 0x8000 { v-0x10000 } else { v };
}
inline fn i8_at(t: const u8[:], at: i64) -> i64 { let v = u8_at(t,at); return if v >= 128 { v-256 } else { v }; }
inline fn u24_at(t: const u8[:], at: i64) -> i64 { return u8_at(t,at)<<16 | u16_at(t,at+1); }
inline fn u32_at(t: const u8[:], at: i64) -> i64 { return u16_at(t,at)<<16 | u16_at(t,at+2); }
inline fn i32_at(t: const u8[:], at: i64) -> i64 { return i16_at(t,at)*65536+u16_at(t,at+2); }
fn tag(s: const u8[:]) -> i64 { return u32_at(s,0); }

// A number computed from a font, as an integer. Values that no font has a use
// for become 0, so that sums of a few of these cannot overflow.
fn whole(v: f64) -> i64 { return if v > -2147483648.0 && v < 2147483648.0 { v as! i64 } else { 0 }; }

// The rest of a table from an offset, or nothing where that is null.
fn sub(t: const u8[:], at: i64) -> const u8[:] {
    return if at <= 0 || at >= t.len { t[..0] } else { t[at..] };
}

struct Face {
    head: const u8[:], hhea: const u8[:], hmtx: const u8[:], vhea: const u8[:], vmtx: const u8[:],
    os2: const u8[:], post: const u8[:], name: const u8[:],
    loca: const u8[:], glyf: const u8[:], cff: const u8[:],
    fvar: const u8[:], avar: const u8[:], gvar: const u8[:], hvar: const u8[:], mvar: const u8[:],
    gdef: const u8[:], gsub: const u8[:], gpos: const u8[:], kern: const u8[:],
    map: const u8[:],           // the character map in use
    selectors: const u8[:],     // variation sequences, cmap format 14
    symbol: bool,               // the map is of private-use symbols
    pages: i32[129],            // where in the map each 512 characters start
    cff2: bool,
    glyphs: i64,
    units: i64,                 // per em
    long_metrics: i64,
}

fn face_count(data: const u8[:]) -> i64 {
    if u32_at(data,0) == 0x74746366 { return u32_at(data,8); }
    return if data.len < 12 { 0 } else { 1 };
}

fn table(data: const u8[:], dir: i64, want: const u8[:]) -> const u8[:] {
    let id = tag(want);
    for i in u16_at(data,dir+4) {
        let e = dir+12+16*i;
        if u32_at(data,e) != id { continue; }
        let at = u32_at(data,e+8);
        let len = u32_at(data,e+12);
        // Keep what a truncated file still has.
        return if at >= data.len { data[..0] } else { data[at..min(data.len,at+len)] };
    }
    return data[..0];
}

// Open one face of a font file or collection. False when it is not a font
// this library can lay out. The face borrows the data.
fn open(data: const u8[:], index: i64) -> Face, bool {
    var dir: i64 = 0;
    if u32_at(data,0) == 0x74746366 && index >= 0 && index < u32_at(data,8) { dir = u32_at(data,12+4*index); }
    let cff2 = table(data,dir,"CFF2");
    let maxp = table(data,dir,"maxp");
    let cmap = table(data,dir,"cmap");
    let map, symbol = choose_map(cmap);
    var f = Face {
        head:table(data,dir,"head"),hhea:table(data,dir,"hhea"),hmtx:table(data,dir,"hmtx"),
        vhea:table(data,dir,"vhea"),vmtx:table(data,dir,"vmtx"),
        os2:table(data,dir,"OS/2"),post:table(data,dir,"post"),name:table(data,dir,"name"),
        loca:table(data,dir,"loca"),glyf:table(data,dir,"glyf"),
        cff:if cff2.len > 0 { cff2 } else { table(data,dir,"CFF ") },
        fvar:table(data,dir,"fvar"),avar:table(data,dir,"avar"),gvar:table(data,dir,"gvar"),
        hvar:table(data,dir,"HVAR"),mvar:table(data,dir,"MVAR"),
        gdef:table(data,dir,"GDEF"),gsub:table(data,dir,"GSUB"),gpos:table(data,dir,"GPOS"),kern:table(data,dir,"kern"),
        map:map,selectors:choose_selectors(cmap),symbol:symbol,pages:pages_of(map),cff2:cff2.len > 0,
        glyphs:u16_at(maxp,4),units:0,long_metrics:0,
    };
    f.units = u16_at(f.head,18);
    f.long_metrics = min(u16_at(f.hhea,34),f.hmtx.len/4);
    let version = u32_at(data,dir);
    let known = version == 0x00010000 || version == 0x4F54544F || version == 0x74727565;
    return f, known && index >= 0 && index < face_count(data) && f.head.len >= 54 && f.units >= 16 && f.glyphs > 0;
}

// ---- characters

fn choose_map(cmap: const u8[:]) -> const u8[:], bool {
    var best: i64 = 0;
    var rank: i64 = 0;
    for i in u16_at(cmap,2) {
        let e = 4+8*i;
        let platform = u16_at(cmap,e);
        let encoding = u16_at(cmap,e+2);
        let at = u32_at(cmap,e+4);
        let format = u16_at(cmap,at);
        if format > 13 || format == 2 || format == 8 { continue; }
        let r: i64 = if platform == 3 && encoding == 10 { 9 } else if platform == 0 && (encoding == 4 || encoding == 6) { 8 }
            else if platform == 3 && encoding == 1 { 7 } else if platform == 0 && encoding < 4 { 3+encoding }
            else if platform == 3 && encoding == 0 { 10 } else { 0 };
        if r > rank { rank = r; best = at; }
    }
    return sub(cmap,best), rank == 10;
}

// How many ranges a character map has, for the formats that need a search.
fn range_count(m: const u8[:]) -> i64 {
    let format = u16_at(m,0);
    if format == 4 { return min(u16_at(m,6)/2,(m.len-16)/8); }
    return if format == 12 || format == 13 { min(u32_at(m,12),(m.len-16)/12) } else { 0 };
}

// The first range that does not end before each multiple of 512, so that a
// lookup has only a few to search.
fn pages_of(m: const u8[:]) -> i32[129] {
    var pages: i32[129] = [0;129];
    let n = range_count(m);
    let short = u16_at(m,0) == 4;
    var i: i64 = 0;
    for &p,k in pages {
        // Gallop from the page before.
        var step: i64 = 1;
        while i+step <= n && range_end(m,short,i+step-1) < k<<9 { i += step; step *= 2; }
        while step > 0 {
            if i+step <= n && range_end(m,short,i+step-1) < k<<9 { i += step; }
            step >>= 1;
        }
        p = i as! i32;
    }
    return pages;
}
inline fn range_end(m: const u8[:], short: bool, i: i64) -> i64 { return if short { u16_at(m,14+2*i) } else { u32_at(m,20+12*i) }; }

fn choose_selectors(cmap: const u8[:]) -> const u8[:] {
    for i in u16_at(cmap,2) {
        let e = 4+8*i;
        let at = u32_at(cmap,e+4);
        if u16_at(cmap,e) == 0 && u16_at(cmap,e+2) == 5 && u16_at(cmap,at) == 14 { return sub(cmap,at); }
    }
    return cmap[..0];
}

// The glyph of a character, or 0 when the font has none.
fn glyph(f: const Face&, cp: i64) -> i64 {
    let g = mapped(f,cp);
    if g == 0 && f.symbol && cp <= 0xFF { return mapped(f,0xF000+cp); }
    return if g < f.glyphs { g } else { 0 };
}

fn mapped(f: const Face&, cp: i64) -> i64 {
    if cp < 0 { return 0; }
    let m = f.map;
    let format = u16_at(m,0);
    if format == 4 {
        if cp > 0xFFFF { return 0; }
        let n = u16_at(m,6)/2;
        var lo: i64 = f.pages[cp>>9];
        var hi: i64 = f.pages[(cp>>9)+1];
        while lo < hi {
            let mid = (lo+hi)>>1;
            if u16_at(m,14+2*mid) < cp { lo = mid+1; } else { hi = mid; }
        }
        if lo >= n { return 0; }
        let first = u16_at(m,16+2*n+2*lo);
        if cp < first { return 0; }
        let delta = u16_at(m,16+4*n+2*lo);
        let at = 16+6*n+2*lo;
        let offset = u16_at(m,at);
        if offset == 0 { return (cp+delta)&0xFFFF; }
        let g = u16_at(m,at+offset+2*(cp-first));
        return if g == 0 { 0 } else { (g+delta)&0xFFFF };
    }
    if format == 12 || format == 13 {
        var lo: i64 = f.pages[min(cp>>9,128)];
        var hi: i64 = if cp < 0x10000 { f.pages[(cp>>9)+1] } else { range_count(m) };
        while lo < hi {
            let mid = (lo+hi)>>1;
            if u32_at(m,20+12*mid) < cp { lo = mid+1; } else { hi = mid; }
        }
        let e = 16+12*lo;
        if e+12 > m.len || lo >= u32_at(m,12) { return 0; }
        let first = u32_at(m,e);
        return if cp < first { 0 } else { u32_at(m,e+8)+(if format == 12 { cp-first } else { 0 }) };
    }
    if format == 0 { return if cp < 256 { u8_at(m,6+cp) } else { 0 }; }
    if format == 6 {
        let i = cp-u16_at(m,6);
        return if i >= 0 && i < u16_at(m,8) { u16_at(m,10+2*i) } else { 0 };
    }
    if format == 10 {
        let i = cp-u32_at(m,12);
        return if i >= 0 && i < u32_at(m,16) { u16_at(m,20+2*i) } else { 0 };
    }
    return 0;
}

// The glyph of a variation sequence: 0 when the font does not support it.
fn variant(f: const Face&, cp: i64, selector: i64) -> i64 {
    let t = f.selectors;
    var lo: i64 = 0;
    var hi = min(u32_at(t,6),t.len/11);
    while lo < hi {
        let mid = (lo+hi)>>1;
        let e = 10+11*mid;
        let s = u24_at(t,e);
        if s < selector { lo = mid+1; continue; }
        if s > selector { hi = mid; continue; }
        let plain = sub(t,u32_at(t,e+3));
        var a: i64 = 0;
        var z = min(u32_at(plain,0),plain.len/4);
        while a < z {
            let k = (a+z)>>1;
            let first = u24_at(plain,4+4*k);
            if cp < first { z = k; }
            else if cp > first+u8_at(plain,7+4*k) { a = k+1; }
            else { return glyph(f,cp); }
        }
        let special = sub(t,u32_at(t,e+7));
        a = 0;
        z = min(u32_at(special,0),special.len/5);
        while a < z {
            let k = (a+z)>>1;
            let c = u24_at(special,4+5*k);
            if c == cp { return u16_at(special,7+5*k); }
            if c < cp { a = k+1; } else { z = k; }
        }
        return 0;
    }
    return 0;
}

// ---- metrics, in font units

fn default_advance(f: const Face&, g: i64) -> i64 {
    if f.long_metrics == 0 { return f.units/2; }
    return u16_at(f.hmtx,4*min(g,f.long_metrics-1));
}
fn left_bearing(f: const Face&, g: i64) -> i64 {
    return i16_at(f.hmtx,if g < f.long_metrics { 4*g+2 } else { 2*f.long_metrics+2*g });
}

struct LineMetrics { ascent: i64, descent: i64, gap: i64 }

// Distances above and below the baseline. Descent is positive.
fn line_metrics(f: const Face&) -> LineMetrics {
    var m = LineMetrics {ascent:i16_at(f.hhea,4),descent:-i16_at(f.hhea,6),gap:i16_at(f.hhea,8)};
    let typographic = f.os2.len >= 78 && u16_at(f.os2,62)&128 != 0;
    if typographic || (m.ascent == 0 && m.descent == 0) {
        m = LineMetrics {ascent:i16_at(f.os2,68),descent:-i16_at(f.os2,70),gap:i16_at(f.os2,72)};
        if !typographic && m.ascent == 0 && m.descent == 0 {
            m.ascent = u16_at(f.os2,74); m.descent = u16_at(f.os2,76);
        }
    }
    return m;
}

struct Style { weight: i64, width: i64, italic: bool, x_height: i64, cap_height: i64 }

fn style(f: const Face&) -> Style {
    let modern = u16_at(f.os2,0) >= 2;
    return Style {
        weight:if f.os2.len >= 6 { u16_at(f.os2,4) } else if u16_at(f.head,44)&1 != 0 { 700 } else { 400 },
        width:if f.os2.len >= 8 { u16_at(f.os2,6) } else { 5 },
        italic:if f.os2.len >= 64 { u16_at(f.os2,62)&0x201 != 0 } else { u16_at(f.head,44)&2 != 0 },
        x_height:if modern { i16_at(f.os2,86) } else { 0 },
        cap_height:if modern { i16_at(f.os2,88) } else { 0 },
    };
}

const FAMILY: i64 = 1;
const SUBFAMILY: i64 = 2;
const FULL_NAME: i64 = 4;
const POSTSCRIPT_NAME: i64 = 6;
const TYPOGRAPHIC_FAMILY: i64 = 16;
const TYPOGRAPHIC_SUBFAMILY: i64 = 17;

// Appends a name, preferring US English. False when the font has none.
fn name(f: const Face&, id: i64, out: u32[>..]&) -> bool {
    var rank: i64 = 0;
    var text = f.name[..0];
    let pool = u16_at(f.name,4);
    for i in u16_at(f.name,2) {
        let e = 6+12*i;
        if e+12 > f.name.len { break; }
        if u16_at(f.name,e+6) != id { continue; }
        let platform = u16_at(f.name,e);
        let language = u16_at(f.name,e+4);
        let r: i64 = if platform == 3 { if language == 0x409 { 4 } else { 2 } } else if platform == 0 { 3 }
            else if platform == 1 && u16_at(f.name,e+2) == 0 && language == 0 { 1 } else { 0 };
        let at = pool+u16_at(f.name,e+10);
        let n = u16_at(f.name,e+8);
        if r <= rank || at+n > f.name.len { continue; }
        rank = r;
        text = f.name[at..at+n];
    }
    if rank == 0 { return false; }
    if rank == 1 {
        for b in text { out.push(if b < 128 { b } else { 0xFFFD }); }    // Mac Roman, ASCII part
        return true;
    }
    var i: i64 = 0;
    while i+2 <= text.len {
        var c = u16_at(text,i);
        i += 2;
        if c >= 0xD800 && c < 0xE000 {
            let d = u16_at(text,i);
            if c < 0xDC00 && d >= 0xDC00 && d < 0xE000 { c = 0x10000+((c-0xD800)<<10)+(d-0xDC00); i += 2; }
            else { c = 0xFFFD; }
        }
        out.push(c as! u32);
    }
    return true;
}
