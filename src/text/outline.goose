namespace outline;

// Unhinted glyph outlines in font units, y up, as path segments. TrueType
// contours give quadratic curves and CFF gives cubic ones. Fill non-zero.
import std;
import math;
import text.sfnt;
import text.vary;
import text.cff;

// Advance widths, and heights for vertical text, at a variation position.
fn advance(f: const sfnt::Face&, g: i64, coords: const i32[:]) -> i64 {
    let base = sfnt::default_advance(f,g);
    if coords.len == 0 { return base; }
    let d, known = vary::advance_delta(f,g,coords);
    if known { return base+vary::rounded(d); }
    if f.gvar.len == 0 { return base; }
    var w = Work {};
    let ends, ok = load(f,g,coords,w,0);
    return if ok { vary::rounded(ends[1].x-ends[0].x) } else { base };
}

struct Box { left: f64, bottom: f64, right: f64, top: f64 }

// Append a glyph's outline. False when the glyph is missing or damaged. A
// blank glyph is a success with no segments.
fn draw(f: const sfnt::Face&, g: i64, coords: const i32[:], out: cff::Segment[>..]&) -> bool {
    if g < 0 || g >= f.glyphs { return false; }
    if f.glyf.len == 0 { return cff::draw(f,g,coords,out); }
    var w = Work {};
    let phantom, ok = load(f,g,coords,w,0);
    if !ok { return false; }
    let shift = phantom[0].x;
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

root struct Work {
    pts: vary::Point[>..] = [],
    ends: i32[>..] = [],
    moves: vary::Point[>..<] = [],      // component offsets, by depth
    components: i64 = 0,
}

const MAX_POINTS: i64 = 100000;
const MAX_COMPONENTS: i64 = 2000;

// Read a glyph with its components. Returns the phantom points.
recursive fn load(f: const sfnt::Face&, g: i64, coords: const i32[:], w: Work&, depth: i64) -> vary::Point[4], bool {
    var phantom: vary::Point[4] = [vary::Point {x:0.0,y:0.0};4];
    w.components += 1;
    if depth > 16 || w.components > MAX_COMPONENTS || g >= f.glyphs { return phantom, false; }
    let long = sfnt::u16_at(f.head,50) != 0;
    if (g+1)*(if long { 4 } else { 2 })+(if long { 4 } else { 2 }) > f.loca.len { return phantom, false; }
    let from = if long { sfnt::u32_at(f.loca,4*g) } else { 2*sfnt::u16_at(f.loca,2*g) };
    let to = if long { sfnt::u32_at(f.loca,4*g+4) } else { 2*sfnt::u16_at(f.loca,2*g+2) };
    if from > to || to > f.glyf.len { return phantom, false; }
    let d = f.glyf[from..to];
    phantom[0].x = sfnt::i16_at(d,2)-sfnt::left_bearing(f,g);
    phantom[1].x = phantom[0].x+sfnt::default_advance(f,g);
    if d.len < 10 {
        return phantom, vary::glyph_deltas(f,g,coords,phantom[..],w.ends[..0]);
    }
    let contours = sfnt::i16_at(d,0);
    if contours >= 0 { return phantom, simple(f,g,d,contours,coords,w,phantom); }

    let mark = w.moves.len;
    if !offsets(f,g,d,coords,w,phantom) { return phantom, false; }
    let base = w.pts.len;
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
        let start = w.pts.len;
        let inner, ok = load(f,child,coords,w,depth+1);
        if !ok || p > d.len { return phantom, false; }
        if flags&512 != 0 { phantom = inner; }
        for &q in w.pts[start..] { let x = q.x; q.x = xx*x+yx*q.y; q.y = xy*x+yy*q.y; }
        var dx = w.moves[index].x;
        var dy = w.moves[index].y;
        if flags&2 == 0 {
            // Attach a point of the component to one already placed.
            let a = base+(if size == 4 { sfnt::u16_at(d,at+4) } else { sfnt::u8_at(d,at+4) });
            let b = start+(if size == 4 { sfnt::u16_at(d,at+6) } else { sfnt::u8_at(d,at+5) });
            if a >= start || b >= w.pts.len { return phantom, false; }
            dx = w.pts[a].x-w.pts[b].x;
            dy = w.pts[a].y-w.pts[b].y;
        } else if flags&2048 != 0 && flags&4096 == 0 {
            dx *= sqrt(xx*xx+xy*xy);
            dy *= sqrt(yx*yx+yy*yy);
        }
        for &q in w.pts[start..] { q.x += dx; q.y += dy; }
        index += 1;
        at = p;
        if flags&32 == 0 { break; }
    }
    w.moves.resize(mark,vary::Point {x:0.0,y:0.0});
    return phantom, true;
}

