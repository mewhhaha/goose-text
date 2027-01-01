namespace outline;

// Unhinted glyph outlines in font units, y up, as path segments. TrueType
// contours give quadratic curves and CFF gives cubic ones. Fill non-zero.
import std;
import math;
import text.sfnt;
import text.vary;
import text.cff;

// Advance widths, and heights for vertical text, at a variation position.
fn advance(f: const sfnt::Face&, g: i64, coords: const i32[:], w: Work&) -> i64 {
    let base = sfnt::default_advance(f,g);
    if coords.len == 0 { return base; }
    let d, known = vary::advance_delta(f,g,coords,w);
    if known { return base+vary::rounded(d); }
    if f.gvar.len == 0 { return base; }
    clear(w);
    return if load(f,g,coords,w,0) { vary::rounded(w.phantom[1].x-w.phantom[0].x) } else { base };
}

struct Box { left: f64, bottom: f64, right: f64, top: f64 }

// Append a glyph's outline. False when the glyph is missing or damaged. A
// blank glyph is a success with no segments.
fn draw(f: const sfnt::Face&, g: i64, coords: const i32[:], w: Work&, out: cff::Segment[>..]&) -> bool {
    if g < 0 || g >= f.glyphs { return false; }
    if f.glyf.len == 0 { return cff::draw(f,g,coords,w,out); }
    clear(w);
    if coords.len == 0 {
        let from = out.len;
        if quick(f,g,0.0,0.0,w,0,from,out) {
            if w.left != 0 { for &s in out[from..] { s.x -= w.left; s.x1 -= w.left; s.x2 -= w.left; } }
            return true;
        }
        out.resize(from,cff::Segment {kind:cff::MOVE});
        clear(w);
    }
    if !load(f,g,coords,w,0) { return false; }
    let shift = w.phantom[0].x;
    var start: i64 = 0;
    for end in w.ends { contour(w.pts[start..end],shift,out); start = end; }
    return true;
}

// The box around the drawn segments, by the extremes of each curve.
fn bounds(path: const cff::Segment[:]) -> Box {
    if path.len == 0 { return Box {left:0.0,bottom:0.0,right:0.0,top:0.0}; }
    var b = Box {left:path[0].x,bottom:path[0].y,right:path[0].x,top:path[0].y};
    var px = path[0].x;
    var py = path[0].y;
    for s in path {
        if s.kind == cff::CLOSE { continue; }
        if s.kind == cff::QUAD || s.kind == cff::CUBIC {
            let quad = s.kind == cff::QUAD;
            let x2 = if quad { s.x1 } else { s.x2 };
            let y2 = if quad { s.y1 } else { s.y2 };
            extend(px,s.x1,x2,s.x,quad,b.left,b.right);
            extend(py,s.y1,y2,s.y,quad,b.bottom,b.top);
        }
        b.left = min(b.left,s.x); b.right = max(b.right,s.x);
        b.bottom = min(b.bottom,s.y); b.top = max(b.top,s.y);
        px = s.x; py = s.y;
    }
    return b;
}

fn extend(a: f64, b: f64, c: f64, d: f64, quad: bool, lo: f64&, hi: f64&) {
    let low = lo; let high = hi;
    if min(b,c) >= min(low,min(a,d)) && max(b,c) <= max(high,max(a,d)) { return; }
    var roots: f64[2] = [-1.0;2];
    if quad { if a-2.0*b+d != 0.0 { roots[0] = (a-b)/(a-2.0*b+d); } }
    else {
        let p = d-a+3.0*(b-c);
        let q = a-2.0*b+c;
        let r = b-a;
        if abs(p) < 1.0e-9 { if q != 0.0 { roots[0] = -r/(2.0*q); } }
        else {
            let s = q*q-p*r;
            if s >= 0.0 { roots[0] = (-q+sqrt(s))/p; roots[1] = (-q-sqrt(s))/p; }
        }
    }
    for t in roots {
        if t <= 0.0 || t >= 1.0 { continue; }
        let u = 1.0-t;
        let v = if quad { u*u*a+2.0*u*t*b+t*t*d } else { u*u*u*a+3.0*u*u*t*b+3.0*u*t*t*c+t*t*t*d };
        lo = min(lo,v); hi = max(hi,v);
    }
}

