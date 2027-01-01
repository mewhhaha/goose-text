// Runs font requests from stdin for tests/test_font.py. The input starts with
// a face index, the size of a font file and its bytes, padded to a whole word.
// Words are little-endian u32.
import std;
import os;
import math;
import text.sfnt;
import text.vary;
import text.cff;
import text.outline;
import text.layout;
import text.shape;

fn get(data: const u8[:], at: i64) -> i64 {
    let s = data[at..at+4];
    return ((s[0] | (s[1] as u32)<<8 | (s[2] as u32)<<16 | (s[3] as u32)<<24) as! i32);
}
fn put(out: u8[>..]&, v: i64) { for i in 4 { out.push((v>>(8*i)) as! u8); } }

// Operation, argument, count, then the values:
//   0  set the design position: axis tag and value in 1/65536ths, repeated
//   1  glyphs of characters          2  advances of glyphs
//   3  outline of each glyph, as segments in 1/64ths
//   4  line metrics and style        5  variation sequence glyphs, in pairs
//   6  shape, with the script as argument: direction, language, feature
//      count, features and values, then the text
fn main() {
    var data: u8[>..] = [];
    while read_stdin(data,1<<20) {}
    let size = get(data,4);
    let face, good = sfnt::open(data[8..8+size],get(data,0));
    if !good { exit(3); }
    var out: u8[>..] = [];
    var v: i64[>..] = [];
    var coords: i32[>..] = [];
    var path: cff::Segment[>..] = [];
    var work = outline::Work {};
    var plan = otl::Plan {};
    var planned: i64[>..] = [];         // what the plan was made for
    var buffer = otl::Buffer {};
    var at = 8+((size+3)&~3);
    while at < data.len {
        let op = get(data,at);
        let arg = get(data,at+4);
        let n = get(data,at+8);
        v.clear();
        for i in n { v.push(get(data,at+12+4*i)); }
        at += 12+4*n;
        if op == 0 {
            var settings: vary::Setting[>..] = [];
            for i in n/2 { settings.push(vary::Setting {tag:v[2*i],value:v[2*i+1]/65536.0}); }
            coords.clear();
            vary::place(face,settings,coords);
            planned.clear();
            put(out,coords.len);
            for c in coords { put(out,c); }
        } else if op == 1 {
            put(out,n);
            for c in v { put(out,sfnt::glyph(face,c)); }
        } else if op == 2 {
            put(out,n);
            for g in v { put(out,outline::advance(face,g,coords,work)); }
        } else if op == 3 {
            path.clear();
            var ends: i64[>..] = [];
            for g in v { if outline::draw(face,g,coords,work,path) { ends.push(path.len); } else { ends.push(-1); } }
            put(out,n+7*path.len);
            for e in ends { put(out,e); }
            for s in path {
                put(out,s.kind);
                for x in [s.x1,s.y1,s.x2,s.y2,s.x,s.y] { put(out,floor(x*64.0+0.5) as! i64); }
            }
        } else if op == 4 {
            let m = sfnt::line_metrics(face);
            let s = sfnt::style(face);
            put(out,9);
            for x in [m.ascent,m.descent,m.gap,s.weight,s.width,s.italic as i64,s.x_height,s.cap_height,face.units] { put(out,x); }
        } else if op == 5 {
            put(out,n/2);
            for i in n/2 { put(out,sfnt::variant(face,v[2*i],v[2*i+1])); }
        } else if op == 6 {
            var features: shaper::Feature[>..] = [];
            for i in v[2] { features.push(shaper::Feature {tag:v[3+2*i],value:v[4+2*i]}); }
            var text: u32[>..] = [];
            var clusters: i32[>..] = [];
            for c,i in v[3+2*v[2]..] { text.push(c as! u32); clusters.push(i as! i32); }
            // Runs with the same settings share a plan, as they would in a program.
            var same = planned.len == 4+2*v[2] && planned[0] == arg;
            if same { for x,i in planned[1..] { same = same && x == v[i]; } }
            if !same {
                shaper::prepare(face,coords,shaper::Options {script:arg,language:v[1],rtl:v[0] != 0},features,plan);
                planned.clear(); planned.push(arg); planned.append(v[..3+2*v[2]]);
            }
            shaper::shape(face,coords,plan,text,clusters,buffer);
            put(out,5*buffer.len);
            for g in buffer.glyphs[..buffer.len] { for x in [g.id,g.cluster,g.advance,g.x,g.y] { put(out,x); } }
        } else { exit(2); }
    }
    write_stdout(out);
}
