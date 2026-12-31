// Times for tests/bench.py, which runs HarfBuzz over the same work. Reads from
// stdin: the size of the font, the font padded to a whole word, the same for a
// text, then the milliseconds to run for and the weight in 1/65536ths or 0.
// Words are little-endian u32.
//
// With a text, this shapes each line of it, and prints the characters, glyphs,
// a checksum of the glyphs, and the nanoseconds of the first and fastest round.
// Without one it prints the nanoseconds to look up the glyph of a character, to
// get the advance of a glyph and to get its outline, in tenths.
import std;
import os;
import text.utf;
import text.unicode;
import text.sfnt;
import text.vary;
import text.cff;
import text.outline;
import text.layout;
import text.shape;

root struct Run {
    text: u32[>..] = [],
    starts: i32[>..] = [],
    glyphs: i64 = 0,
    chars: i64 = 0,
    sum: u64 = 1469598103934665603,
}

fn get(data: const u8[:], at: i64) -> i64 {
    let s = data[at..at+4];
    return s[0] | (s[1] as i64)<<8 | (s[2] as i64)<<16 | (s[3] as i64)<<24;
}

fn mix(h: u64, v: i64) -> u64 { return (h^(v&0xFFFFFFFF) as u64)*1099511628211; }

// The script and direction of a line, by its first character that has one.
fn script_of(text: const u32[:]) -> i64 {
    for c in text {
        let s = ucd::script(c);
        if s != ucd::SC_ZYYY && s != ucd::SC_ZINH && s != ucd::SC_ZZZZ { return s; }
    }
    return ucd::SC_ZZZZ;
}

fn shape(face: const sfnt::Face&, coords: const i32[:], plan: otl::Plan&, script: i64, r: Run&, b: otl::Buffer&, sum: bool) {
    if plan.script != script || plan.chars.len == 0 {
        shaper::prepare(face,coords,shaper::Options {script:script,rtl:shaper::runs_right_to_left(script)},[],plan);
    }
    shaper::shape(face,coords,plan,r.text,r.starts,b);
    r.glyphs += b.len; r.chars += r.text.len;
    if sum { for g in b.glyphs[..b.len] { for v in [g.id,g.cluster,g.advance,g.x,g.y] { r.sum = mix(r.sum,v); } } }
}

// Each script needs a plan of its own. The texts mix Japanese ones, or Latin
// lines with those of one other script.
fn round(face: const sfnt::Face&, coords: const i32[:], text: const u8[:], r: Run&, b: otl::Buffer&, sum: bool,
         common: otl::Plan&, main: otl::Plan&, hira: otl::Plan&, kana: otl::Plan&, hani: otl::Plan&, latin: otl::Plan&) {
    r.glyphs = 0; r.chars = 0;
    var at: i64 = 0;
    while at < text.len {
        var end = at;
        while end < text.len && text[end] != '\n' { end += 1; }
        r.text.clear(); r.starts.clear();
        utf::decode8(text[at..end],r.text,r.starts);
        at = end+1;
        let s = script_of(r.text);
        if s == ucd::SC_ZZZZ { shape(face,coords,common,s,r,b,sum); }
        else if s == ucd::SC_HIRA { shape(face,coords,hira,s,r,b,sum); }
        else if s == ucd::SC_KANA { shape(face,coords,kana,s,r,b,sum); }
        else if s == ucd::SC_HANI { shape(face,coords,hani,s,r,b,sum); }
        else if s == ucd::SC_LATN { shape(face,coords,latin,s,r,b,sum); }
        else { shape(face,coords,main,s,r,b,sum); }
    }
}

fn time_shaping(data: const u8[:], text: const u8[:], limit: i64, weight: i64) {
    let begin = clock_ns();
    let face, good = sfnt::open(data,0);
    if !good { exit(3); }
    var coords: i32[>..] = [];
    if weight != 0 { vary::place(face,[vary::Setting {tag:sfnt::tag("wght"),value:weight/65536.0}],coords); }
    var common = otl::Plan {}; var main = otl::Plan {}; var hira = otl::Plan {}; var kana = otl::Plan {}; var hani = otl::Plan {};
    var latin = otl::Plan {};
    var r = Run {};
    var b = otl::Buffer {};
    round(face,coords,text,r,b,false,common,main,hira,kana,hani,latin);
    let first = clock_ns()-begin;
    round(face,coords,text,r,b,true,common,main,hira,kana,hani,latin);
    var best: i64 = 1<<62;
    var n: i64 = 0;
    let start = clock_ns();
    while n < 3 || clock_ns()-start < limit {
        let from = clock_ns();
        round(face,coords,text,r,b,false,common,main,hira,kana,hani,latin);
        best = min(best,clock_ns()-from);
        n += 1;
    }
    print(r.chars," ",r.glyphs," ",r.sum," ",first," ",best);
}

fn time_font(data: const u8[:], limit: i64, weight: i64) {
    let face, good = sfnt::open(data,0);
    if !good { exit(3); }
    var coords: i32[>..] = [];
    if weight != 0 { vary::place(face,[vary::Setting {tag:sfnt::tag("wght"),value:weight/65536.0}],coords); }
    var path: cff::Segment[>..] = [];
    var work = outline::Work {};
    var sum: i64 = 0;
    for op in 3 {
        var best: i64 = 1<<62;
        let count: i64 = if op == 0 { 0x3000 } else { min(face.glyphs,3000) };
        let start = clock_ns();
        while clock_ns()-start < limit {
            let from = clock_ns();
            if op == 0 { for c in count { sum += sfnt::glyph(face,c); } }
            if op == 1 { for g in count { sum += outline::advance(face,g,coords,work); } }
            if op == 2 { for g in count { path.clear(); outline::draw(face,g,coords,work,path); sum += path.len; } }
            best = min(best,clock_ns()-from);
        }
        print(best*10/count);
    }
    if sum == 0 { print("nothing"); }       // which also keeps the work from being left out
}

fn main() {
    var data: u8[>..] = [];
    while read_stdin(data,1<<20) {}
    let size = get(data,0);
    let next = 4+((size+3)&~3);
    let length = get(data,next);
    let tail = next+4+((length+3)&~3);
    let limit = get(data,tail)*1000000;
    let weight = get(data,tail+4);
    if length == 0 { time_font(data[4..4+size],limit,weight); }
    else { time_shaping(data[4..4+size],data[next+4..next+4+length],limit,weight); }
}
