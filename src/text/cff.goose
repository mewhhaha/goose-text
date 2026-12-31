namespace cff;

// Compact Font Format 1 and 2 outlines: the table's structure and the Type 2
// charstring interpreter. Hints are parsed and ignored. The layout of the
// index and dictionary readers follows Pen's, see THIRD_PARTY.md.
import std;
import math;
import text.sfnt;
import text.vary;
import text.outline;

const MOVE: i64 = 0;
const LINE: i64 = 1;
const QUAD: i64 = 2;
const CUBIC: i64 = 3;
const CLOSE: i64 = 4;

// A path segment that ends at x,y. QUAD has one control point.
struct Segment { kind: i64, x1: f64 = 0.0, y1: f64 = 0.0, x2: f64 = 0.0, y2: f64 = 0.0, x: f64 = 0.0, y: f64 = 0.0 }

struct Index { count: i64 = 0, width: i64 = 0, offsets: i64 = 0, base: i64 = 0, end: i64 = 0 }

fn number(t: const u8[:], at: i64, size: i64) -> i64 {
    var v: i64 = 0;
    for i in size { v = v<<8 | sfnt::u8_at(t,at+i); }
    return v;
}

// Its end is 0 when the index is damaged.
fn index(t: const u8[:], at: i64, wide: bool) -> Index {
    let head: i64 = if wide { 4 } else { 2 };
    if at <= 0 || at+head > t.len { return Index {}; }
    let count = number(t,at,head);
    if count == 0 { return Index {end:at+head}; }
    let width = sfnt::u8_at(t,at+head);
    let offsets = at+head+1;
    let base = offsets+(count+1)*width-1;
    let end = base+number(t,offsets+count*width,width);
    if width < 1 || width > 4 || end > t.len { return Index {}; }
    return Index {count:count,width:width,offsets:offsets,base:base,end:end};
}

fn entry(t: const u8[:], x: Index, i: i64) -> const u8[:] {
    if i < 0 || i >= x.count { return t[..0]; }
    let a = x.base+number(t,x.offsets+i*x.width,x.width);
    let b = x.base+number(t,x.offsets+(i+1)*x.width,x.width);
    return if a > b || a <= x.base || b > x.end { t[..0] } else { t[a..b] };
}

// ---- dictionaries

struct Dict {
    charset: i64 = 0, chars: i64 = 0, private_size: i64 = 0, private_at: i64 = 0,
    fonts: i64 = 0, select: i64 = 0, store: i64 = 0, subrs: i64 = 0, group: i64 = 0,
    matrix: f64[6] = [0.0;6], scaled: bool = false,
}

fn real(t: const u8[:], at: i64&) -> f64 {
    var digits = 0.0;
    var power: i64 = 0;
    var exponent: i64 = 0;
    var negative = false; var fraction = false; var scaled: i64 = 0;
    while at < t.len {
        let b = t[at] as i64;
        at += 1;
        for d in [b>>4,b&15] {
            if d == 15 {
                let e = clamp(power+(if scaled < 0 { -exponent } else { exponent }),-60,60);
                var scale = 1.0;
                for _ in abs(e) { scale *= 10.0; }
                let v = if e < 0 { digits/scale } else { digits*scale };
                return if negative { -v } else { v };
            }
            if d < 10 {
                if scaled != 0 { exponent = min(1000,exponent*10+d); }
                else { digits = digits*10.0+d; if fraction { power -= 1; } }
            } else if d == 10 { fraction = true; }
            else if d == 11 { scaled = 1; }
            else if d == 12 { scaled = -1; }
            else if d == 14 { negative = true; }
        }
    }
    return 0.0;
}