// ---- glyf

// What drawing keeps between glyphs. Use one for each face.
root struct Work {
    pts: vary::Point[>..] = [],         // [0,used), and room after that
    used: i64 = 0,
    phantom: vary::Point[4] = [vary::Point {};4],
    ends: i32[>..] = [],
    flags: u8[>..] = [],
    moves: vary::Point[>..<] = [],      // component offsets, by depth
    components: i64 = 0,
    left: i64 = 0,                      // of a glyph drawn by quick, where its box begins
    // For vary::stand and vary::glyph_deltas.
    place: i32[>..] = [], rows: vary::Rows[>..] = [], shares: f64[>..] = [], tuples: f64[>..] = [],
    common: i32[>..] = [], own: i32[>..] = [],
    dx: i32[>..] = [], dy: i32[>..] = [],
    original: vary::Point[>..] = [], shifts: vary::Point[>..] = [],
    // What cff::draw read of the face.
    top: cff::Dict = cff::Dict {},      // chars is 0 until then
    globals: cff::Index = cff::Index {},
    chars: cff::Index = cff::Index {},
    fonts: cff::Font[>..] = [],
    stack: f64[>..] = [],
    parts: f64[>..] = [],               // how much each region of a group counts for the glyph
    group: i64 = -1,
}
fn clear(w: Work&) { w.used = 0; w.ends.clear(); w.moves.resize(0,vary::Point {}); w.components = 0; }

const MAX_POINTS: i64 = 100000;
const MAX_COMPONENTS: i64 = 2000;

// Room for n more points.
fn points(w: Work&, n: i64) {
    if w.used+n > w.pts.len { w.pts.resize(2*(w.used+n),vary::Point {}); }
    w.used += n;
}

// The bytes of a glyph in glyf.
fn data(f: const sfnt::Face&, g: i64) -> const u8[:], bool {
    let none = f.glyf[..0];
    if g >= f.glyphs { return none, false; }
    let long = sfnt::u16_at(f.head,50) != 0;
    if (g+2)*(if long { 4 } else { 2 }) > f.loca.len { return none, false; }
    let from = if long { sfnt::u32_at(f.loca,4*g) } else { 2*sfnt::u16_at(f.loca,2*g) };
    let to = if long { sfnt::u32_at(f.loca,4*g+4) } else { 2*sfnt::u16_at(f.loca,2*g+2) };
    if from > to || to > f.glyf.len { return none, false; }
    return f.glyf[from..to], true;
}

