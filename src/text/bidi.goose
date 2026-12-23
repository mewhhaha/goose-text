namespace bidi;

// The Unicode Bidirectional Algorithm (UAX 9), rules P2 to L2.
import std;
import text.unicode;

const AUTO: i64 = -1;
const MAX_DEPTH: i64 = 125;
const REMOVED: u8 = 255;        // class of a character that rule X9 drops

struct Embedding { level: u8, forced: u8, isolate: bool }

inline fn is_isolate(k: i64) -> bool { return k >= ucd::BC_LRI && k <= ucd::BC_FSI; }
inline fn is_strong(k: i64) -> bool { return k == ucd::BC_L || k == ucd::BC_R || k == ucd::BC_AL; }
// Embeddings, overrides, their terminator and boundary neutrals.
inline fn is_dropped(k: i64) -> bool { return k == ucd::BC_BN || (k >= ucd::BC_LRE && k <= ucd::BC_PDF); }
inline fn is_neutral(k: i64) -> bool { return (k >= ucd::BC_B && k <= ucd::BC_ON) || k >= ucd::BC_LRI; }

fn classes(text: const u32[:], out: u8[>..]&) {
    for cp in text { out.push(ucd::bidi(cp) as! u8); }
}

// Levels of a text of any number of paragraphs. `base` is 0, 1 or AUTO for
// each of them. Returns the level of the first.
fn levels(text: const u32[:], base: i64, out: u8[>..]&) -> i64 {
    var kinds: u8[>..] = [];
    classes(text,kinds);
    return resolve(text,kinds,base,out);
}

// The same from given classes, which higher-level protocols can change.
// `kinds` is overwritten.
fn resolve(text: const u32[:], kinds: u8[:], base: i64, out: u8[>..]&) -> i64 {
    out.clear();
    out.resize(kinds.len,0);
    // Matching isolate ends, 1-based. An unmatched initiator has -1.
    var pairs: i32[>..] = [];
    var first: i64 = -1;
    var at: i64 = 0;
    while at < kinds.len {
        var end = at;
        var plain = true;
        while end < kinds.len {
            let k = kinds[end] as i64;
            end += 1;
            if k == ucd::BC_B { break; }
            if k == ucd::BC_R || k == ucd::BC_AL || k == ucd::BC_AN || k >= ucd::BC_LRE { plain = false; }
        }
        var level = if base == AUTO { 0 } else { base };
        // Text without right-to-left characters or controls stays at 0.
        if !plain || level != 0 {
            pairs.clear();
            pairs.resize(end-at,0);
            match_isolates(kinds[at..end],pairs);
            if base == AUTO { level = first_strong(kinds[at..end],pairs,0,end-at); }
            paragraph(text[at..end],kinds[at..end],pairs,level,out[at..end]);
        }
        if first < 0 { first = level; }
        at = end;
    }
    return if first >= 0 { first } else { max(base,0) };
}

fn match_isolates(kinds: const u8[:], pairs: i32[:]) {
    var open: i32[>..<] = [];
    for k,i in kinds {
        if is_isolate(k) { pairs[i] = -1; open.push(i as! i32); }
        else if k == ucd::BC_PDI && open.len > 0 {
            let j = open.pop() as i64;
            pairs[j] = (i+1) as! i32;
            pairs[i] = (j+1) as! i32;
        }
    }
}

// Rules P2 and P3: 1 when the first strong character is right-to-left.
fn first_strong(kinds: const u8[:], pairs: const i32[:], from: i64, to: i64) -> i64 {
    var i = from;
    while i < to {
        let k = kinds[i] as i64;
        if is_strong(k) { return if k == ucd::BC_L { 0 } else { 1 }; }
        if is_isolate(k) {
            if pairs[i] < 0 { return 0; }
            i = pairs[i];
        } else { i += 1; }
    }
    return 0;
}

