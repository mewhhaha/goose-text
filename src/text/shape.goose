namespace shaper;

// Text shaping: characters of one script, direction and font to placed
// glyphs. Results match HarfBuzz for the scripts listed in SPEC.md.
//
//   var plan = shaper::Plan {};
//   shaper::prepare(face,coords,options,features,plan);     // once per font and script
//   shaper::shape(face,coords,plan,text,clusters,buffer);   // for each run
import std;
import math;
import text.sfnt;
import text.vary;
import text.cff;
import text.outline;
import text.layout;
import text.unicode;
import text.convert;

struct Options {
    script: i64,                // ucd::SC_*
    language: i64 = 0,          // an OpenType language tag such as sfnt::tag("TRK ")
    rtl: bool = false,
}

struct Feature { tag: i64, value: i64 }

// Bits of a glyph's mask. Most features apply to every glyph.
const ALL: i64 = 1;
const ISOL: i64 = 2;
const FINA: i64 = 4;
const FIN2: i64 = 8;
const FIN3: i64 = 16;
const MEDI: i64 = 32;
const MED2: i64 = 64;
const INIT: i64 = 128;
const FRAC: i64 = 256;
const NUMR: i64 = 512;
const DNOM: i64 = 1024;
const RTLM: i64 = 2048;
const LJMO: i64 = 4096;
const VJMO: i64 = 8192;
const TJMO: i64 = 16384;

const DEFAULT: i64 = 0;
const ARABIC: i64 = 1;
const HEBREW: i64 = 2;
const HANGUL: i64 = 3;
const THAI: i64 = 4;

struct Step { lookup: i32, stage: i32, mask: i32, value: i32, zwnj: bool, zwj: bool, filter: i32 = 0, filters: i32 = 0 }

root struct Plan {
    options: Options = Options {script:ucd::SC_ZZZZ},
    kind: i64 = DEFAULT,
    substitutions: Step[>..] = [],
    positions: Step[>..] = [],
    filters: otl::Filter[>..] = [],
    // Recent answers of the font: the key above bit 32, the value below.
    glyphs: i64[256] = [-1;256],
    advances: i64[512] = [-1;512],
    found: i64 = 0,             // masks of the features the font has
    has_mark: bool = false,     // GPOS places marks
    use_gpos: bool = false,
    use_kern: bool = false,
    machine: bool = false,
}

// ---- scripts

fn runs_right_to_left(script: i64) -> bool {
    let tag = ucd::script_tag(script);
    for t in ["Adlm","Arab","Armi","Avst","Chrs","Cprt","Elym","Gara","Hatr","Hebr","Khar","Lydi","Mand","Mani","Mend",
              "Merc","Mero","Narb","Nbat","Nkoo","Orkh","Ougr","Palm","Phli","Phlp","Phnx","Prti","Rohg","Samr","Sarb",
              "Sidt","Sogd","Sogo","Syrc","Thaa","Yezi"] { if t == tag { return true; } }
    return false;
}

// Whether shaping is complete for a script. The others need syllable
// reordering that this version does not have, so their glyphs are the right
// ones for simple text only.
fn is_complete(script: i64) -> bool {
    let tag = ucd::script_tag(script);
    for t in ["Beng","Deva","Gujr","Guru","Knda","Mlym","Orya","Taml","Telu","Khmr","Mymr","Tibt","Sinh","Buhd","Hano",
              "Tglg","Tagb","Limb","Tale","Bugi","Khar","Sylo","Tfng","Bali","Cham","Kali","Lepc","Rjng","Saur","Sund",
              "Egyp","Java","Kthi","Mtei","Lana","Tavt","Batk","Brah","Cakm","Plrd","Shrd","Takr","Dupl","Gran","Khoj",
              "Sind","Mahj","Modi","Hmng","Sidd","Tirh","Ahom","Mult","Bhks","Marc","Newa","Gonm","Soyo","Zanb","Dogr",
              "Gong","Maka","Nand","Hmnp","Wcho","Diak","Kits","Yezi","Vith","Kawi","Nagm","Gara","Gukh","Krai","Sunu",
              "Tutg","Todr","Onao","Sidt","Tayo","Tols"] { if t == tag { return false; } }
    return true;
}

fn is_joining(script: i64) -> bool {
    return script == ucd::SC_ARAB || script == ucd::SC_SYRC || script == ucd::SC_MONG || script == ucd::SC_NKOO ||
        script == ucd::SC_PHAG || script == ucd::SC_MAND || script == ucd::SC_MANI || script == ucd::SC_PHLP ||
        script == ucd::SC_ADLM || script == ucd::SC_ROHG || script == ucd::SC_SOGD || script == ucd::SC_CHRS || script == ucd::SC_OUGR;
}

// The OpenType tag of a script, which is not always its ISO code.
fn layout_tag(script: i64) -> i64 {
    if script == ucd::SC_ZYYY || script == ucd::SC_ZINH || script == ucd::SC_ZZZZ { return sfnt::tag("DFLT"); }
    if script == ucd::SC_HIRA { return sfnt::tag("kana"); }
    if script == ucd::SC_LAOO { return sfnt::tag("lao "); }
    if script == ucd::SC_YIII { return sfnt::tag("yi  "); }
    if script == ucd::SC_NKOO { return sfnt::tag("nko "); }
    if script == ucd::SC_VAII { return sfnt::tag("vai "); }
    return sfnt::tag(ucd::script_tag(script)) | 0x20000000;
}

// Select the script's table, and the language's features within it.
fn language_system(t: const u8[:], script: i64, language: i64) -> const u8[:], bool, i64 {
    let list = otl::at16(t,4);
    var best = list[..0];
    var chosen: i64 = 0;
    for want in [layout_tag(script),sfnt::tag("DFLT"),sfnt::tag("dflt"),sfnt::tag("latn")] {
        for i in sfnt::u16_at(list,0) {
            if sfnt::u32_at(list,2+6*i) == want { best = otl::at16(list,6+6*i); chosen = want; break; }
        }
        if chosen != 0 { break; }
    }
    let exact = chosen != 0 && chosen == layout_tag(script);
    if language != 0 {
        for i in sfnt::u16_at(best,2) {
            if sfnt::u32_at(best,4+6*i) == language { return otl::at16(best,8+6*i), exact, chosen; }
        }
    }
    return otl::at16(best,0), exact, chosen;
}