fn dict(t: const u8[:]) -> Dict {
    var d = Dict {};
    var stack: f64[48] = [0.0;48];
    var n: i64 = 0;
    var at: i64 = 0;
    while at < t.len {
        var op = t[at] as i64;
        at += 1;
        if op >= 28 && op != 31 && op != 255 {
            var v = 0.0;
            if op == 28 { v = sfnt::i16_at(t,at); at += 2; }
            else if op == 29 { v = sfnt::i32_at(t,at); at += 4; }
            else if op == 30 { v = real(t,at); }
            else if op < 247 { v = op-139; }
            else if op < 251 { v = (op-247)*256+sfnt::u8_at(t,at)+108; at += 1; }
            else { v = -(op-251)*256-sfnt::u8_at(t,at)-108; at += 1; }
            if n < 48 { stack[n] = v; n += 1; }
            continue;
        }
        if op == 12 { op = 256+sfnt::u8_at(t,at); at += 1; }
        let last = if n > 0 { sfnt::whole(stack[n-1]) } else { 0 };
        if op == 15 { d.charset = last; }
        else if op == 17 { d.chars = last; }
        else if op == 18 && n >= 2 { d.private_size = sfnt::whole(stack[n-2]); d.private_at = last; }
        else if op == 19 { d.subrs = last; }
        else if op == 22 { d.group = last; }
        else if op == 24 { d.store = last; }
        else if op == 256+7 && n >= 6 { d.scaled = true; for i in 6 { d.matrix[i] = stack[n-6+i]; } }
        else if op == 256+36 { d.fonts = last; }
        else if op == 256+37 { d.select = last; }
        n = 0;
    }
    return d;
}

fn font_of(t: const u8[:], select: i64, g: i64) -> i64 {
    if select <= 0 { return 0; }
    let format = sfnt::u8_at(t,select);
    if format == 0 { return sfnt::u8_at(t,select+1+g); }
    let wide = format == 4;
    if format != 3 && !wide { return 0; }
    let size: i64 = if wide { 6 } else { 3 };
    let key: i64 = if wide { 4 } else { 2 };
    let from = select+1+key;
    var lo: i64 = 0;
    var hi = number(t,select+1,key);
    while hi-lo > 1 {
        let mid = (lo+hi)>>1;
        if number(t,from+mid*size,key) <= g { lo = mid; } else { hi = mid; }
    }
    return number(t,from+lo*size+key,size-key);
}

// The glyph of a Standard Encoding code, for accented glyphs built with
// the endchar operator of old fonts.
fn standard_glyph(t: const u8[:], charset: i64, code: i64, glyphs: i64) -> i64 {
    var sid: i64 = 0;
    if code >= 32 && code <= 126 { sid = code-31; }
    else if code >= 161 && code <= 251 { sid = STANDARD[code-161]; }
    if sid == 0 { return -1; }
    if charset == 0 { return if sid <= 228 { sid } else { -1 }; }
    let format = sfnt::u8_at(t,charset);
    var at = charset+1;
    var g: i64 = 1;
    while g < glyphs && at < t.len {
        let first = sfnt::u16_at(t,at);
        at += 2;
        var more: i64 = 0;
        if format == 1 { more = sfnt::u8_at(t,at); at += 1; }
        if format == 2 { more = sfnt::u16_at(t,at); at += 2; }
        if sid >= first && sid <= first+more { return g+sid-first; }
        g += more+1;
    }
    return -1;
}
const STANDARD: u8[91] = [
    96,97,98,99,100,101,102,103,104,105,106,107,108,109,110,0,111,112,113,114,0,115,116,117,118,119,120,121,122,0,
    123,0,124,125,126,127,128,129,130,131,0,132,133,0,134,135,136,137,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
    138,0,139,0,0,0,0,140,141,142,143,0,0,0,0,0,144,0,0,0,145,0,0,146,147,148,149];

// ---- charstrings

// A set of glyphs with its own subroutines. Fonts of many characters have
// several, and others one.
struct Font { id: i64, good: bool, locals: Index, group: i64, matrix: f64[6], plain: bool }

struct Pen {
    n: i64 = 0,
    x: f64 = 0.0, y: f64 = 0.0,
    open: bool = false, x0: f64 = 0.0, y0: f64 = 0.0,
    matrix: f64[6], plain: bool,
    stems: i64 = 0,
    done: bool = false, accented: bool = false,
    group: i64,             // of the variation store
    budget: i64 = 500000,
    locals: Index,
}

fn read(f: const sfnt::Face&, w: outline::Work&) -> bool {
    let t = f.cff;
    if t.len < 5 { return false; }
    let head = sfnt::u8_at(t,2);
    if f.cff2 {
        let end = head+sfnt::u16_at(t,3);
        if end > t.len || head < 5 { return false; }
        w.top = dict(t[head..end]);
        w.globals = index(t,end,true);
    } else {
        let names = index(t,head,false);
        let tops = index(t,names.end,false);
        let strings = index(t,tops.end,false);
        w.globals = index(t,strings.end,false);
        w.top = dict(entry(t,tops,0));
    }
    w.chars = index(t,w.top.chars,f.cff2);
    w.fonts.clear();
    return true;
}