fn paragraph(text: const u32[:], kinds: u8[:], pairs: const i32[:], base: i64, out: u8[:]) {
    let n = kinds.len;
    var original: u8[>..] = [];
    original.append(kinds);
    explicit(kinds,pairs,base,out);

    // Neighbors compare by these levels, before the implicit rules raise them.
    var embedded: u8[>..] = [];
    embedded.append(out);

    // Level runs of the characters X9 keeps, then the sequences they form.
    var kept: i32[>..] = [];
    for k,i in kinds { if k != REMOVED { kept.push(i as! i32); } }
    var runs: i32[>..] = [];        // start of each in kept, then its end
    var run_of: i32[>..] = [];      // by index in the text, for isolate ends
    run_of.resize(n,-1);
    for i,j in kept {
        if j == 0 || out[i] != out[kept[j-1]] { runs.push(j as! i32); }
        run_of[i] = (runs.len-1) as! i32;
    }
    let count = runs.len;
    runs.push(kept.len as! i32);
    var seq: i32[>..] = [];
    var brackets: Bracket[>..] = [];
    for r in count {
        let head = kept[runs[r]] as i64;
        if original[head] == ucd::BC_PDI && pairs[head] > 0 { continue; }
        seq.clear();
        var run = r;
        loop {
            for i in kept[runs[run]..runs[run+1]] { seq.push(i); }
            let tail = seq[seq.len-1] as i64;
            if !is_isolate(original[tail]) || pairs[tail] < 0 { break; }
            run = run_of[pairs[tail]-1];
        }
        let head_at = seq[0] as i64;
        let tail_at = seq[seq.len-1] as i64;
        let level = out[head_at] as i64;
        let prev = neighbor(kinds,embedded,head_at-1,-1,base);
        let next = if is_isolate(original[tail_at]) { base } else { neighbor(kinds,embedded,tail_at+1,1,base) };
        sequence(text,original,kinds,seq,level,max(level,prev)&1,max(level,next)&1,brackets,out);
    }

    // L1, with the dropped characters taking the level before them.
    var trailing = true;
    var i = n;
    while i > 0 {
        i -= 1;
        let k = original[i] as i64;
        if k == ucd::BC_B || k == ucd::BC_S { out[i] = base as! u8; trailing = true; }
        else if k == ucd::BC_WS || is_isolate(k) || k == ucd::BC_PDI { if trailing { out[i] = base as! u8; } }
        else if !is_dropped(k) { trailing = false; }
        else if trailing { out[i] = base as! u8; }
    }
    var last = base as! u8;
    for j in n {
        if is_dropped(original[j]) { out[j] = last; } else { last = out[j]; }
    }
}

fn neighbor(kinds: const u8[:], embedded: const u8[:], from: i64, step: i64, base: i64) -> i64 {
    var i = from;
    while i >= 0 && i < kinds.len {
        if kinds[i] != REMOVED { return embedded[i]; }
        i += step;
    }
    return base;
}

// Rules X1 to X9.
fn explicit(kinds: u8[:], pairs: const i32[:], base: i64, out: u8[:]) {
    var stack: Embedding[>..<] = [];
    stack.push(Embedding {level:base as! u8,forced:REMOVED,isolate:false});
    var over_isolates: i64 = 0;
    var over_embeddings: i64 = 0;
    var valid: i64 = 0;
    for i in kinds.len {
        var k = kinds[i] as i64;
        let top = stack[stack.len-1];
        let level = top.level as i64;
        if k >= ucd::BC_LRE && k <= ucd::BC_RLO && k != ucd::BC_PDF {
            let rtl = k == ucd::BC_RLE || k == ucd::BC_RLO;
            let next = if rtl { (level+1)|1 } else { (level+2)&~1 };
            if next <= MAX_DEPTH && over_isolates == 0 && over_embeddings == 0 {
                let forced = if k == ucd::BC_LRO { ucd::BC_L as! u8 } else if k == ucd::BC_RLO { ucd::BC_R as! u8 } else { REMOVED };
                stack.push(Embedding {level:next as! u8,forced:forced,isolate:false});
            } else if over_isolates == 0 { over_embeddings += 1; }
            out[i] = level as! u8;
            kinds[i] = REMOVED;
        } else if is_isolate(k) {
            out[i] = top.level;
            if top.forced != REMOVED { kinds[i] = top.forced; }
            var rtl = k == ucd::BC_RLI;
            if k == ucd::BC_FSI {
                let end = if pairs[i] < 0 { kinds.len } else { (pairs[i] as i64)-1 };
                rtl = first_strong(kinds,pairs,i+1,end) == 1;
            }
            let next = if rtl { (level+1)|1 } else { (level+2)&~1 };
            if next <= MAX_DEPTH && over_isolates == 0 && over_embeddings == 0 {
                valid += 1;
                stack.push(Embedding {level:next as! u8,forced:REMOVED,isolate:true});
            } else { over_isolates += 1; }
        } else if k == ucd::BC_PDI {
            if over_isolates > 0 { over_isolates -= 1; }
            else if valid > 0 {
                over_embeddings = 0;
                while !stack[stack.len-1].isolate { stack.pop(); }
                stack.pop();
                valid -= 1;
            }
            let now = stack[stack.len-1];
            out[i] = now.level;
            if now.forced != REMOVED { kinds[i] = now.forced; }
        } else if k == ucd::BC_PDF {
            if over_isolates == 0 {
                if over_embeddings > 0 { over_embeddings -= 1; }
                else if !top.isolate && stack.len >= 2 { stack.pop(); }
            }
            out[i] = level as! u8;
            kinds[i] = REMOVED;
        } else if k == ucd::BC_B { out[i] = base as! u8; }
        else if k == ucd::BC_BN { out[i] = level as! u8; kinds[i] = REMOVED; }
        else {
            out[i] = top.level;
            if top.forced != REMOVED { kinds[i] = top.forced; }
        }
    }
}