// Read a glyph with its components. This also sets the phantom points.
recursive fn load(f: const sfnt::Face&, g: i64, coords: const i32[:], w: Work&, depth: i64) -> bool {
    w.components += 1;
    if depth > 16 || w.components > MAX_COMPONENTS { return false; }
    let d, ok = data(f,g);
    if !ok { return false; }
    let left = sfnt::i16_at(d,2)-sfnt::left_bearing(f,g);
    w.phantom[0].x = left;
    if coords.len > 0 {
        w.phantom[0].y = 0.0;
        w.phantom[1] = vary::Point {x:left+sfnt::default_advance(f,g)};
        w.phantom[2] = vary::Point {}; w.phantom[3] = vary::Point {};
    }
    if d.len < 10 { return vary_phantom(f,g,coords,w,w.used,w.ends.len); }
    let contours = sfnt::i16_at(d,0);
    if contours >= 0 { return simple(f,g,d,contours,coords,w); }

    let mark = w.moves.len;
    if !offsets(f,g,d,coords,w) { return false; }
    var phantom = w.phantom;
    let base = w.used;
    var at: i64 = 10;
    var index = mark;
    loop {
        let flags = sfnt::u16_at(d,at);
        let child = sfnt::u16_at(d,at+2);
        let size: i64 = if flags&1 != 0 { 4 } else { 2 };
        var p = at+4+size;
        var xx = 1.0; var xy = 0.0; var yx = 0.0; var yy = 1.0;
        if flags&8 != 0 { xx = sfnt::i16_at(d,p)/16384.0; yy = xx; p += 2; }
        else if flags&64 != 0 { xx = sfnt::i16_at(d,p)/16384.0; yy = sfnt::i16_at(d,p+2)/16384.0; p += 4; }
        else if flags&128 != 0 {
            xx = sfnt::i16_at(d,p)/16384.0; xy = sfnt::i16_at(d,p+2)/16384.0;
            yx = sfnt::i16_at(d,p+4)/16384.0; yy = sfnt::i16_at(d,p+6)/16384.0;
            p += 8;
        }
        let start = w.used;
        if !load(f,child,coords,w,depth+1) || p > d.len { return false; }
        if flags&512 != 0 { phantom = w.phantom; }
        if flags&(8 | 64 | 128) != 0 { for &q in w.pts[start..w.used] { let x = q.x; q.x = xx*x+yx*q.y; q.y = xy*x+yy*q.y; } }
        var dx = w.moves[index].x;
        var dy = w.moves[index].y;
        if flags&2 == 0 {
            // Attach a point of the component to one already placed.
            let a = base+(if size == 4 { sfnt::u16_at(d,at+4) } else { sfnt::u8_at(d,at+4) });
            let b = start+(if size == 4 { sfnt::u16_at(d,at+6) } else { sfnt::u8_at(d,at+5) });
            if a >= start || b >= w.used { return false; }
            dx = w.pts[a].x-w.pts[b].x;
            dy = w.pts[a].y-w.pts[b].y;
        } else if flags&2048 != 0 && flags&4096 == 0 {
            dx *= sqrt(xx*xx+xy*xy);
            dy *= sqrt(yx*yx+yy*yy);
        }
        for &q in w.pts[start..w.used] { q.x += dx; q.y += dy; }
        index += 1;
        at = p;
        if flags&32 == 0 { break; }
    }
    w.moves.resize(mark,vary::Point {});
    w.phantom = phantom;
    return true;
}

// Read the flags and contour ends of a simple glyph. Returns how many points
// it has, and where the bytes for x and y begin. The first is -1 if damaged.
fn flags(d: const u8[:], contours: i64, w: Work&) -> i64, i64, i64 {
    let base = w.used;
    var n: i64 = 0;
    for i in contours {
        let end = sfnt::u16_at(d,10+2*i)+1;
        if end < n { return -1, 0, 0; }
        n = end;
        w.ends.push((base+end) as! i32);
    }
    if base+n > MAX_POINTS { return -1, 0, 0; }
    var at = 12+2*contours+sfnt::u16_at(d,10+2*contours);
    if w.flags.len < n { w.flags.resize(n,0); }
    var i: i64 = 0;
    var across: i64 = 0;
    var up: i64 = 0;
    while i < n {
        if at >= d.len { return -1, 0, 0; }
        let k = d[at] as i64;
        at += 1;
        w.flags[i] = k as! u8;
        i += 1;
        let wide = step_size(k>>1&1,k>>4&1);
        let high = step_size(k>>2&1,k>>5&1);
        across += wide; up += high;
        if k&8 != 0 {
            let end = min(n,i+sfnt::u8_at(d,at));
            at += 1;
            across += wide*(end-i); up += high*(end-i);
            while i < end { w.flags[i] = k as! u8; i += 1; }
        }
    }
    return if at+across+up <= d.len { n } else { -1 }, at, at+across;
}

fn simple(f: const sfnt::Face&, g: i64, d: const u8[:], contours: i64, coords: const i32[:], w: Work&) -> bool {
    let base = w.used;
    let contour = w.ends.len;
    let n, from, rise = flags(d,contours,w);
    if n < 0 { return false; }
    points(w,n);
    var at = from; var up = rise;
    var x: i64 = 0; var y: i64 = 0;
    for &q,j in w.pts[base..w.used] {
        let k = w.flags[j] as i64;
        x += step(d,at,k>>1&1,k>>4&1);
        y += step(d,up,k>>2&1,k>>5&1);
        q.x = x; q.y = y;
        q.on = k&1 != 0;
    }
    return coords.len == 0 || vary_phantom(f,g,coords,w,base,contour);
}