// ---- plans

struct Request { tag: i64, mask: i64, stage: i64, value: i64 = 1, zwnj: bool = true, zwj: bool = true }

// Ask for features in a stage. One that an earlier stage has stays there.
fn ask(list: Request[>..]&, stage: i64, tags: const u8[:], mask: i64, zwj: bool, zwnj: bool = true) {
    var i: i64 = 0;
    while i+4 <= tags.len {
        let t = sfnt::tag(tags[i..]);
        var known = false;
        for r in list { known = known || r.tag == t; }
        if !known { list.push(Request {tag:t,mask:mask,stage:stage,zwnj:zwnj,zwj:zwj}); }
        i += 4;
    }
}

// Work out which lookups to run for a font, script, language and features.
fn prepare(f: const sfnt::Face&, coords: const i32[:], options: Options, features: const Feature[:], plan: Plan&) {
    plan.options = options;
    plan.substitutions.clear(); plan.positions.clear(); plan.filters.clear();
    plan.glyphs = [-1;256]; plan.advances = [-1;512];
    plan.found = 0;
    let sub, exact, _ = language_system(f.gsub,options.script,options.language);
    let place, _, place_script = language_system(f.gpos,options.script,options.language);
    plan.kind = if options.script == ucd::SC_HEBR { HEBREW } else if options.script == ucd::SC_HANG { HANGUL }
        else if options.script == ucd::SC_THAI || options.script == ucd::SC_LAOO { THAI }
        else if options.script == ucd::SC_ARAB || (is_joining(options.script) && exact) { ARABIC } else { DEFAULT };

    var list: Request[>..] = [];
    ask(list,0,"rvrn",ALL,true);
    ask(list,1,if options.rtl { "rtla" } else { "ltraltrm" },ALL,true);
    if options.rtl { ask(list,1,"rtlm",RTLM,true); }
    ask(list,1,"frac",FRAC,true); ask(list,1,"numr",NUMR,true); ask(list,1,"dnom",DNOM,true);
    var last: i64 = 1;
    if plan.kind == ARABIC {
        ask(list,2,"stch",ALL,true);
        ask(list,3,"ccmplocl",ALL,false);
        ask(list,4,"isol",ISOL,false); ask(list,5,"fina",FINA,false); ask(list,6,"fin2",FIN2,false);
        ask(list,7,"fin3",FIN3,false); ask(list,8,"medi",MEDI,false); ask(list,9,"med2",MED2,false);
        ask(list,10,"init",INIT,false);
        ask(list,11,"rlig",ALL,false);
        ask(list,12,"calt",ALL,false);
        ask(list,13,"rcltligacligmset",ALL,false);
        last = 13;
    } else if plan.kind == HANGUL {
        ask(list,1,"ljmo",LJMO,true); ask(list,1,"vjmo",VJMO,true); ask(list,1,"tjmo",TJMO,true);
    }
    // A joiner keeps marks after it away from the letter before it.
    ask(list,last,"markmkmk",ALL,false,false);
    ask(list,last,"abvmblwmccmploclrlig",ALL,true);
    ask(list,last,"caltcligcursdistkernligarclt",ALL,true);
    for want in features {
        var known = false;
        for &r in list { if r.tag == want.tag { r.value = want.value; known = true; if want.value != 0 { r.mask = ALL; } } }
        if !known { list.push(Request {tag:want.tag,mask:ALL,stage:last,value:want.value}); }
    }
    collect(f,f.gsub,sub,coords,list,plan,plan.substitutions,false);
    collect(f,f.gpos,place,coords,list,plan,plan.positions,true);

    var kern = true;
    for want in features { if want.tag == sfnt::tag("kern") { kern = want.value != 0; } }
    plan.has_mark = finds(f.gpos,place,"mark");
    plan.use_gpos = f.gpos.len > 0 && (plan.kind != HEBREW || place_script == sfnt::tag("hebr"));
    plan.machine = f.kern.len > 0 && (!plan.use_gpos || !finds(f.gpos,place,"kern"));
    plan.use_kern = plan.machine && kern;
}

fn finds(t: const u8[:], system: const u8[:], tag: const u8[:]) -> bool {
    let list = otl::at16(t,6);
    for i in sfnt::u16_at(system,4) {
        if sfnt::u32_at(list,2+6*sfnt::u16_at(system,6+2*i)) == sfnt::tag(tag) { return true; }
    }
    return false;
}

fn collect(f: const sfnt::Face&, t: const u8[:], system: const u8[:], coords: const i32[:], list: const Request[:],
           plan: Plan&, out: Step[>..]&, placing: bool) {
    let all = otl::at16(t,6);
    let changes = variation(t,coords);
    var steps: Step[>..] = [];
    let required = sfnt::u16_at(system,2);
    var required_stage: i64 = 0;
    if system.len > 0 && required != 0xFFFF {
        let tag = sfnt::u32_at(all,2+6*required);
        for r in list { if r.tag == tag { required_stage = r.stage; break; } }
        gather(all,changes,required,Request {tag:tag,mask:ALL,stage:required_stage},steps);
    }
    for r in list {
        for i in sfnt::u16_at(system,4) {
            let index = sfnt::u16_at(system,6+2*i);
            if sfnt::u32_at(all,2+6*index) != r.tag { continue; }
            if !placing { plan.found |= r.mask; }
            if r.value != 0 { gather(all,changes,index,r,steps); }
            break;
        }
    }
    sort(steps) { a, b => a.stage < b.stage || (a.stage == b.stage && a.lookup < b.lookup) };
    // Features that share a lookup run it once, each on its own glyphs.
    for s in steps {
        if out.len > 0 {
            let last .= out[out.len-1];
            if last.stage == s.stage && last.lookup == s.lookup {
                last.mask |= s.mask; last.zwnj = last.zwnj && s.zwnj; last.zwj = last.zwj && s.zwj;
                last.value = max(last.value,s.value);
                continue;
            }
        }
        out.push(s);
    }
    for &s in out {
        s.filter = plan.filters.len as! i32;
        otl::summarize(t,placing,s.lookup,plan.filters);
        s.filters = (plan.filters.len-s.filter) as! i32;
    }
}