struct Bracket { open: i32, close: i32 }

// Rules W1 to W7, N0 to N2, I1 and I2 on one isolating run sequence.
fn sequence(text: const u32[:], original: const u8[:], kinds: u8[:], seq: const i32[:], level: i64,
            sos: i64, eos: i64, brackets: Bracket[>..]&, out: u8[:]) {
    let before = if sos == 1 { ucd::BC_R } else { ucd::BC_L };
    var last = before;          // W1's previous class
    var strong = before;        // W2 and W7's last strong class
    var number: i64 = -1;       // W4's class when a number was just before
    var pending: i64 = -1;      // first of a run of ET not next to a number
    var mixed = false;
    for i,j in seq {
        var k = kinds[i] as i64;
        if k == ucd::BC_NSM { k = if is_isolate(last) || last == ucd::BC_PDI { ucd::BC_ON } else { last }; }
        last = k;
        if is_strong(k) { strong = k; }
        if k == ucd::BC_EN && strong == ucd::BC_AL { k = ucd::BC_AN; }
        if k == ucd::BC_AL { k = ucd::BC_R; }
        kinds[i] = k as! u8;
    }
    // W4 to W7 on the results.
    strong = before;
    for i,j in seq {
        var k = kinds[i] as i64;
        if k == ucd::BC_ES || k == ucd::BC_CS {
            let next = if j+1 < seq.len { kinds[seq[j+1]] as i64 } else { -1 };
            if number == ucd::BC_EN && next == ucd::BC_EN { k = ucd::BC_EN; }
            else if k == ucd::BC_CS && number == ucd::BC_AN && next == ucd::BC_AN { k = ucd::BC_AN; }
            else { k = ucd::BC_ON; }
            number = -1;
        } else { number = if k == ucd::BC_EN || k == ucd::BC_AN { k } else { -1 }; }
        if k == ucd::BC_ET {
            if j > 0 && was_number(kinds[seq[j-1]]) { k = NUMBER; }
            else { if pending < 0 { pending = j; } k = ucd::BC_ON; }
        } else {
            if k == ucd::BC_EN {
                if pending >= 0 { for p in seq[pending..j] { kinds[p] = NUMBER as! u8; } }
                k = NUMBER;
            }
            pending = -1;
        }
        kinds[i] = k as! u8;
    }
    for i in seq {
        let k = kinds[i] as i64;
        if k == ucd::BC_L || k == ucd::BC_R { strong = k; }
        else if k == NUMBER { kinds[i] = (if strong == ucd::BC_L { ucd::BC_L } else { ucd::BC_EN }) as! u8; }
        if is_neutral(kinds[i]) { mixed = true; }
    }
    if mixed {
        let own = if level&1 == 1 { ucd::BC_R } else { ucd::BC_L };
        pair_brackets(text,original,kinds,seq,own,before,brackets);
        // N1 and N2
        var side = before;
        var j: i64 = 0;
        while j < seq.len {
            let k = kinds[seq[j]] as i64;
            if !is_neutral(k) { side = direction(k); j += 1; continue; }
            var end = j;
            while end < seq.len && is_neutral(kinds[seq[end]]) { end += 1; }
            let next = if end < seq.len { direction(kinds[seq[end]]) } else if eos == 1 { ucd::BC_R } else { ucd::BC_L };
            let to = if side == next { side } else { own };
            for i in seq[j..end] { kinds[i] = to as! u8; }
            j = end;
        }
    }
    for i in seq {
        let k = kinds[i] as i64;
        if level&1 == 0 {
            if k == ucd::BC_R { out[i] = (level+1) as! u8; }
            else if k != ucd::BC_L { out[i] = (level+2) as! u8; }
        } else if k != ucd::BC_R { out[i] = (level+1) as! u8; }
    }
}