// Whether each contour starts on the curve, and not at a control point.
fn starts_on(w: const Work&) -> bool {
    var start: i64 = 0;
    for end in w.ends {
        if start < end && w.flags[start]&1 == 0 { return false; }
        start = end;
    }
    return true;
}

// Draw a glyph of a font at its default design, where its parts are only moved
// and start on the curve. False for the others, and for damaged ones.
recursive fn quick(f: const sfnt::Face&, g: i64, dx: f64, dy: f64, w: Work&, depth: i64, from: i64, out: cff::Segment[>..]&) -> bool {
    w.components += 1;
    if depth > 16 || w.components > MAX_COMPONENTS || out.len-from > MAX_POINTS { return false; }
    let d, ok = data(f,g);
    if !ok { return false; }
    var left = sfnt::i16_at(d,2)-sfnt::left_bearing(f,g);
    let contours = sfnt::i16_at(d,0);
    if d.len < 10 { w.left = left; return true; }
    if contours >= 0 {
        w.ends.clear();
        let n, across, up = flags(d,contours,w);
        if n < 0 || !starts_on(w) { return false; }
        direct(d,across,up,dx,dy,w,out);
        w.left = left;
        return true;
    }
    var at: i64 = 10;
    loop {
        if at+6 > d.len { return false; }
        let kind = sfnt::u16_at(d,at);
        if kind&2 == 0 || kind&(8 | 64 | 128) != 0 { return false; }
        let wide = kind&1 != 0;
        let x = if wide { sfnt::i16_at(d,at+4) } else { sfnt::i8_at(d,at+4) };
        let y = if wide { sfnt::i16_at(d,at+6) } else { sfnt::i8_at(d,at+5) };
        if !quick(f,sfnt::u16_at(d,at+2),dx+x,dy+y,w,depth+1,from,out) { return false; }
        if kind&512 != 0 { left = w.left; }
        at += if wide { 8 } else { 6 };
        if at > d.len { return false; }
        if kind&32 == 0 { break; }
    }
    w.left = left;
    return true;
}

// Draw a simple glyph without a list of its points.
fn direct(d: const u8[:], across: i64, rise: i64, dx: f64, dy: f64, w: const Work&, out: cff::Segment[>..]&) {
    var at = across; var up = rise;
    var x = dx; var y = dy;
    var j: i64 = 0;
    for e in w.ends {
        let end = e as i64;
        if j == end { continue; }
        let first = w.flags[j] as i64;
        x += step(d,at,first>>1&1,first>>4&1);
        y += step(d,up,first>>2&1,first>>5&1);
        j += 1;
        if j == end { continue; }
        out.push(cff::Segment {kind:cff::MOVE,x:x,y:y});
        let x0 = x; let y0 = y;
        var cx = x; var cy = y;
        var pending = false;
        while j < end {
            let k = w.flags[j] as i64;
            j += 1;
            x += step(d,at,k>>1&1,k>>4&1);
            y += step(d,up,k>>2&1,k>>5&1);
            let on = k&1 != 0;
            if pending { out.push(cff::Segment {kind:cff::QUAD,x1:cx,y1:cy,x:if on { x } else { (cx+x)*0.5 },y:if on { y } else { (cy+y)*0.5 }}); }
            else if on { out.push(cff::Segment {kind:cff::LINE,x:x,y:y}); }
            pending = !on;
            cx = x; cy = y;
        }
        if pending { out.push(cff::Segment {kind:cff::QUAD,x1:cx,y1:cy,x:x0,y:y0}); }
        out.push(cff::Segment {kind:cff::CLOSE,x:x0,y:y0});
    }
}

