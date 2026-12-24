// Lists by table: a value is {row, how many elements are left}. A row has the count, the length and where the
// elements are. They are kept from the last to the first, so the front grows. All that is in blocks can move.
#![allow(static_mut_refs, dangerous_implicit_autorefs)]
use std::time::Instant;
type P = *mut u8;
const STAT: bool = cfg!(stat);
/// Where the elements with `lo < left <= hi` of a row are: at `base + left * step`. As a TLB, for lists.
#[derive(Clone, Copy)] struct Near { row: u32, lo: u32, hi: u32, step: i32, base: usize }
static mut NEAR: [Near; 64] = [Near { row: 0, lo: 0, hi: 0, step: 0, base: 0 }; 64];
#[inline] unsafe fn forget(i: u32) { let n = &mut NEAR[i as usize & 63]; if n.row == i { n.row = 0; } }
#[inline(never)] unsafe fn find(l: L) { let x = r(l.row); let b = x.tail().left;
    let (y, d, most) = if x.kind() == JOIN { let len = x.len(); let s = seg(&mut *(x.data as *mut Index), len - (l.left - b)); let d = (b + len).wrapping_sub(s.e + s.start); (r(s.row), d, s.e) } else { (r(l.row), b, u32::MAX) };
    // `left - d` counts the own elements of y.
    let e = l.left.wrapping_sub(d); let size = if y.text() { 1 } else { 8usize }; let cap = 240 / size as u32;
    let (from, n, slots) = match y.kind() { INLINE => (0, y.len(), &y.data as *const u64 as P), PAGED => { let i = (e - 1) / cap; (i * cap, cap, (*(y.data as *mut Pages)).p[i as usize].add(16)) } DRAFT if y.data & FORWARD == 0 => (0, cap, y.slots()), _ => (0, y.len(), y.slots()) };
    let (step, base) = if y.kind() != INLINE && y.kind() != PAGED && y.data & FORWARD != 0 { (-(size as i32), (slots as usize).wrapping_add(y.len().wrapping_add(d) as usize * size)) }
        else { (size as i32, (slots as usize).wrapping_sub((d as usize + from as usize + 1) * size)) };
    NEAR[l.row as usize & 63] = Near { row: l.row, lo: d + from, hi: d + (from + n).min(most), step, base }; }
/// The first element and the rest, as get_list does.
#[inline(always)] unsafe fn pop(l: L) -> (u64, L) { loop { let n = &NEAR[l.row as usize & 63];
    if n.row == l.row && l.left > n.lo && l.left <= n.hi { let p = n.base.wrapping_add((l.left as isize * n.step as isize) as usize); let v = if n.step & 7 == 0 { *(p as *const u64) } else { *(p as *const u8) as u64 };
        return (v, if l.left - 1 > n.lo { L { row: l.row, left: l.left - 1 } } else { tl(l) }); }
    find(l); } }
