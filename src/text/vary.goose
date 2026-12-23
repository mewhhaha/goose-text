namespace vary;

// Variable fonts. A position in the design space is one coordinate per
// axis, in 1/16384ths from -16384 to 16384. An empty list is the default.
import std;
import math;
import text.sfnt;

struct Axis { tag: i64, least: f64, normal: f64, most: f64 }

fn fixed(t: const u8[:], at: i64) -> f64 { return sfnt::i32_at(t,at)/65536.0; }
fn axis_count(f: const sfnt::Face&) -> i64 { return sfnt::u16_at(f.fvar,8); }
fn axis(f: const sfnt::Face&, i: i64) -> Axis {
    let p = sfnt::u16_at(f.fvar,4)+i*sfnt::u16_at(f.fvar,10);
    return Axis {tag:sfnt::u32_at(f.fvar,p),least:fixed(f.fvar,p+4),normal:fixed(f.fvar,p+8),most:fixed(f.fvar,p+12)};
}

fn rounded(x: f64) -> i64 { return sfnt::whole(floor(x+0.5)); }

struct Setting { tag: i64, value: f64 }

// Appends the coordinates for user settings such as {"wght",650}. Axes
// that are not named stay at their default.
fn place(f: const sfnt::Face&, settings: const Setting[:], coords: i32[>..]&) {
    var at: i64 = 8;
    let maps = sfnt::u16_at(f.avar,6);
    for i in axis_count(f) {
        let a = axis(f,i);
        var x = 0.0;
        for s in settings {
            if s.tag != a.tag { continue; }
            let v = max(a.least,min(a.most,s.value));
            x = if v < a.normal && a.normal > a.least { (v-a.normal)/(a.normal-a.least) }
                else if v > a.normal && a.most > a.normal { (v-a.normal)/(a.most-a.normal) } else { 0.0 };
        }
        if i < maps {
            let n = sfnt::u16_at(f.avar,at);
            x = segment(f.avar,at+2,n,x);
            at += 2+4*n;
        }
        coords.push(rounded(x*16384.0) as! i32);
    }
}

// One avar segment map.
fn segment(t: const u8[:], at: i64, n: i64, x: f64) -> f64 {
    for i in n {
        let from = sfnt::i16_at(t,at+4*i)/16384.0;
        let to = sfnt::i16_at(t,at+4*i+2)/16384.0;
        if x == from { return to; }
        if x > from { continue; }
        if i == 0 { return x-from+to; }
        let before = sfnt::i16_at(t,at+4*i-4)/16384.0;
        let start = sfnt::i16_at(t,at+4*i-2)/16384.0;
        return start+(to-start)*(x-before)/(from-before);
    }
    if n == 0 { return x; }
    return x-sfnt::i16_at(t,at+4*n-4)/16384.0+sfnt::i16_at(t,at+4*n-2)/16384.0;
}

// The share of a delta that applies along one axis.
fn support(x: i64, from: i64, peak: i64, to: i64) -> f64 {
    if peak == 0 || x == peak { return 1.0; }
    if from > peak || peak > to || (from < 0 && to > 0) { return 1.0; }
    if x <= from || x >= to { return 0.0; }
    return if x < peak { (x-from) as f64/(peak-from) } else { (to-x) as f64/(to-peak) };
}

fn region(regions: const u8[:], index: i64, coords: const i32[:]) -> f64 {
    let axes = sfnt::u16_at(regions,0);
    if index >= sfnt::u16_at(regions,2) { return 0.0; }
    var part = 1.0;
    for i in axes {
        let p = 4+6*(index*axes+i);
        let x: i64 = if i < coords.len { coords[i] } else { 0 };
        part *= support(x,sfnt::i16_at(regions,p),sfnt::i16_at(regions,p+2),sfnt::i16_at(regions,p+4));
        if part == 0.0 { return 0.0; }
    }
    return part;
}

