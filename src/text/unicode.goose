namespace ucd;

// Character properties. Each lookup is two table reads and a field read.
// Values outside 0..10FFFF have the properties of U+FFFF, a noncharacter.
import std;
import text.unicode_tables;

inline fn half(at: i64) -> i64 { return DATA[at] | (DATA[at+1] as i64) << 8; }
inline fn word(at: i64) -> i64 {
    let s = DATA[at..at+4];
    return s[0] | (s[1] as i64) << 8 | (s[2] as i64) << 16 | (s[3] as i64) << 24;
}

// The property record of a character. Fetch it once to read several fields.
fn record(cp: i64) -> i64 {
    let c = if cp < 0 || cp > 0x10FFFF { 0xFFFF } else { cp };
    let page = half(AT_INDEX+2*(c>>7));
    return AT_RECORDS+16*half(AT_BLOCKS+2*(page<<7 | c&127));
}

inline fn category_of(r: i64) -> i64 { return DATA[r]; }
inline fn script_of(r: i64) -> i64 { return DATA[r+1]; }
inline fn combining_of(r: i64) -> i64 { return DATA[r+2]; }
inline fn bidi_of(r: i64) -> i64 { return DATA[r+3]; }
inline fn grapheme_of(r: i64) -> i64 { return DATA[r+4]; }
inline fn word_of(r: i64) -> i64 { return DATA[r+5]; }
inline fn sentence_of(r: i64) -> i64 { return DATA[r+6]; }
inline fn line_of(r: i64) -> i64 { return DATA[r+7]; }
inline fn width_of(r: i64) -> i64 { return DATA[r+8] & 15; }
inline fn joining_of(r: i64) -> i64 { return DATA[r+8] >> 4; }
inline fn vertical_of(r: i64) -> i64 { return DATA[r+9] & 15; }
inline fn conjunct_of(r: i64) -> i64 { return DATA[r+9] >> 4; }
inline fn flags_of(r: i64) -> i64 { return half(r+12); }

fn category(cp: i64) -> i64 { return category_of(record(cp)); }
fn script(cp: i64) -> i64 { return script_of(record(cp)); }
fn combining(cp: i64) -> i64 { return combining_of(record(cp)); }
fn bidi(cp: i64) -> i64 { return bidi_of(record(cp)); }
fn width(cp: i64) -> i64 { return width_of(record(cp)); }
fn joining(cp: i64) -> i64 { return joining_of(record(cp)); }
fn vertical(cp: i64) -> i64 { return vertical_of(record(cp)); }
fn has(cp: i64, flag: i64) -> bool { return flags_of(record(cp)) & flag != 0; }
fn is_mark(cp: i64) -> bool { let c = category(cp); return c >= GC_MN && c <= GC_ME; }

// The four-letter ISO 15924 code of a script.
fn script_tag(id: i64) -> const u8[:] {
    let i = if id < 0 || id >= SCRIPT_COUNT { 0 } else { id };
    return DATA[AT_TAGS+4*i..AT_TAGS+4*i+4];
}

// Whether text in a script uses a character, by Script_Extensions.
fn in_script(cp: i64, id: i64) -> bool {
    let r = record(cp);
    if flags_of(r) & HAS_EXTENSIONS == 0 { return script_of(r) == id; }
    let at = AT_EXTENSIONS+32*(DATA[r+10] as i64);
    for s in DATA[at+1..at+1+DATA[at]] { if s == id { return true; } }
    return false;
}

// Position of the row whose first word is key, among rows of `stride` words.
fn row(at: i64, count: i64, stride: i64, key: i64) -> i64 {
    var lo: i64 = 0;
    var hi = count;
    while lo < hi {
        let mid = (lo+hi)>>1;
        let p = at+4*stride*mid;
        let k = word(p);
        if k == key { return p; }
        if k < key { lo = mid+1; } else { hi = mid; }
    }
    return -1;
}

// The character that mirrors this one in right-to-left text, or itself.
fn mirror(cp: i64) -> i64 {
    if !has(cp,MIRRORED) { return cp; }
    let p = row(AT_MIRROR,MIRROR_COUNT,2,cp);
    return if p < 0 { cp } else { word(p+4) };
}

const LOWER: i64 = 0;
const UPPER: i64 = 1;
const TITLE: i64 = 2;
const FOLD: i64 = 3;

// Appends the full mapping of one character, without language or context
// rules. See text.convert for whole strings.
fn map_case(cp: i64, kind: i64, out: u32[>..]&) {
    if has(cp,HAS_CASE) {
        let p = row(AT_CASE,CASE_COUNT,5,cp);
        if p >= 0 { pooled(word(p+4+4*kind),out); return; }
    }
    out.push(cp as! u32);
}

fn pooled(span: i64, out: u32[>..]&) {
    let at = AT_POOL+4*(span>>8);
    for i in span&255 { out.push(word(at+4*i) as! u32); }
}