#[derive(Clone, Copy, PartialEq, Debug)] struct L { row: u32, left: u32 }
const NIL: L = L { row: 0, left: 0 };
/// info: kind (4 bits) and own elements (28 bits).
#[derive(Clone, Copy)] #[repr(C)] struct Row { count: u32, info: u32, data: u64 }
const INLINE: u32 = 0; const EXACT: u32 = 1; const DRAFT: u32 = 2; const PAGED: u32 = 3; const JOIN: u32 = 4; const KIND: u32 = 7; const TEXT: u32 = 8;
// EXACT: tail, slots (tail only if LINKED). DRAFT: 16 bytes (tail, forward) and 240 of slots. PAGED: Pages. JOIN: Index.
const LINK: u64 = 1 << 63; const FORWARD: u64 = 1 << 62; const ADDR: u64 = (1 << 48) - 1;
struct Pages { tail: L, p: Vec<P> }
#[derive(Clone, Copy)] struct Seg { row: u32, e: u32, start: u32 }
struct Index { tail: L, first: usize, hint: usize, segs: Vec<Seg> }
static mut T: *mut Row = std::ptr::null_mut(); static mut TOP: u32 = 1; static mut FREE: u32 = 0; static mut ROWS: i64 = 0;
static mut COUNTS: u64 = 0; static mut WORDS: u64 = 0; static mut CLOCK: u32 = 0; static mut RECENT: [(u32, u32); 256] = [(0, 0); 256]; static mut OPEN: Vec<(u32, u32)> = Vec::new();
// ---- Blocks: pages of 64 KB with blocks of one size
#[repr(C)] struct Head { free: P, size: u32, used: u32, fresh: u32, listed: bool, leaving: bool }
static mut AVAIL: [Vec<*mut Head>; 17] = [const { Vec::new() }; 17]; static mut PAGES: Vec<*mut Head> = Vec::new(); static mut BIG: i64 = 0; static mut EMPTY: Vec<P> = Vec::new();
const PS: usize = 65536; fn layout() -> std::alloc::Layout { std::alloc::Layout::from_size_align(PS, PS).unwrap() }
#[inline] unsafe fn head(p: P) -> *mut Head { (p as usize & !(PS - 1)) as *mut Head }
#[inline] unsafe fn alloc(n: usize) -> P { let c = n.div_ceil(16); loop {
    let Some(&h) = AVAIL[c].last() else { let h = EMPTY.pop().unwrap_or_else(|| std::alloc::alloc(layout())) as *mut Head; *h = Head { free: std::ptr::null_mut(), size: c as u32 * 16, used: 0, fresh: 256, listed: true, leaving: false }; AVAIL[c].push(h); PAGES.push(h); continue };
    if (*h).leaving { AVAIL[c].pop(); (*h).listed = false; continue; }
    if !(*h).free.is_null() { let p = (*h).free; (*h).free = *(p as *mut P); (*h).used += 1; return p; }
    if (*h).fresh as usize + c * 16 <= PS { let p = (h as P).add((*h).fresh as usize); (*h).fresh += c as u32 * 16; (*h).used += 1; return p; }
    AVAIL[c].pop(); (*h).listed = false; } }
#[inline] unsafe fn free(p: P) { let h = head(p); *(p as *mut P) = (*h).free; (*h).free = p; (*h).used -= 1; if !(*h).listed && !(*h).leaving { (*h).listed = true; AVAIL[(*h).size as usize / 16].push(h); } }
unsafe fn live() -> i64 { PAGES.iter().map(|h| ((**h).used * (**h).size) as i64).sum::<i64>() + ROWS * 16 + BIG }
// ---- Rows
#[inline] unsafe fn r(i: u32) -> &'static mut Row { &mut *T.add(i as usize) }
impl Row { #[inline] fn kind(&self) -> u32 { self.info >> 28 & KIND } #[inline] fn text(&self) -> bool { self.info >> 28 & TEXT != 0 } #[inline] fn len(&self) -> u32 { self.info & 0xfffffff }
    #[inline] fn set_len(&mut self, n: u32) { self.info = self.info & 0xf0000000 | n } #[inline] fn ptr(&self) -> P { (self.data & ADDR) as P }
    #[inline] unsafe fn tail(&self) -> L { match self.kind() { INLINE => NIL, PAGED => (*(self.data as *mut Pages)).tail, JOIN => (*(self.data as *mut Index)).tail, _ => if self.data & LINK != 0 { *(self.ptr() as *mut L) } else { NIL } } }
    /// Where the slots of a block start.
    #[inline] unsafe fn slots(&self) -> P { if self.kind() == DRAFT { self.ptr().add(16) } else if self.data & LINK != 0 { self.ptr().add(8) } else { self.ptr() } } }
#[inline] unsafe fn row(kind: u32, len: u32, data: u64) -> u32 { let i = if FREE != 0 { let i = FREE; FREE = r(i).data as u32; i } else { TOP += 1; TOP - 1 }; *r(i) = Row { count: 1, info: kind << 28 | len, data }; ROWS += 1; RECENT[i as usize & 255] = (i, CLOCK); i }
#[inline] unsafe fn inc(l: L) { if l.left > 0 { r(l.row).count += 1; if STAT { COUNTS += 1; } } }
#[inline] unsafe fn drop_l(l: L) { if l.left > 0 { let x = r(l.row); if x.count > 1 { x.count -= 1; if STAT { COUNTS += 1; } } else { bury(l.row); } } }
#[inline(never)] unsafe fn bury(i: u32) { let mut todo: Vec<u32> = vec![]; let mut i = i; loop {
    let x = r(i); if STAT { COUNTS += 1; } x.count -= 1; if x.count == 0 { forget(i); let t = x.tail();
        match x.kind() { INLINE => {} PAGED => { let b = Box::from_raw(x.data as *mut Pages); BIG -= 32 + 8 * b.p.capacity() as i64; for p in &b.p { free(*p); } }
            JOIN => { let b = Box::from_raw(x.data as *mut Index); BIG -= 48 + 12 * b.segs.capacity() as i64; todo.extend(b.segs[b.first..].iter().map(|s| s.row)); } _ => free(x.ptr()) }
        ROWS -= 1; x.data = FREE as u64; FREE = i; if t.left > 0 { i = t.row; continue; } }
    match todo.pop() { Some(x) => i = x, None => return } } }