// A value from an ItemVariationStore.
fn delta(store: const u8[:], outer: i64, inner: i64, coords: const i32[:]) -> f64 {
    if coords.len == 0 || outer >= sfnt::u16_at(store,6) { return 0.0; }
    let regions = sfnt::sub(store,sfnt::u32_at(store,2));
    let t = sfnt::sub(store,sfnt::u32_at(store,8+4*outer));
    if inner >= sfnt::u16_at(t,0) { return 0.0; }
    let flags = sfnt::u16_at(t,2);
    let count = sfnt::u16_at(t,4);
    let words = min(flags&0x7FFF,count);
    let long = flags&0x8000 != 0;
    let small: i64 = if long { 2 } else { 1 };
    var p = 6+2*count+inner*small*(words+count);
    var sum = 0.0;
    for i in count {
        let wide = i < words;
        let d = if wide { if long { sfnt::i32_at(t,p) } else { sfnt::i16_at(t,p) } }
            else if long { sfnt::i16_at(t,p) } else { sfnt::i8_at(t,p) };
        p += if wide { 2*small } else { small };
        if d != 0 { sum += d*region(regions,sfnt::u16_at(t,6+2*i),coords); }
    }
    return sum;
}

// A DeltaSetIndexMap entry.
fn mapped(map: const u8[:], index: i64) -> i64, i64 {
    if map.len == 0 { return index>>16, index&0xFFFF; }
    let long = sfnt::u8_at(map,0) == 1;
    let format = sfnt::u8_at(map,1);
    let count = if long { sfnt::u32_at(map,2) } else { sfnt::u16_at(map,2) };
    if count == 0 { return index>>16, index&0xFFFF; }
    let size = (format>>4&3)+1;
    let p = (if long { 6 } else { 4 })+size*min(index,count-1);
    var v: i64 = 0;
    for i in size { v = v<<8 | sfnt::u8_at(map,p+i); }
    let bits = (format&15)+1;
    return v>>bits, v&((1<<bits)-1);
}

// The change to a glyph's advance from HVAR. False without that table.
fn advance_delta(f: const sfnt::Face&, g: i64, coords: const i32[:]) -> f64, bool {
    if f.hvar.len < 20 { return 0.0, false; }
    let outer, inner = mapped(sfnt::sub(f.hvar,sfnt::u32_at(f.hvar,8)),g);
    return delta(sfnt::sub(f.hvar,sfnt::u32_at(f.hvar,4)),outer,inner,coords), true;
}

// The change to a font-wide metric such as "hasc" or "xhgt".
fn metric_delta(f: const sfnt::Face&, tag: const u8[:], coords: const i32[:]) -> f64 {
    let size = sfnt::u16_at(f.mvar,6);
    for i in sfnt::u16_at(f.mvar,8) {
        let p = 12+i*size;
        if sfnt::u32_at(f.mvar,p) == sfnt::tag(tag) {
            return delta(sfnt::sub(f.mvar,sfnt::u16_at(f.mvar,10)),sfnt::u16_at(f.mvar,p+4),sfnt::u16_at(f.mvar,p+6),coords);
        }
    }
    return 0.0;
}

// ---- glyph variations (gvar)

struct Point { x: f64, y: f64, on: bool = true }

// Packed point numbers. False for a damaged list. No points means all.
fn points(t: const u8[:], at: i64&, out: i32[>..]&) -> bool {
    out.clear();
    var n = sfnt::u8_at(t,at);
    at += 1;
    if n >= 128 { n = (n&127)<<8 | sfnt::u8_at(t,at); at += 1; }
    var id: i64 = 0;
    while out.len < n {
        if at >= t.len { return false; }
        let run = t[at] as i64;
        at += 1;
        for _ in (run&127)+1 {
            if run >= 128 { id += sfnt::u16_at(t,at); at += 2; } else { id += sfnt::u8_at(t,at); at += 1; }
            if out.len < n { out.push(id as! i32); }
        }
    }
    return true;
}

fn deltas(t: const u8[:], at: i64&, n: i64, out: i32[>..]&) -> bool {
    out.clear();
    while out.len < n {
        if at >= t.len { return false; }
        let run = t[at] as i64;
        at += 1;
        for _ in (run&63)+1 {
            var d: i64 = 0;
            if run&128 == 0 {
                if run&64 != 0 { d = sfnt::i16_at(t,at); at += 2; } else { d = sfnt::i8_at(t,at); at += 1; }
            }
            if out.len < n { out.push(d as! i32); }
        }
    }
    return true;
}