fn font(f: const sfnt::Face&, w: const outline::Work&, id: i64) -> Font {
    let t = f.cff;
    let top .= w.top;
    var o = Font {id:id,good:false,locals:Index {},group:0,matrix:[1.0,0.0,0.0,1.0,0.0,0.0],plain:true};
    var d = top;
    if top.fonts != 0 { d = dict(entry(t,index(t,top.fonts,f.cff2),id)); }
    if d.private_at < 0 || d.private_size < 0 || d.private_size > t.len-d.private_at { return o; }
    let own = dict(t[d.private_at..d.private_at+d.private_size]);
    o.good = true;
    o.group = own.group;
    if own.subrs != 0 { o.locals = index(t,d.private_at+own.subrs,f.cff2); }
    if top.fonts != 0 && d.scaled {
        o.matrix = if top.scaled { product(d.matrix,top.matrix) } else { d.matrix };
        o.plain = false;
    } else if top.scaled { o.matrix = top.matrix; o.plain = false; }
    if !o.plain {
        for &v in o.matrix { v *= f.units; if abs(v-floor(v+0.5)) < 1.0e-6 { v = floor(v+0.5); } }
        o.plain = o.matrix == [1.0,0.0,0.0,1.0,0.0,0.0];
    }
    return o;
}

fn draw(f: const sfnt::Face&, g: i64, coords: const i32[:], w: outline::Work&, out: Segment[>..]&) -> bool {
    if w.top.chars == 0 && !read(f,w) { return false; }
    if g >= w.chars.count { return false; }
    let id = if w.top.fonts != 0 { font_of(f.cff,w.top.select,g) } else { 0 };
    var k: i64 = 0;
    while k < w.fonts.len && w.fonts[k].id != id { k += 1; }
    if k == w.fonts.len {
        if k == 64 { k = 0; w.fonts.clear(); }
        w.fonts.push(font(f,w,id));
    }
    let o .= w.fonts[k];
    if !o.good { return false; }
    var p = Pen {matrix:o.matrix,plain:o.plain,group:o.group,locals:o.locals};
    w.group = -1;
    if w.stack.len == 0 { w.stack.resize(513,0.0); }
    let from = out.len;
    if !run(f,entry(f.cff,w.chars,g),coords,p,w,0,out) { out.resize(from,Segment {kind:MOVE}); return false; }
    close(p,out);
    return true;
}

fn product(a: f64[6], b: f64[6]) -> f64[6] {
    return [a[0]*b[0]+a[1]*b[2],a[0]*b[1]+a[1]*b[3],a[2]*b[0]+a[3]*b[2],a[2]*b[1]+a[3]*b[3],
            a[4]*b[0]+a[5]*b[2]+b[4],a[4]*b[1]+a[5]*b[3]+b[5]];
}

inline fn placed(p: const Pen&, x: f64, y: f64) -> f64, f64 {
    if p.plain { return x, y; }
    let m = p.matrix;
    return m[0]*x+m[2]*y+m[4], m[1]*x+m[3]*y+m[5];
}

inline fn close(p: Pen&, out: Segment[>..]&) {
    if !p.open { return; }
    let x,y = placed(p,p.x0,p.y0);
    out.push(Segment {kind:CLOSE,x:x,y:y});
    p.open = false;
}
fn move(p: Pen&, dx: f64, dy: f64, out: Segment[>..]&) {
    close(p,out);
    p.x += dx; p.y += dy;
    p.x0 = p.x; p.y0 = p.y;
}
fn begin(p: Pen&, out: Segment[>..]&) {
    let x,y = placed(p,p.x,p.y);
    out.push(Segment {kind:MOVE,x:x,y:y});
    p.x0 = p.x; p.y0 = p.y;
    p.open = true;
}
fn line(p: Pen&, dx: f64, dy: f64, out: Segment[>..]&) {
    if !p.open { begin(p,out); }
    p.x += dx; p.y += dy;
    let x,y = placed(p,p.x,p.y);
    out.push(Segment {kind:LINE,x:x,y:y});
}
fn curve(p: Pen&, ax: f64, ay: f64, bx: f64, by: f64, cx: f64, cy: f64, out: Segment[>..]&) {
    if !p.open { begin(p,out); }
    let x1 = p.x+ax; let y1 = p.y+ay;
    let x2 = x1+bx; let y2 = y1+by;
    p.x = x2+cx; p.y = y2+cy;
    if p.plain { out.push(Segment {kind:CUBIC,x1:x1,y1:y1,x2:x2,y2:y2,x:p.x,y:p.y}); return; }
    let ux,uy = placed(p,x1,y1);
    let vx,vy = placed(p,x2,y2);
    let x,y = placed(p,p.x,p.y);
    out.push(Segment {kind:CUBIC,x1:ux,y1:uy,x2:vx,y2:vy,x:x,y:y});
}