fn gather(all: const u8[:], changes: const u8[:], index: i64, r: Request, steps: Step[>..]&) {
    var feature = otl::at16(all,6+6*index);
    for i in sfnt::u16_at(changes,4) {
        if sfnt::u16_at(changes,6+6*i) == index { feature = sfnt::sub(changes,sfnt::u32_at(changes,8+6*i)); break; }
    }
    for i in sfnt::u16_at(feature,2) {
        steps.push(Step {lookup:sfnt::u16_at(feature,4+2*i) as! i32,stage:r.stage as! i32,mask:r.mask as! i32,
                         value:r.value as! i32,zwnj:r.zwnj,zwj:r.zwj});
    }
}

// The feature substitutions that apply at a place in the design space.
fn variation(t: const u8[:], coords: const i32[:]) -> const u8[:] {
    if sfnt::u32_at(t,0) < 0x00010001 { return t[..0]; }
    let v = sfnt::sub(t,sfnt::u32_at(t,10));
    for i in min(sfnt::u32_at(v,4),v.len/8) {
        let conditions = sfnt::sub(v,sfnt::u32_at(v,8+8*i));
        var holds = true;
        for k in sfnt::u16_at(conditions,0) {
            let c = sfnt::sub(conditions,sfnt::u32_at(conditions,2+4*k));
            let axis = sfnt::u16_at(c,2);
            let x: i64 = if axis < coords.len { coords[axis] } else { 0 };
            if sfnt::u16_at(c,0) != 1 || x < sfnt::i16_at(c,4) || x > sfnt::i16_at(c,6) { holds = false; break; }
        }
        if holds { return sfnt::sub(v,sfnt::u32_at(v,12+8*i)); }
    }
    return t[..0];
}

fn glyph(f: const sfnt::Face&, plan: Plan&, cp: i64) -> i64 {
    let known .= plan.glyphs[cp&255];
    if known>>32 != cp { known = cp<<32 | sfnt::glyph(f,cp); }
    return known&0xFFFFFFFF;
}

fn advance(f: const sfnt::Face&, coords: const i32[:], plan: Plan&, id: i64) -> i64 {
    let known .= plan.advances[id&511];
    if known>>32 != id { known = id<<32 | outline::advance(f,id,coords)&0xFFFFFFFF; }
    return known as! i32;
}

// ---- characters

// Combining classes reordered so that marks stack as fonts expect.
fn mark_order(cp: i64, r: i64) -> i64 {
    let c = ucd::category_of(r);
    if c < ucd::GC_MN || c > ucd::GC_ME { return 0; }
    if cp == 0x1A60 || cp == 0x0FC6 { return 254; }
    if cp == 0x0F39 { return 127; }
    let ccc = ucd::combining_of(r);
    if ccc >= 10 && ccc <= 35 { return ORDERS[ccc-10]; }
    if ccc == 84 || ccc == 91 { return 0; }
    if ccc == 103 { return 3; }
    if ccc == 130 { return 132; }
    if ccc == 132 { return 131; }
    return ccc;
}
const ORDERS: u8[26] = [22,15,16,17,23,18,19,20,21,14,24,12,25,13,10,11,26,28,29,30,31,32,33,27,34,35];

fn describe(g: otl::Glyph&, cp: i64) {
    let r = ucd::record(cp);
    let gc = ucd::category_of(r);
    var t: i64 = 0;
    if ucd::flags_of(r)&ucd::IGNORABLE != 0 && !(cp >= 0x1D173 && cp <= 0x1D17A) && cp != 0x115F && cp != 0x1160 && cp != 0x3164 && cp != 0xFFA0 {
        t |= otl::IGNORABLE;
        if cp == 0x200C { t |= otl::ZWNJ; }
        if cp == 0x200D { t |= otl::ZWJ; }
        if (cp >= 0x180B && cp <= 0x180D) || cp == 0x180F || (cp >= 0xE0020 && cp <= 0xE007F) || cp == 0x034F { t |= otl::HIDDEN; }
    }
    if gc >= ucd::GC_MN && gc <= ucd::GC_ME { t |= otl::COMBINING | otl::CONTINUES; }
    g.cp = cp as! i32;
    g.order = mark_order(cp,r) as! u8;
    g.traits = t as! i32;
}

inline fn is_selector(cp: i64) -> bool { return (cp >= 0xFE00 && cp <= 0xFE0F) || (cp >= 0xE0100 && cp <= 0xE01EF); }
inline fn combines(g: const otl::Glyph&) -> bool { return g.traits&otl::COMBINING != 0; }

// Widths of spaces as fractions of an em, or special rules above 32.
const FOUR_EIGHTEENTHS: i64 = 33;
const FIGURE: i64 = 34;
const POINT: i64 = 35;
const NARROW: i64 = 36;
const PLAIN: i64 = 37;
fn space_width(cp: i64) -> i64 {
    if cp == 0x20 || cp == 0xA0 { return PLAIN; }
    if cp >= 0x2000 && cp <= 0x200A { return [2,1,2,1,3,4,6,FIGURE,POINT,5,16][cp-0x2000]; }
    if cp == 0x202F { return NARROW; }
    if cp == 0x205F { return FOUR_EIGHTEENTHS; }
    if cp == 0x3000 { return 1; }
    return 0;
}

// Output a character with its glyph in place of the current one, which
// stays until skipped.
fn emit(b: otl::Buffer&, cp: i64, id: i64) {
    otl::reserve(b,1);
    var g = b.glyphs[b.at];
    let mask = g.mask;
    describe(g,cp);
    g.id = id as! i32; g.mask = mask;
    b.glyphs[b.done] = g;
    b.done += 1;
}
inline fn take(b: otl::Buffer&, id: i64) { b.glyphs[b.at].id = id as! i32; otl::next(b); }