fn simple(f: const sfnt::Face&, g: i64, d: const u8[:], contours: i64, coords: const i32[:], w: Work&,
          phantom: vary::Point[4]&) -> bool {
    var ends: i32[>..] = [];
    var n: i64 = 0;
    for i in contours {
        let end = sfnt::u16_at(d,10+2*i)+1;
        if end < n { return false; }
        n = end;
        ends.push(end as! i32);
    }
    let base = w.pts.len;
    if base+n > MAX_POINTS { return false; }
    var flags: u8[>..] = [];
    var at = 12+2*contours+sfnt::u16_at(d,10+2*contours);
    while flags.len < n {
        if at >= d.len { return false; }
        let k = d[at];
        at += 1;
        var times: i64 = 1;
        if k&8 != 0 { times += sfnt::u8_at(d,at); at += 1; }
        for _ in times { if flags.len < n { flags.push(k); } }
    }
    var pts: vary::Point[>..] = [];
    var x: i64 = 0;
    for k in flags {
        if k&2 != 0 { let v = sfnt::u8_at(d,at); at += 1; x += if k&16 != 0 { v } else { -v }; }
        else if k&16 == 0 { x += sfnt::i16_at(d,at); at += 2; }
        pts.push(vary::Point {x:x,y:0.0,on:k&1 != 0});
    }
    var y: i64 = 0;
    for k,i in flags {
        if k&4 != 0 { let v = sfnt::u8_at(d,at); at += 1; y += if k&32 != 0 { v } else { -v }; }
        else if k&32 == 0 { y += sfnt::i16_at(d,at); at += 2; }
        pts[i].y = y;
    }
    if at > d.len { return false; }
    if coords.len > 0 {
        for p in phantom { pts.push(p); }
        if !vary::glyph_deltas(f,g,coords,pts,ends) { return false; }
        for i in 4 { phantom[i] = pts[n+i]; }
    }
    w.pts.append(pts[..n]);
    for e in ends { w.ends.push((base+e) as! i32); }
    return true;
}

// The offset of each component, after variation, onto w.moves.
fn offsets(f: const sfnt::Face&, g: i64, d: const u8[:], coords: const i32[:], w: Work&, phantom: vary::Point[4]&) -> bool {
    var pts: vary::Point[>..] = [];
    var at: i64 = 10;
    loop {
        if at+6 > d.len || pts.len > MAX_COMPONENTS { return false; }
        let flags = sfnt::u16_at(d,at);
        at += 4;
        var p = vary::Point {x:0.0,y:0.0};
        if flags&1 != 0 {
            if flags&2 != 0 { p.x = sfnt::i16_at(d,at); p.y = sfnt::i16_at(d,at+2); }
            at += 4;
        } else {
            if flags&2 != 0 { p.x = sfnt::i8_at(d,at); p.y = sfnt::i8_at(d,at+1); }
            at += 2;
        }
        pts.push(p);
        at += if flags&8 != 0 { 2 } else if flags&64 != 0 { 4 } else if flags&128 != 0 { 8 } else { 0 };
        if flags&32 == 0 { break; }
    }
    let n = pts.len;
    if coords.len > 0 {
        for p in phantom { pts.push(p); }
        if !vary::glyph_deltas(f,g,coords,pts,w.ends[..0]) { return false; }
        for i in 4 { phantom[i] = pts[n+i]; }
    }
    for p in pts[..n] { w.moves.push(p); }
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
        else { start.x = (pts[0].x+last.x)/2.0; start.y = (pts[0].y+last.y)/2.0; from = -1; }
    }
    // Then every other point, ending where the contour began.
    let lead: i64 = if from < 0 { 0 } else { 1 };
    out.push(cff::Segment {kind:cff::MOVE,x:start.x-shift,y:start.y});
    var control = start;
    var pending = false;
    for j in pts.len-lead {
        let i = (from+j+1)%pts.len;
        let p = pts[i];
        if pending {
            let x = if p.on { p.x } else { (control.x+p.x)/2.0 };
            let y = if p.on { p.y } else { (control.y+p.y)/2.0 };
            out.push(cff::Segment {kind:cff::QUAD,x1:control.x-shift,y1:control.y,x:x-shift,y:y});
        } else if p.on { out.push(cff::Segment {kind:cff::LINE,x:p.x-shift,y:p.y}); }
        pending = !p.on;
        control = p;
    }
    if pending { out.push(cff::Segment {kind:cff::QUAD,x1:control.x-shift,y1:control.y,x:start.x-shift,y:start.y}); }
    out.push(cff::Segment {kind:cff::CLOSE,x:start.x-shift,y:start.y});
}
