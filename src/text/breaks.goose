namespace breaks;

// Text segmentation (UAX 29) and line breaking (UAX 14) over code points.
// Each function fills `out` with one entry per position, 0 through the
// length: whether the text may be divided before the character there.
import std;
import text.unicode;

const NONE: u8 = 0;
const MAY: u8 = 1;
const MUST: u8 = 2;     // line breaks only

fn start(n: i64, out: u8[>..]&) {
    out.clear();
    out.resize(n+1,NONE);
    if n > 0 { out[0] = MAY; out[n] = MAY; }
}

// ---- grapheme clusters

// Feed characters in order to find clusters without holding the text.
struct Cluster {
    last: i64 = -1,
    regional: bool = false,     // an unpaired regional indicator precedes
    picture: bool = false,      // a pictograph, then extenders, precede
    joined: bool = false,       // and the last of those is a joiner
    conjunct: i64 = 0,          // 1 after a consonant, 2 once linked
}

// Whether a cluster starts at this character.
fn cluster_starts(s: Cluster&, cp: i64) -> bool {
    let r = ucd::record(cp);
    let kind = ucd::grapheme_of(r);
    let last = s.last;
    let picture = ucd::flags_of(r)&ucd::PICTOGRAPHIC != 0;
    let conjunct = ucd::conjunct_of(r);
    var split = true;
    if last < 0 { split = true; }
    else if last == ucd::GB_CR { split = kind != ucd::GB_LF; }
    else if last == ucd::GB_LF || last == ucd::GB_CONTROL { split = true; }
    else if kind == ucd::GB_CR || kind == ucd::GB_LF || kind == ucd::GB_CONTROL { split = true; }
    else if kind == ucd::GB_EXTEND || kind == ucd::GB_ZWJ || kind == ucd::GB_SPACINGMARK || last == ucd::GB_PREPEND { split = false; }
    else if last == ucd::GB_L { split = kind != ucd::GB_L && kind != ucd::GB_V && kind != ucd::GB_LV && kind != ucd::GB_LVT; }
    else if last == ucd::GB_LV || last == ucd::GB_V { split = kind != ucd::GB_V && kind != ucd::GB_T; }
    else if last == ucd::GB_LVT || last == ucd::GB_T { split = kind != ucd::GB_T; }
    else if kind == ucd::GB_REGIONAL_INDICATOR { split = !s.regional; }
    if split && s.conjunct == 2 && conjunct == ucd::CB_CONSONANT { split = false; }
    if split && picture && s.joined { split = false; }

    s.regional = kind == ucd::GB_REGIONAL_INDICATOR && !(last == kind && s.regional);
    s.joined = s.picture && kind == ucd::GB_ZWJ;
    s.picture = picture || (s.picture && kind == ucd::GB_EXTEND);
    if conjunct == ucd::CB_CONSONANT { s.conjunct = 1; }
    else if conjunct == ucd::CB_LINKER { if s.conjunct == 1 { s.conjunct = 2; } }
    else if conjunct != ucd::CB_EXTEND { s.conjunct = 0; }
    s.last = kind;
    return split;
}

fn graphemes(text: const u32[:], out: u8[>..]&) {
    start(text.len,out);
    var s = Cluster {};
    for cp,i in text { if cluster_starts(s,cp) { out[i] = MAY; } }
}

// ---- words

inline fn is_letter(k: i64) -> bool { return k == ucd::WB_ALETTER || k == ucd::WB_HEBREW_LETTER; }
inline fn is_ignored(k: i64) -> bool { return k >= ucd::WB_EXTEND && k <= ucd::WB_FORMAT; }
inline fn word_class(cp: i64) -> i64 { return ucd::word_of(ucd::record(cp)); }