// A selector no glyph was found for stops acting as a mark.
fn take_selector(f: const sfnt::Face&, b: otl::Buffer&) {
    b.glyphs[b.at].traits &= ~otl::COMBINING as! i32;
    take(b,sfnt::glyph(f,b.glyphs[b.at].cp));
}

recursive fn split(f: const sfnt::Face&, b: otl::Buffer&, cp: i64, shortest: bool) -> bool {
    let a,z = convert::split(cp);
    if a == cp { return false; }
    let zid = if z != 0 { sfnt::glyph(f,z) } else { 0 };
    if z != 0 && zid == 0 { return false; }
    let aid = sfnt::glyph(f,a);
    if !(shortest && aid != 0) && split(f,b,a,shortest) { if z != 0 { emit(b,z,zid); } return true; }
    if aid == 0 { return false; }
    emit(b,a,aid);
    if z != 0 { emit(b,z,zid); }
    return true;
}

fn decompose(f: const sfnt::Face&, plan: Plan&, b: otl::Buffer&, shortest: bool) {
    let cp = b.glyphs[b.at].cp as i64;
    let id = glyph(f,plan,cp);
    if shortest && id != 0 { take(b,id); return; }
    if split(f,b,cp,shortest) { b.at += 1; return; }
    if id != 0 { take(b,id); return; }
    let space = space_width(cp);
    if space != 0 {
        let blank = sfnt::glyph(f,0x20);
        if blank != 0 { b.glyphs[b.at].space = space as! u8; take(b,blank); return; }
    }
    if cp == 0x2011 { take(b,sfnt::glyph(f,0x2010)); return; }
    take(b,id);
}

// Choose between composed and separate accents by what the font has.
fn normalize(f: const sfnt::Face&, plan: Plan&, b: otl::Buffer&) {
    var simple = true;
    while b.at < b.len {
        var end = b.at+1;
        while end < b.len && !combines(b.glyphs[end]) { end += 1; }
        if end < b.len { end -= 1; }
        while b.at < end {
            let extra = b.len;
            decompose(f,plan,b,true);
            end += b.len-extra;     // room made while decomposing moves the input
        }
        if b.at >= b.len { break; }
        simple = false;
        end = b.at+1;
        var selects = false;
        while end < b.len && combines(b.glyphs[end]) { selects = selects || is_selector(b.glyphs[end].cp); end += 1; }
        while b.at < end {
            let extra = b.len;
            if !selects { decompose(f,plan,b,plan.kind == HANGUL); }
            else if b.at+1 < end && is_selector(b.glyphs[b.at+1].cp) {
                let id = sfnt::variant(f,b.glyphs[b.at].cp,b.glyphs[b.at+1].cp);
                if id != 0 {
                    otl::merge(b,b.at,b.at+2);
                    take(b,id);
                    b.at += 1;
                } else {
                    take(b,sfnt::glyph(f,b.glyphs[b.at].cp));
                    take_selector(f,b);
                }
                while b.at < end && is_selector(b.glyphs[b.at].cp) { take_selector(f,b); }
            } else { take(b,sfnt::glyph(f,b.glyphs[b.at].cp)); }
            end += b.len-extra;
        }
    }
    otl::rewind(b);
    if simple { return; }

    var i: i64 = 0;
    while i < b.len {
        if b.glyphs[i].order == 0 { i += 1; continue; }
        var end = i+1;
        while end < b.len && b.glyphs[end].order != 0 { end += 1; }
        if end-i <= 32 {
            for j in i+1..end {
                var k = j;
                while k > i && b.glyphs[k-1].order > b.glyphs[j].order { k -= 1; }
                if k == j { continue; }
                otl::merge(b,k,j+1);
                let g = b.glyphs[j];
                var m = j;
                while m > k { b.glyphs[m] = b.glyphs[m-1]; m -= 1; }
                b.glyphs[k] = g;
            }
            if plan.kind == ARABIC { reorder_arabic(b,i,end); }
            if plan.kind == HEBREW { reorder_hebrew(b,i,end); }
        }
        i = end;
    }
    for j in 1..max(1,b.len-1) {
        if b.glyphs[j].cp == 0x034F && (b.glyphs[j+1].order == 0 || b.glyphs[j-1].order <= b.glyphs[j+1].order) {
            b.glyphs[j].traits &= ~otl::HIDDEN as! i32;
        }
    }
    // Hangul syllables were put together already.
    if b.len == 0 || plan.kind == HANGUL { return; }
    otl::next(b);
    var starter: i64 = 0;
    while b.at < b.len {
        let g .= b.glyphs[b.at];
        if combines(g) && (starter == b.done-1 || b.glyphs[b.done-1].order < g.order) {
            let whole = compose(plan,b.glyphs[starter].cp,g.cp);
            let id = if whole >= 0 { sfnt::glyph(f,whole) } else { 0 };
            if id != 0 {
                otl::next(b);
                otl::merge_done(b,starter,b.done);
                b.done -= 1;
                describe(b.glyphs[starter],whole);
                b.glyphs[starter].id = id as! i32;
                continue;
            }
        }
        otl::next(b);
        if b.glyphs[b.done-1].order == 0 { starter = b.done-1; }
    }
    otl::rewind(b);
}