inline fn step_size(short: i64, same: i64) -> i64 { return short+2*((short | same)^1); }
// The distance to the next point: a byte when `short`, whose sign is `same`, or
// two bytes unless `same`. There is no telling which comes next, so this has
// no branches on it.
inline fn step(d: const u8[:], at: i64&, short: i64, same: i64) -> i64 {
    let v = if at+2 <= d.len { (d[at] as i64)<<8 | d[at+1] } else { sfnt::u8_at(d,at)<<8 };
    let flip = same-1;
    at += step_size(short,same);
    return ((v>>8)^flip)-flip&-short | (v<<48>>48)&flip&(short-1);
}

// Move the points from `base`, together with the phantom points.
fn vary_phantom(f: const sfnt::Face&, g: i64, coords: const i32[:], w: Work&, base: i64, contour: i64) -> bool {
    if coords.len == 0 { return true; }
    let n = w.used;
    points(w,4);
    for p,i in w.phantom { w.pts[n+i] = p; }
    if !vary::glyph_deltas(f,g,coords,w,base,contour) { return false; }
    for &p,i in w.phantom { p = w.pts[n+i]; }
    w.used = n;
    return true;
}

// The offset of each component, after variation, onto w.moves.
fn offsets(f: const sfnt::Face&, g: i64, d: const u8[:], coords: const i32[:], w: Work&) -> bool {
    let base = w.used;
    var at: i64 = 10;
    loop {
        if at+6 > d.len || w.used-base > MAX_COMPONENTS { return false; }
        let flags = sfnt::u16_at(d,at);
        at += 4;
        var p = vary::Point {};
        if flags&1 != 0 {
            if flags&2 != 0 { p.x = sfnt::i16_at(d,at); p.y = sfnt::i16_at(d,at+2); }
            at += 4;
        } else {
            if flags&2 != 0 { p.x = sfnt::i8_at(d,at); p.y = sfnt::i8_at(d,at+1); }
            at += 2;
        }
        points(w,1);
        w.pts[w.used-1] = p;
        at += if flags&8 != 0 { 2 } else if flags&64 != 0 { 4 } else if flags&128 != 0 { 8 } else { 0 };
        if flags&32 == 0 { break; }
    }
    if !vary_phantom(f,g,coords,w,base,w.ends.len) { return false; }
    for p in w.pts[base..w.used] { w.moves.push(p); }
    w.used = base;
    return true;
}

// One closed contour. Two control points in a row imply a point between.
fn contour(pts: const vary::Point[:], shift: f64, out: cff::Segment[>..]&) {
    if pts.len < 2 { return; }
    var from: i64 = 0;
    var start = pts[0];
    if !start.on {
        let last = pts[pts.len-1];
        if last.on { start = last; from = pts.len-1; }
        else { start.x = (pts[0].x+last.x)*0.5; start.y = (pts[0].y+last.y)*0.5; from = -1; }
    }
    // Then every other point, ending where the contour began.
    let lead: i64 = if from < 0 { 0 } else { 1 };
    out.push(cff::Segment {kind:cff::MOVE,x:start.x-shift,y:start.y});
    var control = start;
    var pending = false;
    var i = from;
    for _ in pts.len-lead {
        i += 1;
        if i == pts.len { i = 0; }
        let p = pts[i];
        if pending {
            let x = if p.on { p.x } else { (control.x+p.x)*0.5 };
            let y = if p.on { p.y } else { (control.y+p.y)*0.5 };
            out.push(cff::Segment {kind:cff::QUAD,x1:control.x-shift,y1:control.y,x:x-shift,y:y});
        } else if p.on { out.push(cff::Segment {kind:cff::LINE,x:p.x-shift,y:p.y}); }
        pending = !p.on;
        control = p;
    }
    if pending { out.push(cff::Segment {kind:cff::QUAD,x1:control.x-shift,y1:control.y,x:start.x-shift,y:start.y}); }
    out.push(cff::Segment {kind:cff::CLOSE,x:start.x-shift,y:start.y});
}