// A European number, or a terminator next to one, until W7 has run.
const NUMBER: i64 = 64;
inline fn was_number(k: i64) -> bool { return k == NUMBER; }
inline fn direction(k: i64) -> i64 { return if k == ucd::BC_L { k } else { ucd::BC_R }; }

fn canonical_bracket(cp: i64) -> i64 {
    return if cp == 0x2329 { 0x3008 } else if cp == 0x232A { 0x3009 } else { cp };
}

// Rule N0.
fn pair_brackets(text: const u32[:], original: const u8[:], kinds: u8[:], seq: const i32[:], own: i64, before: i64,
                 brackets: Bracket[>..]&) {
    var wanted: i64[63] = [0;63];
    var places: i32[63] = [0;63];
    var depth: i64 = 0;
    brackets.clear();
    for i,j in seq {
        if kinds[i] != ucd::BC_ON { continue; }
        let cp = text[i] as i64;
        let flags = ucd::flags_of(ucd::record(cp));
        if flags&ucd::BRACKET_OPEN != 0 {
            if depth == 63 { break; }
            wanted[depth] = canonical_bracket(ucd::mirror(cp));
            places[depth] = j as! i32;
            depth += 1;
        } else if flags&ucd::BRACKET_CLOSE != 0 {
            let c = canonical_bracket(cp);
            var d = depth;
            while d > 0 {
                d -= 1;
                if wanted[d] != c { continue; }
                brackets.push(Bracket {open:places[d],close:j as! i32});
                depth = d;
                break;
            }
        }
    }
    if brackets.len == 0 { return; }
    sort(brackets) { a, b => a.open < b.open };
    // Each strong character is seen by at most 63 nested pairs.
    var context = before;
    var seen: i64 = 0;
    for b in brackets {
        while seen < b.open {
            let k = kinds[seq[seen]] as i64;
            if !is_neutral(k) { context = direction(k); }
            seen += 1;
        }
        var other = false;
        var same = false;
        for i in seq[b.open+1..b.close] {
            let k = kinds[i] as i64;
            if is_neutral(k) { continue; }
            if direction(k) == own { same = true; break; }
            other = true;
        }
        if !same && !other { continue; }
        let to = if same || context == own { own } else { context };
        for end in [b.open,b.close] {
            kinds[seq[end]] = to as! u8;
            // Marks after a bracket follow it.
            for i in seq[end+1..] {
                if original[i] != ucd::BC_NSM { break; }
                kinds[i] = to as! u8;
            }
        }
    }
}

// Rule L2: the characters of one line, left to right, given their levels.
fn visual_order(line: const u8[:], out: i32[>..]&) {
    let from = out.len;
    var high: i64 = 0;
    var low: i64 = 255;
    for l,i in line {
        out.push(i as! i32);
        high = max(high,l as i64);
        if l&1 == 1 { low = min(low,l as i64); }
    }
    var level = high;
    while level >= low {
        var i: i64 = 0;
        while i < line.len {
            if line[i] < level { i += 1; continue; }
            var end = i;
            while end < line.len && line[end] >= level { end += 1; }
            reverse(out[from+i..from+end]);
            i = end;
        }
        level -= 1;
    }
}