fn words(text: const u32[:], out: u8[>..]&) {
    start(text.len,out);
    var raw: i64 = -1;          // the class just before
    var a: i64 = -1;            // the last that counts, and the one before
    var b: i64 = -1;
    var regional = false;
    for cp,i in text {
        let k = word_class(cp);
        let newline = k >= ucd::WB_CR && k <= ucd::WB_NEWLINE;
        if raw < 0 || newline || (raw >= ucd::WB_CR && raw <= ucd::WB_NEWLINE) {
            out[i] = if raw == ucd::WB_CR && k == ucd::WB_LF { NONE } else { MAY };
            raw = k; a = k; b = -1; regional = k == ucd::WB_REGIONAL_INDICATOR;
            continue;
        }
        if is_ignored(k) { raw = k; continue; }
        var split = true;
        if raw == ucd::WB_ZWJ && ucd::has(cp,ucd::PICTOGRAPHIC) { split = false; }
        else if raw == ucd::WB_WSEGSPACE && k == raw { split = false; }
        else if is_letter(a) && is_letter(k) { split = false; }
        else if is_letter(a) && (k == ucd::WB_MIDLETTER || k == ucd::WB_MIDNUMLET || k == ucd::WB_SINGLE_QUOTE) {
            split = !is_letter(word_after(text,i)) && !(a == ucd::WB_HEBREW_LETTER && k == ucd::WB_SINGLE_QUOTE);
        }
        else if is_letter(k) && is_letter(b) && (a == ucd::WB_MIDLETTER || a == ucd::WB_MIDNUMLET || a == ucd::WB_SINGLE_QUOTE) { split = false; }
        else if a == ucd::WB_HEBREW_LETTER && k == ucd::WB_DOUBLE_QUOTE { split = word_after(text,i) != ucd::WB_HEBREW_LETTER; }
        else if a == ucd::WB_DOUBLE_QUOTE && k == ucd::WB_HEBREW_LETTER && b == k { split = false; }
        else if (a == ucd::WB_NUMERIC || is_letter(a)) && k == ucd::WB_NUMERIC { split = false; }
        else if a == ucd::WB_NUMERIC && is_letter(k) { split = false; }
        else if k == ucd::WB_NUMERIC && b == k && (a == ucd::WB_MIDNUM || a == ucd::WB_MIDNUMLET || a == ucd::WB_SINGLE_QUOTE) { split = false; }
        else if a == ucd::WB_NUMERIC && (k == ucd::WB_MIDNUM || k == ucd::WB_MIDNUMLET || k == ucd::WB_SINGLE_QUOTE) { split = word_after(text,i) != a; }
        else if a == ucd::WB_KATAKANA && k == a { split = false; }
        else if k == ucd::WB_EXTENDNUMLET { split = !(is_letter(a) || a == ucd::WB_NUMERIC || a == ucd::WB_KATAKANA || a == k); }
        else if a == ucd::WB_EXTENDNUMLET { split = !(is_letter(k) || k == ucd::WB_NUMERIC || k == ucd::WB_KATAKANA); }
        else if k == ucd::WB_REGIONAL_INDICATOR && a == k { split = !regional; }
        if split { out[i] = MAY; }
        regional = k == ucd::WB_REGIONAL_INDICATOR && !(a == k && regional);
        b = a; a = k; raw = k;
    }
}

fn word_after(text: const u32[:], i: i64) -> i64 {
    for cp in text[i+1..] {
        let k = word_class(cp);
        if !is_ignored(k) { return k; }
    }
    return -1;
}

// ---- sentences

fn sentences(text: const u32[:], out: u8[>..]&) {
    start(text.len,out);
    var raw: i64 = -1;
    var a: i64 = -1;
    var b: i64 = -1;
    var stop: i64 = 0;          // ATERM or STERM while it can still end one
    var phase: i64 = 0;         // 1 after the stop, 2 closers, 3 spaces, 4 a separator
    for cp,i in text {
        let k = ucd::sentence_of(ucd::record(cp));
        if raw < 0 { raw = k; a = k; phase = if is_stop(k) { 1 } else { 0 }; stop = k; continue; }
        if raw == ucd::SB_SEP || raw == ucd::SB_LF || (raw == ucd::SB_CR && k != ucd::SB_LF) {
            out[i] = MAY;
            raw = k; a = k; b = -1; stop = k; phase = if is_stop(k) { 1 } else { 0 };
            continue;
        }
        if raw == ucd::SB_CR { raw = k; a = k; continue; }
        if k == ucd::SB_EXTEND || k == ucd::SB_FORMAT { raw = k; continue; }
        var split = false;
        if phase > 0 {
            let line = k == ucd::SB_SEP || k == ucd::SB_CR || k == ucd::SB_LF;
            if phase == 1 && stop == ucd::SB_ATERM && k == ucd::SB_NUMERIC { split = false; }
            else if phase == 1 && stop == ucd::SB_ATERM && k == ucd::SB_UPPER && (b == ucd::SB_UPPER || b == ucd::SB_LOWER) { split = false; }
            else if line || k == ucd::SB_SP || (k == ucd::SB_CLOSE && phase <= 2) { split = false; }
            else if is_stop(k) || k == ucd::SB_SCONTINUE { split = false; }
            else if stop == ucd::SB_ATERM && lower_ahead(text,i) { split = false; }
            else { split = true; }
        }
        if split { out[i] = MAY; }
        if is_stop(k) { phase = 1; stop = k; }
        else if phase > 0 && phase <= 2 && k == ucd::SB_CLOSE { phase = 2; }
        else if phase > 0 && k == ucd::SB_SP { phase = 3; }
        else { phase = 0; }
        b = a; a = k; raw = k;
    }
}