fn compose(plan: const Plan&, a: i64, z: i64) -> i64 {
    let c = convert::join(a,z);
    if c >= 0 || plan.kind != HEBREW || (plan.use_gpos && plan.has_mark) { return c; }
    // Presentation forms for fonts that cannot place points.
    if z == 0x5B4 { return if a == 0x5D9 { 0xFB1D } else { -1 }; }
    if z == 0x5B7 { return if a == 0x5F2 { 0xFB1F } else if a == 0x5D0 { 0xFB2E } else { -1 }; }
    if z == 0x5B8 { return if a == 0x5D0 { 0xFB2F } else { -1 }; }
    if z == 0x5B9 { return if a == 0x5D5 { 0xFB4B } else { -1 }; }
    if z == 0x5BC {
        if a >= 0x5D0 && a <= 0x5EA { return [0xFB30,0xFB31,0xFB32,0xFB33,0xFB34,0xFB35,0xFB36,-1,0xFB38,0xFB39,0xFB3A,0xFB3B,0xFB3C,-1,0xFB3E,-1,
            0xFB40,0xFB41,-1,0xFB43,0xFB44,-1,0xFB46,0xFB47,0xFB48,0xFB49,0xFB4A][a-0x5D0]; }
        return if a == 0xFB2A { 0xFB2C } else if a == 0xFB2B { 0xFB2D } else { -1 };
    }
    if z == 0x5BF { return if a == 0x5D1 { 0xFB4C } else if a == 0x5DB { 0xFB4D } else if a == 0x5E4 { 0xFB4E } else { -1 }; }
    if z == 0x5C1 { return if a == 0x5E9 { 0xFB2A } else if a == 0xFB49 { 0xFB2C } else { -1 }; }
    if z == 0x5C2 { return if a == 0x5E9 { 0xFB2B } else if a == 0xFB49 { 0xFB2D } else { -1 }; }
    return -1;
}

fn reorder_hebrew(b: otl::Buffer&, from: i64, end: i64) {
    for i in from+2..max(from+2,end) {
        let c0 = b.glyphs[i-2].order; let c1 = b.glyphs[i-1].order; let c2 = b.glyphs[i].order;
        if (c0 == 20 || c0 == 21) && (c1 == 22 || c1 == 23) && (c2 == 25 || c2 == 220) {
            otl::merge(b,i-1,i+1);
            let g = b.glyphs[i];
            b.glyphs[i] = b.glyphs[i-1];
            b.glyphs[i-1] = g;
            break;
        }
    }
}

// Some Arabic marks belong closest to the letter whatever their class.
fn is_modifier(cp: i64) -> bool {
    for m in [0x654,0x655,0x658,0x6DC,0x6E3,0x6E7,0x6E8,0x8CA,0x8CB,0x8CD,0x8CE,0x8CF,0x8D3,0x8F3] { if m == cp { return true; } }
    return false;
}
fn reorder_arabic(b: otl::Buffer&, from: i64, end: i64) {
    var start = from;
    var i = from;
    for order in [220,230] {
        while i < end && b.glyphs[i].order < order { i += 1; }
        if i == end { break; }
        if b.glyphs[i].order > order { continue; }
        var j = i;
        while j < end && b.glyphs[j].order == order && is_modifier(b.glyphs[j].cp) { j += 1; }
        if i == j { continue; }
        otl::merge(b,start,j);
        for k in i..j {
            let g = b.glyphs[k];
            var m = k;
            while m > start { b.glyphs[m] = b.glyphs[m-1]; m -= 1; }
            b.glyphs[start] = g;
            b.glyphs[start].order = if order == 220 { 25 } else { 26 };
            start += 1;
        }
        i = j;
    }
}

// Joining forms, from each letter's type and the letters beside it. A row
// per state holds the form given to the previous letter, the form of this
// one, and the next state, for types U L R D, Alaph and Dalath-Rish.
const JOINS: i16[126] = [
    0,0,0, 0,2,2, 0,2,1, 0,2,2, 0,2,1, 0,2,6,
    0,0,0, 0,2,2, 0,2,1, 0,2,2, 0,8,5, 0,2,6,
    0,0,0, 0,2,2, 128,4,1, 128,4,3, 128,4,4, 128,4,6,
    0,0,0, 0,2,2, 32,4,1, 32,4,3, 32,4,4, 32,4,6,
    0,0,0, 0,2,2, 64,2,1, 64,2,2, 64,8,5, 64,2,6,
    0,0,0, 0,2,2, 2,2,1, 2,2,2, 2,8,5, 2,2,6,
    0,0,0, 0,2,2, 0,2,1, 0,2,2, 0,16,5, 0,2,6];

fn join(b: otl::Buffer&) {
    var last: i64 = -1;
    var state: i64 = 0;
    for i in b.len {
        let cp = b.glyphs[i].cp as i64;
        let joint = ucd::joining(cp);
        if joint == ucd::JT_T { continue; }
        var column: i64 = if joint == ucd::JT_L { 1 } else if joint == ucd::JT_R { 2 } else if joint == ucd::JT_D || joint == ucd::JT_C { 3 } else { 0 };
        if cp == 0x710 { column = 4; }
        if cp == 0x715 || cp == 0x716 || cp == 0x72A || cp == 0x72F { column = 5; }
        let row = 18*state+3*column;
        if JOINS[row] != 0 && last >= 0 { form(b.glyphs[last],JOINS[row]); }
        form(b.glyphs[i],JOINS[row+1]);
        last = i;
        state = JOINS[row+2];
    }
    // Mongolian variation selectors take the form of their letter.
    for i in 1..max(1,b.len) {
        let cp = b.glyphs[i].cp;
        if (cp >= 0x180B && cp <= 0x180D) || cp == 0x180F { b.glyphs[i].mask = b.glyphs[i-1].mask; }
    }
}
const FORMS: i64 = 254;
fn form(g: otl::Glyph&, mask: i64) { g.mask = (g.mask&~FORMS | mask) as! u32; }

// Thai and Lao SARA AM is a ring above, which goes under any tone marks,
// and a following vowel.
fn split_am(b: otl::Buffer&) {
    while b.at < b.len {
        let cp = b.glyphs[b.at].cp as i64;
        if cp != 0xE33 && cp != 0xEB3 { otl::next(b); continue; }
        emit(b,cp-0xE33+0xE4D,0);
        emit(b,cp-1,0);
        b.at += 1;
        let end = b.done;
        b.glyphs[end-2].traits |= otl::CONTINUES as! i32;
        var start = end-2;
        while start > 0 && is_tone(b.glyphs[start-1].cp) { start -= 1; }
        if start < end-2 {
            otl::merge_done(b,start,end);
            let ring = b.glyphs[end-2];
            var i = end-2;
            while i > start { b.glyphs[i] = b.glyphs[i-1]; i -= 1; }
            b.glyphs[start] = ring;
        } else if start > 0 { otl::merge_done(b,start-1,end); }
    }
    otl::rewind(b);
}
fn is_tone(cp: i64) -> bool {
    let c = cp&~0x80;
    return (c >= 0xE34 && c <= 0xE37) || (c >= 0xE47 && c <= 0xE4E) || c == 0xE31 || c == 0xE3B;
}