// Move a glyph's points, of which the last four are its phantom points.
// `ends` holds the index after each contour, or nothing for a composite.
fn glyph_deltas(f: const sfnt::Face&, g: i64, coords: const i32[:], pts: Point[:], ends: const i32[:]) -> bool {
    let t = f.gvar;
    if coords.len == 0 || t.len == 0 || g >= sfnt::u16_at(t,12) { return true; }
    let axes = sfnt::u16_at(t,4);
    let base = sfnt::u32_at(t,16);
    let long = sfnt::u16_at(t,14)&1 != 0;
    let from = base+(if long { sfnt::u32_at(t,20+4*g) } else { 2*sfnt::u16_at(t,20+2*g) });
    let to = base+(if long { sfnt::u32_at(t,24+4*g) } else { 2*sfnt::u16_at(t,22+2*g) });
    if from == to { return true; }
    if from > to || to > t.len || axes > 64 { return false; }
    let d = t[from..to];
    let count = sfnt::u16_at(d,0);
    var at = sfnt::u16_at(d,2);
    var common: i32[>..] = [];
    var own: i32[>..] = [];
    var dx: i32[>..] = [];
    var dy: i32[>..] = [];
    var original: Point[>..] = [];
    original.append(pts);
    if count&0x8000 != 0 && !points(d,at,common) { return false; }
    var h: i64 = 4;
    for _ in count&0xFFF {
        let size = sfnt::u16_at(d,h);
        let kind = sfnt::u16_at(d,h+2);
        h += 4;
        var part = 1.0;
        let peaks = if kind&0x8000 != 0 { sfnt::sub(d,h) } else { sfnt::sub(t,sfnt::u32_at(t,8)+2*axes*(kind&0xFFF)) };
        if kind&0x8000 != 0 { h += 2*axes; }
        for i in axes {
            let peak = sfnt::i16_at(peaks,2*i);
            let x: i64 = if i < coords.len { coords[i] } else { 0 };
            if kind&0x4000 != 0 { part *= support(x,sfnt::i16_at(d,h+2*i),peak,sfnt::i16_at(d,h+2*axes+2*i)); }
            else { part *= support(x,min(peak,0),peak,max(peak,0)); }
        }
        if kind&0x4000 != 0 { h += 4*axes; }
        let next = at+size;
        if next > d.len { return false; }
        if part != 0.0 {
            var p = at;
            let run = d[..next];
            if kind&0x2000 != 0 { if !points(run,p,own) { return false; } }
            else { own.clear(); own.append(common); }
            let n = if own.len == 0 { pts.len } else { own.len };
            if !deltas(run,p,n,dx) || !deltas(run,p,n,dy) { return false; }
            if own.len == 0 {
                for &q,i in pts { q.x += dx[i]*part; q.y += dy[i]*part; }
            } else { spread(original,ends,own,dx,dy,part,pts); }
        }
        at = next;
    }
    return true;
}

// Apply deltas of some points, and infer those of the others from their
// neighbors along each contour.
fn spread(original: const Point[:], ends: const i32[:], own: const i32[:], dx: const i32[:], dy: const i32[:],
          part: f64, pts: Point[:]) {
    var moves: Point[>..] = [];
    moves.resize(pts.len,Point {x:0.0,y:0.0,on:false});
    for p,i in own { if p < pts.len { moves[p] = Point {x:dx[i],y:dy[i],on:true}; } }
    var start: i64 = 0;
    for e in ends {
        let end = e as i64;
        var first = start;
        while first < end && !moves[first].on { first += 1; }
        if first < end {
            var a = first;
            loop {
                var z = if a+1 == end { start } else { a+1 };
                while !moves[z].on { z = if z+1 == end { start } else { z+1 }; }
                var i = if a+1 == end { start } else { a+1 };
                while i != z {
                    moves[i].x = between(original[i].x,original[a].x,original[z].x,moves[a].x,moves[z].x);
                    moves[i].y = between(original[i].y,original[a].y,original[z].y,moves[a].y,moves[z].y);
                    i = if i+1 == end { start } else { i+1 };
                }
                if z == first { break; }
                a = z;
            }
        }
        start = end;
    }
    for &q,i in pts { q.x += moves[i].x*part; q.y += moves[i].y*part; }
}

fn between(x: f64, a: f64, z: f64, da: f64, dz: f64) -> f64 {
    if a == z { return if da == dz { da } else { 0.0 }; }
    if x <= min(a,z) { return if a < z { da } else { dz }; }
    if x >= max(a,z) { return if a < z { dz } else { da }; }
    return da+(dz-da)*(x-a)/(z-a);
}