recursive fn run(f: const sfnt::Face&, code: const u8[:], coords: const i32[:], p: Pen&, w: outline::Work&, depth: i64, out: Segment[>..]&) -> bool {
    if depth > 10 { return false; }
    var i: i64 = 0;
    while i < code.len {
        let op = code[i] as i64;
        i += 1;
        if op >= 32 || op == 28 {
            var v = 0.0;
            if op == 28 { v = sfnt::i16_at(code,i); i += 2; }
            else if op < 247 { v = op-139; }
            else if op < 251 { v = (op-247)*256+sfnt::u8_at(code,i)+108; i += 1; }
            else if op < 255 { v = -(op-251)*256-sfnt::u8_at(code,i)-108; i += 1; }
            else { v = sfnt::i32_at(code,i)/65536.0; i += 4; }
            if p.n >= 513 { return false; }
            w.stack[p.n] = v;
            p.n += 1;
            continue;
        }
        p.budget -= 1+p.n;
        if p.budget < 0 { return false; }
        if op == 10 || op == 29 {
            if p.n == 0 { return false; }
            p.n -= 1;
            let from = if op == 10 { p.locals } else { w.globals };
            let bias: i64 = if from.count < 1240 { 107 } else if from.count < 33900 { 1131 } else { 32768 };
            let id = sfnt::whole(w.stack[p.n])+bias;
            if id < 0 || id >= from.count || !run(f,entry(f.cff,from,id),coords,p,w,depth+1,out) { return false; }
            if p.done { return true; }
            continue;
        }
        if op == 11 { return true; }
        if op == 14 {
            if p.n >= 4 && !f.cff2 && !p.accented {
                // An accent over a base glyph, both named by character code.
                p.accented = true;
                let k = p.n-4;
                let dx = w.stack[k]; let dy = w.stack[k+1];
                let base = standard_glyph(f.cff,w.top.charset,sfnt::whole(w.stack[k+2]),w.chars.count);
                let accent = standard_glyph(f.cff,w.top.charset,sfnt::whole(w.stack[k+3]),w.chars.count);
                if base < 0 || accent < 0 { return false; }
                for part in 2 {
                    close(p,out);
                    p.n = 0; p.stems = 0; p.done = false;
                    p.x = if part == 0 { 0.0 } else { dx };
                    p.y = if part == 0 { 0.0 } else { dy };
                    let g = if part == 0 { base } else { accent };
                    if !run(f,entry(f.cff,w.chars,g),coords,p,w,depth+1,out) { return false; }
                }
            }
            p.done = true;
            return true;
        }
        if op == 16 && f.cff2 { if !blend(f,coords,p,w) { return false; } continue; }
        if op == 15 && f.cff2 { if p.n > 0 { p.group = sfnt::whole(w.stack[p.n-1]); } p.n = 0; continue; }
        if op == 12 {
            let sub = sfnt::u8_at(code,i);
            i += 1;
            if !flex(p,w.stack,sub,out) { return false; }
            continue;
        }
        if op == 19 || op == 20 { p.stems += p.n/2; p.n = 0; i += (p.stems+7)/8; continue; }
        if op == 1 || op == 3 || op == 18 || op == 23 { p.stems += p.n/2; p.n = 0; continue; }
        if !paint(p,w.stack,op,out) { return false; }
        p.n = 0;
    }
    return true;
}