// Conjoining jamo become a syllable when the font has it, and a syllable the
// font lacks becomes jamo.
fn hangul(f: const sfnt::Face&, b: otl::Buffer&) {
    while b.at < b.len {
        let cp = b.glyphs[b.at].cp as i64;
        if cp >= 0x1100 && cp < 0x1160 && b.at+1 < b.len {
            let v = b.glyphs[b.at+1].cp as i64;
            if v < 0x1160 || v > 0x11A7 { otl::next(b); continue; }
            var t: i64 = if b.at+2 < b.len { b.glyphs[b.at+2].cp } else { 0 };
            if t < 0x11A8 || t > 0x11FF { t = 0; }
            let n: i64 = if t != 0 { 3 } else { 2 };
            var whole = convert::join(cp,v);
            if whole >= 0 && t != 0 { whole = convert::join(whole,t); }
            if whole >= 0 && sfnt::glyph(f,whole) != 0 {
                otl::merge(b,b.at,b.at+n);
                emit(b,whole,0);
                b.at += n;
                continue;
            }
            b.glyphs[b.at].mask |= LJMO as! u32;
            b.glyphs[b.at+1].mask |= VJMO as! u32;
            if t != 0 { b.glyphs[b.at+2].mask |= TJMO as! u32; }
            otl::merge(b,b.at,b.at+n);
            for _ in n { otl::next(b); }
            continue;
        }
        if convert::is_syllable(cp) {
            let t: i64 = if (cp-0xAC00)%28 == 0 && b.at+1 < b.len { b.glyphs[b.at+1].cp } else { 0 };
            let whole = if t > 0x11A7 && t < 0x11C3 { convert::join(cp,t) } else { -1 };
            if whole >= 0 && sfnt::glyph(f,whole) != 0 {
                otl::merge(b,b.at,b.at+2);
                emit(b,whole,0);
                b.at += 2;
                continue;
            }
            let own = sfnt::glyph(f,cp) != 0;
            let final = t >= 0x11A8 && t <= 0x11FF;
            if !own || final {
                var lv = cp;
                var tail: i64 = 0;
                if (cp-0xAC00)%28 != 0 { let x,y = convert::split(cp); lv = x; tail = y; }
                let l,v = convert::split(lv);
                if sfnt::glyph(f,l) != 0 && sfnt::glyph(f,v) != 0 && (tail == 0 || sfnt::glyph(f,tail) != 0) {
                    let from = b.done;
                    emit(b,l,0); b.glyphs[b.done-1].mask |= LJMO as! u32;
                    emit(b,v,0); b.glyphs[b.done-1].mask |= VJMO as! u32;
                    if tail != 0 { emit(b,tail,0); b.glyphs[b.done-1].mask |= TJMO as! u32; }
                    b.at += 1;
                    if final { b.glyphs[b.at].mask |= TJMO as! u32; otl::next(b); }
                    otl::merge_done(b,from,b.done);
                    continue;
                }
            }
        }
        otl::next(b);
    }
    otl::rewind(b);
}

fn fractions(b: otl::Buffer&, plan: const Plan&) {
    if plan.found&FRAC == 0 && (plan.found&NUMR == 0 || plan.found&DNOM == 0) { return; }
    let rtl = plan.options.rtl;
    for i in b.len {
        if b.glyphs[i].cp != 0x2044 { continue; }
        var start = i;
        var end = i+1;
        while start > 0 && ucd::category(b.glyphs[start-1].cp) == ucd::GC_ND { start -= 1; }
        while end < b.len && ucd::category(b.glyphs[end].cp) == ucd::GC_ND { end += 1; }
        if start == i || end == i+1 { continue; }
        for k in start..end {
            let side = if k == i { 0 } else if (k < i) != rtl { NUMR } else { DNOM };
            b.glyphs[k].mask |= (FRAC | side) as! u32;
        }
    }
}

// ---- shaping

// Shape a run of characters in reading order. `clusters` names each one, for
// instance by its offset in the source text, and must not decrease. Glyphs
// land in b.glyphs[..b.len] from left to right. The font and coordinates must
// be the ones the plan was prepared with.
fn shape(f: const sfnt::Face&, coords: const i32[:], plan: Plan&, text: const u32[:], clusters: const i32[:], b: otl::Buffer&) {
    b.glyphs.clear();
    b.done = 0; b.at = 0; b.serial = 0; b.known = false;
    b.len = text.len;
    b.budget = max(16384,text.len*1024);
    b.work = max(1<<22,text.len*16384);
    b.limit = max(16384,text.len*64);
    for cp,i in text {
        var g = otl::Glyph {cluster:clusters[i],mask:ALL as! u32};
        describe(g,cp);
        // Sequences that must not be divided share a cluster.
        if i > 0 && !otl::trait(g,otl::CONTINUES) {
            if cp >= 0x1F3FB && cp <= 0x1F3FF { g.traits |= otl::CONTINUES as! i32; }
            else if cp == 0x200D { g.traits |= otl::CONTINUES as! i32; }
            else if text[i-1] == 0x200D && ucd::has(cp,ucd::PICTOGRAPHIC) { g.traits |= otl::CONTINUES as! i32; }
            else if (cp >= 0xFF9E && cp <= 0xFF9F) || (cp >= 0xE0020 && cp <= 0xE007F) { g.traits |= otl::CONTINUES as! i32; }
            else if cp >= 0x1F1E6 && cp <= 0x1F1FF && text[i-1] >= 0x1F1E6 && text[i-1] <= 0x1F1FF &&
                !otl::trait(b.glyphs[i-1],otl::CONTINUES) { g.traits |= otl::CONTINUES as! i32; }
        }
        b.glyphs.push(g);
    }
    var i: i64 = 0;
    while i < b.len {
        var end = i+1;
        while end < b.len && otl::trait(b.glyphs[end],otl::CONTINUES) { end += 1; }
        otl::merge(b,i,end);
        i = end;
    }
    if plan.options.rtl {
        for &g in b.glyphs[..b.len] {
            let m = ucd::mirror(g.cp);
            if m != g.cp && sfnt::glyph(f,m) != 0 { g.cp = m as! i32; } else { g.mask |= RTLM as! u32; }
        }
    }
    if plan.kind == THAI { split_am(b); }
    if plan.kind == HANGUL { hangul(f,b); }
    normalize(f,plan,b);
    fractions(b,plan);
    if plan.kind == ARABIC { join(b); }

    let classes = otl::has_classes(f);
    for &g in b.glyphs[..b.len] {
        if classes { otl::classify(f,g); }
        else { g.kind = (if ucd::category(g.cp) == ucd::GC_MN && !otl::trait(g,otl::IGNORABLE) { otl::MARK } else { otl::BASE }) as! u8; }
    }
    var p = otl::Pass {table:f.gsub,placing:false,backward:plan.options.rtl,coords:coords};
    for s in plan.substitutions {
        p.mask = s.mask; p.alternate = s.value; p.skip_zwnj = s.zwnj; p.skip_zwj = s.zwj;
        otl::apply(f,p,b,s.lookup,plan.filters[s.filter..s.filter+s.filters]);
    }
    place(f,coords,plan,b);
    if plan.options.rtl { reverse(b.glyphs[..b.len]); }
}

