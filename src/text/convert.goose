namespace convert;

// Normalization (UAX 15) and full case conversion of code point strings.
import std;
import text.unicode;

const NFD: i64 = 0;
const NFC: i64 = 1;
const NFKD: i64 = 2;
const NFKC: i64 = 3;

const S_BASE: i64 = 0xAC00;
const L_BASE: i64 = 0x1100;
const V_BASE: i64 = 0x1161;
const T_BASE: i64 = 0x11A7;

inline fn is_syllable(cp: i64) -> bool { return cp >= S_BASE && cp < S_BASE+11172; }

// One canonical step: the first part, and the second or 0. A character
// that does not decompose gives itself.
fn split(cp: i64) -> i64, i64 {
    if is_syllable(cp) {
        let s = cp-S_BASE;
        if s%28 != 0 { return cp-s%28, T_BASE+s%28; }
        return L_BASE+s/588, V_BASE+s%588/28;
    }
    if ucd::has(cp,ucd::HAS_CANONICAL) {
        let p = ucd::row(ucd::AT_CANONICAL,ucd::CANONICAL_COUNT,3,cp);
        if p >= 0 { return ucd::word(p+4), ucd::word(p+8); }
    }
    return cp, 0;
}

// The primary composite of a pair, or -1.
fn join(a: i64, b: i64) -> i64 {
    if a >= L_BASE && a < L_BASE+19 {
        if b >= V_BASE && b < V_BASE+21 { return S_BASE+588*(a-L_BASE)+28*(b-V_BASE); }
        return -1;
    }
    if b > T_BASE && b < T_BASE+28 { return if is_syllable(a) && (a-S_BASE)%28 == 0 { a+b-T_BASE } else { -1 }; }
    if !ucd::has(b,ucd::COMPOSES) { return -1; }
    var lo: i64 = 0;
    var hi = ucd::COMPOSE_COUNT;
    let key = a<<32 | b;
    while lo < hi {
        let mid = (lo+hi)>>1;
        let p = ucd::AT_COMPOSE+12*mid;
        let k = ucd::word(p)<<32 | ucd::word(p+4);
        if k == key { return ucd::word(p+8); }
        if k < key { lo = mid+1; } else { hi = mid; }
    }
    return -1;
}

fn decompose(cp: i64, compatible: bool, out: u32[>..]&) {
    if cp < 0xA0 { out.push(cp as! u32); return; }
    if compatible && ucd::has(cp,ucd::HAS_COMPATIBLE) {
        let p = ucd::row(ucd::AT_COMPATIBLE,ucd::COMPATIBLE_COUNT,2,cp);
        if p >= 0 { ucd::pooled(ucd::word(p+4),out); return; }
    }
    // Only the first part decomposes further. No chain is longer than 4.
    var tail: u32[4] = [0;4];
    var n: i64 = 0;
    var c = cp;
    while n < 4 {
        let a,b = split(c);
        if a == c { break; }
        c = a;
        if b != 0 { tail[n] = b as! u32; n += 1; }
    }
    out.push(c as! u32);
    while n > 0 { n -= 1; out.push(tail[n]); }
}

// Canonical ordering of the marks in out[from..], stably by class.
fn order(out: u32[:]) {
    var start: i64 = 0;
    var i: i64 = 0;
    var last: i64 = 0;
    var sorted = true;
    while i <= out.len {
        let ccc = if i < out.len { ucd::combining(out[i]) } else { 0 };
        if ccc != 0 {
            if ccc < last { sorted = false; }
            last = ccc; i += 1;
            continue;
        }
        if !sorted { order_marks(out[start..i]); }
        i += 1; start = i; last = 0; sorted = true;
    }
}

fn order_marks(marks: u32[:]) {
    if marks.len <= 24 {
        for i in 1..marks.len {
            let cp = marks[i];
            let ccc = ucd::combining(cp);
            var j = i;
            while j > 0 && ucd::combining(marks[j-1]) > ccc { marks[j] = marks[j-1]; j -= 1; }
            marks[j] = cp;
        }
        return;
    }
    // A counting sort keeps a hostile run of marks linear.
    var at: i64[257] = [0;257];
    var from: u32[>..] = [];
    from.append(marks);
    for cp in from { at[ucd::combining(cp)+1] += 1; }
    for i in 256 { at[i+1] += at[i]; }
    for cp in from {
        let ccc = ucd::combining(cp);
        marks[at[ccc]] = cp;
        at[ccc] += 1;
    }
}

// Appends the normalized text.
fn normalize(text: const u32[:], form: i64, out: u32[>..]&) {
    let from = out.len;
    for cp in text { decompose(cp,form >= NFKD,out); }
    order(out[from..]);
    if form == NFD || form == NFKD { return; }
    var starter: i64 = -1;
    var last: i64 = 0;          // class of the last mark kept after the starter
    var n = from;
    for i in from..out.len {
        let cp = out[i] as i64;
        let ccc = ucd::combining(cp);
        if starter >= 0 && (last < ccc || (last == 0 && n == starter+1)) {
            let whole = join(out[starter],cp);
            if whole >= 0 { out[starter] = whole as! u32; continue; }
        }
        if ccc == 0 { starter = n; }
        last = ccc;
        out[n] = cp as! u32;
        n += 1;
    }
    out.resize(n,0);
}

// Appends the text in another case, with the Final_Sigma rule. Turkic,
// Lithuanian and title-casing word boundaries are left to the caller.
fn to_case(text: const u32[:], kind: i64, out: u32[>..]&) {
    var cased = false;      // a cased letter precedes, past ignorable ones
    var next: i64 = -1;     // where the last scan for a following one ended
    var follows = false;
    for cp,i in text {
        if cp < 0x80 && kind != ucd::TITLE {
            let up = cp >= 'A' && cp <= 'Z';
            let low = cp >= 'a' && cp <= 'z';
            if kind == ucd::UPPER { out.push(if low { cp-32 } else { cp }); }
            else { out.push(if up { cp+32 } else { cp }); }
            if up || low { cased = true; }
            else if !ucd::has(cp,ucd::CASE_IGNORABLE) { cased = false; }
            continue;
        }
        if cp == 0x3A3 && kind == ucd::LOWER {
            if next <= i {
                next = i+1;
                while next < text.len && ucd::has(text[next],ucd::CASE_IGNORABLE) { next += 1; }
                follows = next < text.len && ucd::has(text[next],ucd::CASED);
            }
            out.push(if cased && !follows { 0x3C2 } else { 0x3C3 });
        } else { ucd::map_case(cp,kind,out); }
        let flags = ucd::flags_of(ucd::record(cp));
        if flags & ucd::CASE_IGNORABLE == 0 { cased = flags & ucd::CASED != 0; }
    }
}