#[inline] unsafe fn at(p: P, text: bool, i: usize) -> u64 { if text { *p.add(i) as u64 } else { *(p as *mut u64).add(i) } }
#[inline] unsafe fn set(p: P, text: bool, i: usize, v: u64) { if text { *p.add(i) = v as u8 } else { *(p as *mut u64).add(i) = v } if STAT { WORDS += 1; } }
/// The own element of a row that has `e` elements from it to the end.
#[inline] unsafe fn own(x: &Row, e: u32) -> u64 { let i = e as usize - 1; let t = x.text(); match x.kind() {
    INLINE => at(&x.data as *const u64 as P, t, i),
    PAGED => { let n = if t { 240 } else { 30 }; at((*(x.data as *mut Pages)).p[i / n].add(16), t, i % n) }
    _ => at(x.slots(), t, if x.data & FORWARD != 0 { x.len() as usize - e as usize } else { i }) } }
#[inline] unsafe fn seg(q: &mut Index, pos: u32) -> Seg { let s = q.segs[q.hint]; if pos >= s.start && pos - s.start < s.e { return s; }
    q.hint = if pos >= s.start && q.hint + 1 < q.segs.len() && pos - q.segs[q.hint + 1].start < q.segs[q.hint + 1].e { q.hint + 1 } else { q.segs.partition_point(|s| s.start <= pos) - 1 }; q.segs[q.hint] }
#[inline] unsafe fn nth(l: L, back: u32) -> u64 { let x = r(l.row); let e = l.left - back - x.tail().left; if x.kind() == JOIN { let pos = x.len() - e; let s = seg(&mut *(x.data as *mut Index), pos); own(r(s.row), s.e - (pos - s.start)) } else { own(x, e) } }
#[inline] unsafe fn hd(l: L) -> u64 { nth(l, 0) }
#[inline(never)] unsafe fn tl(l: L) -> L { let x = r(l.row); if x.count == 1 { forget(l.row); } let left = l.left - 1; let t = x.tail(); if left == t.left { inc(t); drop_l(l); return t; }
    if x.count == 1 { if x.kind() == PAGED { let q = &mut *(x.data as *mut Pages); let e = left - t.left; let n = if x.text() { 240 } else { 30 }; if e % n == 0 { while q.p.len() as u32 > e / n { free(q.p.pop().unwrap()); } x.set_len(e); } }
        else if x.kind() == JOIN { let q = &mut *(x.data as *mut Index); let pos = x.len() - (left - t.left); while q.segs[q.first].start + q.segs[q.first].e <= pos { let s = q.segs[q.first]; q.first += 1; drop_l(L { row: s.row, left: 1 }); } } }
    L { row: l.row, left } }
unsafe fn hot(i: u32) -> bool { let (a, t) = RECENT[i as usize & 255]; a == i && CLOCK.wrapping_sub(t) < 1000 }
#[inline] unsafe fn cons(v: u64, t: L) -> L { CLOCK = CLOCK.wrapping_add(10); let text = v < 256;
    if t.left > 0 { let x = r(t.row); if x.count == 1 && x.data & FORWARD == 0 && x.kind() == DRAFT && (text || !x.text()) { let e = t.left - x.tail().left; if e < if x.text() { 240 } else { 30 } { set(x.ptr().add(16), x.text(), e as usize, v); x.set_len(e + 1); return L { row: t.row, left: t.left + 1 }; } } }
    grow(v, t) }