fn place(f: const sfnt::Face&, coords: const i32[:], plan: Plan&, b: otl::Buffer&) {
    let backward = plan.options.rtl;
    for &g in b.glyphs[..b.len] {
        g.advance = advance(f,coords,plan,g.id) as! i32;
        if g.space != 0 && !otl::trait(g,otl::LIGATED) { g.advance = space_advance(f,coords,g.space,g.advance) as! i32; }
    }
    var p = otl::Pass {table:f.gpos,placing:true,backward:backward,coords:coords};
    if plan.use_gpos {
        for s in plan.positions { p.mask = s.mask; p.skip_zwnj = s.zwnj; p.skip_zwj = s.zwj; otl::apply(f,p,b,s.lookup,plan.filters[s.filter..s.filter+s.filters]); }
    }
    if plan.use_kern { if backward { reverse(b.glyphs[..b.len]); } kern(f,b); if backward { reverse(b.glyphs[..b.len]); } }
    // Marks take no room of their own.
    let shift = !plan.use_gpos && !backward;
    if plan.kind != HANGUL {
        for &g in b.glyphs[..b.len] {
            if g.kind&otl::MARK == 0 { continue; }
            if shift { g.x -= g.advance; }
            g.advance = 0;
        }
    }
    let blank = sfnt::glyph(f,0x20);
    for &g in b.glyphs[..b.len] {
        if otl::trait(g,otl::IGNORABLE) && !otl::trait(g,otl::SUBSTITUTED) { g.advance = 0; g.x = 0; }
    }
    otl::settle(b,p);
    if !plan.use_gpos && plan.kind != HANGUL && plan.kind != THAI { stack_marks(f,coords,backward,b); }
    var n: i64 = 0;
    for i in b.len {
        if otl::trait(b.glyphs[i],otl::IGNORABLE) && !otl::trait(b.glyphs[i],otl::SUBSTITUTED) {
            if blank == 0 { continue; }
            b.glyphs[i].id = blank as! i32;
        }
        if n != i { b.glyphs[n] = b.glyphs[i]; }
        n += 1;
    }
    b.len = n;
}

fn space_advance(f: const sfnt::Face&, coords: const i32[:], space: i64, own: i64) -> i64 {
    if space <= 16 { return (f.units+space/2)/space; }
    if space == FOUR_EIGHTEENTHS { return f.units*4/18; }
    if space == NARROW { return own/2; }
    if space == FIGURE {
        for c in 10 { let g = sfnt::glyph(f,'0'+c); if g != 0 { return outline::advance(f,g,coords); } }
    }
    if space == POINT {
        for c in ['.',','] { let g = sfnt::glyph(f,c); if g != 0 { return outline::advance(f,g,coords); } }
    }
    return own;
}

// ---- marks in fonts without GPOS

// Where a mark goes, as a combining class of 200 or more, from its class
// after mark_order.
fn mark_side(cp: i64, order: i64) -> i64 {
    if order >= 200 { return order; }
    if cp>>8 == 0x0E {
        if order == 0 {
            if cp == 0xE31 || (cp >= 0xE34 && cp <= 0xE37) || cp == 0xE47 || (cp >= 0xE4C && cp <= 0xE4E) { return 232; }
            if cp == 0xEB1 || (cp >= 0xEB4 && cp <= 0xEB7) || cp == 0xEBB || cp == 0xECC || cp == 0xECD { return 230; }
            if cp == 0xEBC { return 220; }
        } else if cp == 0xE3A { return 222; }
    }
    // Hebrew points, then Arabic and Syriac marks, Thai, Lao and Tibetan.
    if order >= 10 && order <= 26 {
        return [232,228,12,214,228,220,220,220,220,220,220,220,220,220,220,220,230][order-10];
    }
    if order == 29 || order == 32 { return 220; }
    if order >= 27 && order <= 36 { return 230; }
    if order == 3 { return 222; }
    if order == 107 { return 232; }
    if order == 118 || order == 129 || order == 132 { return 220; }
    if order == 122 || order == 130 { return 230; }
    return order;
}

fn box_of(f: const sfnt::Face&, id: i64, coords: const i32[:], path: cff::Segment[>..]&) -> outline::Box, bool {
    path.clear();
    let ok = outline::draw(f,id,coords,path);
    var box = outline::bounds(path);
    box.left = floor(box.left); box.bottom = floor(box.bottom); box.right = ceil(box.right); box.top = ceil(box.top);
    return box, ok;
}

