// Runs length-prefixed requests from stdin for tests/test_unicode.py. Words
// are little-endian u32: operation, argument, count, then the values.
import std;
import os;
import text.unicode;
import text.utf;
import text.convert;
import text.breaks;
import text.bidi;

fn get(data: const u8[:], at: i64) -> u32 {
    let s = data[at..at+4];
    return s[0] | (s[1] as u32)<<8 | (s[2] as u32)<<16 | (s[3] as u32)<<24;
}
fn put(out: u8[>..]&, v: i64) { for i in 4 { out.push((v>>(8*i)) as! u8); } }

fn main() {
    var data: u8[>..] = [];
    while read_stdin(data,1<<20) {}
    var out: u8[>..] = [];
    var text: u32[>..] = [];
    var cps: u32[>..] = [];
    var marks: u8[>..] = [];
    var kinds: u8[>..] = [];
    var starts: i32[>..] = [];
    var units: u16[>..] = [];
    var bytes: u8[>..] = [];
    var at: i64 = 0;
    while at < data.len {
        let op = get(data,at) as i64;
        let arg = get(data,at+4) as! i32;
        let n = get(data,at+8) as i64;
        text.clear(); cps.clear(); marks.clear(); starts.clear(); kinds.clear(); units.clear(); bytes.clear();
        for i in n { text.push(get(data,at+12+4*i)); }
        at += 12+4*n;
        if op < 4 {
            if op == 0 { breaks::graphemes(text,marks); }
            if op == 1 { breaks::words(text,marks); }
            if op == 2 { breaks::sentences(text,marks); }
            if op == 3 { breaks::lines(text,marks); }
            put(out,marks.len);
            for m in marks { put(out,m); }
        } else if op == 4 || op == 5 {
            // Bidi over characters, or over classes given as values.
            var level: i64 = 0;
            if op == 4 { level = bidi::levels(text,arg,marks); }
            else {
                for c in text { kinds.push(c as! u8); }
                level = bidi::resolve(text,kinds,arg,marks);
            }
            bidi::visual_order(marks,starts);
            put(out,1+2*marks.len);
            put(out,level);
            for m in marks { put(out,m); }
            for s in starts { put(out,s); }
        } else if op == 6 || op == 7 {
            if op == 6 { convert::normalize(text,arg,cps); } else { convert::to_case(text,arg,cps); }
            put(out,cps.len);
            for c in cps { put(out,c); }
        } else if op == 8 || op == 9 {
            // Decode code units, then encode the result again.
            if op == 8 {
                for c in text { bytes.push(c as! u8); }
                utf::decode8(bytes,cps,starts);
            } else {
                for c in text { units.push(c as! u16); }
                utf::decode16(units,cps,starts);
            }
            bytes.clear(); units.clear();
            for c in cps { if op == 8 { utf::encode8(c,bytes); } else { utf::encode16(c,units); } }
            put(out,2*cps.len+bytes.len+units.len);
            for c in cps { put(out,c); }
            for s in starts { put(out,s); }
            for b in bytes { put(out,b); }
            for u in units { put(out,u); }
        } else if op == 10 {
            // Every property of each character.
            put(out,14*n);
            for c in text {
                let r = ucd::record(c);
                for v in [ucd::category_of(r),ucd::script_of(r),ucd::combining_of(r),ucd::bidi_of(r),ucd::grapheme_of(r),
                          ucd::word_of(r),ucd::sentence_of(r),ucd::line_of(r),ucd::width_of(r),ucd::joining_of(r),
                          ucd::vertical_of(r),ucd::conjunct_of(r),ucd::flags_of(r),ucd::mirror(c)] { put(out,v); }
            }
        } else { exit(2); }
    }
    write_stdout(out);
}