#[inline(never)] unsafe fn grow(v: u64, t: L) -> L { let text = v < 256;
    if t.left == 0 { return L { row: row(if text { TEXT } else { 0 } | INLINE, 1, v), left: 1 }; }
    forget(t.row); let x = r(t.row); let up = L { row: t.row, left: t.left + 1 }; let base = x.tail();
    let e = (t.left - base.left) as usize; let cap = if x.text() { 240 } else { 30 };
    if x.count > 1 || x.kind() == JOIN || (x.kind() != INLINE && x.kind() != PAGED && x.data & FORWARD != 0) || (!text && x.text() && (e >= 30 || x.kind() == PAGED)) {
        let p = alloc(16); *(p as *mut L) = t; set(p.add(8), text, 0, v); if STAT { WORDS += 1; } return L { row: row(if text { TEXT } else { 0 } | EXACT, 1, p as u64 | LINK), left: up.left }; }
    if x.kind() == PAGED { let q = &mut *(x.data as *mut Pages); while q.p.len() > e.div_ceil(cap) { free(q.p.pop().unwrap()); } if q.p.len() == e / cap { BIG -= 8 * q.p.capacity() as i64; q.p.push(alloc(256)); BIG += 8 * q.p.capacity() as i64; } set(q.p[e / cap].add(16), x.text(), e % cap, v); x.set_len(e as u32 + 1); return up; }
    if e == cap && (text || !x.text()) { // full: the draft becomes the first page
        let mut p = x.ptr(); if x.kind() != DRAFT { p = alloc(256); std::ptr::copy_nonoverlapping(x.slots(), p.add(16), 240); if STAT { WORDS += 30; } free(x.ptr()); }
        let q = alloc(256); set(q.add(16), x.text(), 0, v); let b = Box::new(Pages { tail: base, p: vec![p, q] }); BIG += 32 + 8 * b.p.capacity() as i64; x.data = Box::into_raw(b) as u64; x.info = (x.info >> 28 & TEXT | PAGED) << 28 | e as u32 + 1; return up; }
    let (inside, room) = if x.kind() == INLINE { (true, 8) } else { (false, (*head(x.ptr())).size as usize - if x.kind() == DRAFT { 16 } else if x.data & LINK != 0 { 8 } else { 0 }) };
    let convert = x.text() && !text; let size = if x.text() && !convert { 1 } else { 8 };
    if !convert && (e + 1) * size <= room { let p = if inside { &mut x.data as *mut u64 as P } else { x.slots() }; set(p, x.text(), e, v); x.set_len(e as u32 + 1); return up; }
    // A bigger block: a draft for a list being built, the exact size for one that grows now and then.
    let link = base.left > 0; let draft = hot(t.row); let off = if draft { 16 } else if link { 8 } else { 0 };
    let p = alloc(if draft { 256 } else { off + (e + 1) * size }); if link { *(p as *mut L) = base; }
    let nt = x.text() && !convert; let old = *x;
    if convert || inside { for i in 0..e { set(p.add(off), nt, i, own(&old, i as u32 + 1)); } } else { std::ptr::copy_nonoverlapping(old.slots(), p.add(off), e * size); if STAT { WORDS += (e * size).div_ceil(8) as u64; } }
    set(p.add(off), nt, e, v); if !inside { free(old.ptr()); }
    x.data = p as u64 | if link { LINK } else { 0 }; x.info = (if nt { TEXT } else { 0 } | if draft { DRAFT } else { EXACT }) << 28 | e as u32 + 1;
    RECENT[t.row as usize & 255] = (t.row, CLOCK); if draft { OPEN.push((t.row, 0)); } up }