// Place marks around their letters by the glyphs' extents.
fn stack_marks(f: const sfnt::Face&, coords: const i32[:], backward: bool, b: otl::Buffer&) {
    var path: cff::Segment[>..] = [];
    let gap = f.units/16;
    var i: i64 = 0;
    while i < b.len {
        let base = i;
        i += 1;
        if combines(b.glyphs[base]) { continue; }
        while i < b.len && (combines(b.glyphs[i]) || otl::trait(b.glyphs[i],otl::IGNORABLE)) { i += 1; }
        if i == base+1 { continue; }
        let letter .= b.glyphs[base];
        let own, ok = box_of(f,letter.id,coords,path);
        if !ok { continue; }
        let parts: i64 = if letter.whole { letter.part } else { 1 };
        let top = sfnt::whole(own.top) + letter.y;
        let bottom = sfnt::whole(own.bottom) + letter.y;
        var up = top; var down = bottom;
        var left: i64 = 0; let advance = outline::advance(f,letter.id,coords); var width = advance;
        var last_part: i64 = -1; var last_side: i64 = 255;
        var offset: i64 = if backward { 0 } else { -letter.advance };
        for j in base+1..i {
            let g .= b.glyphs[j];
            let side = mark_side(g.cp,g.order);
            if side == 0 {
                offset += if backward { g.advance } else { -g.advance };
                continue;
            }
            if parts > 1 {
                var part = otl::part_index(g)-1;
                if letter.ligature == 0 || letter.ligature != g.ligature || part < 0 || part >= parts { part = parts-1; }
                if part != last_part {
                    last_part = part; last_side = 255;
                    left = (if backward { parts-1-part } else { part })*advance/parts;
                    width = advance/parts;
                }
            }
            if side != last_side { last_side = side; up = top; down = bottom; }
            let mark, drawn = box_of(f,g.id,coords,path);
            if drawn {
                let from = sfnt::whole(mark.left); let size = sfnt::whole(mark.right) - from;
                let low = sfnt::whole(mark.bottom); let high = sfnt::whole(mark.top);
                g.x = (if side == 233 || side == 234 { left+(if backward { 0 } else { width })-size/2-from }
                    else if side == 200 || side == 218 || side == 228 { left-from }
                    else if side == 216 || side == 222 || side == 232 { left+width-size-from }
                    else { left+(width-size)/2-from }) as! i32;
                var y: i64 = 0;
                if side == 233 || side == 218 || side == 220 || side == 222 || side == 200 || side == 202 {
                    if side != 200 && side != 202 { down -= gap; }
                    y = down-high;
                    // Never lift a mark that belongs below.
                    if y > 0 { down -= y; y = 0; }
                    down -= high-low;
                } else if side >= 214 && side <= 234 {
                    if side != 214 && side != 216 { up += gap; }
                    y = up-low;
                    // Nor drop one that belongs above by much.
                    if y <= 0 { let half = -y/2; up += half; y += half; }
                    up += high-low;
                }
                g.y = y as! i32;
            }
            g.advance = 0;
            g.x += offset as! i32;
        }
    }
}

// ---- the kern table

fn kern(f: const sfnt::Face&, b: otl::Buffer&) {
    let t = f.kern;
    let apple = sfnt::u32_at(t,0) == 0x00010000;
    var at: i64 = if apple { 8 } else { 4 };
    for _ in if apple { sfnt::u32_at(t,4) } else { sfnt::u16_at(t,2) } {
        if at >= t.len { break; }
        let size = if apple { sfnt::u32_at(t,at) } else { sfnt::u16_at(t,at+2) };
        let format = if apple { sfnt::u8_at(t,at+5) } else { sfnt::u8_at(t,at+4) };
        let flags = if apple { sfnt::u8_at(t,at+4) } else { sfnt::u8_at(t,at+5) };
        // Horizontal pairs without cross-stream or minimum values.
        let usable = if apple { flags&0xE0 == 0 } else { flags&7 == 1 };
        let body = sfnt::sub(t,at+(if apple { 8 } else { 6 }));
        if usable && (format == 0 || format == 2) { kern_pairs(body,format,if apple { 8 } else { 6 },b); }
        if size < 6 { break; }
        at += size;
    }
}

fn kern_pairs(t: const u8[:], format: i64, head: i64, b: otl::Buffer&) {
    var i: i64 = 0;
    while i < b.len {
        var j = i+1;
        while j < b.len && (b.glyphs[j].kind&otl::MARK != 0 ||
            (otl::trait(b.glyphs[j],otl::IGNORABLE) && !otl::trait(b.glyphs[j],otl::SUBSTITUTED))) { j += 1; }
        if j >= b.len { break; }
        let k = if format == 0 { pair_value(t,b.glyphs[i].id,b.glyphs[j].id) } else { class_value(t,head,b.glyphs[i].id,b.glyphs[j].id) };
        if k != 0 {
            let half = k>>1;
            b.glyphs[i].advance += half as! i32;
            b.glyphs[j].advance += (k-half) as! i32;
            b.glyphs[j].x += (k-half) as! i32;
        }
        i = j;
    }
}

fn pair_value(t: const u8[:], a: i64, z: i64) -> i64 {
    let want = a<<16 | z;
    var lo: i64 = 0;
    var hi = min(sfnt::u16_at(t,0),max(0,(t.len-8)/6));
    while lo < hi {
        let mid = (lo+hi)>>1;
        let key = sfnt::u32_at(t,8+6*mid);
        if key == want { return sfnt::i16_at(t,12+6*mid); }
        if key < want { lo = mid+1; } else { hi = mid; }
    }
    return 0;
}

// Offsets in this format count from the start of the subtable's header.
fn class_value(t: const u8[:], head: i64, a: i64, z: i64) -> i64 {
    let left = sfnt::u16_at(t,2)-head; let right = sfnt::u16_at(t,4)-head; let array = sfnt::u16_at(t,6)-head;
    let i = a-sfnt::u16_at(t,left); let j = z-sfnt::u16_at(t,right);
    let row = if i >= 0 && i < sfnt::u16_at(t,left+2) { sfnt::u16_at(t,left+4+2*i) } else { array+head };
    let column = if j >= 0 && j < sfnt::u16_at(t,right+2) { sfnt::u16_at(t,right+4+2*j) } else { 0 };
    return if row+column < array+head { 0 } else { sfnt::i16_at(t,row+column-head) };
}