inline fn is_stop(k: i64) -> bool { return k == ucd::SB_ATERM || k == ucd::SB_STERM; }

fn lower_ahead(text: const u32[:], i: i64) -> bool {
    for cp in text[i..] {
        let k = ucd::sentence_of(ucd::record(cp));
        if k == ucd::SB_LOWER { return true; }
        if k == ucd::SB_OLETTER || k == ucd::SB_UPPER || is_stop(k) || (k >= ucd::SB_CR && k <= ucd::SB_SEP) { return false; }
    }
    return false;
}

// ---- lines

// Flags beside a line break class, for the rules that look past the class.
const WIDE: i64 = 256;          // East Asian width F, W or H
const INITIAL: i64 = 512;       // opening quotation mark
const FINAL: i64 = 1024;
const CIRCLE: i64 = 2048;       // U+25CC
const RESERVED: i64 = 4096;     // unassigned pictograph
const JOINER: i64 = 8192;       // ends in a zero width joiner

fn line_class(cp: i64) -> i64 {
    let r = ucd::record(cp);
    var k = ucd::line_of(r);
    let gc = ucd::category_of(r);
    if k == ucd::LB_AI || k == ucd::LB_SG || k == ucd::LB_XX { k = ucd::LB_AL; }
    else if k == ucd::LB_CJ { k = ucd::LB_NS; }
    else if k == ucd::LB_SA { k = if gc == ucd::GC_MN || gc == ucd::GC_MC { ucd::LB_CM } else { ucd::LB_AL }; }
    let ea = ucd::width_of(r);
    if ea == ucd::EA_F || ea == ucd::EA_W || ea == ucd::EA_H { k |= WIDE; }
    if k&255 == ucd::LB_QU {
        if gc == ucd::GC_PI { k |= INITIAL; }
        if gc == ucd::GC_PF { k |= FINAL; }
    }
    if cp == 0x25CC { k |= CIRCLE; }
    if gc == ucd::GC_CN && ucd::flags_of(r)&ucd::PICTOGRAPHIC != 0 { k |= RESERVED; }
    return k;
}

inline fn is_newline(k: i64) -> bool { return k == ucd::LB_BK || k == ucd::LB_CR || k == ucd::LB_LF || k == ucd::LB_NL; }
inline fn is_alpha(k: i64) -> bool { return k == ucd::LB_AL || k == ucd::LB_HL; }
inline fn is_hyphen(k: i64) -> bool { return k == ucd::LB_HY || k == ucd::LB_HH; }
inline fn is_hangul(k: i64) -> bool { return k == ucd::LB_JL || k == ucd::LB_JV || k == ucd::LB_JT || k == ucd::LB_H2 || k == ucd::LB_H3; }
inline fn is_aksara(u: i64) -> bool { return u&CIRCLE != 0 || u&255 == ucd::LB_AK || u&255 == ucd::LB_AS; }

// Characters with their marks, as rules LB9 and LB10 combine them.
struct LineUnit { kind: i32, at: i32 }

