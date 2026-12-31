namespace vary;

// Variable fonts. A position in the design space is one coordinate per
// axis, in 1/16384ths from -16384 to 16384. An empty list is the default.
import std;
import math;
import text.sfnt;
import text.outline;

struct Axis { tag: i64, least: f64, normal: f64, most: f64 }

fn fixed(t: const u8[:], at: i64) -> f64 { return sfnt::i32_at(t,at)/65536.0; }
fn axis_count(f: const sfnt::Face&) -> i64 { return sfnt::u16_at(f.fvar,8); }
fn axis(f: const sfnt::Face&, i: i64) -> Axis {
    let p = sfnt::u16_at(f.fvar,4)+i*sfnt::u16_at(f.fvar,10);
    return Axis {tag:sfnt::u32_at(f.fvar,p),least:fixed(f.fvar,p+4),normal:fixed(f.fvar,p+8),most:fixed(f.fvar,p+12)};
}

// To the nearest integer, and halves away from zero as in HarfBuzz.
fn rounded(x: f64) -> i64 { return sfnt::whole(if x < 0.0 { x-0.5 } else { x+0.5 }); }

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
        // HarfBuzz rounds to 1/65536ths before and after the map.
        x = rounded(x*65536.0)/65536.0;
        if i < maps {
            let n = sfnt::u16_at(f.avar,at);
            x = segment(f.avar,at+2,n,x);
            at += 2+4*n;
        }
        coords.push(((rounded(x*65536.0)+2)>>2) as! i32);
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
    let at = 4+6*index*axes;
    if index >= sfnt::u16_at(regions,2) || at+6*axes > regions.len { return 0.0; }
    let t = regions[at..at+6*axes];
    var part = 1.0;
    for i in axes {
        let peak = sfnt::i16_at(t,6*i+2);
        let x: i64 = if i < coords.len { coords[i] } else { 0 };
        if peak == 0 || x == peak { continue; }
        part *= support(x,sfnt::i16_at(t,6*i),peak,sfnt::i16_at(t,6*i+4));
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
    let size = (words+count)*(if long { 2 } else { 1 });
    let from = 6+2*count+inner*size;
    if from+size > t.len { return 0.0; }
    let row = t[from..from+size];
    var sum = 0.0;
    for i in count {
        let d = if long { if i < words { sfnt::i32_at(row,4*i) } else { sfnt::i16_at(row,2*(words+i)) } }
            else if i < words { sfnt::i16_at(row,2*i) } else { sfnt::i8_at(row,words+i) };
        if d != 0 { sum += d*region(regions,sfnt::u16_at(t,6+2*i),coords); }
    }
    return sum;
}

// A part of HVAR's store, with what each of its columns counts for at the
// place where it was last used.
struct Rows { at: i64 = 0, size: i64 = 0, items: i64 = 0, words: i64 = 0, first: i64 = 0, count: i64 = 0 }