/// The pieces of a list, each with one more owner, until its last tail.
unsafe fn pieces(q: &mut Index, total: &mut u32, mut l: L) { while l.left > 0 { let x = r(l.row); let t = x.tail(); let e = l.left - t.left;
    if x.kind() == JOIN { let y = &*(x.data as *mut Index); let pos = x.len() - e; for s in &y.segs[y.first..] { if s.start + s.e > pos { let cut = pos.saturating_sub(s.start); push(q, total, s.row, s.e - cut); } } } else { push(q, total, l.row, e); } l = t; } }
unsafe fn push(q: &mut Index, total: &mut u32, i: u32, e: u32) { r(i).count += 1; if STAT { COUNTS += 1; } BIG -= 12 * q.segs.capacity() as i64; q.segs.push(Seg { row: i, e, start: *total }); BIG += 12 * q.segs.capacity() as i64; *total += e; if STAT { WORDS += 2; } }
/// a ++ b. Takes both.
unsafe fn cat(a: L, b: L) -> L { if a.left == 0 { return b; } if b.left == 0 { return a; }
    if a.left <= 8 && b.left > 1 { let mut l = b; for k in (0..a.left).rev() { l = cons(look(a, k), l); } drop_l(a); return l; }
    let x = r(a.row); let j = if x.count == 1 && x.kind() == JOIN { a } else {
        let mut q = Box::new(Index { tail: NIL, first: 0, hint: 0, segs: Vec::new() }); BIG += 48; let mut n = 0; pieces(&mut q, &mut n, a); drop_l(a); if STAT { WORDS += 4; } L { row: row(JOIN, n, Box::into_raw(q) as u64), left: n } };
    forget(j.row); let x = r(j.row); let q = &mut *(x.data as *mut Index); let mut n = x.len();
    if q.tail.left > 0 { let t = std::mem::replace(&mut q.tail, NIL); pieces(q, &mut n, t); drop_l(t); }
    let y = r(b.row); let plain = y.kind() != JOIN && y.tail().left == 0;
    if b.left <= 8 { let text = (0..b.left).all(|k| look(b, k) < 256); let s = q.segs.last_mut().unwrap(); let z = r(s.row);
        let mut open = z.count == 1 && z.kind() == DRAFT && z.data & FORWARD != 0 && s.e == z.len() && z.text() == text && z.len() + b.left <= if text { 240 } else { 30 };
        if !open && z.count == 1 && z.kind() == DRAFT && z.data & FORWARD != 0 && z.len() < 30 && z.text() && !text { let v: Vec<u64> = (0..z.len()).map(|k| own(z, z.len() - k)).collect(); z.info &= !(TEXT << 28); for (k, v) in v.iter().enumerate() { set(z.slots(), false, k, *v); } open = s.e == z.len() && z.len() + b.left <= 30; }
        let i = if open { s.row } else { let p = alloc(256); let i = row(DRAFT | if text { TEXT } else { 0 }, 0, p as u64 | FORWARD); push(q, &mut n, i, 0); r(i).count = 1; OPEN.push((i, 0)); i };
        let z = r(i); let m = z.len(); for k in 0..b.left { set(z.slots(), z.text(), (m + k) as usize, look(b, k)); } z.set_len(m + b.left); q.segs.last_mut().unwrap().e += b.left; n += b.left; drop_l(b);
    } else if plain { push(q, &mut n, b.row, b.left); drop_l(b); } else { q.tail = b; if STAT { WORDS += 1; } }
    x.set_len(n); L { row: j.row, left: j.left + b.left } }
/// Once a second: a draft that did not change since the last time takes its exact size.
unsafe fn cool() { for n in &mut NEAR { n.row = 0; } let mut keep = vec![]; for (i, seen) in std::mem::take(&mut OPEN) { let x = r(i); if x.count == 0 || x.kind() != DRAFT { continue; } if x.len() != seen { keep.push((i, x.len())); continue; }
    let link = x.data & LINK != 0; let off = if link { 8 } else { 0 }; let n = x.len() as usize * if x.text() { 1 } else { 8 }; if off + n > 224 { continue; }
    let p = alloc(off + n); if link { *(p as *mut L) = x.tail(); } std::ptr::copy_nonoverlapping(x.slots(), p.add(off), n); free(x.ptr()); x.data = x.data & !ADDR | p as u64; x.info = x.info & !(KIND << 28) | EXACT << 28; } OPEN = keep; }
