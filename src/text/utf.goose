namespace utf;

// UTF-8 and UTF-16 to code points and back. Every ill-formed sequence
// becomes U+FFFD. In UTF-8 that is one per maximal subpart, as browsers do.
import std;

const REPLACEMENT: i64 = 0xFFFD;

// One character and how many bytes it takes. `at` is within the text.
fn next8(text: const u8[:], at: i64) -> i64, i64 {
    let a = text[at] as i64;
    if a < 0x80 { return a, 1; }
    if a < 0xC2 || a > 0xF4 { return REPLACEMENT, 1; }
    let more: i64 = if a < 0xE0 { 1 } else if a < 0xF0 { 2 } else { 3 };
    var cp = a & (0x3F>>more);
    // The second byte excludes overlong forms, surrogates and high planes.
    var lo: i64 = 0x80;
    var hi: i64 = 0xBF;
    if a == 0xE0 { lo = 0xA0; }
    if a == 0xED { hi = 0x9F; }
    if a == 0xF0 { lo = 0x90; }
    if a == 0xF4 { hi = 0x8F; }
    for i in more {
        if at+1+i >= text.len { return REPLACEMENT, i+1; }
        let b = text[at+1+i] as i64;
        if b < lo || b > hi { return REPLACEMENT, i+1; }
        cp = cp<<6 | b&0x3F;
        lo = 0x80; hi = 0xBF;
    }
    return cp, more+1;
}

fn next16(text: const u16[:], at: i64) -> i64, i64 {
    let a = text[at] as i64;
    if a < 0xD800 || a > 0xDFFF { return a, 1; }
    if a < 0xDC00 && at+1 < text.len {
        let b = text[at+1] as i64;
        if b >= 0xDC00 && b <= 0xDFFF { return 0x10000+((a-0xD800)<<10)+(b-0xDC00), 2; }
    }
    return REPLACEMENT, 1;
}

// Append the characters of a text and where each starts, in code units.
fn decode8(text: const u8[:], cps: u32[>..]&, starts: i32[>..]&) {
    var n = cps.len;
    var m = starts.len;
    cps.resize(n+text.len,0); starts.resize(m+text.len,0);
    var at: i64 = 0;
    while at < text.len {
        let a = text[at] as i64;
        starts[m] = at as! i32;
        m += 1; n += 1;
        if a < 0x80 { cps[n-1] = a as! u32; at += 1; continue; }
        // Most others take two or three bytes, and only some need more checks.
        if at+2 < text.len {
            let b = text[at+1] as i64;
            let c = text[at+2] as i64;
            if a >= 0xC2 && a < 0xE0 && b>>6 == 2 { cps[n-1] = ((a&31)<<6 | b&63) as! u32; at += 2; continue; }
            if a > 0xE0 && a < 0xF0 && a != 0xED && b>>6 == 2 && c>>6 == 2 { cps[n-1] = ((a&15)<<12 | (b&63)<<6 | c&63) as! u32; at += 3; continue; }
        }
        let cp, size = next8(text,at);
        cps[n-1] = cp as! u32;
        at += size;
    }
    cps.resize(n,0); starts.resize(m,0);
}
fn decode16(text: const u16[:], cps: u32[>..]&, starts: i32[>..]&) {
    var at: i64 = 0;
    while at < text.len {
        let cp, n = next16(text,at);
        cps.push(cp as! u32); starts.push(at as! i32);
        at += n;
    }
}

inline fn scalar(cp: i64) -> i64 {
    return if cp < 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) { REPLACEMENT } else { cp };
}

fn encode8(cp: i64, out: u8[>..]&) {
    let c = scalar(cp);
    if c < 0x80 { out.push(c as! u8); return; }
    if c < 0x800 { out.push((0xC0 | c>>6) as! u8); }
    else {
        if c < 0x10000 { out.push((0xE0 | c>>12) as! u8); }
        else {
            out.push((0xF0 | c>>18) as! u8);
            out.push((0x80 | c>>12&63) as! u8);
        }
        out.push((0x80 | c>>6&63) as! u8);
    }
    out.push((0x80 | c&63) as! u8);
}
fn encode16(cp: i64, out: u16[>..]&) {
    let c = scalar(cp);
    if c < 0x10000 { out.push(c as! u16); return; }
    out.push((0xD800+((c-0x10000)>>10)) as! u16);
    out.push((0xDC00+(c&0x3FF)) as! u16);
}