// Where lines may break. Classes that depend on the language keep their
// defaults: strict kana, and no dictionary for Thai, Lao, Khmer or Burmese.
fn lines(text: const u32[:], out: u8[>..]&) {
    start(text.len,out);
    if text.len == 0 { return; }
    out[0] = NONE;
    out[text.len] = MUST;
    var units: LineUnit[>..] = [];
    for cp,i in text {
        var k = line_class(cp);
        let c = k&255;
        if c == ucd::LB_CM || c == ucd::LB_ZWJ {
            if units.len > 0 {
                let last .= units[units.len-1];
                let base = (last.kind as i64)&255;
                if !is_newline(base) && base != ucd::LB_SP && base != ucd::LB_ZW {
                    last.kind = (last.kind&~JOINER | (if c == ucd::LB_ZWJ { JOINER } else { 0 })) as! i32;
                    continue;
                }
            }
            k = ucd::LB_AL | (if c == ucd::LB_ZWJ { JOINER } else { 0 });
        }
        units.push(LineUnit {kind:k as! i32,at:i as! i32});
    }
    var solid: i64 = -1;        // the last unit that is not a space
    var number: i64 = 0;        // 1 in NU (SY|IS)*, 2 after its closer
    var regional = false;
    for u,i in units {
        let a = if i > 0 { units[i-1].kind as i64 } else { -1 };
        if i > 0 {
            let s = if solid >= 0 { units[solid].kind as i64 } else { -1 };
            out[u.at] = line_rule(units,i,a,s,solid,number,regional);
        }
        let k = (u.kind as i64)&255;
        if k == ucd::LB_NU { number = 1; }
        else if number == 1 && (k == ucd::LB_CL || k == ucd::LB_CP) { number = 2; }
        else if number != 1 || (k != ucd::LB_SY && k != ucd::LB_IS) { number = 0; }
        regional = k == ucd::LB_RI && !(a >= 0 && a&255 == k && regional);
        if k != ucd::LB_SP { solid = i; }
    }
}

