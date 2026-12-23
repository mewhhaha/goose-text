// Shapes a line of mixed text with the font on stdin and prints its glyphs
// from left to right: bidi runs, then shaping of each.
import std;
import os;
import text.utf;
import text.unicode;
import text.bidi;
import text.sfnt;
import text.layout;
import text.shape;

fn main() {
    var font: u8[>..] = [];
    while read_stdin(font,1<<20) {}
    let face, ok = sfnt::open(font,0);
    if !ok { print("not a font"); return; }

    var text: u32[>..] = [];
    var starts: i32[>..] = [];          // the byte each character begins at
    utf::decode8("Office: \xD8\xB3\xD9\x84\xD8\xA7\xD9\x85!",text,starts);
    var levels: u8[>..] = [];
    bidi::levels(text,bidi::AUTO,levels);

    // A run has one direction and script. Common characters join the script
    // before them, which is enough for a line like this one.
    let coords: i32[>..] = [];          // from vary::place for a variable font
    var plan = shaper::Plan {};
    var line = otl::Buffer {};
    var at: i64 = 0;
    while at < text.len {
        let rtl = levels[at]&1 != 0;
        let script = ucd::script(text[at]);
        var end = at+1;
        while end < text.len && levels[end]&1 == levels[at]&1 { end += 1; }
        shaper::prepare(face,coords,shaper::Options {script:script,rtl:rtl},[],plan);
        shaper::shape(face,coords,plan,text[at..end],starts[at..end],line);
        for g in line.glyphs[..line.len] { print("glyph ",g.id,", byte ",g.cluster,", advance ",g.advance,", offset ",g.x," ",g.y); }
        at = end;
    }
}