/// Empty the pages with less than half in use: only the rows change.
unsafe fn compact() { for n in &mut NEAR { n.row = 0; } for h in &PAGES { if ((**h).used * (**h).size) as usize * 2 < PS { (**h).leaving = true; } }
    for i in 1..TOP { let x = r(i); if x.count == 0 { continue; } match x.kind() { EXACT | DRAFT => { if (*head(x.ptr())).leaving { let old = x.ptr(); x.data = x.data & !ADDR | shift(old) as u64; } } PAGED => for p in (*(x.data as *mut Pages)).p.iter_mut() { if (*head(*p)).leaving { *p = shift(*p); } }, _ => {} } }
    for a in &mut AVAIL { a.retain(|h| !(**h).leaving); }
    PAGES.retain(|h| { let gone = (**h).leaving; if gone { assert!((**h).used == 0); std::alloc::dealloc(*h as P, layout()); } !gone }); }
unsafe fn shift(old: P) -> P { let n = (*head(old)).size as usize; let p = alloc(n); std::ptr::copy_nonoverlapping(old, p, n); free(old); p }
unsafe fn make(v: &[u64]) -> L { let mut l = NIL; for x in v.iter().rev() { l = cons(*x, l); } l }
unsafe fn items(l: L) -> Vec<u64> { let mut v = vec![]; inc(l); let mut l = l; while l.left > 0 { let (h, t) = pop(l); v.push(h); l = t; } v }
unsafe fn look(mut l: L, mut k: u32) -> u64 { loop { let t = r(l.row).tail(); if l.left - k > t.left { return nth(l, k); } k -= l.left - t.left; l = t; } }
unsafe fn peek(l: L) -> Vec<u64> { (0..l.left).map(|k| look(l, k)).collect() }

unsafe fn model(seed: u64, steps: u64) -> u64 { let mut s = seed; let mut q = |n: u64| { s ^= s << 13; s ^= s >> 7; s ^= s << 17; s % n };
    let mut all: Vec<(L, Vec<u64>)> = vec![]; let mut checks = 0;
    for step in 0..steps { let k = all.len() as u64; let base = if q(2) == 0 { 0 } else { 1000 };
        match q(16) {
            0 | 1 => { let n = [1, 2, 5, 9, 29, 30, 31, 70, 239, 240, 241, 300][q(12) as usize]; let v: Vec<u64> = (0..n).map(|x| if q(40) == 0 { 5000 + x } else { base + x % 200 }).collect(); all.push((make(&v), v)); }
            2 | 3 if k > 0 => { let (l, v) = all[q(k) as usize].clone(); inc(l); all.push((l, v)); }
            4 | 5 if k > 1 => { let (x, vx) = all.swap_remove(q(k) as usize); let (y, vy) = all.swap_remove(q(k - 1) as usize); if vx.len() + vy.len() > 1500 { drop_l(x); drop_l(y); continue; } let mut v = vx; v.extend(vy); all.push((cat(x, y), v)); }
            6 | 7 if k > 0 => { let (mut l, mut v) = all.swap_remove(q(k) as usize); for x in 0..q(60) { let e = if q(20) == 0 { 7000 } else { base + x }; v.push(e); l = cat(l, make(&[e])); } all.push((l, v)); }
            8 | 9 if k > 0 => { let (mut l, mut v) = all.swap_remove(q(k) as usize); let n = (q(80) as usize).min(v.len()); for _ in 0..n { l = pop(l).1; } v.drain(..n); all.push((l, v)); }
            10 | 11 if k > 0 => { let (mut l, mut v) = all.swap_remove(q(k) as usize); for _ in 0..q(4) { if q(2) == 0 { CLOCK = CLOCK.wrapping_add(5000); } let e = base + q(9); v.insert(0, e); l = cons(e, l); } all.push((l, v)); }
            12 => if q(4) == 0 { cool() }, 13 => if q(40) == 0 { compact() },
            _ if k > 12 => { let (l, _) = all.swap_remove(q(k) as usize); drop_l(l); }
            _ => {} }
        if step % 16 == 0 { for (l, v) in &all { assert!(l.left as usize == v.len() && items(*l) == *v && peek(*l) == *v, "seed {seed} step {step}"); checks += 1; } } }
    for (l, _) in all.drain(..) { drop_l(l); } assert!(ROWS == 0 && live() == 0, "left {} {}", ROWS, live()); checks }