fn add_rows(f: const sfnt::Face&, i: i64, coords: const i32[:], w: outline::Work&) {
    let at = sfnt::u32_at(f.hvar,4);
    let store = sfnt::sub(f.hvar,at);
    let regions = sfnt::sub(store,sfnt::u32_at(store,2));
    let from = sfnt::u32_at(store,8+4*i);
    let t = sfnt::sub(store,from);
    let count = sfnt::u16_at(t,4);
    let words = sfnt::u16_at(t,2);
    var rows = Rows {at:at+from+6+2*count,size:words+count,items:sfnt::u16_at(t,0),words:words,first:w.shares.len,count:count};
    // The others are left to delta.
    if t.len == 0 || words > count || count > 256 || rows.at+rows.size*rows.items > f.hvar.len { rows.items = 0; rows.count = 0; }
    for k in rows.count { w.shares.push(region(regions,sfnt::u16_at(t,6+2*k),coords)); }
    w.rows.push(rows);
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

// Note a place in the design space, and what the parts of HVAR and the shared
// tuples of gvar count for there.
fn stand(f: const sfnt::Face&, coords: const i32[:], w: outline::Work&) {
    var same = w.place.len == coords.len;
    if same { for c,i in coords { same = same && w.place[i] == c; } }
    if same { return; }
    w.place.clear(); w.place.append(coords);
    w.rows.clear(); w.shares.clear();
    let store = sfnt::sub(f.hvar,sfnt::u32_at(f.hvar,4));
    for i in min(64,sfnt::u16_at(store,6)) { add_rows(f,i,coords,w); }
    w.tuples.clear();
    let axes = sfnt::u16_at(f.gvar,4);
    if axes > 64 { return; }
    for i in min(256,sfnt::u16_at(f.gvar,6)) { w.tuples.push(tuple(sfnt::sub(f.gvar,sfnt::u32_at(f.gvar,8)+2*axes*i),axes,coords)); }
}

// The share of a tuple without its own limits.
fn tuple(peaks: const u8[:], axes: i64, coords: const i32[:]) -> f64 {
    var part = 1.0;
    for i in axes {
        let peak = sfnt::i16_at(peaks,2*i);
        let x: i64 = if i < coords.len { coords[i] } else { 0 };
        if peak == 0 || x == peak { continue; }
        part *= support(x,min(peak,0),peak,max(peak,0));
        if part == 0.0 { break; }
    }
    return part;
}

// The change to a glyph's advance from HVAR. False without that table.
fn advance_delta(f: const sfnt::Face&, g: i64, coords: const i32[:], w: outline::Work&) -> f64, bool {
    if f.hvar.len < 20 { return 0.0, false; }
    let outer, inner = mapped(sfnt::sub(f.hvar,sfnt::u32_at(f.hvar,8)),g);
    stand(f,coords,w);
    if outer < w.rows.len && inner < w.rows[outer].items {
        let r = w.rows[outer];
        let from = r.at+inner*r.size;
        let row = f.hvar[from..from+r.size];
        let shares = w.shares[r.first..r.first+r.count];
        var sum = 0.0;
        for i in r.words { sum += sfnt::i16_at(row,2*i)*shares[i]; }
        for i in r.words..r.count { sum += sfnt::i8_at(row,r.words+i)*shares[i]; }
        return sum, true;
    }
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

struct Point { x: f64 = 0.0, y: f64 = 0.0, on: bool = true }


// Packed point numbers. False for a damaged list. No points means all.
fn points(t: const u8[:], at: i64&, out: i32[>..]&) -> bool {
    var n = sfnt::u8_at(t,at);
    at += 1;
    if n >= 128 { n = (n&127)<<8 | sfnt::u8_at(t,at); at += 1; }
    out.resize(n,0);
    var id: i64 = 0;
    var k: i64 = 0;
    while k < n {
        if at >= t.len { return false; }
        let run = t[at] as i64;
        at += 1;
        let end = min(n,k+(run&127)+1);
        let size: i64 = if run >= 128 { 2 } else { 1 };
        if at+size*(end-k) > t.len { return false; }
        while k < end {
            id += if size == 2 { sfnt::u16_at(t,at) } else { t[at] };
            at += size;
            out[k] = id as! i32;
            k += 1;
        }
    }
    return true;
}

fn deltas(t: const u8[:], at: i64&, n: i64, out: i32[>..]&) -> bool {
    out.resize(n,0);
    var k: i64 = 0;
    while k < n {
        if at >= t.len { return false; }
        let run = t[at] as i64;
        at += 1;
        let end = min(n,k+(run&63)+1);
        if run&128 != 0 { for &v in out[k..end] { v = 0; } k = end; continue; }
        let size: i64 = if run&64 != 0 { 2 } else { 1 };
        if at+size*(end-k) > t.len { return false; }
        let from = t[at..at+size*(end-k)];
        if size == 1 { for &v,i in out[k..end] { v = from[i] as! i8; } }
        else { for &v,i in out[k..end] { v = sfnt::i16_at(from,2*i) as! i32; } }
        at += size*(end-k);
        k = end;
    }
    return true;
}

// Add a share of packed deltas to one coordinate of every point.
fn shift(t: const u8[:], at: i64&, part: f64, up: bool, pts: Point[:]) -> bool {
    var k: i64 = 0;
    while k < pts.len {
        if at >= t.len { return false; }
        let run = t[at] as i64;
        at += 1;
        let start = k;
        k = min(pts.len,k+(run&63)+1);
        if run&128 != 0 { continue; }
        let size = (if run&64 != 0 { 2 } else { 1 })*(k-start);
        if at+size > t.len { return false; }
        let from = t[at..at+size];
        at += size;
        if run&64 != 0 {
            if up { for &q,i in pts[start..k] { q.y += sfnt::i16_at(from,2*i)*part; } }
            else { for &q,i in pts[start..k] { q.x += sfnt::i16_at(from,2*i)*part; } }
        } else if up { for &q,i in pts[start..k] { q.y += (from[i] as! i8)*part; } }
        else { for &q,i in pts[start..k] { q.x += (from[i] as! i8)*part; } }
    }
    return true;
}

// Move a glyph's points in w.pts[base..w.used], of which the last four are its
// phantom points, and their contours in w.ends[contour..]. A composite has none.
fn glyph_deltas(f: const sfnt::Face&, g: i64, coords: const i32[:], w: outline::Work&, base: i64, contour: i64) -> bool {
    let t = f.gvar;
    if coords.len == 0 || t.len == 0 || g >= sfnt::u16_at(t,12) { return true; }
    let axes = sfnt::u16_at(t,4);
    let data = sfnt::u32_at(t,16);
    let long = sfnt::u16_at(t,14)&1 != 0;
    let from = data+(if long { sfnt::u32_at(t,20+4*g) } else { 2*sfnt::u16_at(t,20+2*g) });
    let to = data+(if long { sfnt::u32_at(t,24+4*g) } else { 2*sfnt::u16_at(t,22+2*g) });
    if from == to { return true; }
    if from > to || to > t.len || axes > 64 { return false; }
    let d = t[from..to];
    let count = sfnt::u16_at(d,0);
    var at = sfnt::u16_at(d,2);
    stand(f,coords,w);
    w.original.clear();
    if contour < w.ends.len { w.original.append(w.pts[base..w.used]); }
    w.common.clear();
    if count&0x8000 != 0 && !points(d,at,w.common) { return false; }
    var h: i64 = 4;
    for _ in count&0xFFF {
        let size = sfnt::u16_at(d,h);
        let kind = sfnt::u16_at(d,h+2);
        h += 4;
        var part = 1.0;
        let peaks = if kind&0x8000 != 0 { sfnt::sub(d,h) } else { sfnt::sub(t,sfnt::u32_at(t,8)+2*axes*(kind&0xFFF)) };
        if kind&0x8000 != 0 { h += 2*axes; }
        if kind&0x4000 == 0 { part = if kind&0x8000 == 0 && kind&0xFFF < w.tuples.len { w.tuples[kind&0xFFF] } else { tuple(peaks,axes,coords) }; }
        else { for i in axes {
            let peak = sfnt::i16_at(peaks,2*i);
            let x: i64 = if i < coords.len { coords[i] } else { 0 };
            if peak == 0 || x == peak { continue; }
            part *= support(x,sfnt::i16_at(d,h+2*i),peak,sfnt::i16_at(d,h+2*axes+2*i));
            if part == 0.0 { break; }
        } }
        if kind&0x4000 != 0 { h += 4*axes; }
        let next = at+size;
        if next > d.len { return false; }
        if part != 0.0 {
            var p = at;
            let run = d[..next];
            let private = kind&0x2000 != 0;
            if private && !points(run,p,w.own) { return false; }
            if private && w.own.len == 0 || !private && w.common.len == 0 {
                if !shift(run,p,part,false,w.pts[base..w.used]) || !shift(run,p,part,true,w.pts[base..w.used]) { return false; }
                at = next;
                continue;
            }
            let named = if private { w.own.len } else { w.common.len };
            if !deltas(run,p,named,w.dx) || !deltas(run,p,named,w.dy) { return false; }
            spread(w.original,w.ends[contour..],base,if private { w.own[..] } else { w.common[..] },w.dx,w.dy,part,w.pts[base..w.used],w.shifts);
        }
        at = next;
    }
    return true;
}

// Apply deltas of some points, and infer those of the others from their
// neighbors along each contour.
fn spread(original: const Point[:], ends: const i32[:], base: i64, which: const i32[:], dx: const i32[:], dy: const i32[:],
          part: f64, pts: Point[:], moves: Point[>..]&) {
    if ends.len == 0 {
        for p,i in which { if p < pts.len { pts[p].x += dx[i]*part; pts[p].y += dy[i]*part; } }
        return;
    }
    moves.clear();
    moves.resize(pts.len,Point {on:false});
    for p,i in which { if p < pts.len { moves[p] = Point {x:dx[i],y:dy[i],on:true}; } }
    var start: i64 = 0;
    for e in ends {
        let end = e-base;
        var first = start;
        while first < end && !moves[first].on { first += 1; }
        if first < end {
            var a = first;
            loop {
                var z = if a+1 == end { start } else { a+1 };
                while !moves[z].on { z = if z+1 == end { start } else { z+1 }; }
                var i = if a+1 == end { start } else { a+1 };
                let from = original[a]; let to = original[z];
                let da = moves[a]; let dz = moves[z];
                while i != z {
                    let o .= original[i];
                    moves[i].x = between(o.x,from.x,to.x,da.x,dz.x);
                    moves[i].y = between(o.y,from.y,to.y,da.y,dz.y);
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

inline fn between(x: f64, a: f64, z: f64, da: f64, dz: f64) -> f64 {
    if a == z { return if da == dz { da } else { 0.0 }; }
    if x <= min(a,z) { return if a < z { da } else { dz }; }
    if x >= max(a,z) { return if a < z { dz } else { da }; }
    return da+(dz-da)*(x-a)/(z-a);
}