fn line_rule(units: const LineUnit[:], i: i64, a: i64, s: i64, solid: i64, number: i64, regional: bool) -> u8 {
    let b = units[i].kind as i64;
    let l = a&255; let r = b&255; let t = if s < 0 { -1 } else { s&255 };
    let before = if i > 1 { units[i-2].kind as i64 } else { -1 };
    let after = if i+1 < units.len { units[i+1].kind as i64 } else { -1 };
    if is_newline(l) { return if l == ucd::LB_CR && r == ucd::LB_LF { NONE } else { MUST }; }           // 4, 5
    if is_newline(r) || r == ucd::LB_SP || r == ucd::LB_ZW { return NONE; }                             // 6, 7
    if t == ucd::LB_ZW { return MAY; }                                                                 // 8
    if a&JOINER != 0 { return NONE; }                                                                  // 8a
    if r == ucd::LB_WJ || l == ucd::LB_WJ || l == ucd::LB_GL { return NONE; }                           // 11, 12
    if r == ucd::LB_GL && l != ucd::LB_SP && l != ucd::LB_BA && !is_hyphen(l) { return NONE; }          // 12a
    if r == ucd::LB_CL || r == ucd::LB_CP || r == ucd::LB_EX || r == ucd::LB_SY { return NONE; }        // 13
    if t == ucd::LB_OP { return NONE; }                                                                // 14
    if s >= 0 && s&INITIAL != 0 {                                                                      // 15a
        let p = if solid > 0 { (units[solid-1].kind as i64)&255 } else { ucd::LB_BK };
        if is_newline(p) || p == ucd::LB_OP || p == ucd::LB_QU || p == ucd::LB_GL || p == ucd::LB_SP || p == ucd::LB_ZW { return NONE; }
    }
    if b&FINAL != 0 {                                                                                  // 15b
        let n = if after < 0 { ucd::LB_BK } else { after&255 };
        if is_newline(n) || n == ucd::LB_SP || n == ucd::LB_GL || n == ucd::LB_WJ || n == ucd::LB_CL || n == ucd::LB_QU ||
           n == ucd::LB_CP || n == ucd::LB_EX || n == ucd::LB_IS || n == ucd::LB_SY || n == ucd::LB_ZW { return NONE; }
    }
    if l == ucd::LB_SP && r == ucd::LB_IS && after >= 0 && after&255 == ucd::LB_NU { return MAY; }      // 15c
    if r == ucd::LB_IS { return NONE; }                                                                // 15d
    if (t == ucd::LB_CL || t == ucd::LB_CP) && r == ucd::LB_NS { return NONE; }                         // 16
    if t == ucd::LB_B2 && r == ucd::LB_B2 { return NONE; }                                             // 17
    if l == ucd::LB_SP { return MAY; }                                                                 // 18
    if r == ucd::LB_QU && (b&INITIAL == 0 || a&WIDE == 0 || after < 0 || after&WIDE == 0) { return NONE; }   // 19, 19a
    if l == ucd::LB_QU && (a&FINAL == 0 || b&WIDE == 0 || before < 0 || before&WIDE == 0) { return NONE; }
    if l == ucd::LB_CB || r == ucd::LB_CB { return MAY; }                                              // 20
    if is_hyphen(l) && is_alpha(r) {                                                                   // 20a
        let p = if before < 0 { ucd::LB_BK } else { before&255 };
        if is_newline(p) || p == ucd::LB_SP || p == ucd::LB_ZW || p == ucd::LB_CB || p == ucd::LB_GL { return NONE; }
    }
    if r == ucd::LB_BA || is_hyphen(r) || r == ucd::LB_NS || l == ucd::LB_BB { return NONE; }           // 21
    if is_hyphen(l) && before >= 0 && before&255 == ucd::LB_HL && r != ucd::LB_HL { return NONE; }     // 21a
    if l == ucd::LB_SY && r == ucd::LB_HL { return NONE; }                                             // 21b
    if r == ucd::LB_IN { return NONE; }                                                                // 22
    if (is_alpha(l) && r == ucd::LB_NU) || (l == ucd::LB_NU && is_alpha(r)) { return NONE; }           // 23
    let picture_l = l == ucd::LB_ID || l == ucd::LB_EB || l == ucd::LB_EM;
    let picture_r = r == ucd::LB_ID || r == ucd::LB_EB || r == ucd::LB_EM;
    if (l == ucd::LB_PR && picture_r) || (picture_l && r == ucd::LB_PO) { return NONE; }               // 23a
    let affix_l = l == ucd::LB_PR || l == ucd::LB_PO;
    let affix_r = r == ucd::LB_PR || r == ucd::LB_PO;
    if (affix_l && is_alpha(r)) || (is_alpha(l) && affix_r) { return NONE; }                           // 24
    if number > 0 && affix_r { return NONE; }                                                         // 25
    if r == ucd::LB_NU && (number == 1 || affix_l || l == ucd::LB_HY || l == ucd::LB_IS) { return NONE; }
    if affix_l && r == ucd::LB_OP && after >= 0 {
        if after&255 == ucd::LB_NU { return NONE; }
        if after&255 == ucd::LB_IS && i+2 < units.len && (units[i+2].kind as i64)&255 == ucd::LB_NU { return NONE; }
    }
    if l == ucd::LB_JL && (r == ucd::LB_JL || r == ucd::LB_JV || r == ucd::LB_H2 || r == ucd::LB_H3) { return NONE; }  // 26
    if (l == ucd::LB_JV || l == ucd::LB_H2) && (r == ucd::LB_JV || r == ucd::LB_JT) { return NONE; }
    if (l == ucd::LB_JT || l == ucd::LB_H3) && r == ucd::LB_JT { return NONE; }
    if (is_hangul(l) && r == ucd::LB_PO) || (l == ucd::LB_PR && is_hangul(r)) { return NONE; }         // 27
    if is_alpha(l) && is_alpha(r) { return NONE; }                                                    // 28
    if l == ucd::LB_AP && is_aksara(b) { return NONE; }                                                // 28a
    if is_aksara(a) && (r == ucd::LB_VF || r == ucd::LB_VI) { return NONE; }
    let consonant = r == ucd::LB_AK || b&CIRCLE != 0;
    if l == ucd::LB_VI && before >= 0 && is_aksara(before) && consonant { return NONE; }
    if is_aksara(a) && is_aksara(b) && after >= 0 && after&255 == ucd::LB_VF { return NONE; }
    if l == ucd::LB_IS && is_alpha(r) { return NONE; }                                                // 29
    if (is_alpha(l) || l == ucd::LB_NU) && r == ucd::LB_OP && b&WIDE == 0 { return NONE; }              // 30
    if l == ucd::LB_CP && a&WIDE == 0 && (is_alpha(r) || r == ucd::LB_NU) { return NONE; }
    if l == ucd::LB_RI && r == l && regional { return NONE; }                                         // 30a
    if r == ucd::LB_EM && (l == ucd::LB_EB || a&RESERVED != 0) { return NONE; }                         // 30b
    return MAY;
}