fn main() { unsafe {
    T = std::alloc::alloc(std::alloc::Layout::array::<Row>(1 << 25).unwrap()) as *mut Row; for i in 0..1 { *r(i) = Row { count: 0, info: 0, data: 0 }; }
    let mut c = 0; for seed in 1..=8u64 { c += model(seed * 88172645463325252, 60_000); } println!("model: {c} lists compared, nothing left");
    for base in [1000u64, 0] { for n in [1u64, 2, 5, 10, 30, 100, 1_000_000] { let v: Vec<u64> = (0..n).map(|i| base + (i & 127)).collect(); let l = make(&v); let build = live(); for _ in 0..3 { cool(); } let rest = live(); drop_l(l);
        let rounds = 10_000_000 / n; let mut best = f64::MAX; for _ in 0..3 { let t = Instant::now(); let mut s = 0; for _ in 0..rounds { let mut l = NIL; for i in 0..n { l = cons(std::hint::black_box(base + (i & 127)), l); } let mut m = NIL; while l.left > 0 { let (h, t) = pop(l); m = cons(h ^ 1, m); l = t; } while m.left > 0 { let (h, t) = pop(m); s += h; m = t; } OPEN.clear(); } std::hint::black_box(s); best = best.min(t.elapsed().as_nanos() as f64 / (rounds * n) as f64); }
        println!("{} n={n}: building {build} B, at rest {rest} B, Erlang {} B, {best:.1} ns", if base == 0 { "text" } else { "numbers" }, 16 * n); } }
    let v: Vec<u64> = (1000..2000).collect(); let a = make(&v); let b = make(&v); let mut z = 0;
    let zero = || { COUNTS = 0; WORDS = 0; Instant::now() }; let show = |s: &str, t: Instant, n: u64| println!("{s}: {:.2} us, {} count writes, {} words", t.elapsed().as_nanos() as f64 / 1000.0 / n as f64, COUNTS / n, WORDS / n);
    let t = zero(); for _ in 0..10000 { inc(a); inc(b); let x = std::hint::black_box(cat(a, b)); drop_l(x); } show("A ++ B 1000 + 1000 kept", t, 10000);
    let t = zero(); for _ in 0..10000 { inc(a); inc(b); let mut x = cat(a, b); while x.left > 0 { let (h, t) = pop(x); z += h; x = t; } } show("A ++ B and read", t, 10000);
    let t = zero(); for _ in 0..10000 { inc(a); let mut x = a; while x.left > 0 { let (h, t) = pop(x); z += h; x = t; } } show("read a kept list", t, 10000);
    for n in [1000u64, 10_000, 100_000] { let t = zero(); let mut l = NIL; for i in 0..n { l = cat(l, make(&[i + 1000])); } show(&format!("Acc ++ [X] {n}"), t, 1); println!("   {} B", live()); assert!(items(l).len() as u64 == n); drop_l(l); }
    std::hint::black_box(z);
    // A million small lists, nine of ten freed at random.
    let pages = || PAGES.len() * PS / 1024 / 1024; let mut all: Vec<L> = (0..1_000_000u64).map(|i| make(&[i + 1000, i + 1001, i + 1002, i + 1003])).collect(); cool(); cool(); OPEN.clear(); compact(); let full = pages();
    let mut s = 1u64; let mut kept = vec![]; for l in all.drain(..) { s ^= s << 13; s ^= s >> 7; s ^= s << 17; if s % 10 == 0 { kept.push(l) } else { drop_l(l) } }
    let sparse = pages(); let t = Instant::now(); compact(); println!("fragmentation: {full} MB full, {sparse} MB after freeing 90%, {} MB after moving ({:.1} ms)", pages(), t.elapsed().as_secs_f64() * 1000.0);
    assert!(kept.iter().all(|l| { let v = items(*l); v.len() == 4 && v[3] == v[0] + 3 }));
} }