fn paint(p: Pen&, s: const f64[:], op: i64, out: Segment[>..]&) -> bool {
    let n = p.n;
    var i: i64 = 0;
    if op == 21 { if n < 2 { return false; } move(p,s[n-2],s[n-1],out); }
    else if op == 22 { if n < 1 { return false; } move(p,s[n-1],0.0,out); }
    else if op == 4 { if n < 1 { return false; } move(p,0.0,s[n-1],out); }
    else if op == 5 { while i+2 <= n { line(p,s[i],s[i+1],out); i += 2; } }
    else if op == 6 || op == 7 {
        var across = op == 6;
        for v in s[..n] { if across { line(p,v,0.0,out); } else { line(p,0.0,v,out); } across = !across; }
    }
    else if op == 8 || op == 24 {
        while i+6 <= n { curve(p,s[i],s[i+1],s[i+2],s[i+3],s[i+4],s[i+5],out); i += 6; }
        if op == 24 && i+2 <= n { line(p,s[i],s[i+1],out); }
    }
    else if op == 25 {
        while i+8 <= n { line(p,s[i],s[i+1],out); i += 2; }
        if i+6 <= n { curve(p,s[i],s[i+1],s[i+2],s[i+3],s[i+4],s[i+5],out); }
    }
    else if op == 26 || op == 27 {
        var extra = 0.0;
        if n%4 != 0 { extra = s[0]; i = 1; }
        while i+4 <= n {
            if op == 26 { curve(p,extra,s[i],s[i+1],s[i+2],0.0,s[i+3],out); }
            else { curve(p,s[i],extra,s[i+1],s[i+2],s[i+3],0.0,out); }
            extra = 0.0;
            i += 4;
        }
    }
    else if op == 30 || op == 31 {
        var across = op == 31;
        while i+4 <= n {
            let extra = if n-i == 5 { s[i+4] } else { 0.0 };
            if across { curve(p,s[i],0.0,s[i+1],s[i+2],extra,s[i+3],out); }
            else { curve(p,0.0,s[i],s[i+1],s[i+2],s[i+3],extra,out); }
            across = !across;
            i += 4;
        }
    }
    else { return false; }
    return true;
}

// The flex operators, and the arithmetic ones that old fonts may use.
fn flex(p: Pen&, s: const f64[:], op: i64, out: Segment[>..]&) -> bool {
    let n = p.n;
    if op == 34 && n >= 7 {
        curve(p,s[0],0.0,s[1],s[2],s[3],0.0,out);
        curve(p,s[4],0.0,s[5],-s[2],s[6],0.0,out);
    } else if op == 35 && n >= 12 {
        curve(p,s[0],s[1],s[2],s[3],s[4],s[5],out);
        curve(p,s[6],s[7],s[8],s[9],s[10],s[11],out);
    } else if op == 36 && n >= 9 {
        curve(p,s[0],s[1],s[2],s[3],s[4],0.0,out);
        curve(p,s[5],0.0,s[6],s[7],s[8],-(s[1]+s[3]+s[7]),out);
    } else if op == 37 && n >= 11 {
        let dx = s[0]+s[2]+s[4]+s[6]+s[8];
        let dy = s[1]+s[3]+s[5]+s[7]+s[9];
        curve(p,s[0],s[1],s[2],s[3],s[4],s[5],out);
        if abs(dx) > abs(dy) { curve(p,s[6],s[7],s[8],s[9],s[10],-dy,out); }
        else { curve(p,s[6],s[7],s[8],s[9],-dx,s[10],out); }
    } else { return op == 0; }      // dotsection is obsolete, others unsupported
    p.n = 0;
    return true;
}

// CFF2's blend: n defaults, then the deltas of each for every region.
fn blend(f: const sfnt::Face&, coords: const i32[:], p: Pen&, w: outline::Work&) -> bool {
    if p.n < 1 { return false; }
    p.n -= 1;
    let count = sfnt::whole(w.stack[p.n]);
    let store = sfnt::sub(f.cff,w.top.store+2);
    if w.top.store == 0 || p.group < 0 || p.group >= sfnt::u16_at(store,6) { return false; }
    let data = sfnt::sub(store,sfnt::u32_at(store,8+4*p.group));
    let k = sfnt::u16_at(data,4);
    let base = p.n-count*(k+1);
    if count < 0 || base < 0 { return false; }
    if coords.len > 0 {
        if w.group != p.group {
            w.group = p.group;
            w.parts.clear();
            let regions = sfnt::sub(store,sfnt::u32_at(store,2));
            for r in k { w.parts.push(vary::region(regions,sfnt::u16_at(data,6+2*r),coords)); }
        }
        for part,r in w.parts {
            if part == 0.0 { continue; }
            for i in count { w.stack[base+i] += w.stack[base+count+i*k+r]*part; }
        }
    }
    p.n = base+count;
    return true;
}
