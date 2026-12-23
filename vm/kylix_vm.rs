// ============================================================================
// Kylix VM - File 1 of 2: BEAM Engine (Terms, Loader, Scheduler, Interpreter)
// Pure Rust std, zero external crates, Erlang/OTP 29 .beam compatible.
// ============================================================================

#![allow(dead_code, unused_variables, unused_assignments)]

mod kylix_bif;
mod kylix_dist;

use std::cell::RefCell;
use std::cmp::Ordering;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::env;
use std::fs::{self, File};
use std::io::Read;
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::PathBuf;
use std::rc::Rc;
use std::time::{Duration, Instant};

// ============================================================================
// 1. Arbitrary-Precision Signed Integer (BigInt)
// ============================================================================

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BigInt {
    pub neg: bool,
    pub limbs: Vec<u32>, // little-endian base 2^32, no trailing zeros
}

impl BigInt {
    pub fn zero() -> Self { Self { neg: false, limbs: Vec::new() } }

    pub fn from_i128(v: i128) -> Self {
        if v == 0 { return Self::zero(); }
        let neg = v < 0;
        let mag: u128 = if neg { v.wrapping_neg() as u128 } else { v as u128 };
        Self::from_u128(neg, mag)
    }

    pub fn from_u128(neg: bool, mut mag: u128) -> Self {
        if mag == 0 { return Self::zero(); }
        let mut limbs = Vec::new();
        while mag > 0 {
            limbs.push((mag & 0xFFFF_FFFF) as u32);
            mag >>= 32;
        }
        Self { neg, limbs }
    }

    pub fn from_be_unsigned(bytes: &[u8]) -> Self {
        let mut b = Self::zero();
        for &byte in bytes {
            b = b.shl(8).add(&Self::from_i128(byte as i128));
        }
        b.norm();
        b
    }

    pub fn from_be_signed(bytes: &[u8]) -> Self {
        if bytes.is_empty() { return Self::zero(); }
        let neg = (bytes[0] & 0x80) != 0;
        if !neg {
            return Self::from_be_unsigned(bytes);
        }
        // Two's complement: -( (~bytes) + 1 )
        let inv: Vec<u8> = bytes.iter().map(|x| !x).collect();
        let mag = Self::from_be_unsigned(&inv).add(&Self::from_i128(1));
        Self { neg: !mag.is_zero(), limbs: mag.limbs }
    }

    pub fn from_le_unsigned(neg: bool, bytes: &[u8]) -> Self {
        let mut limbs = Vec::new();
        let mut i = 0;
        while i < bytes.len() {
            let mut w: u32 = 0;
            for j in 0..4 {
                if i + j < bytes.len() {
                    w |= (bytes[i + j] as u32) << (8 * j);
                }
            }
            limbs.push(w);
            i += 4;
        }
        let mut r = Self { neg, limbs };
        r.norm();
        r
    }

    pub fn to_le_bytes(&self) -> Vec<u8> {
        if self.is_zero() { return vec![0]; }
        let mut out = Vec::with_capacity(self.limbs.len() * 4);
        for &w in &self.limbs {
            out.push((w & 0xFF) as u8);
            out.push(((w >> 8) & 0xFF) as u8);
            out.push(((w >> 16) & 0xFF) as u8);
            out.push(((w >> 24) & 0xFF) as u8);
        }
        while out.len() > 1 && *out.last().unwrap() == 0 {
            out.pop();
        }
        out
    }

    pub fn to_be_unsigned_bytes(&self) -> Vec<u8> {
        let mut le = self.to_le_bytes();
        le.reverse();
        le
    }

    pub fn is_zero(&self) -> bool { self.limbs.is_empty() }

    pub fn norm(&mut self) {
        while self.limbs.last() == Some(&0) {
            self.limbs.pop();
        }
        if self.limbs.is_empty() {
            self.neg = false;
        }
    }

    pub fn to_i128(&self) -> Option<i128> {
        if self.limbs.len() > 4 { return None; }
        let mut mag: u128 = 0;
        for (i, &w) in self.limbs.iter().enumerate() {
            mag |= (w as u128) << (32 * i);
        }
        if self.neg {
            if mag == (1u128 << 127) {
                Some(i128::MIN)
            } else if mag < (1u128 << 127) {
                Some(-(mag as i128))
            } else {
                None
            }
        } else if mag <= i128::MAX as u128 {
            Some(mag as i128)
        } else {
            None
        }
    }

    pub fn to_f64(&self) -> f64 {
        let mut v = 0.0f64;
        for &w in self.limbs.iter().rev() {
            v = v * 4294967296.0 + (w as f64);
        }
        if self.neg { -v } else { v }
    }

    pub fn neg(&self) -> Self {
        if self.is_zero() { return Self::zero(); }
        Self { neg: !self.neg, limbs: self.limbs.clone() }
    }

    pub fn abs(&self) -> Self {
        Self { neg: false, limbs: self.limbs.clone() }
    }

    fn cmp_mag(a: &[u32], b: &[u32]) -> Ordering {
        if a.len() != b.len() { return a.len().cmp(&b.len()); }
        for i in (0..a.len()).rev() {
            if a[i] != b[i] { return a[i].cmp(&b[i]); }
        }
        Ordering::Equal
    }

    fn add_mag(a: &[u32], b: &[u32]) -> Vec<u32> {
        let n = a.len().max(b.len());
        let mut out = Vec::with_capacity(n + 1);
        let mut carry: u64 = 0;
        for i in 0..n {
            let av = *a.get(i).unwrap_or(&0) as u64;
            let bv = *b.get(i).unwrap_or(&0) as u64;
            let s = av + bv + carry;
            out.push(s as u32);
            carry = s >> 32;
        }
        if carry > 0 { out.push(carry as u32); }
        out
    }

    // Assumes |a| >= |b|
    fn sub_mag(a: &[u32], b: &[u32]) -> Vec<u32> {
        let mut out = Vec::with_capacity(a.len());
        let mut borrow: i64 = 0;
        for i in 0..a.len() {
            let av = a[i] as i64;
            let bv = *b.get(i).unwrap_or(&0) as i64;
            let mut d = av - bv - borrow;
            if d < 0 {
                d += 1i64 << 32;
                borrow = 1;
            } else {
                borrow = 0;
            }
            out.push(d as u32);
        }
        while out.last() == Some(&0) { out.pop(); }
        out
    }

    pub fn add(&self, o: &Self) -> Self {
        if self.neg == o.neg {
            let mut r = Self { neg: self.neg, limbs: Self::add_mag(&self.limbs, &o.limbs) };
            r.norm();
            r
        } else {
            match Self::cmp_mag(&self.limbs, &o.limbs) {
                Ordering::Equal => Self::zero(),
                Ordering::Greater => {
                    let mut r = Self { neg: self.neg, limbs: Self::sub_mag(&self.limbs, &o.limbs) };
                    r.norm();
                    r
                }
                Ordering::Less => {
                    let mut r = Self { neg: o.neg, limbs: Self::sub_mag(&o.limbs, &self.limbs) };
                    r.norm();
                    r
                }
            }
        }
    }

    pub fn sub(&self, o: &Self) -> Self { self.add(&o.neg()) }

    pub fn mul(&self, o: &Self) -> Self {
        if self.is_zero() || o.is_zero() { return Self::zero(); }
        let mut out = vec![0u32; self.limbs.len() + o.limbs.len()];
        for i in 0..self.limbs.len() {
            let mut carry: u64 = 0;
            let a = self.limbs[i] as u64;
            for j in 0..o.limbs.len() {
                let prod = a * (o.limbs[j] as u64) + (out[i + j] as u64) + carry;
                out[i + j] = prod as u32;
                carry = prod >> 32;
            }
            out[i + o.limbs.len()] = carry as u32;
        }
        let mut r = Self { neg: self.neg != o.neg, limbs: out };
        r.norm();
        r
    }

    pub fn bit_len(&self) -> usize {
        if self.limbs.is_empty() { return 0; }
        let top = *self.limbs.last().unwrap();
        (self.limbs.len() - 1) * 32 + (32 - top.leading_zeros() as usize)
    }

    pub fn get_bit(&self, bit: usize) -> bool {
        let w = bit / 32;
        let b = bit % 32;
        if w >= self.limbs.len() { false } else { ((self.limbs[w] >> b) & 1) != 0 }
    }

    pub fn set_bit(&mut self, bit: usize) {
        let w = bit / 32;
        let b = bit % 32;
        if w >= self.limbs.len() { self.limbs.resize(w + 1, 0); }
        self.limbs[w] |= 1u32 << b;
    }

    pub fn shl(&self, shift: usize) -> Self {
        if self.is_zero() || shift == 0 { return self.clone(); }
        let word_shift = shift / 32;
        let bit_shift = shift % 32;
        let mut out = vec![0u32; word_shift + self.limbs.len() + 1];
        let mut carry: u32 = 0;
        for (i, &w) in self.limbs.iter().enumerate() {
            if bit_shift == 0 {
                out[i + word_shift] = w;
            } else {
                out[i + word_shift] = (w << bit_shift) | carry;
                carry = w >> (32 - bit_shift);
            }
        }
        if carry > 0 { out[word_shift + self.limbs.len()] = carry; }
        let mut r = Self { neg: self.neg, limbs: out };
        r.norm();
        r
    }

    pub fn shr_trunc(&self, shift: usize) -> Self {
        if self.is_zero() || shift == 0 { return self.clone(); }
        let word_shift = shift / 32;
        let bit_shift = shift % 32;
        if word_shift >= self.limbs.len() { return Self::zero(); }
        let mut out = vec![0u32; self.limbs.len() - word_shift];
        for i in 0..out.len() {
            let lo = self.limbs[i + word_shift];
            let hi = *self.limbs.get(i + word_shift + 1).unwrap_or(&0);
            out[i] = if bit_shift == 0 { lo } else { (lo >> bit_shift) | (hi << (32 - bit_shift)) };
        }
        let mut r = Self { neg: self.neg, limbs: out };
        r.norm();
        r
    }

    pub fn div_rem(&self, o: &Self) -> Option<(Self, Self)> {
        if o.is_zero() { return None; }
        let a = self.abs();
        let b = o.abs();
        if Self::cmp_mag(&a.limbs, &b.limbs) == Ordering::Less {
            return Some((Self::zero(), self.clone()));
        }
        let mut q = Self::zero();
        let mut r = Self::zero();
        for bit in (0..a.bit_len()).rev() {
            r = r.shl(1);
            if a.get_bit(bit) {
                if r.limbs.is_empty() { r.limbs.push(1); } else { r.limbs[0] |= 1; }
            }
            if Self::cmp_mag(&r.limbs, &b.limbs) != Ordering::Less {
                r.limbs = Self::sub_mag(&r.limbs, &b.limbs);
                r.norm();
                q.set_bit(bit);
            }
        }
        q.neg = !q.is_zero() && (self.neg != o.neg);
        r.neg = !r.is_zero() && self.neg;
        Some((q, r))
    }

    pub fn to_radix_string(&self, base: u32) -> String {
        if self.is_zero() { return "0".to_string(); }
        let b = Self::from_i128(base as i128);
        let mut cur = self.abs();
        let mut digits = Vec::new();
        while !cur.is_zero() {
            let (q, r) = cur.div_rem(&b).unwrap();
            let d = r.to_i128().unwrap() as u32;
            let ch = if d < 10 { (b'0' + d as u8) as char } else { (b'A' + (d - 10) as u8) as char };
            digits.push(ch);
            cur = q;
        }
        if self.neg { digits.push('-'); }
        digits.into_iter().rev().collect()
    }

    pub fn from_radix_str(s: &str, base: u32) -> Option<Self> {
        let s = s.trim();
        if s.is_empty() { return None; }
        let (neg, rest) = if let Some(r) = s.strip_prefix('-') {
            (true, r)
        } else if let Some(r) = s.strip_prefix('+') {
            (false, r)
        } else {
            (false, s)
        };
        if rest.is_empty() { return None; }
        let b = Self::from_i128(base as i128);
        let mut acc = Self::zero();
        for ch in rest.chars() {
            let d = ch.to_digit(base)?;
            acc = acc.mul(&b).add(&Self::from_i128(d as i128));
        }
        if neg && !acc.is_zero() { acc.neg = true; }
        Some(acc)
    }

    pub fn low_byte(&self) -> u8 {
        if self.is_zero() { return 0; }
        let lo = (self.limbs[0] & 0xFF) as u8;
        if self.neg { (0u8).wrapping_sub(lo) } else { lo }
    }
}

impl Ord for BigInt {
    fn cmp(&self, o: &Self) -> Ordering {
        match (self.neg, o.neg) {
            (true, false) => Ordering::Less,
            (false, true) => Ordering::Greater,
            (false, false) => Self::cmp_mag(&self.limbs, &o.limbs),
            (true, true) => Self::cmp_mag(&o.limbs, &self.limbs),
        }
    }
}

impl PartialOrd for BigInt {
    fn partial_cmp(&self, o: &Self) -> Option<Ordering> { Some(self.cmp(o)) }
}

// ============================================================================
// 2. Atom Table & Erlang Terms
// ============================================================================

pub type AtomId = u32;

pub struct AtomTable {
    by_name: HashMap<String, AtomId>,
    by_id: Vec<String>,
}

impl AtomTable {
    pub fn new() -> Self {
        let mut t = Self { by_name: HashMap::new(), by_id: Vec::new() };
        // Pre-intern common atoms
        for name in [
            "false", "true", "ok", "error", "undefined", "throw", "exit",
            "badarg", "badarith", "badmatch", "case_clause", "if_clause",
            "function_clause", "try_clause", "badfun", "badarity", "undef",
            "badrecord", "badmap", "badkey", "bad_filter", "bad_generator",
            "bad_generators", "else_clause", "normal", "EXIT", "none",
            "erlang", "lists", "maps", "binary", "unicode", "string", "sets",
            "proplists", "filename", "file", "filelib", "io", "io_lib", "math",
            "code", "ets", "os", "timer", "module", "exports", "attributes",
            "compile", "md5", "all", "utf8", "utf16", "utf32", "big", "little",
            "native", "signed", "unsigned", "integer", "float", "bitstring",
            "append", "private_append", "nonode@nohost", "otp_release",
            "version", "external", "auto_local", "novalue", "noproc",
            "kylix_vm", "minor_version", "deterministic", "ordered", "reversed",
            "global", "leading", "trailing", "both", "standard_io",
            "standard_error", "set", "ordered_set", "bag", "duplicate_bag",
            "named_table", "public", "protected", "private", "millisecond",
            "microsecond", "nanosecond", "second",
        ] {
            t.intern(name);
        }
        t
    }

    pub fn intern(&mut self, name: &str) -> AtomId {
        if let Some(&id) = self.by_name.get(name) {
            return id;
        }
        let id = self.by_id.len() as AtomId;
        self.by_id.push(name.to_string());
        self.by_name.insert(name.to_string(), id);
        id
    }

    pub fn get(&self, id: AtomId) -> &str {
        &self.by_id[id as usize]
    }

    pub fn lookup(&self, name: &str) -> Option<AtomId> {
        self.by_name.get(name).copied()
    }
}

#[derive(Clone, Debug)]
pub struct BinVal {
    pub bytes: Rc<Vec<u8>>,
    pub bit_offset: usize,
    pub bit_len: usize,
}

impl BinVal {
    pub fn from_bytes(v: Vec<u8>) -> Self {
        let bit_len = v.len() * 8;
        Self { bytes: Rc::new(v), bit_offset: 0, bit_len }
    }

    pub fn is_byte_aligned(&self) -> bool {
        self.bit_offset % 8 == 0 && self.bit_len % 8 == 0
    }

    pub fn to_bytes_aligned(&self) -> Vec<u8> {
        if self.bit_offset % 8 == 0 && self.bit_len % 8 == 0 {
            let start = self.bit_offset / 8;
            let len = self.bit_len / 8;
            return self.bytes[start..start + len].to_vec();
        }
        let nbytes = (self.bit_len + 7) / 8;
        let mut out = vec![0u8; nbytes];
        for i in 0..self.bit_len {
            if self.get_bit(i) {
                out[i / 8] |= 1 << (7 - (i % 8));
            }
        }
        out
    }

    pub fn get_bit(&self, idx: usize) -> bool {
        let abs = self.bit_offset + idx;
        ((self.bytes[abs / 8] >> (7 - (abs % 8))) & 1) != 0
    }

    pub fn cmp_bits(&self, o: &Self) -> Ordering {
        let min_len = self.bit_len.min(o.bit_len);
        for i in 0..min_len {
            let a = self.get_bit(i);
            let b = o.get_bit(i);
            if a != b { return a.cmp(&b); }
        }
        self.bit_len.cmp(&o.bit_len)
    }
}

#[derive(Clone, Debug)]
pub enum FunVal {
    Local {
        module: AtomId,
        entry_label: usize,
        arity: usize,
        env: Vec<Term>,
    },
    Export {
        module: AtomId,
        func: AtomId,
        arity: usize,
    },
}

#[derive(Clone, Debug)]
pub struct NativeRecVal {
    pub module: AtomId,
    pub name: AtomId,
    pub exported: bool,
    pub fields: BTreeMap<AtomId, Term>,
}

#[derive(Clone, Debug)]
pub struct BinMatchCtx {
    pub bin: BinVal,
    pub bit_pos: usize, // relative to bin (0..=bin.bit_len)
}

#[derive(Clone, Debug)]
pub enum Term {
    Int(i128),
    BigInt(Rc<BigInt>),
    Float(f64),
    Atom(AtomId),
    Nil,
    Cons(Rc<(Term, Term)>),
    Tuple(Rc<Vec<Term>>),
    Bin(BinVal),
    Map(Rc<BTreeMap<OrdTerm, Term>>),
    Fun(Rc<FunVal>),
    NativeRec(Rc<NativeRecVal>),
    Pid(u64),
    Port(u64),
    Ref(u64),
    CatchTag { is_try: bool, mod_id: usize, fail_pc: usize },
    MatchCtx(Rc<RefCell<BinMatchCtx>>),
}

// Wrapper providing exact Erlang term ordering (for BTreeMap keys)
#[derive(Clone, Debug)]
pub struct OrdTerm(pub Term);

impl Term {
    pub fn from_bigint(b: BigInt) -> Term {
        if let Some(v) = b.to_i128() {
            Term::Int(v)
        } else {
            Term::BigInt(Rc::new(b))
        }
    }

    pub fn as_bigint(&self) -> Option<BigInt> {
        match self {
            Term::Int(v) => Some(BigInt::from_i128(*v)),
            Term::BigInt(b) => Some((**b).clone()),
            _ => None,
        }
    }

    pub fn as_f64(&self) -> Option<f64> {
        match self {
            Term::Int(v) => Some(*v as f64),
            Term::BigInt(b) => Some(b.to_f64()),
            Term::Float(f) => Some(*f),
            _ => None,
        }
    }

    pub fn type_rank(&self) -> u8 {
        // Canonical Erlang term order:
        // number < atom < ref < fun < port < pid < tuple < map < nil < list < bitstring < native_record
        match self {
            Term::Int(_) | Term::BigInt(_) | Term::Float(_) => 0,
            Term::Atom(_) => 1,
            Term::Ref(_) => 2,
            Term::Fun(_) => 3,
            Term::Port(_) => 4,
            Term::Pid(_) => 5,
            Term::Tuple(_) => 6,
            Term::Map(_) => 7,
            Term::Nil => 8,
            Term::Cons(_) => 9,
            Term::Bin(_) => 10,
            Term::NativeRec(_) => 11,
            Term::CatchTag { .. } | Term::MatchCtx(_) => 12,
        }
    }

    pub fn is_integer(&self) -> bool { matches!(self, Term::Int(_) | Term::BigInt(_)) }
    pub fn is_number(&self) -> bool { matches!(self, Term::Int(_) | Term::BigInt(_) | Term::Float(_)) }

    pub fn cons(h: Term, t: Term) -> Term { Term::Cons(Rc::new((h, t))) }
    pub fn tuple(v: Vec<Term>) -> Term { Term::Tuple(Rc::new(v)) }
    pub fn list(items: Vec<Term>) -> Term {
        let mut acc = Term::Nil;
        for item in items.into_iter().rev() {
            acc = Term::cons(item, acc);
        }
        acc
    }
    pub fn string(s: &str) -> Term {
        let mut acc = Term::Nil;
        for ch in s.chars().rev() {
            acc = Term::cons(Term::Int(ch as i128), acc);
        }
        acc
    }

    pub fn to_vec(&self) -> Option<Vec<Term>> {
        let mut out = Vec::new();
        let mut cur = self;
        loop {
            match cur {
                Term::Nil => return Some(out),
                Term::Cons(pair) => {
                    out.push(pair.0.clone());
                    cur = &pair.1;
                }
                _ => return None,
            }
        }
    }

    pub fn to_string_lossy(&self) -> Option<String> {
        let mut s = String::new();
        let mut cur = self;
        loop {
            match cur {
                Term::Nil => return Some(s),
                Term::Cons(pair) => {
                    if let Term::Int(c) = pair.0 {
                        if let Some(ch) = char::from_u32(c as u32) {
                            s.push(ch);
                            cur = &pair.1;
                            continue;
                        }
                    }
                    return None;
                }
                _ => return None,
            }
        }
    }
}

// Global atom name comparison needs atom strings; we compare atoms by string in exact_cmp
thread_local! {
    static ATOM_NAMES_TL: RefCell<Vec<String>> = const { RefCell::new(Vec::new()) };
}

pub fn sync_atom_names_tl(atoms: &AtomTable) {
    ATOM_NAMES_TL.with(|cell| {
        let mut v = cell.borrow_mut();
        if v.len() < atoms.by_id.len() {
            for s in &atoms.by_id[v.len()..] {
                v.push(s.clone());
            }
        }
    });
}

fn atom_name_tl(id: AtomId) -> String {
    ATOM_NAMES_TL.with(|cell| {
        cell.borrow().get(id as usize).cloned().unwrap_or_default()
    })
}

pub fn cmp_numbers(a: &Term, b: &Term) -> Ordering {
    match (a, b) {
        (Term::Int(x), Term::Int(y)) => x.cmp(y),
        (Term::Int(x), Term::BigInt(y)) => BigInt::from_i128(*x).cmp(y),
        (Term::BigInt(x), Term::Int(y)) => (**x).cmp(&BigInt::from_i128(*y)),
        (Term::BigInt(x), Term::BigInt(y)) => x.cmp(y),
        (Term::Float(x), Term::Float(y)) => {
            if *x == *y { Ordering::Equal } else if *x < *y { Ordering::Less } else { Ordering::Greater }
        }
        (Term::Float(f), int_t) | (int_t, Term::Float(f)) => {
            let is_a_float = matches!(a, Term::Float(_));
            let ord = cmp_float_int(*f, int_t);
            if is_a_float { ord } else { ord.reverse() }
        }
        _ => Ordering::Equal,
    }
}

fn cmp_float_int(f: f64, int_t: &Term) -> Ordering {
    if f.is_nan() { return Ordering::Greater; }
    let bi = int_t.as_bigint().unwrap();
    if f.is_infinite() {
        return if f.is_sign_positive() { Ordering::Greater } else { Ordering::Less };
    }
    if f == 0.0 {
        return if bi.is_zero() { Ordering::Equal } else if bi.neg { Ordering::Greater } else { Ordering::Less };
    }
    let f_neg = f < 0.0;
    if f_neg && !bi.neg { return Ordering::Less; }
    if !f_neg && bi.neg { return Ordering::Greater; }
    // Compare exact value: decompose f = m * 2^e
    let bits = f.abs().to_bits();
    let exp_bits = ((bits >> 52) & 0x7FF) as i32;
    let frac = bits & ((1u64 << 52) - 1);
    let (mant, exp) = if exp_bits == 0 {
        (frac, -1022 - 52)
    } else {
        ((1u64 << 52) | frac, exp_bits - 1023 - 52)
    };
    let mag_ord = if exp >= 0 {
        let f_bi = BigInt::from_u128(false, mant as u128).shl(exp as usize);
        f_bi.cmp(&bi.abs())
    } else {
        let shift = (-exp) as usize;
        let lhs = BigInt::from_u128(false, mant as u128);
        let rhs = bi.abs().shl(shift);
        lhs.cmp(&rhs)
    };
    if f_neg { mag_ord.reverse() } else { mag_ord }
}

pub fn term_cmp(a: &Term, b: &Term, exact: bool) -> Ordering {
    let ra = a.type_rank();
    let rb = b.type_rank();
    if ra != rb { return ra.cmp(&rb); }
    match (a, b) {
        (x, y) if x.is_number() && y.is_number() => {
            let c = cmp_numbers(x, y);
            if c != Ordering::Equal || !exact {
                c
            } else {
                // In exact map key order: int < float, and -0.0 vs +0.0 distinguished by sign bit
                match (x, y) {
                    (Term::Float(fx), Term::Float(fy)) => {
                        if *fx == 0.0 && *fy == 0.0 {
                            fy.is_sign_negative().cmp(&fx.is_sign_negative())
                        } else {
                            Ordering::Equal
                        }
                    }
                    (Term::Float(_), _) => Ordering::Greater,
                    (_, Term::Float(_)) => Ordering::Less,
                    _ => Ordering::Equal,
                }
            }
        }
        (Term::Atom(x), Term::Atom(y)) => {
            if x == y { Ordering::Equal } else { atom_name_tl(*x).cmp(&atom_name_tl(*y)) }
        }
        (Term::Ref(x), Term::Ref(y)) => x.cmp(y),
        (Term::Port(x), Term::Port(y)) => x.cmp(y),
        (Term::Pid(x), Term::Pid(y)) => x.cmp(y),
        (Term::Nil, Term::Nil) => Ordering::Equal,
        (Term::Cons(x), Term::Cons(y)) => {
            let c = term_cmp(&x.0, &y.0, exact);
            if c != Ordering::Equal { c } else { term_cmp(&x.1, &y.1, exact) }
        }
        (Term::Tuple(x), Term::Tuple(y)) => {
            if x.len() != y.len() { return x.len().cmp(&y.len()); }
            for (ex, ey) in x.iter().zip(y.iter()) {
                let c = term_cmp(ex, ey, exact);
                if c != Ordering::Equal { return c; }
            }
            Ordering::Equal
        }
        (Term::Map(x), Term::Map(y)) => {
            if x.len() != y.len() { return x.len().cmp(&y.len()); }
            for ((kx, _), (ky, _)) in x.iter().zip(y.iter()) {
                let c = term_cmp(&kx.0, &ky.0, exact);
                if c != Ordering::Equal { return c; }
            }
            for ((_, vx), (_, vy)) in x.iter().zip(y.iter()) {
                let c = term_cmp(vx, vy, exact);
                if c != Ordering::Equal { return c; }
            }
            Ordering::Equal
        }
        (Term::Bin(x), Term::Bin(y)) => x.cmp_bits(y),
        (Term::NativeRec(x), Term::NativeRec(y)) => {
            let c = atom_name_tl(x.module).cmp(&atom_name_tl(y.module));
            if c != Ordering::Equal { return c; }
            let c2 = atom_name_tl(x.name).cmp(&atom_name_tl(y.name));
            if c2 != Ordering::Equal { return c2; }
            if x.fields.len() != y.fields.len() { return x.fields.len().cmp(&y.fields.len()); }
            for ((kx, vx), (ky, vy)) in x.fields.iter().zip(y.fields.iter()) {
                let ck = atom_name_tl(*kx).cmp(&atom_name_tl(*ky));
                if ck != Ordering::Equal { return ck; }
                let cv = term_cmp(vx, vy, exact);
                if cv != Ordering::Equal { return cv; }
            }
            Ordering::Equal
        }
        (Term::Fun(x), Term::Fun(y)) => {
            format!("{:?}", x).cmp(&format!("{:?}", y))
        }
        _ => Ordering::Equal,
    }
}

pub fn term_eq_exact(a: &Term, b: &Term) -> bool {
    match (a, b) {
        (Term::Int(x), Term::Int(y)) => x == y,
        (Term::BigInt(x), Term::BigInt(y)) => x == y,
        (Term::Int(x), Term::BigInt(y)) => BigInt::from_i128(*x) == **y,
        (Term::BigInt(x), Term::Int(y)) => **x == BigInt::from_i128(*y),
        (Term::Float(x), Term::Float(y)) => x.to_bits() == y.to_bits(),
        (Term::Atom(x), Term::Atom(y)) => x == y,
        (Term::Nil, Term::Nil) => true,
        (Term::Pid(x), Term::Pid(y)) => x == y,
        (Term::Port(x), Term::Port(y)) => x == y,
        (Term::Ref(x), Term::Ref(y)) => x == y,
        (Term::Cons(x), Term::Cons(y)) => term_eq_exact(&x.0, &y.0) && term_eq_exact(&x.1, &y.1),
        (Term::Tuple(x), Term::Tuple(y)) => {
            x.len() == y.len() && x.iter().zip(y.iter()).all(|(a, b)| term_eq_exact(a, b))
        }
        (Term::Bin(x), Term::Bin(y)) => x.cmp_bits(y) == Ordering::Equal,
        (Term::Map(x), Term::Map(y)) => {
            x.len() == y.len()
                && x.iter().zip(y.iter()).all(|((kx, vx), (ky, vy))| {
                    term_eq_exact(&kx.0, &ky.0) && term_eq_exact(vx, vy)
                })
        }
        (Term::NativeRec(x), Term::NativeRec(y)) => {
            x.module == y.module && x.name == y.name && x.fields.len() == y.fields.len()
                && x.fields.iter().zip(y.fields.iter()).all(|((kx, vx), (ky, vy))| {
                    kx == ky && term_eq_exact(vx, vy)
                })
        }
        (Term::Fun(x), Term::Fun(y)) => match (&**x, &**y) {
            (
                FunVal::Local { module: m1, entry_label: l1, arity: a1, env: e1 },
                FunVal::Local { module: m2, entry_label: l2, arity: a2, env: e2 },
            ) => m1 == m2 && l1 == l2 && a1 == a2 && e1.len() == e2.len()
                && e1.iter().zip(e2.iter()).all(|(a, b)| term_eq_exact(a, b)),
            (
                FunVal::Export { module: m1, func: f1, arity: a1 },
                FunVal::Export { module: m2, func: f2, arity: a2 },
            ) => m1 == m2 && f1 == f2 && a1 == a2,
            _ => false,
        },
        _ => false,
    }
}

pub fn term_eq_arith(a: &Term, b: &Term) -> bool {
    term_cmp(a, b, false) == Ordering::Equal
}

impl PartialEq for OrdTerm {
    fn eq(&self, other: &Self) -> bool { term_eq_exact(&self.0, &other.0) }
}
impl Eq for OrdTerm {}
impl PartialOrd for OrdTerm {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> { Some(self.cmp(other)) }
}
impl Ord for OrdTerm {
    fn cmp(&self, other: &Self) -> Ordering { term_cmp(&self.0, &other.0, true) }
}

// ============================================================================
// 3. BEAM Bytecode & Module Representation
// ============================================================================

#[derive(Clone, Debug)]
pub enum Arg {
    U(usize),
    I(i128),
    BigI(Rc<BigInt>),
    A(AtomId), // 0 means Nil
    X(usize),
    Y(usize),
    F(usize),
    Fr(usize),
    Lit(usize),
    List(Vec<Arg>),
    Alloc(Vec<(usize, usize)>),
}

#[derive(Clone, Debug)]
pub struct Instr {
    pub op: u8,
    pub args: Vec<Arg>,
}

#[derive(Clone, Debug)]
pub struct FunEntry {
    pub func: AtomId,
    pub arity: usize,
    pub label: usize,
    pub index: usize,
    pub num_free: usize,
}

#[derive(Clone, Debug)]
pub struct NativeRecDef {
    pub name: AtomId,
    pub exported: bool,
    pub fields: Vec<(AtomId, Option<Term>)>,
}

pub struct BeamModule {
    pub name: AtomId,
    pub atoms: Vec<AtomId>, // 1-indexed in BEAM; atoms[0] is dummy
    pub imports: Vec<(AtomId, AtomId, usize)>,
    pub exports: HashMap<(AtomId, usize), usize>, // (func, arity) -> label
    pub locals: HashMap<(AtomId, usize), usize>,
    pub lambdas: Vec<FunEntry>,
    pub literals: Vec<Term>,
    pub strings: Vec<u8>,
    pub code: Vec<Instr>,
    pub labels: Vec<usize>, // label -> pc in `code`
    pub attrs: Term,
    pub compile_info: Term,
    pub md5: Vec<u8>,
    pub native_records: HashMap<AtomId, NativeRecDef>,
}

// ============================================================================
// 4. BEAM IFF Loader & Operand Decoder (OTP 29 Compatible)
// ============================================================================

fn read_u32_be(b: &[u8], p: usize) -> u32 {
    u32::from_be_bytes([b[p], b[p + 1], b[p + 2], b[p + 3]])
}

fn read_i32_be(b: &[u8], p: usize) -> i32 {
    i32::from_be_bytes([b[p], b[p + 1], b[p + 2], b[p + 3]])
}

fn decode_compact_arg(data: &[u8], pos: &mut usize) -> Result<Arg, String> {
    if *pos >= data.len() {
        return Err("unexpected EOF in BEAM code".into());
    }
    let b0 = data[*pos];
    *pos += 1;
    let tag = b0 & 0x07;
    if tag == 7 {
        // Extended z-tag
        let sub = (b0 >> 4) as usize;
        return match sub {
            1 => {
                // list
                let len = match decode_compact_arg(data, pos)? {
                    Arg::U(n) => n,
                    other => return Err(format!("expected U len for list, got {:?}", other)),
                };
                let mut items = Vec::with_capacity(len);
                for _ in 0..len {
                    items.push(decode_compact_arg(data, pos)?);
                }
                Ok(Arg::List(items))
            }
            2 => {
                let r = match decode_compact_arg(data, pos)? {
                    Arg::U(n) => n,
                    other => return Err(format!("expected U for fr, got {:?}", other)),
                };
                Ok(Arg::Fr(r))
            }
            3 => {
                let len = match decode_compact_arg(data, pos)? {
                    Arg::U(n) => n,
                    other => return Err(format!("expected U len for alloc, got {:?}", other)),
                };
                let mut items = Vec::with_capacity(len);
                for _ in 0..len {
                    let k = match decode_compact_arg(data, pos)? { Arg::U(n) => n, _ => 0 };
                    let v = match decode_compact_arg(data, pos)? { Arg::U(n) => n, _ => 0 };
                    items.push((k, v));
                }
                Ok(Arg::Alloc(items))
            }
            4 => {
                let idx = match decode_compact_arg(data, pos)? {
                    Arg::U(n) => n,
                    other => return Err(format!("expected U for literal, got {:?}", other)),
                };
                Ok(Arg::Lit(idx))
            }
            5 => {
                // Typed register #tr{r, type_idx}: return underlying register
                let reg = decode_compact_arg(data, pos)?;
                let _type_idx = decode_compact_arg(data, pos)?;
                Ok(reg)
            }
            _ => Err(format!("unknown BEAM z-tag {}", sub)),
        };
    }

    let (is_big, val_i128, big_opt): (bool, i128, Option<BigInt>) = if (b0 & 0x08) == 0 {
        (false, (b0 >> 4) as i128, None)
    } else if (b0 & 0x10) == 0 {
        let b1 = data[*pos];
        *pos += 1;
        let v = (((b0 & 0xE0) as i128) << 3) | (b1 as i128);
        (false, v, None)
    } else {
        let len_code = (b0 >> 5) & 0x07;
        let nbytes = if len_code < 7 {
            (len_code + 2) as usize
        } else {
            let extra = match decode_compact_arg(data, pos)? {
                Arg::U(n) => n,
                _ => return Err("bad extended int length".into()),
            };
            extra + 9
        };
        let slice = &data[*pos..*pos + nbytes];
        *pos += nbytes;
        if tag == 1 {
            let bi = BigInt::from_be_signed(slice);
            if let Some(v) = bi.to_i128() {
                (false, v, None)
            } else {
                (true, 0, Some(bi))
            }
        } else {
            let bi = BigInt::from_be_unsigned(slice);
            if let Some(v) = bi.to_i128() {
                (false, v, None)
            } else {
                (true, 0, Some(bi))
            }
        }
    };

    Ok(match tag {
        0 => Arg::U(val_i128 as usize),
        1 => if is_big { Arg::BigI(Rc::new(big_opt.unwrap())) } else { Arg::I(val_i128) },
        2 => Arg::A(val_i128 as u32),
        3 => Arg::X(val_i128 as usize),
        4 => Arg::Y(val_i128 as usize),
        5 => Arg::F(val_i128 as usize),
        6 => Arg::I(val_i128),
        _ => return Err(format!("unknown tag {}", tag)),
    })
}

fn op_arity(op: u8) -> Result<usize, String> {
    Ok(match op {
        1 => 1,   // label
        2 => 3,   // func_info
        3 => 0,   // int_code_end
        4 => 2,   // call
        5 => 3,   // call_last
        6 => 2,   // call_only
        7 => 2,   // call_ext
        8 => 3,   // call_ext_last
        9 => 2,   // bif0
        10 => 4,  // bif1
        11 => 5,  // bif2
        12 => 2,  // allocate
        13 => 3,  // allocate_heap
        16 => 2,  // test_heap
        18 => 1,  // deallocate
        19 => 0,  // return
        20 => 0,  // send
        21 => 0,  // remove_message
        22 => 0,  // timeout
        23 => 2,  // loop_rec
        24 => 1,  // loop_rec_end
        25 => 1,  // wait
        26 => 2,  // wait_timeout
        39..=44 => 3, // is_lt..is_ne_exact
        45..=57 => 2, // type tests
        58 => 3,  // test_arity
        59 => 3,  // select_val
        60 => 3,  // select_tuple_arity
        61 => 1,  // jump
        62 => 2,  // catch
        63 => 1,  // catch_end
        64 => 2,  // move
        65 => 3,  // get_list
        66 => 3,  // get_tuple_element
        67 => 3,  // set_tuple_element
        69 => 3,  // put_list
        72 => 1,  // badmatch
        73 => 0,  // if_end
        74 => 1,  // case_end
        75 => 1,  // call_fun
        77 => 2,  // is_function
        78 => 2,  // call_ext_only
        96 => 2,  // fmove
        97 => 2,  // fconv
        98..=101 => 4, // fadd..fdiv
        102 => 3, // fnegate
        104 => 2, // try
        105 => 1, // try_end
        106 => 1, // try_case
        107 => 1, // try_case_end
        108 => 2, // raise
        112 => 1, // apply
        113 => 2, // apply_last
        114 => 2, // is_boolean
        115 => 3, // is_function2
        117..=119 => 7, // bs_get_integer2/float2/binary2
        120 => 5, // bs_skip_bits2
        121 => 3, // bs_test_tail2
        124 => 5, // gc_bif1
        125 => 6, // gc_bif2
        129 => 2, // is_bitstr
        132 => 4, // bs_match_string
        133 => 0, // bs_init_writable
        136 => 2, // trim
        138 => 5, // bs_get_utf8
        139 => 4, // bs_skip_utf8
        140 => 5, // bs_get_utf16
        141 => 4, // bs_skip_utf16
        142 => 5, // bs_get_utf32
        143 => 4, // bs_skip_utf32
        149 => 0, // on_load
        152 => 7, // gc_bif3
        153 => 1, // line
        154 => 5, // put_map_assoc
        155 => 5, // put_map_exact
        156 => 2, // is_map
        157 => 3, // has_map_fields
        158 => 3, // get_map_elements
        159 => 4, // is_tagged_tuple
        160 => 0, // build_stacktrace
        161 => 0, // raw_raise
        162 => 2, // get_hd
        163 => 2, // get_tl
        164 => 2, // put_tuple2
        165 => 3, // bs_get_tail
        166 => 4, // bs_start_match3
        167 => 3, // bs_get_position
        168 => 2, // bs_set_position
        169 => 2, // swap
        170 => 4, // bs_start_match4
        171 => 3, // make_fun3
        172 => 1, // init_yregs
        173 => 2, // recv_marker_bind
        174 => 1, // recv_marker_clear
        175 => 1, // recv_marker_reserve
        176 => 1, // recv_marker_use
        177 => 6, // bs_create_bin
        178 => 3, // call_fun2
        179 => 0, // nif_start
        180 => 1, // badrecord
        181 => 5, // update_record
        182 => 3, // bs_match
        183 => 2, // executable_line
        184 => 4, // debug_line
        185 => 6, // bif3
        186 => 2, // is_any_native_record
        187 => 4, // is_native_record
        188 => 3, // get_record_elements
        189 => 6, // put_record
        190 => 3, // is_record_accessible
        191 => 5, // get_record_field
        _ => return Err(format!("unsupported BEAM opcode {}", op)),
    })
}

pub fn load_beam_bytes(bytes: &[u8], atoms: &mut AtomTable) -> Result<BeamModule, String> {
    if bytes.len() < 12 || &bytes[0..4] != b"FOR1" || &bytes[8..12] != b"BEAM" {
        return Err("invalid BEAM IFF header".into());
    }
    let mut chunks: HashMap<[u8; 4], &[u8]> = HashMap::new();
    let mut pos = 12usize;
    while pos + 8 <= bytes.len() {
        let mut tag = [0u8; 4];
        tag.copy_from_slice(&bytes[pos..pos + 4]);
        let sz = read_u32_be(bytes, pos + 4) as usize;
        let data_start = pos + 8;
        let data_end = data_start + sz;
        if data_end > bytes.len() { return Err("truncated BEAM chunk".into()); }
        chunks.insert(tag, &bytes[data_start..data_end]);
        pos = data_end + ((4 - (sz % 4)) % 4);
    }

    // 1. Atom table (AtU8 or Atom)
    let mut mod_atoms = vec![0u32]; // 1-indexed
    if let Some(at) = chunks.get(b"AtU8").or_else(|| chunks.get(b"Atom")) {
        let count_raw = read_i32_be(at, 0);
        let mut p = 4usize;
        if count_raw < 0 {
            let count = (-count_raw) as usize;
            for _ in 0..count {
                let len = match decode_compact_arg(at, &mut p)? {
                    Arg::U(n) => n,
                    _ => return Err("bad AtU8 varint length".into()),
                };
                let s = std::str::from_utf8(&at[p..p + len]).map_err(|_| "bad utf8 atom")?;
                p += len;
                mod_atoms.push(atoms.intern(s));
            }
        } else {
            let count = count_raw as usize;
            for _ in 0..count {
                let len = at[p] as usize;
                p += 1;
                let s = std::str::from_utf8(&at[p..p + len]).map_err(|_| "bad utf8 atom")?;
                p += len;
                mod_atoms.push(atoms.intern(s));
            }
        }
    } else {
        return Err("missing AtU8 chunk".into());
    }
    sync_atom_names_tl(atoms);
    let mod_name = mod_atoms[1];

    // 2. Import table (ImpT)
    let mut imports = Vec::new();
    if let Some(imp) = chunks.get(b"ImpT") {
        let n = read_u32_be(imp, 0) as usize;
        for i in 0..n {
            let o = 4 + i * 12;
            let m = mod_atoms[read_u32_be(imp, o) as usize];
            let f = mod_atoms[read_u32_be(imp, o + 4) as usize];
            let a = read_u32_be(imp, o + 8) as usize;
            imports.push((m, f, a));
        }
    }

    // 3. Export table (ExpT)
    let mut exports = HashMap::new();
    if let Some(exp) = chunks.get(b"ExpT") {
        let n = read_u32_be(exp, 0) as usize;
        for i in 0..n {
            let o = 4 + i * 12;
            let f = mod_atoms[read_u32_be(exp, o) as usize];
            let a = read_u32_be(exp, o + 4) as usize;
            let l = read_u32_be(exp, o + 8) as usize;
            exports.insert((f, a), l);
        }
    }

    // 4. Local table (LocT)
    let mut locals = HashMap::new();
    if let Some(loc) = chunks.get(b"LocT") {
        let n = read_u32_be(loc, 0) as usize;
        for i in 0..n {
            let o = 4 + i * 12;
            let f = mod_atoms[read_u32_be(loc, o) as usize];
            let a = read_u32_be(loc, o + 4) as usize;
            let l = read_u32_be(loc, o + 8) as usize;
            locals.insert((f, a), l);
        }
    }

    // 5. Fun table (FunT)
    let mut lambdas = Vec::new();
    if let Some(ft) = chunks.get(b"FunT") {
        let n = read_u32_be(ft, 0) as usize;
        for i in 0..n {
            let o = 4 + i * 24;
            let func = mod_atoms[read_u32_be(ft, o) as usize];
            let arity = read_u32_be(ft, o + 4) as usize;
            let label = read_u32_be(ft, o + 8) as usize;
            let index = read_u32_be(ft, o + 12) as usize;
            let num_free = read_u32_be(ft, o + 16) as usize;
            lambdas.push(FunEntry { func, arity, label, index, num_free });
        }
    }

    // 6. String table (StrT)
    let strings = chunks.get(b"StrT").map(|s| s.to_vec()).unwrap_or_default();

    // 7. Literal table (LitT)
    let mut literals = Vec::new();
    if let Some(lt) = chunks.get(b"LitT") {
        let uncomp_sz = read_u32_be(lt, 0);
        let raw_buf: Vec<u8>;
        let lit_data: &[u8] = if uncomp_sz == 0 {
            &lt[4..]
        } else {
            raw_buf = kylix_bif::zlib_decompress(&lt[4..])?;
            &raw_buf
        };
        let n = read_u32_be(lit_data, 0) as usize;
        let mut p = 4usize;
        for _ in 0..n {
            let sz = read_u32_be(lit_data, p) as usize;
            p += 4;
            let term = kylix_bif::decode_etf(&lit_data[p..p + sz], atoms)?;
            p += sz;
            literals.push(term);
        }
        sync_atom_names_tl(atoms);
    }

    // 8. Attr & CInf
    let attrs = if let Some(a) = chunks.get(b"Attr") {
        kylix_bif::decode_etf(a, atoms).unwrap_or(Term::Nil)
    } else { Term::Nil };
    let compile_info = if let Some(c) = chunks.get(b"CInf") {
        kylix_bif::decode_etf(c, atoms).unwrap_or(Term::Nil)
    } else { Term::Nil };
    sync_atom_names_tl(atoms);

    // 9. Native Records (Recs chunk - OTP 29 EEP-79)
    let mut native_records = HashMap::new();
    if let Some(rc) = chunks.get(b"Recs") {
        let _ver = read_u32_be(rc, 0);
        let num_items = read_u32_be(rc, 4) as usize;
        let _num_fields = read_u32_be(rc, 8);
        let mut p = 12usize;
        for _ in 0..num_items {
            let _op = rc[p]; // call_last (5)
            p += 1;
            let name_a = match decode_compact_arg(rc, &mut p)? {
                Arg::A(idx) => mod_atoms[idx as usize],
                _ => return Err("bad Recs name".into()),
            };
            let exp_a = match decode_compact_arg(rc, &mut p)? {
                Arg::A(idx) => mod_atoms[idx as usize],
                _ => return Err("bad Recs exported".into()),
            };
            let exported = atoms.get(exp_a) == "true";
            let items = match decode_compact_arg(rc, &mut p)? {
                Arg::List(v) => v,
                _ => return Err("bad Recs field list".into()),
            };
            let mut fields = Vec::new();
            let mut j = 0;
            while j + 1 < items.len() {
                let fname = match &items[j] {
                    Arg::A(idx) => mod_atoms[*idx as usize],
                    _ => return Err("bad Recs field name".into()),
                };
                let def = match &items[j + 1] {
                    Arg::U(0) => None,
                    Arg::A(0) => Some(Term::Nil),
                    Arg::A(idx) => Some(Term::Atom(mod_atoms[*idx as usize])),
                    Arg::I(n) => Some(Term::Int(*n)),
                    Arg::BigI(b) => Some(Term::BigInt(b.clone())),
                    Arg::Lit(idx) => Some(literals[*idx].clone()),
                    _ => None,
                };
                fields.push((fname, def));
                j += 2;
            }
            native_records.insert(name_a, NativeRecDef { name: name_a, exported, fields });
        }
    }

    // 10. Code chunk
    let code_chunk = chunks.get(b"Code").ok_or("missing Code chunk")?;
    let sub_size = read_u32_be(code_chunk, 0) as usize;
    let num_labels = read_u32_be(code_chunk, 12) as usize;
    let mut labels = vec![0usize; num_labels + 2];
    let mut code = Vec::new();
    let mut p = 4 + sub_size;
    while p < code_chunk.len() {
        let op = code_chunk[p];
        p += 1;
        let arity = op_arity(op)?;
        let mut args = Vec::with_capacity(arity);
        for _ in 0..arity {
            args.push(decode_compact_arg(code_chunk, &mut p)?);
        }
        if op == 1 {
            if let Arg::U(lbl) = args[0] {
                if lbl >= labels.len() { labels.resize(lbl + 1, 0); }
                labels[lbl] = code.len();
            }
        }
        code.push(Instr { op, args });
        if op == 3 { break; } // int_code_end
    }

    // Compute simple MD5 over essential chunks
    let mut md5_input = Vec::new();
    for tag in [b"AtU8", b"Code", b"StrT", b"ImpT", b"ExpT", b"FunT", b"LitT", b"Recs"] {
        if let Some(d) = chunks.get(tag) {
            md5_input.extend_from_slice(d);
        }
    }
    let md5 = kylix_bif::md5_bytes(&md5_input).to_vec();

    Ok(BeamModule {
        name: mod_name,
        atoms: mod_atoms,
        imports,
        exports,
        locals,
        lambdas,
        literals,
        strings,
        code,
        labels,
        attrs,
        compile_info,
        md5,
        native_records,
    })
}

// ============================================================================
// 5. Processes, Stack Frames & Virtual Machine State
// ============================================================================

#[derive(Clone, Debug)]
pub struct Frame {
    pub saved_cp: Option<(usize, usize)>,
    pub base: usize, // previous cur_base into proc.y_stack
    pub size: usize, // previous cur_size
    pub is_sync_barrier: bool,
}

#[derive(Clone, Debug)]
pub enum IoWait {
    Accept { port_id: u64, deadline: Option<Instant> },
    Recv { port_id: u64, length: usize, deadline: Option<Instant> },
    Sleep(Instant),
}

#[derive(Clone, Debug)]
pub enum ProcState {
    Runnable,
    Waiting(Option<Instant>),
    WaitingIo(IoWait),
    Exited(Term),
}

#[derive(Clone, Debug)]
pub struct SupChild {
    pub id: Term,
    pub start_mfa: (AtomId, AtomId, Vec<Term>),
    pub restart: AtomId,
    pub child_type: AtomId,
    pub modules: Term,
    pub pid: Option<u64>,
}

#[derive(Clone, Debug)]
pub enum NativeProc {
    GenServer {
        module: AtomId,
        state: Term,
        timeout: Option<Instant>,
    },
    Supervisor {
        module: AtomId,
        strategy: AtomId,
        template: Option<SupChild>,
        children: Vec<SupChild>,
    },
}

pub struct Process {
    pub pid: u64,
    pub x: Vec<Term>,
    pub f: Vec<f64>,
    pub y_stack: Vec<Term>,
    pub frames: Vec<Frame>,
    pub cur_base: usize,
    pub cur_size: usize,
    pub mod_id: usize,
    pub pc: usize,
    pub cp: Option<(usize, usize)>,
    pub mailbox: VecDeque<Term>,
    pub recv_pos: usize,
    pub recv_deadline: Option<Instant>,
    pub dict: BTreeMap<OrdTerm, Term>,
    pub state: ProcState,
    pub last_exc: Option<(AtomId, Term, Term)>,
    pub links: Vec<u64>,
    pub monitors: Vec<(u64, u64)>,
    pub monitored_by: Vec<(u64, u64, Option<Term>)>,
    pub trap_exit: bool,
    pub name: Option<AtomId>,
    pub pending_call: Option<(u64, u64, Option<Instant>)>,
    pub io_timed_out: bool,
    pub in_sync_call: bool,
    pub native: Option<NativeProc>,
}

impl Process {
    pub fn new(pid: u64, mod_id: usize, pc: usize) -> Self {
        Self {
            pid,
            x: vec![Term::Nil; 256],
            f: vec![0.0; 16],
            y_stack: Vec::with_capacity(256),
            frames: Vec::with_capacity(64),
            cur_base: 0,
            cur_size: 0,
            mod_id,
            pc,
            cp: None,
            mailbox: VecDeque::new(),
            recv_pos: 0,
            recv_deadline: None,
            dict: BTreeMap::new(),
            state: ProcState::Runnable,
            last_exc: None,
            links: Vec::new(),
            monitors: Vec::new(),
            monitored_by: Vec::new(),
            trap_exit: false,
            name: None,
            pending_call: None,
            io_timed_out: false,
            in_sync_call: false,
            native: None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ActiveMode {
    False,
    True,
    Once,
    Count(i64),
}

pub enum SocketKind {
    Listener {
        listener: TcpListener,
        pending: VecDeque<u64>,
    },
    Stream {
        stream: TcpStream,
        recv_buf: Vec<u8>,
        eof: bool,
    },
}

pub struct SocketState {
    pub id: u64,
    pub owner: u64,
    pub active: ActiveMode,
    pub binary_mode: bool,
    pub packet_mode: String, // "raw", "http", "http_bin", "line"
    pub send_timeout: Option<u64>,
    pub local_addr: Option<SocketAddr>,
    pub peer_addr: Option<SocketAddr>,
    pub recv_oct: u64,
    pub send_oct: u64,
    pub kind: SocketKind,
}

pub struct VmTimer {
    pub ref_id: u64,
    pub dest: Term,
    pub msg: Term,
    pub deadline: Instant,
    pub interval: Option<Duration>,
    pub is_timer_msg: bool, // true for start_timer ({timeout, Ref, Msg}), false for send_after (Msg)
}

pub struct MnesiaTable {
    pub name: AtomId,
    pub record_name: AtomId,
    pub attributes: Vec<AtomId>,
    pub indices: Vec<usize>, // 1-based tuple positions
    pub is_bag: bool,
    pub rows: Vec<Term>,
}

pub struct EtsTable {
    pub id: u64,
    pub name: AtomId,
    pub owner: u64,
    pub keypos: usize, // 1-based
    pub is_bag: bool,
    pub ordered: bool,
    pub protection: AtomId,
    pub rows: Vec<Term>,
}

pub struct Vm {
    pub atoms: AtomTable,
    pub modules: Vec<BeamModule>,
    pub mod_by_name: HashMap<AtomId, usize>,
    pub code_paths: Vec<PathBuf>,
    pub otp_libs: bool,
    pub procs: Vec<Process>,
    pub pid_to_idx: HashMap<u64, usize>,
    pub run_queue: VecDeque<usize>,
    pub next_pid: u64,
    pub next_port: u64,
    pub port_data: HashMap<u64, Term>,
    pub next_ref: u64,
    pub next_ets: u64,
    pub ets_tables: HashMap<u64, EtsTable>,
    pub ets_by_name: HashMap<AtomId, u64>,
    pub registered: HashMap<AtomId, u64>,
    pub aliases: HashMap<u64, u64>, // alias ref_id -> owner pid
    pub sockets: HashMap<u64, SocketState>,
    pub file_handles: HashMap<u64, File>,
    pub timers: Vec<VmTimer>,
    pub app_env: HashMap<(AtomId, AtomId), Term>,
    pub started_apps: Vec<AtomId>,
    pub persistent_terms: BTreeMap<OrdTerm, Term>,
    pub mnesia_tables: HashMap<AtomId, MnesiaTable>,
    pub atomics: HashMap<u64, Vec<i64>>,
    pub counters: HashMap<u64, Vec<i64>>,
    pub prim_buffers: HashMap<u64, Vec<u8>>,
    pub unbound_local_ports: std::collections::HashSet<u64>,
    pub plain_args: Vec<String>,
    pub node_name: String,
    pub cookie: String,
    dist: Option<kylix_dist::Dist>,
    pub keepalive: bool,
    pub cli_args: HashMap<String, Vec<String>>,
    pub last_undef: Option<String>,
    pub pending_undef_frame: Option<Term>,
    pub start_time: Instant,
    pub halted: Option<i32>,
}

#[derive(Debug)]
pub struct Exc {
    pub class: AtomId,
    pub reason: Term,
}

impl Vm {
    pub fn new(code_paths: Vec<PathBuf>) -> Self {
        let atoms = AtomTable::new();
        sync_atom_names_tl(&atoms);
        Self {
            atoms,
            modules: Vec::new(),
            mod_by_name: HashMap::new(),
            code_paths,
            otp_libs: env::var_os("KYLIX_OTP_LIB").is_some(),
            procs: Vec::new(),
            pid_to_idx: HashMap::new(),
            run_queue: VecDeque::new(),
            next_pid: 1,
            next_port: 1,
            port_data: HashMap::new(),
            next_ref: 1,
            next_ets: 1,
            ets_tables: HashMap::new(),
            ets_by_name: HashMap::new(),
            registered: HashMap::new(),
            aliases: HashMap::new(),
            sockets: HashMap::new(),
            file_handles: HashMap::new(),
            timers: Vec::new(),
            app_env: HashMap::new(),
            started_apps: Vec::new(),
            persistent_terms: BTreeMap::new(),
            mnesia_tables: HashMap::new(),
            atomics: HashMap::new(),
            counters: HashMap::new(),
            prim_buffers: HashMap::new(),
            unbound_local_ports: std::collections::HashSet::new(),
            plain_args: Vec::new(),
            node_name: "nonode@nohost".to_string(),
            dist: None,
            cookie: "nocookie".to_string(),
            keepalive: false,
            cli_args: HashMap::new(),
            last_undef: None,
            pending_undef_frame: None,
            start_time: Instant::now(),
            halted: None,
        }
    }

    pub fn link_procs(&mut self, pid1: u64, pid2: u64) {
        if pid1 == pid2 { return; }
        if let (Some(&i1), Some(&i2)) = (self.pid_to_idx.get(&pid1), self.pid_to_idx.get(&pid2)) {
            if matches!(self.procs[i2].state, ProcState::Exited(_)) {
                let reason = match &self.procs[i2].state {
                    ProcState::Exited(r) => r.clone(),
                    _ => Term::Atom(self.intern("noproc")),
                };
                self.deliver_exit_signal(pid2, pid1, reason);
                return;
            }
            if !self.procs[i1].links.contains(&pid2) { self.procs[i1].links.push(pid2); }
            if !self.procs[i2].links.contains(&pid1) { self.procs[i2].links.push(pid1); }
        }
    }

    pub fn unlink_procs(&mut self, pid1: u64, pid2: u64) {
        if let Some(&i1) = self.pid_to_idx.get(&pid1) {
            self.procs[i1].links.retain(|&p| p != pid2);
        }
        if let Some(&i2) = self.pid_to_idx.get(&pid2) {
            self.procs[i2].links.retain(|&p| p != pid1);
        }
    }

    pub fn monitor_proc(&mut self, watcher_pid: u64, target_pid: u64) -> u64 {
        self.monitor_proc_with_tag(watcher_pid, target_pid, None)
    }

    pub fn monitor_proc_with_tag(&mut self, watcher_pid: u64, target_pid: u64, custom_tag: Option<Term>) -> u64 {
        let r = self.next_ref;
        self.next_ref += 1;
        if let Some(&ti) = self.pid_to_idx.get(&target_pid) {
            if matches!(self.procs[ti].state, ProcState::Exited(_)) {
                let down = custom_tag.unwrap_or_else(|| Term::Atom(self.intern("DOWN")));
                let proc_a = Term::Atom(self.intern("process"));
                let noproc = Term::Atom(self.intern("noproc"));
                let msg = Term::tuple(vec![down, Term::Ref(r), proc_a, Term::Pid(target_pid), noproc]);
                let _ = self.send_msg(&Term::Pid(watcher_pid), msg);
                return r;
            }
            self.procs[ti].monitored_by.push((r, watcher_pid, custom_tag));
        } else {
            let down = custom_tag.unwrap_or_else(|| Term::Atom(self.intern("DOWN")));
            let proc_a = Term::Atom(self.intern("process"));
            let noproc = Term::Atom(self.intern("noproc"));
            let msg = Term::tuple(vec![down, Term::Ref(r), proc_a, Term::Pid(target_pid), noproc]);
            let _ = self.send_msg(&Term::Pid(watcher_pid), msg);
            return r;
        }
        if let Some(&wi) = self.pid_to_idx.get(&watcher_pid) {
            self.procs[wi].monitors.push((r, target_pid));
        }
        r
    }

    pub fn demonitor_proc(&mut self, watcher_pid: u64, ref_id: u64) {
        let mut target_opt = None;
        if let Some(&wi) = self.pid_to_idx.get(&watcher_pid) {
            if let Some(pos) = self.procs[wi].monitors.iter().position(|(r, _)| *r == ref_id) {
                target_opt = Some(self.procs[wi].monitors.remove(pos).1);
            }
        }
        if let Some(target_pid) = target_opt {
            if let Some(&ti) = self.pid_to_idx.get(&target_pid) {
                self.procs[ti].monitored_by.retain(|(r, _, _)| *r != ref_id);
            }
        }
    }

    pub fn deliver_exit_signal(&mut self, from_pid: u64, to_pid: u64, reason: Term) {
        let normal_a = self.intern("normal");
        let kill_a = self.intern("kill");
        let killed_a = self.intern("killed");
        let big_exit_a = self.intern("EXIT");
        let is_kill = matches!(reason, Term::Atom(a) if a == kill_a);
        let is_normal = matches!(reason, Term::Atom(a) if a == normal_a);
        let idx = match self.pid_to_idx.get(&to_pid) {
            Some(&i) => i,
            None => return,
        };
        if matches!(self.procs[idx].state, ProcState::Exited(_)) { return; }
        if is_kill {
            self.exit_process_idx(idx, Term::Atom(killed_a));
        } else if self.procs[idx].trap_exit {
            let msg = Term::tuple(vec![Term::Atom(big_exit_a), Term::Pid(from_pid), reason]);
            let _ = self.send_msg(&Term::Pid(to_pid), msg);
        } else if !is_normal {
            self.exit_process_idx(idx, reason);
        }
    }

    pub fn exit_process_idx(&mut self, idx: usize, reason: Term) {
        if matches!(self.procs[idx].state, ProcState::Exited(_)) { return; }
        let pid = self.procs[idx].pid;
        if let Some(dist) = &mut self.dist { dist.close_pid(pid); }
        self.procs[idx].state = ProcState::Exited(reason.clone());
        if let Some(name) = self.procs[idx].name.take() {
            if self.registered.get(&name) == Some(&pid) {
                self.registered.remove(&name);
            }
        }
        let links = std::mem::take(&mut self.procs[idx].links);
        let monitored_by = std::mem::take(&mut self.procs[idx].monitored_by);
        let down_a = self.intern("DOWN");
        let proc_a = self.intern("process");
        for (ref_id, watcher_pid, custom_tag) in monitored_by {
            let tag = custom_tag.unwrap_or(Term::Atom(down_a));
            let msg = Term::tuple(vec![
                tag,
                Term::Ref(ref_id),
                Term::Atom(proc_a),
                Term::Pid(pid),
                reason.clone(),
            ]);
            let _ = self.send_msg(&Term::Pid(watcher_pid), msg);
        }
        for linked_pid in links {
            if let Some(&li) = self.pid_to_idx.get(&linked_pid) {
                self.procs[li].links.retain(|&p| p != pid);
            }
            self.deliver_exit_signal(pid, linked_pid, reason.clone());
        }
    }

    pub fn make_undef(&mut self, mod_atom: AtomId, fun_atom: AtomId, arity: usize) -> Exc {
        let info = format!("{}:{}/{}", self.atoms.get(mod_atom), self.atoms.get(fun_atom), arity);
        if std::env::var_os("KYLIX_TRACE_UNDEF").is_some() {
            eprintln!("[KYLIX_UNDEF] {}", info);
        }
        self.last_undef = Some(info);
        self.pending_undef_frame = Some(Term::tuple(vec![
            Term::Atom(mod_atom),
            Term::Atom(fun_atom),
            Term::Int(arity as i128),
            Term::Nil,
        ]));
        self.make_error("undef")
    }

    pub fn make_undef_args(&mut self, mod_atom: AtomId, fun_atom: AtomId, args: &[Term]) -> Exc {
        let info = format!("{}:{}/{}", self.atoms.get(mod_atom), self.atoms.get(fun_atom), args.len());
        if std::env::var_os("KYLIX_TRACE_UNDEF").is_some() {
            eprintln!("[KYLIX_UNDEF] {}", info);
        }
        self.last_undef = Some(info);
        self.pending_undef_frame = Some(Term::tuple(vec![
            Term::Atom(mod_atom),
            Term::Atom(fun_atom),
            Term::list(args.to_vec()),
            Term::Nil,
        ]));
        self.make_error("undef")
    }

    pub fn intern(&mut self, s: &str) -> AtomId {
        let id = self.atoms.intern(s);
        sync_atom_names_tl(&self.atoms);
        id
    }

    pub fn load_module_bytes(&mut self, bytes: &[u8]) -> Result<usize, String> {
        let m = load_beam_bytes(bytes, &mut self.atoms)?;
        let name = m.name;
        if let Some(&idx) = self.mod_by_name.get(&name) {
            self.modules[idx] = m;
            Ok(idx)
        } else {
            let idx = self.modules.len();
            self.modules.push(m);
            self.mod_by_name.insert(name, idx);
            Ok(idx)
        }
    }

    pub fn ensure_module(&mut self, mod_atom: AtomId) -> Option<usize> {
        if let Some(&idx) = self.mod_by_name.get(&mod_atom) {
            return Some(idx);
        }
        let fname = format!("{}.beam", self.atoms.get(mod_atom));
        for dir in self.code_paths.clone() {
            let p = dir.join(&fname);
            if p.is_file() {
                if let Ok(bytes) = fs::read(&p) {
                    if let Ok(idx) = self.load_module_bytes(&bytes) {
                        return Some(idx);
                    }
                }
            }
        }
        None
    }

    pub fn spawn_mfa(&mut self, mod_atom: AtomId, fun_atom: AtomId, args: &[Term]) -> Result<u64, Exc> {
        let mod_id = match self.ensure_module(mod_atom) {
            Some(id) => id,
            None => return Err(self.make_error("undef")),
        };
        let arity = args.len();
        let lbl = self.modules[mod_id].exports.get(&(fun_atom, arity))
            .or_else(|| self.modules[mod_id].locals.get(&(fun_atom, arity)))
            .copied()
            .ok_or_else(|| self.make_error("undef"))?;
        let pc = self.modules[mod_id].labels[lbl];
        let pid = self.next_pid;
        self.next_pid += 1;
        let mut p = Process::new(pid, mod_id, pc);
        for (i, a) in args.iter().enumerate() {
            p.x[i] = a.clone();
        }
        let idx = self.procs.len();
        self.procs.push(p);
        self.pid_to_idx.insert(pid, idx);
        self.run_queue.push_back(idx);
        Ok(pid)
    }

    pub fn spawn_fun(&mut self, fun_term: &Term) -> Result<u64, Exc> {
        match fun_term {
            Term::Fun(fv) => match &**fv {
                FunVal::Local { module, entry_label, arity: 0, env } => {
                    let mod_id = self.ensure_module(*module).ok_or_else(|| self.make_error("undef"))?;
                    let pc = self.modules[mod_id].labels[*entry_label];
                    let pid = self.next_pid;
                    self.next_pid += 1;
                    let mut p = Process::new(pid, mod_id, pc);
                    for (i, v) in env.iter().enumerate() {
                        p.x[i] = v.clone();
                    }
                    let idx = self.procs.len();
                    self.procs.push(p);
                    self.pid_to_idx.insert(pid, idx);
                    self.run_queue.push_back(idx);
                    Ok(pid)
                }
                FunVal::Export { module, func, arity: 0 } => {
                    self.spawn_mfa(*module, *func, &[])
                }
                _ => Err(self.make_error("badarg")),
            },
            _ => Err(self.make_error("badarg")),
        }
    }

    pub fn make_error(&mut self, reason: &str) -> Exc {
        Exc { class: self.intern("error"), reason: Term::Atom(self.intern(reason)) }
    }

    pub fn make_error_tuple(&mut self, tag: &str, val: Term) -> Exc {
        Exc {
            class: self.intern("error"),
            reason: Term::tuple(vec![Term::Atom(self.intern(tag)), val]),
        }
    }

    pub fn send_msg(&mut self, dest: &Term, msg: Term) -> Result<Term, Exc> {
        let pid = match dest {
            Term::Pid(p) => *p,
            Term::Ref(r) => match self.aliases.get(r) {
                Some(&p) => p,
                None => return Ok(msg), // inactive/unaliased ref silently drops per OTP spec
            },
            Term::Atom(name) => match self.registered.get(name) {
                Some(&p) => p,
                None => return Err(self.make_error("badarg")),
            },
            Term::Tuple(v) if v.len() == 2 => match (&v[0], &v[1]) {
                (Term::Atom(name), Term::Atom(node)) if self.atoms.get(*node) == self.node_name => {
                    match self.registered.get(name) {
                        Some(&p) => p,
                        None => return Ok(msg), // {Name, Node} ! Msg silently drops if unregistered
                    }
                }
                (Term::Atom(name), Term::Atom(node)) => {
                    if let Some(dist) = &mut self.dist {
                        let etf = kylix_bif::encode_etf(&msg, &self.atoms);
                        if let Err(e) = dist.send(self.atoms.get(*node), self.atoms.get(*name), &etf) {
                            eprintln!("JInterface send failed: {e}");
                        }
                    }
                    return Ok(msg);
                }
                _ => return Err(self.make_error("badarg")),
            },
            _ => return Err(self.make_error("badarg")),
        };
        if let Some(&idx) = self.pid_to_idx.get(&pid) {
            let proc = &mut self.procs[idx];
            if !matches!(proc.state, ProcState::Exited(_)) {
                proc.mailbox.push_back(msg.clone());
                if matches!(proc.state, ProcState::Waiting(_)) {
                    proc.state = ProcState::Runnable;
                    self.run_queue.push_back(idx);
                }
            }
        }
        Ok(msg)
    }

    // Re-entrant synchronous call into a BEAM fun or MFA (used by lists:map/foldl/etc.)
    pub fn call_mfa_sync(&mut self, proc_idx: usize, mod_atom: AtomId, fun_atom: AtomId, args: &[Term]) -> Result<Term, Exc> {
        if let Some(res) = kylix_bif::try_bif(self, proc_idx, mod_atom, fun_atom, args) {
            return res;
        }
        let fun = Term::Fun(Rc::new(FunVal::Export {
            module: mod_atom,
            func: fun_atom,
            arity: args.len(),
        }));
        self.call_fun_sync(proc_idx, &fun, args)
    }

    pub fn call_fun_sync(&mut self, proc_idx: usize, fun_term: &Term, args: &[Term]) -> Result<Term, Exc> {
        let prev_in_sync = self.procs[proc_idx].in_sync_call;
        self.procs[proc_idx].in_sync_call = true;
        let saved_mod = self.procs[proc_idx].mod_id;
        let saved_pc = self.procs[proc_idx].pc;
        let saved_cp = self.procs[proc_idx].cp;
        let saved_base = self.procs[proc_idx].cur_base;
        let saved_size = self.procs[proc_idx].cur_size;
        let saved_x: Vec<Term> = self.procs[proc_idx].x[..32].to_vec();
        let saved_frames_len = self.procs[proc_idx].frames.len();
        let saved_y_len = self.procs[proc_idx].y_stack.len();

        // Push a sync barrier frame and clear cp so callee returns hit the barrier
        self.procs[proc_idx].frames.push(Frame {
            saved_cp: None,
            base: saved_base,
            size: saved_size,
            is_sync_barrier: true,
        });
        self.procs[proc_idx].cp = None;
        self.procs[proc_idx].cur_base = saved_y_len;
        self.procs[proc_idx].cur_size = 0;

        let setup_res = match fun_term {
            Term::Fun(fv) => match &**fv {
                FunVal::Local { module, entry_label, arity, env } => {
                    if args.len() != *arity {
                        Err(self.make_error_tuple("badarity", Term::tuple(vec![fun_term.clone(), Term::list(args.to_vec())])))
                    } else if let Some(mid) = self.ensure_module(*module) {
                        let pc = self.modules[mid].labels[*entry_label];
                        for (i, a) in args.iter().enumerate() { self.procs[proc_idx].x[i] = a.clone(); }
                        for (i, v) in env.iter().enumerate() { self.procs[proc_idx].x[args.len() + i] = v.clone(); }
                        self.procs[proc_idx].mod_id = mid;
                        self.procs[proc_idx].pc = pc;
                        Ok(None)
                    } else {
                        Err(self.make_error("undef"))
                    }
                }
                FunVal::Export { module, func, arity } => {
                    if args.len() != *arity {
                        Err(self.make_error_tuple("badarity", Term::tuple(vec![fun_term.clone(), Term::list(args.to_vec())])))
                    } else {
                        let m = *module;
                        let f = *func;
                        match kylix_bif::try_bif(self, proc_idx, m, f, args) {
                            Some(res) => Ok(Some(res)),
                            None => {
                                if let Some(mid) = self.ensure_module(m) {
                                    if let Some(&lbl) = self.modules[mid].exports.get(&(f, *arity)) {
                                        let pc = self.modules[mid].labels[lbl];
                                        for (i, a) in args.iter().enumerate() { self.procs[proc_idx].x[i] = a.clone(); }
                                        self.procs[proc_idx].mod_id = mid;
                                        self.procs[proc_idx].pc = pc;
                                        Ok(None)
                                    } else {
                                        Err(self.make_error("undef"))
                                    }
                                } else {
                                    Err(self.make_error("undef"))
                                }
                            }
                        }
                    }
                }
            },
            _ => Err(self.make_error_tuple("badfun", fun_term.clone())),
        };

        let result = match setup_res {
            Err(e) => Err(e),
            Ok(Some(res)) => res,
            Ok(None) => self.run_until_barrier(proc_idx, saved_frames_len),
        };

        // Restore caller state
        self.procs[proc_idx].frames.truncate(saved_frames_len);
        self.procs[proc_idx].y_stack.truncate(saved_y_len);
        self.procs[proc_idx].mod_id = saved_mod;
        self.procs[proc_idx].pc = saved_pc;
        self.procs[proc_idx].cp = saved_cp;
        self.procs[proc_idx].cur_base = saved_base;
        self.procs[proc_idx].cur_size = saved_size;
        for (i, v) in saved_x.into_iter().enumerate() {
            self.procs[proc_idx].x[i] = v;
        }
        self.procs[proc_idx].in_sync_call = prev_in_sync;
        result
    }

    fn run_until_barrier(&mut self, proc_idx: usize, barrier_depth: usize) -> Result<Term, Exc> {
        loop {
            if let ProcState::Exited(reason) = self.procs[proc_idx].state.clone() {
                return Err(Exc { class: self.intern("exit"), reason });
            }
            match self.step_proc(proc_idx, 100_000, Some(barrier_depth)) {
                StepOutcome::BarrierReturn(v) => return Ok(v),
                StepOutcome::UncaughtExc(e) => return Err(e),
                StepOutcome::Yield => continue,
                StepOutcome::Waiting => {
                    // Run other processes until this process is woken up (Runnable or Exited)
                    while !matches!(self.procs[proc_idx].state, ProcState::Runnable | ProcState::Exited(_)) {
                        if self.halted.is_some() || (!self.keepalive && proc_idx != 0 && matches!(self.procs[0].state, ProcState::Exited(_))) {
                            return Ok(Term::Atom(self.intern("ok")));
                        }
                        self.tick_other_procs(proc_idx);
                    }
                }
                StepOutcome::Done(v) => return Ok(v),
            }
        }
    }

    fn tick_other_procs(&mut self, skip_idx: usize) {
        self.wake_timers();
        let n = self.run_queue.len();
        let mut ran_any = false;
        for _ in 0..n {
            if let Some(idx) = self.run_queue.pop_front() {
                if idx == skip_idx || self.procs[idx].in_sync_call {
                    self.run_queue.push_back(idx);
                    continue;
                }
                if matches!(self.procs[idx].state, ProcState::Runnable) {
                    ran_any = true;
                    let out = if self.procs[idx].native.is_some() {
                        self.step_native_proc(idx)
                    } else {
                        self.step_proc(idx, 2000, None)
                    };
                    match out {
                        StepOutcome::Yield => {
                            if matches!(self.procs[idx].state, ProcState::Runnable) {
                                self.run_queue.push_back(idx);
                            }
                        }
                        StepOutcome::Done(v) => {
                            let normal_a = self.intern("normal");
                            self.exit_process_idx(idx, Term::Atom(normal_a));
                            let _ = v;
                        }
                        StepOutcome::UncaughtExc(e) => {
                            self.exit_process_idx(idx, e.reason);
                        }
                        _ => {}
                    }
                }
            }
        }
        if !ran_any {
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    pub fn poll_sockets(&mut self) {
        let now = Instant::now();
        let mut to_deliver: Vec<(u64, Term)> = Vec::new();
        let mut new_streams: Vec<(u64, SocketState)> = Vec::new();
        let mut accepted_on_listener: Vec<(u64, u64)> = Vec::new();
        let tcp_a = self.intern("tcp");
        let tcp_closed_a = self.intern("tcp_closed");
        let tcp_passive_a = self.intern("tcp_passive");
        let tcp_error_a = self.intern("tcp_error");
        let econn_a = self.intern("econnreset");

        let sock_ids: Vec<u64> = self.sockets.keys().copied().collect();
        for sid in sock_ids {
            if let Some(sock) = self.sockets.get_mut(&sid) {
                match &mut sock.kind {
                    SocketKind::Listener { listener, pending } => {
                        loop {
                            match listener.accept() {
                                Ok((stream, peer)) => {
                                    let _ = stream.set_nonblocking(true);
                                    let _ = stream.set_nodelay(true);
                                    let local = stream.local_addr().ok();
                                    let cid = self.next_port;
                                    self.next_port += 1;
                                    let cstate = SocketState {
                                        id: cid,
                                        owner: sock.owner,
                                        active: sock.active.clone(),
                                        binary_mode: sock.binary_mode,
                                        packet_mode: sock.packet_mode.clone(),
                                        send_timeout: sock.send_timeout,
                                        local_addr: local,
                                        peer_addr: Some(peer),
                                        recv_oct: 0,
                                        send_oct: 0,
                                        kind: SocketKind::Stream {
                                            stream,
                                            recv_buf: Vec::new(),
                                            eof: false,
                                        },
                                    };
                                    pending.push_back(cid);
                                    new_streams.push((cid, cstate));
                                    accepted_on_listener.push((sid, cid));
                                }
                                Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                                Err(_) => break,
                            }
                        }
                    }
                    SocketKind::Stream { stream, recv_buf, eof } => {
                        if !*eof {
                            let mut buf = [0u8; 65536];
                            match stream.read(&mut buf) {
                                Ok(0) => {
                                    *eof = true;
                                }
                                Ok(n) => {
                                    recv_buf.extend_from_slice(&buf[..n]);
                                    sock.recv_oct += n as u64;
                                }
                                Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
                                Err(_) => {
                                    *eof = true;
                                    if sock.active != ActiveMode::False {
                                        sock.active = ActiveMode::False;
                                        to_deliver.push((sock.owner, Term::tuple(vec![Term::Atom(tcp_error_a), Term::Port(sid), Term::Atom(econn_a)])));
                                    }
                                }
                            }
                        }
                        if sock.active != ActiveMode::False {
                            if !recv_buf.is_empty() {
                                let bytes = std::mem::take(recv_buf);
                                let data = if sock.binary_mode {
                                    Term::Bin(BinVal::from_bytes(bytes))
                                } else {
                                    Term::list(bytes.into_iter().map(|b| Term::Int(b as i128)).collect())
                                };
                                to_deliver.push((sock.owner, Term::tuple(vec![Term::Atom(tcp_a), Term::Port(sid), data])));
                                match sock.active {
                                    ActiveMode::Once => { sock.active = ActiveMode::False; }
                                    ActiveMode::Count(k) => {
                                        if k <= 1 {
                                            sock.active = ActiveMode::False;
                                            to_deliver.push((sock.owner, Term::tuple(vec![Term::Atom(tcp_passive_a), Term::Port(sid)])));
                                        } else {
                                            sock.active = ActiveMode::Count(k - 1);
                                        }
                                    }
                                    _ => {}
                                }
                            } else if *eof {
                                sock.active = ActiveMode::False;
                                to_deliver.push((sock.owner, Term::tuple(vec![Term::Atom(tcp_closed_a), Term::Port(sid)])));
                            }
                        }
                    }
                }
            }
        }
        for (cid, st) in new_streams {
            self.sockets.insert(cid, st);
        }
        for (owner, msg) in to_deliver {
            let _ = self.send_msg(&Term::Pid(owner), msg);
        }

        // Wake WaitingIo processes
        for idx in 0..self.procs.len() {
            let wake_reason = match &self.procs[idx].state {
                ProcState::WaitingIo(IoWait::Sleep(d)) => {
                    if now >= *d { Some(true) } else { None }
                }
                ProcState::WaitingIo(IoWait::Accept { port_id, deadline }) => {
                    let has_conn = match self.sockets.get(port_id) {
                        Some(SocketState { kind: SocketKind::Listener { pending, .. }, .. }) => !pending.is_empty(),
                        _ => true, // closed -> wake so accept returns {error, closed}
                    };
                    if has_conn {
                        Some(false)
                    } else if let Some(d) = deadline {
                        if now >= *d { Some(true) } else { None }
                    } else { None }
                }
                ProcState::WaitingIo(IoWait::Recv { port_id, length, deadline }) => {
                    let ready = match self.sockets.get(port_id) {
                        Some(SocketState { kind: SocketKind::Stream { recv_buf, eof, .. }, .. }) => {
                            *eof || (*length == 0 && !recv_buf.is_empty()) || (*length > 0 && recv_buf.len() >= *length)
                        }
                        _ => true,
                    };
                    if ready {
                        Some(false)
                    } else if let Some(d) = deadline {
                        if now >= *d { Some(true) } else { None }
                    } else { None }
                }
                _ => None,
            };
            if let Some(timed_out) = wake_reason {
                self.procs[idx].io_timed_out = timed_out;
                self.procs[idx].state = ProcState::Runnable;
                self.run_queue.push_back(idx);
            }
        }
    }

    fn poll_dist(&mut self) {
        for _ in 0..256 {
            let Some((pid, bytes)) = self.dist.as_mut().and_then(kylix_dist::Dist::poll) else { break };
            match kylix_bif::decode_etf(&bytes, &mut self.atoms) {
                Ok(msg) => { let _ = self.send_msg(&Term::Pid(pid), msg); }
                Err(e) => eprintln!("JInterface ETF: {e}"),
            }
        }
    }

    pub fn wake_timers(&mut self) {
        self.poll_dist();
        let now = Instant::now();
        // 1. Fire VM timers (send_after / start_timer / send_interval)
        let mut fired: Vec<(Term, Term)> = Vec::new();
        let timeout_a = self.intern("timeout");
        let mut i = 0;
        while i < self.timers.len() {
            if now >= self.timers[i].deadline {
                let msg = if self.timers[i].is_timer_msg {
                    Term::tuple(vec![Term::Atom(timeout_a), Term::Ref(self.timers[i].ref_id), self.timers[i].msg.clone()])
                } else {
                    self.timers[i].msg.clone()
                };
                fired.push((self.timers[i].dest.clone(), msg));
                if let Some(interval) = self.timers[i].interval {
                    self.timers[i].deadline = now + interval;
                    i += 1;
                } else {
                    self.timers.remove(i);
                }
            } else {
                i += 1;
            }
        }
        for (dest, msg) in fired {
            let _ = self.send_msg(&dest, msg);
        }

        // 2. Poll non-blocking TCP sockets
        self.poll_sockets();

        // 3. Wake processes sleeping on receive/gen_server timeout
        for idx in 0..self.procs.len() {
            if let ProcState::Waiting(Some(deadline)) = self.procs[idx].state {
                if now >= deadline {
                    self.procs[idx].state = ProcState::Runnable;
                    self.run_queue.push_back(idx);
                }
            }
        }
    }

    fn parse_timeout_opt(&self, t: &Term) -> Option<Instant> {
        match t {
            Term::Int(ms) if *ms >= 0 => Some(Instant::now() + Duration::from_millis(*ms as u64)),
            _ => None,
        }
    }

    pub fn start_sup_child(&mut self, sup_idx: usize, child: &mut SupChild, extra_args: &[Term]) -> Result<u64, Term> {
        let (m, f, mut args) = child.start_mfa.clone();
        args.extend_from_slice(extra_args);
        match self.call_mfa_sync(sup_idx, m, f, &args) {
            Ok(Term::Tuple(v)) if v.len() >= 2 => {
                let ok_a = self.intern("ok");
                if matches!(v[0], Term::Atom(a) if a == ok_a) {
                    if let Term::Pid(cpid) = v[1] {
                        let sup_pid = self.procs[sup_idx].pid;
                        self.link_procs(sup_pid, cpid);
                        child.pid = Some(cpid);
                        return Ok(cpid);
                    }
                }
                Err(Term::Tuple(v))
            }
            Ok(other) => {
                let ignore_a = self.intern("ignore");
                if matches!(other, Term::Atom(a) if a == ignore_a) {
                    child.pid = None;
                    return Ok(0);
                }
                Err(other)
            }
            Err(e) => {
                if std::env::var_os("KYLIX_TRACE_EXC").is_some() {
                    eprintln!("[KYLIX_SUP_CHILD_ERR] {}:{} -> {}:{}", self.atoms.get(m), self.atoms.get(f), self.atoms.get(e.class), kylix_bif::format_term(&e.reason, &self.atoms));
                }
                Err(e.reason)
            }
        }
    }

    fn step_native_proc(&mut self, idx: usize) -> StepOutcome {
        let native = match self.procs[idx].native.take() {
            Some(n) => n,
            None => return StepOutcome::Waiting,
        };
        match native {
            NativeProc::GenServer { module, mut state, mut timeout } => {
                let msg_opt = self.procs[idx].mailbox.pop_front();
                let (call_from, res) = if let Some(msg) = msg_opt {
                    let gcall = self.intern("$gen_call");
                    let gcast = self.intern("$gen_cast");
                    let hcall = self.intern("handle_call");
                    let hcast = self.intern("handle_cast");
                    let hinfo = self.intern("handle_info");
                    match &msg {
                        Term::Tuple(v) if v.len() == 3 && matches!(v[0], Term::Atom(a) if a == gcall) => {
                            let from = v[1].clone();
                            let req = v[2].clone();
                            (Some(from.clone()), self.call_mfa_sync(idx, module, hcall, &[req, from, state.clone()]))
                        }
                        Term::Tuple(v) if v.len() == 2 && matches!(v[0], Term::Atom(a) if a == gcast) => {
                            let req = v[1].clone();
                            (None, self.call_mfa_sync(idx, module, hcast, &[req, state.clone()]))
                        }
                        _ => (None, self.call_mfa_sync(idx, module, hinfo, &[msg, state.clone()])),
                    }
                } else if let Some(dl) = timeout {
                    if Instant::now() >= dl {
                        timeout = None;
                        let hinfo = self.intern("handle_info");
                        let timeout_a = Term::Atom(self.intern("timeout"));
                        (None, self.call_mfa_sync(idx, module, hinfo, &[timeout_a, state.clone()]))
                    } else {
                        self.procs[idx].native = Some(NativeProc::GenServer { module, state, timeout });
                        self.procs[idx].state = ProcState::Waiting(timeout);
                        return StepOutcome::Waiting;
                    }
                } else {
                    self.procs[idx].native = Some(NativeProc::GenServer { module, state, timeout });
                    self.procs[idx].state = ProcState::Waiting(None);
                    return StepOutcome::Waiting;
                };

                let reply_a = self.intern("reply");
                let noreply_a = self.intern("noreply");
                let stop_a = self.intern("stop");
                let term_a = self.intern("terminate");
                match res {
                    Ok(Term::Tuple(v)) if !v.is_empty() => {
                        match v[0] {
                            Term::Atom(a) if a == reply_a && v.len() >= 3 => {
                                if let Some(Term::Tuple(fv)) = call_from {
                                    if fv.len() == 2 {
                                        let _ = self.send_msg(&fv[0], Term::tuple(vec![fv[1].clone(), v[1].clone()]));
                                    }
                                }
                                state = v[2].clone();
                                timeout = if v.len() >= 4 { self.parse_timeout_opt(&v[3]) } else { None };
                                self.procs[idx].native = Some(NativeProc::GenServer { module, state, timeout });
                                if !self.procs[idx].mailbox.is_empty() {
                                    StepOutcome::Yield
                                } else {
                                    self.procs[idx].state = ProcState::Waiting(timeout);
                                    StepOutcome::Waiting
                                }
                            }
                            Term::Atom(a) if a == noreply_a && v.len() >= 2 => {
                                state = v[1].clone();
                                timeout = if v.len() >= 3 { self.parse_timeout_opt(&v[2]) } else { None };
                                self.procs[idx].native = Some(NativeProc::GenServer { module, state, timeout });
                                if !self.procs[idx].mailbox.is_empty() {
                                    StepOutcome::Yield
                                } else {
                                    self.procs[idx].state = ProcState::Waiting(timeout);
                                    StepOutcome::Waiting
                                }
                            }
                            Term::Atom(a) if a == stop_a && v.len() >= 3 => {
                                let reason = v[1].clone();
                                let new_state = if v.len() >= 4 {
                                    if let Some(Term::Tuple(fv)) = call_from {
                                        if fv.len() == 2 {
                                            let _ = self.send_msg(&fv[0], Term::tuple(vec![fv[1].clone(), v[2].clone()]));
                                        }
                                    }
                                    v[3].clone()
                                } else {
                                    v[2].clone()
                                };
                                let _ = self.call_mfa_sync(idx, module, term_a, &[reason.clone(), new_state]);
                                StepOutcome::Done(reason)
                            }
                            _ => {
                                self.procs[idx].native = Some(NativeProc::GenServer { module, state, timeout });
                                StepOutcome::Yield
                            }
                        }
                    }
                    Ok(_) => {
                        self.procs[idx].native = Some(NativeProc::GenServer { module, state, timeout });
                        StepOutcome::Yield
                    }
                    Err(e) => {
                        let _ = self.call_mfa_sync(idx, module, term_a, &[e.reason.clone(), state]);
                        StepOutcome::UncaughtExc(e)
                    }
                }
            }
            NativeProc::Supervisor { module, strategy, template, mut children } => {
                if let Some(msg) = self.procs[idx].mailbox.pop_front() {
                    let gcall = self.intern("$gen_call");
                    let exit_a = self.intern("EXIT");
                    let which_a = self.intern("which_children");
                    let count_a = self.intern("count_children");
                    let start_child_a = self.intern("start_child");
                    let term_child_a = self.intern("terminate_child");
                    let del_child_a = self.intern("delete_child");
                    let rest_child_a = self.intern("restart_child");
                    let ok_a = self.intern("ok");
                    let err_a = self.intern("error");
                    let undef_a = self.intern("undefined");
                    let simple_a = self.intern("simple_one_for_one");

                    if let Term::Tuple(v) = &msg {
                        if v.len() == 3 && matches!(v[0], Term::Atom(a) if a == gcall) {
                            let from = v[1].clone();
                            let req = v[2].clone();
                            let reply = match &req {
                                Term::Atom(a) if *a == which_a => {
                                    let items: Vec<Term> = children.iter().map(|c| {
                                        let pt = match c.pid {
                                            Some(p) if p > 0 => Term::Pid(p),
                                            _ => Term::Atom(undef_a),
                                        };
                                        Term::tuple(vec![c.id.clone(), pt, Term::Atom(c.child_type), c.modules.clone()])
                                    }).collect();
                                    Term::list(items)
                                }
                                Term::Atom(a) if *a == count_a => {
                                    let specs = children.len() as i128;
                                    let active = children.iter().filter(|c| c.pid.unwrap_or(0) > 0).count() as i128;
                                    let sup_a = self.intern("supervisor");
                                    let sups = children.iter().filter(|c| c.child_type == sup_a).count() as i128;
                                    let workers = specs - sups;
                                    Term::list(vec![
                                        Term::tuple(vec![Term::Atom(self.intern("specs")), Term::Int(specs)]),
                                        Term::tuple(vec![Term::Atom(self.intern("active")), Term::Int(active)]),
                                        Term::tuple(vec![Term::Atom(self.intern("supervisors")), Term::Int(sups)]),
                                        Term::tuple(vec![Term::Atom(self.intern("workers")), Term::Int(workers)]),
                                    ])
                                }
                                Term::Tuple(rv) if rv.len() == 2 && matches!(rv[0], Term::Atom(a) if a == start_child_a) => {
                                    if strategy == simple_a {
                                        if let Some(mut child) = template.clone() {
                                            let extra = rv[1].to_vec().unwrap_or_default();
                                            match self.start_sup_child(idx, &mut child, &extra) {
                                                Ok(cpid) => {
                                                    children.push(child);
                                                    Term::tuple(vec![Term::Atom(ok_a), Term::Pid(cpid)])
                                                }
                                                Err(reason) => Term::tuple(vec![Term::Atom(err_a), reason]),
                                            }
                                        } else {
                                            Term::tuple(vec![Term::Atom(err_a), Term::Atom(self.intern("bad_spec"))])
                                        }
                                    } else if let Some(mut child) = kylix_bif::parse_child_spec(self, &rv[1]) {
                                        match self.start_sup_child(idx, &mut child, &[]) {
                                            Ok(cpid) => {
                                                children.push(child);
                                                Term::tuple(vec![Term::Atom(ok_a), Term::Pid(cpid)])
                                            }
                                            Err(reason) => Term::tuple(vec![Term::Atom(err_a), reason]),
                                        }
                                    } else {
                                        Term::tuple(vec![Term::Atom(err_a), Term::Atom(self.intern("bad_spec"))])
                                    }
                                }
                                Term::Tuple(rv) if rv.len() == 2 && matches!(rv[0], Term::Atom(a) if a == term_child_a) => {
                                    let target = &rv[1];
                                    let mut found = false;
                                    for c in &mut children {
                                        let m = term_eq_exact(&c.id, target) || matches!(target, Term::Pid(p) if c.pid == Some(*p));
                                        if m {
                                            found = true;
                                            if let Some(cpid) = c.pid.take() {
                                                if cpid > 0 {
                                                    let shut = Term::Atom(self.intern("shutdown"));
                                                    let my_pid = self.procs[idx].pid;
                                                    self.deliver_exit_signal(my_pid, cpid, shut);
                                                }
                                            }
                                            break;
                                        }
                                    }
                                    if found { Term::Atom(ok_a) } else { Term::tuple(vec![Term::Atom(err_a), Term::Atom(self.intern("not_found"))]) }
                                }
                                Term::Tuple(rv) if rv.len() == 2 && matches!(rv[0], Term::Atom(a) if a == del_child_a) => {
                                    children.retain(|c| !term_eq_exact(&c.id, &rv[1]));
                                    Term::Atom(ok_a)
                                }
                                Term::Tuple(rv) if rv.len() == 2 && matches!(rv[0], Term::Atom(a) if a == rest_child_a) => {
                                    let mut reply_t = Term::tuple(vec![Term::Atom(err_a), Term::Atom(self.intern("not_found"))]);
                                    for i in 0..children.len() {
                                        if term_eq_exact(&children[i].id, &rv[1]) {
                                            let mut c = children[i].clone();
                                            match self.start_sup_child(idx, &mut c, &[]) {
                                                Ok(cpid) => {
                                                    children[i] = c;
                                                    reply_t = Term::tuple(vec![Term::Atom(ok_a), Term::Pid(cpid)]);
                                                }
                                                Err(r) => { reply_t = Term::tuple(vec![Term::Atom(err_a), r]); }
                                            }
                                            break;
                                        }
                                    }
                                    reply_t
                                }
                                _ => Term::Atom(ok_a),
                            };
                            if let Term::Tuple(fv) = from {
                                if fv.len() == 2 {
                                    let _ = self.send_msg(&fv[0], Term::tuple(vec![fv[1].clone(), reply]));
                                }
                            }
                        } else if v.len() == 3 && matches!(v[0], Term::Atom(a) if a == exit_a) {
                            if let Term::Pid(dead_pid) = v[1] {
                                for c in &mut children {
                                    if c.pid == Some(dead_pid) {
                                        c.pid = None;
                                    }
                                }
                            }
                        }
                    }
                    self.procs[idx].native = Some(NativeProc::Supervisor { module, strategy, template, children });
                    if !self.procs[idx].mailbox.is_empty() {
                        StepOutcome::Yield
                    } else {
                        self.procs[idx].state = ProcState::Waiting(None);
                        StepOutcome::Waiting
                    }
                } else {
                    self.procs[idx].native = Some(NativeProc::Supervisor { module, strategy, template, children });
                    self.procs[idx].state = ProcState::Waiting(None);
                    StepOutcome::Waiting
                }
            }
        }
    }

    pub fn run_scheduler(&mut self, root_pid: u64) -> Result<Term, Exc> {
        let root_idx = *self.pid_to_idx.get(&root_pid).unwrap();
        let mut root_result: Option<Term> = None;
        loop {
            if let Some(_code) = self.halted {
                return Ok(Term::Atom(self.intern("ok")));
            }
            self.wake_timers();
            if let Some(idx) = self.run_queue.pop_front() {
                if !matches!(self.procs[idx].state, ProcState::Runnable) { continue; }
                let out = if self.procs[idx].native.is_some() {
                    self.step_native_proc(idx)
                } else {
                    self.step_proc(idx, 2000, None)
                };
                match out {
                    StepOutcome::Yield => {
                        if matches!(self.procs[idx].state, ProcState::Runnable) {
                            self.run_queue.push_back(idx);
                        }
                    }
                    StepOutcome::Done(v) => {
                        let normal_a = self.intern("normal");
                        self.exit_process_idx(idx, Term::Atom(normal_a));
                        if idx == root_idx {
                            if self.keepalive {
                                root_result = Some(v);
                            } else {
                                return Ok(v);
                            }
                        }
                    }
                    StepOutcome::UncaughtExc(e) => {
                        if std::env::var_os("KYLIX_TRACE_EXC").is_some() {
                            let mname = self.modules.get(self.procs[idx].mod_id).map(|m| self.atoms.get(m.name)).unwrap_or("?");
                            eprintln!("[KYLIX_EXC] pid={} mod={} {}:{}", self.procs[idx].pid, mname, self.atoms.get(e.class), kylix_bif::format_term(&e.reason, &self.atoms));
                        }
                        self.exit_process_idx(idx, e.reason.clone());
                        if idx == root_idx {
                            return Err(e);
                        }
                    }
                    StepOutcome::Waiting => {}
                    StepOutcome::BarrierReturn(v) => {
                        if idx == root_idx { return Ok(v); }
                    }
                }
            } else {
                // Check if root exited
                if matches!(self.procs[root_idx].state, ProcState::Exited(_)) && !self.keepalive {
                    return Ok(root_result.unwrap_or_else(|| Term::Atom(self.intern("ok"))));
                }
                // Find earliest timer deadline
                let mut earliest: Option<Instant> = None;
                let mut has_io = self.dist.is_some() || !self.sockets.is_empty();
                for t in &self.timers {
                    earliest = Some(match earliest { Some(e) => e.min(t.deadline), None => t.deadline });
                }
                for p in &self.procs {
                    match &p.state {
                        ProcState::Waiting(Some(d)) | ProcState::WaitingIo(IoWait::Sleep(d)) => {
                            earliest = Some(match earliest { Some(e) => e.min(*d), None => *d });
                        }
                        ProcState::WaitingIo(IoWait::Accept { deadline, .. })
                        | ProcState::WaitingIo(IoWait::Recv { deadline, .. }) => {
                            has_io = true;
                            if let Some(d) = deadline {
                                earliest = Some(match earliest { Some(e) => e.min(*d), None => *d });
                            }
                        }
                        _ => {}
                    }
                }
                if has_io || self.keepalive {
                    let sleep_d = if let Some(d) = earliest {
                        let now = Instant::now();
                        if d > now { (d - now).min(Duration::from_millis(2)) } else { Duration::from_millis(0) }
                    } else {
                        Duration::from_millis(2)
                    };
                    if !sleep_d.is_zero() { std::thread::sleep(sleep_d); }
                } else if let Some(d) = earliest {
                    let now = Instant::now();
                    if d > now {
                        std::thread::sleep((d - now).min(Duration::from_millis(2)));
                    }
                } else {
                    return Err(self.make_error("deadlock"));
                }
            }
        }
    }

    fn resolve_val(&self, proc_idx: usize, mod_id: usize, arg: &Arg) -> Term {
        let p = &self.procs[proc_idx];
        let m = &self.modules[mod_id];
        match arg {
            Arg::X(i) => p.x[*i].clone(),
            Arg::Y(i) => p.y_stack[p.cur_base + *i].clone(),
            Arg::A(0) => Term::Nil,
            Arg::A(idx) => Term::Atom(m.atoms[*idx as usize]),
            Arg::I(n) => Term::Int(*n),
            Arg::BigI(b) => Term::BigInt(b.clone()),
            Arg::U(n) => Term::Int(*n as i128),
            Arg::Lit(idx) => m.literals[*idx].clone(),
            Arg::Fr(i) => Term::Float(p.f[*i]),
            _ => Term::Nil,
        }
    }

    fn store_val(&mut self, proc_idx: usize, dst: &Arg, val: Term) {
        let p = &mut self.procs[proc_idx];
        match dst {
            Arg::X(i) => p.x[*i] = val,
            Arg::Y(i) => {
                let slot = p.cur_base + *i;
                p.y_stack[slot] = val;
            }
            Arg::Fr(i) => {
                if let Some(f) = val.as_f64() { p.f[*i] = f; }
            }
            _ => {}
        }
    }

    fn unwind_exc(&mut self, proc_idx: usize, exc: Exc, barrier_depth: Option<usize>) -> Option<Exc> {
        let min_depth = barrier_depth.unwrap_or(0);
        loop {
            let base = self.procs[proc_idx].cur_base;
            let size = self.procs[proc_idx].cur_size;
            // Scan y(0)..y(size-1) from top of frame upward (exact BEAM order!)
            let mut found: Option<(usize, bool, usize, usize)> = None;
            for i in 0..size {
                if let Term::CatchTag { is_try, mod_id, fail_pc } = self.procs[proc_idx].y_stack[base + i] {
                    found = Some((i, is_try, mod_id, fail_pc));
                    break;
                }
            }
            if let Some((slot, is_try, cmod, cpc)) = found {
                let mut stack_term = self.build_raw_stack(proc_idx);
                if let Some(frame) = self.pending_undef_frame.take() {
                    stack_term = Term::cons(frame, stack_term);
                }
                if is_try {
                    self.procs[proc_idx].x[0] = Term::Atom(exc.class);
                    self.procs[proc_idx].x[1] = exc.reason;
                    self.procs[proc_idx].x[2] = stack_term;
                } else {
                    // Legacy catch formatting
                    let throw_a = self.intern("throw");
                    let exit_a = self.intern("exit");
                    let big_exit = self.intern("EXIT");
                    let val = if exc.class == throw_a {
                        exc.reason
                    } else if exc.class == exit_a {
                        Term::tuple(vec![Term::Atom(big_exit), exc.reason])
                    } else {
                        Term::tuple(vec![
                            Term::Atom(big_exit),
                            Term::tuple(vec![exc.reason, stack_term]),
                        ])
                    };
                    self.procs[proc_idx].x[0] = val;
                    self.procs[proc_idx].y_stack[base + slot] = Term::Nil;
                }
                self.procs[proc_idx].mod_id = cmod;
                self.procs[proc_idx].pc = cpc;
                return None;
            }
            // Pop frame
            if self.procs[proc_idx].frames.len() <= min_depth {
                return Some(exc);
            }
            if let Some(fr) = self.procs[proc_idx].frames.pop() {
                if fr.is_sync_barrier {
                    self.procs[proc_idx].frames.push(fr);
                    return Some(exc);
                }
                self.procs[proc_idx].y_stack.truncate(base);
                self.procs[proc_idx].cur_base = fr.base;
                self.procs[proc_idx].cur_size = fr.size;
                self.procs[proc_idx].cp = fr.saved_cp;
                if let Some((rmod, rpc)) = fr.saved_cp {
                    self.procs[proc_idx].mod_id = rmod;
                    self.procs[proc_idx].pc = rpc;
                }
            } else {
                return Some(exc);
            }
        }
    }

    fn build_raw_stack(&mut self, proc_idx: usize) -> Term {
        let mod_name = self.modules[self.procs[proc_idx].mod_id].name;
        let line_a = self.intern("line");
        let loc = Term::list(vec![Term::tuple(vec![Term::Atom(line_a), Term::Int(1)])]);
        let entry = Term::tuple(vec![
            Term::Atom(mod_name),
            Term::Atom(self.intern("unknown")),
            Term::Int(0),
            loc,
        ]);
        Term::list(vec![entry])
    }

    // ========================================================================
    // 6. Core BEAM Bytecode Interpreter Loop
    // ========================================================================

    fn step_proc(&mut self, proc_idx: usize, mut budget: usize, barrier_depth: Option<usize>) -> StepOutcome {
        while budget > 0 {
            if self.halted.is_some() {
                return StepOutcome::Done(Term::Atom(self.intern("ok")));
            }
            let mod_id = self.procs[proc_idx].mod_id;
            let pc = self.procs[proc_idx].pc;
            let instr = self.modules[mod_id].code[pc].clone();
            self.procs[proc_idx].pc = pc + 1;

            macro_rules! jump_lbl {
                ($lbl_arg:expr) => {{
                    if let Arg::F(lbl) = $lbl_arg {
                        if lbl > 0 {
                            self.procs[proc_idx].pc = self.modules[mod_id].labels[lbl];
                        }
                    }
                }};
            }

            macro_rules! raise_now {
                ($exc:expr) => {{
                    let e = $exc;
                    if let Some(uncaught) = self.unwind_exc(proc_idx, e, barrier_depth) {
                        return StepOutcome::UncaughtExc(uncaught);
                    }
                    continue;
                }};
            }

            match instr.op {
                // label, line, executable_line, debug_line, on_load, nif_start, test_heap, recv_marker_*
                1 | 16 | 149 | 153 | 173..=176 | 179 | 183 | 184 => {}
                // func_info -> function_clause exception!
                2 => {
                    raise_now!(self.make_error("function_clause"));
                }
                // int_code_end
                3 => {
                    return StepOutcome::Done(self.procs[proc_idx].x[0].clone());
                }
                // call Arity Label
                4 => {
                    budget = budget.saturating_sub(1);
                    let ret_pc = self.procs[proc_idx].pc;
                    self.procs[proc_idx].cp = Some((mod_id, ret_pc));
                    jump_lbl!(instr.args[1]);
                }
                // call_last Arity Label Deallocate
                5 => {
                    budget = budget.saturating_sub(1);
                    if let Arg::U(dealloc) = instr.args[2] {
                        self.do_deallocate(proc_idx, dealloc);
                    }
                    jump_lbl!(instr.args[1]);
                }
                // call_only Arity Label
                6 => {
                    budget = budget.saturating_sub(1);
                    jump_lbl!(instr.args[1]);
                }
                // call_ext Arity ExtFunc
                7 => {
                    budget = budget.saturating_sub(1);
                    let mut arity = match instr.args[0] { Arg::U(a) => a, _ => 0 };
                    let imp_idx = match instr.args[1] { Arg::U(i) => i, _ => 0 };
                    let (mut m_atom, mut f_atom, _) = self.modules[mod_id].imports[imp_idx];
                    let mut args: Vec<Term> = self.procs[proc_idx].x[..arity].to_vec();
                    if self.atoms.get(m_atom) == "erlang" && self.atoms.get(f_atom) == "apply" && arity == 3 {
                        match (&args[0], &args[1], args[2].to_vec()) {
                            (Term::Atom(tm), Term::Atom(tf), Some(al)) => {
                                m_atom = *tm; f_atom = *tf; arity = al.len();
                                for (i, v) in al.iter().enumerate() { self.procs[proc_idx].x[i] = v.clone(); }
                                args = al;
                            }
                            _ => raise_now!(self.make_error("badarg")),
                        }
                    }
                    if let Some(res) = kylix_bif::try_bif(self, proc_idx, m_atom, f_atom, &args) {
                        if matches!(self.procs[proc_idx].state, ProcState::Waiting(_) | ProcState::WaitingIo(_)) {
                            self.procs[proc_idx].pc = pc;
                            return StepOutcome::Waiting;
                        }
                        match res {
                            Ok(val) => { self.procs[proc_idx].x[0] = val; }
                            Err(e) => raise_now!(e),
                        }
                    } else if let Some(target_mod) = self.ensure_module(m_atom) {
                        if let Some(&lbl) = self.modules[target_mod].exports.get(&(f_atom, arity)) {
                            let ret_pc = self.procs[proc_idx].pc;
                            self.procs[proc_idx].cp = Some((mod_id, ret_pc));
                            self.procs[proc_idx].mod_id = target_mod;
                            self.procs[proc_idx].pc = self.modules[target_mod].labels[lbl];
                        } else {
                            raise_now!(self.make_undef_args(m_atom, f_atom, &args));
                        }
                    } else {
                        raise_now!(self.make_undef_args(m_atom, f_atom, &args));
                    }
                }
                // call_ext_last Arity ExtFunc Deallocate
                8 => {
                    budget = budget.saturating_sub(1);
                    let mut arity = match instr.args[0] { Arg::U(a) => a, _ => 0 };
                    let imp_idx = match instr.args[1] { Arg::U(i) => i, _ => 0 };
                    let dealloc = match instr.args[2] { Arg::U(d) => d, _ => 0 };
                    let (mut m_atom, mut f_atom, _) = self.modules[mod_id].imports[imp_idx];
                    let mut args: Vec<Term> = self.procs[proc_idx].x[..arity].to_vec();
                    if self.atoms.get(m_atom) == "erlang" && self.atoms.get(f_atom) == "apply" && arity == 3 {
                        match (&args[0], &args[1], args[2].to_vec()) {
                            (Term::Atom(tm), Term::Atom(tf), Some(al)) => {
                                m_atom = *tm; f_atom = *tf; arity = al.len();
                                for (i, v) in al.iter().enumerate() { self.procs[proc_idx].x[i] = v.clone(); }
                                args = al;
                            }
                            _ => raise_now!(self.make_error("badarg")),
                        }
                    }
                    if let Some(res) = kylix_bif::try_bif(self, proc_idx, m_atom, f_atom, &args) {
                        if matches!(self.procs[proc_idx].state, ProcState::Waiting(_) | ProcState::WaitingIo(_)) {
                            self.procs[proc_idx].pc = pc;
                            return StepOutcome::Waiting;
                        }
                        match res {
                            Ok(val) => {
                                self.procs[proc_idx].x[0] = val;
                                self.do_deallocate(proc_idx, dealloc);
                                if let Some(out) = self.do_return(proc_idx, barrier_depth) {
                                    return out;
                                }
                            }
                            Err(e) => raise_now!(e),
                        }
                    } else if let Some(target_mod) = self.ensure_module(m_atom) {
                        if let Some(&lbl) = self.modules[target_mod].exports.get(&(f_atom, arity)) {
                            self.do_deallocate(proc_idx, dealloc);
                            self.procs[proc_idx].mod_id = target_mod;
                            self.procs[proc_idx].pc = self.modules[target_mod].labels[lbl];
                        } else {
                            raise_now!(self.make_undef_args(m_atom, f_atom, &args));
                        }
                    } else {
                        raise_now!(self.make_undef_args(m_atom, f_atom, &args));
                    }
                }
                // call_ext_only Arity ExtFunc
                78 => {
                    budget = budget.saturating_sub(1);
                    let mut arity = match instr.args[0] { Arg::U(a) => a, _ => 0 };
                    let imp_idx = match instr.args[1] { Arg::U(i) => i, _ => 0 };
                    let (mut m_atom, mut f_atom, _) = self.modules[mod_id].imports[imp_idx];
                    let mut args: Vec<Term> = self.procs[proc_idx].x[..arity].to_vec();
                    if self.atoms.get(m_atom) == "erlang" && self.atoms.get(f_atom) == "apply" && arity == 3 {
                        match (&args[0], &args[1], args[2].to_vec()) {
                            (Term::Atom(tm), Term::Atom(tf), Some(al)) => {
                                m_atom = *tm; f_atom = *tf; arity = al.len();
                                for (i, v) in al.iter().enumerate() { self.procs[proc_idx].x[i] = v.clone(); }
                                args = al;
                            }
                            _ => raise_now!(self.make_error("badarg")),
                        }
                    }
                    if let Some(res) = kylix_bif::try_bif(self, proc_idx, m_atom, f_atom, &args) {
                        if matches!(self.procs[proc_idx].state, ProcState::Waiting(_) | ProcState::WaitingIo(_)) {
                            self.procs[proc_idx].pc = pc;
                            return StepOutcome::Waiting;
                        }
                        match res {
                            Ok(val) => {
                                self.procs[proc_idx].x[0] = val;
                                if let Some(out) = self.do_return(proc_idx, barrier_depth) {
                                    return out;
                                }
                            }
                            Err(e) => raise_now!(e),
                        }
                    } else if let Some(target_mod) = self.ensure_module(m_atom) {
                        if let Some(&lbl) = self.modules[target_mod].exports.get(&(f_atom, arity)) {
                            self.procs[proc_idx].mod_id = target_mod;
                            self.procs[proc_idx].pc = self.modules[target_mod].labels[lbl];
                        } else {
                            raise_now!(self.make_undef_args(m_atom, f_atom, &args));
                        }
                    } else {
                        raise_now!(self.make_undef_args(m_atom, f_atom, &args));
                    }
                }
                // bif0 Bif Dst
                9 => {
                    let imp_idx = match instr.args[0] { Arg::U(i) => i, _ => 0 };
                    let (m_atom, f_atom, _) = self.modules[mod_id].imports[imp_idx];
                    match kylix_bif::try_bif(self, proc_idx, m_atom, f_atom, &[]) {
                        Some(Ok(v)) => self.store_val(proc_idx, &instr.args[1], v),
                        Some(Err(e)) => raise_now!(e),
                        None => raise_now!(self.make_error("undef")),
                    }
                }
                // bif1 Fail Bif A1 Dst
                10 => {
                    let imp_idx = match instr.args[1] { Arg::U(i) => i, _ => 0 };
                    let (m_atom, f_atom, _) = self.modules[mod_id].imports[imp_idx];
                    let a1 = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    match kylix_bif::try_bif(self, proc_idx, m_atom, f_atom, &[a1]) {
                        Some(Ok(v)) => self.store_val(proc_idx, &instr.args[3], v),
                        Some(Err(e)) => {
                            if let Arg::F(0) = instr.args[0] { raise_now!(e); }
                            jump_lbl!(instr.args[0]);
                        }
                        None => raise_now!(self.make_error("undef")),
                    }
                }
                // bif2 Fail Bif A1 A2 Dst
                11 => {
                    let imp_idx = match instr.args[1] { Arg::U(i) => i, _ => 0 };
                    let (m_atom, f_atom, _) = self.modules[mod_id].imports[imp_idx];
                    let a1 = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let a2 = self.resolve_val(proc_idx, mod_id, &instr.args[3]);
                    match kylix_bif::try_bif(self, proc_idx, m_atom, f_atom, &[a1, a2]) {
                        Some(Ok(v)) => self.store_val(proc_idx, &instr.args[4], v),
                        Some(Err(e)) => {
                            if let Arg::F(0) = instr.args[0] { raise_now!(e); }
                            jump_lbl!(instr.args[0]);
                        }
                        None => raise_now!(self.make_error("undef")),
                    }
                }
                // bif3 Fail Bif A1 A2 A3 Dst (OTP 29!)
                185 => {
                    let imp_idx = match instr.args[1] { Arg::U(i) => i, _ => 0 };
                    let (m_atom, f_atom, _) = self.modules[mod_id].imports[imp_idx];
                    let a1 = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let a2 = self.resolve_val(proc_idx, mod_id, &instr.args[3]);
                    let a3 = self.resolve_val(proc_idx, mod_id, &instr.args[4]);
                    match kylix_bif::try_bif(self, proc_idx, m_atom, f_atom, &[a1, a2, a3]) {
                        Some(Ok(v)) => self.store_val(proc_idx, &instr.args[5], v),
                        Some(Err(e)) => {
                            if let Arg::F(0) = instr.args[0] { raise_now!(e); }
                            jump_lbl!(instr.args[0]);
                        }
                        None => raise_now!(self.make_error("undef")),
                    }
                }
                // gc_bif1 Fail Live Bif A1 Dst
                124 => {
                    let imp_idx = match instr.args[2] { Arg::U(i) => i, _ => 0 };
                    let (m_atom, f_atom, _) = self.modules[mod_id].imports[imp_idx];
                    let a1 = self.resolve_val(proc_idx, mod_id, &instr.args[3]);
                    match kylix_bif::try_bif(self, proc_idx, m_atom, f_atom, &[a1]) {
                        Some(Ok(v)) => self.store_val(proc_idx, &instr.args[4], v),
                        Some(Err(e)) => {
                            if let Arg::F(0) = instr.args[0] { raise_now!(e); }
                            jump_lbl!(instr.args[0]);
                        }
                        None => raise_now!(self.make_error("undef")),
                    }
                }
                // gc_bif2 Fail Live Bif A1 A2 Dst
                125 => {
                    let imp_idx = match instr.args[2] { Arg::U(i) => i, _ => 0 };
                    let (m_atom, f_atom, _) = self.modules[mod_id].imports[imp_idx];
                    let a1 = self.resolve_val(proc_idx, mod_id, &instr.args[3]);
                    let a2 = self.resolve_val(proc_idx, mod_id, &instr.args[4]);
                    match kylix_bif::try_bif(self, proc_idx, m_atom, f_atom, &[a1, a2]) {
                        Some(Ok(v)) => self.store_val(proc_idx, &instr.args[5], v),
                        Some(Err(e)) => {
                            if let Arg::F(0) = instr.args[0] { raise_now!(e); }
                            jump_lbl!(instr.args[0]);
                        }
                        None => raise_now!(self.make_error("undef")),
                    }
                }
                // gc_bif3 Fail Live Bif A1 A2 A3 Dst
                152 => {
                    let imp_idx = match instr.args[2] { Arg::U(i) => i, _ => 0 };
                    let (m_atom, f_atom, _) = self.modules[mod_id].imports[imp_idx];
                    let a1 = self.resolve_val(proc_idx, mod_id, &instr.args[3]);
                    let a2 = self.resolve_val(proc_idx, mod_id, &instr.args[4]);
                    let a3 = self.resolve_val(proc_idx, mod_id, &instr.args[5]);
                    match kylix_bif::try_bif(self, proc_idx, m_atom, f_atom, &[a1, a2, a3]) {
                        Some(Ok(v)) => self.store_val(proc_idx, &instr.args[6], v),
                        Some(Err(e)) => {
                            if let Arg::F(0) = instr.args[0] { raise_now!(e); }
                            jump_lbl!(instr.args[0]);
                        }
                        None => raise_now!(self.make_error("undef")),
                    }
                }
                // allocate / allocate_heap
                12 | 13 => {
                    let need = match instr.args[0] { Arg::U(n) => n, _ => 0 };
                    let p = &mut self.procs[proc_idx];
                    let old_base = p.cur_base;
                    let old_size = p.cur_size;
                    let new_base = p.y_stack.len();
                    p.y_stack.resize(new_base + need, Term::Nil);
                    p.frames.push(Frame {
                        saved_cp: p.cp,
                        base: old_base,
                        size: old_size,
                        is_sync_barrier: false,
                    });
                    p.cp = None;
                    p.cur_base = new_base;
                    p.cur_size = need;
                }
                // init_yregs List
                172 => {
                    if let Arg::List(ys) = &instr.args[0] {
                        for y in ys {
                            self.store_val(proc_idx, y, Term::Nil);
                        }
                    }
                }
                // trim N Remaining
                136 => {
                    let n = match instr.args[0] { Arg::U(k) => k, _ => 0 };
                    let p = &mut self.procs[proc_idx];
                    let rem = p.cur_size.saturating_sub(n);
                    for i in 0..rem {
                        p.y_stack[p.cur_base + i] = p.y_stack[p.cur_base + i + n].clone();
                    }
                    p.cur_size = rem;
                    p.y_stack.truncate(p.cur_base + rem);
                }
                // deallocate N
                18 => {
                    let n = match instr.args[0] { Arg::U(k) => k, _ => 0 };
                    self.do_deallocate(proc_idx, n);
                }
                // return
                19 => {
                    if let Some(out) = self.do_return(proc_idx, barrier_depth) {
                        return out;
                    }
                }
                // send
                20 => {
                    let dest = self.procs[proc_idx].x[0].clone();
                    let msg = self.procs[proc_idx].x[1].clone();
                    match self.send_msg(&dest, msg) {
                        Ok(v) => self.procs[proc_idx].x[0] = v,
                        Err(e) => raise_now!(e),
                    }
                }
                // loop_rec Fail Dst
                23 => {
                    let p = &mut self.procs[proc_idx];
                    if p.recv_pos < p.mailbox.len() {
                        let msg = p.mailbox[p.recv_pos].clone();
                        self.store_val(proc_idx, &instr.args[1], msg);
                    } else {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // remove_message
                21 => {
                    let p = &mut self.procs[proc_idx];
                    if p.recv_pos < p.mailbox.len() {
                        p.mailbox.remove(p.recv_pos);
                    }
                    p.recv_pos = 0;
                    p.recv_deadline = None;
                }
                // loop_rec_end Label
                24 => {
                    self.procs[proc_idx].recv_pos += 1;
                    jump_lbl!(instr.args[0]);
                }
                // wait Label
                25 => {
                    jump_lbl!(instr.args[0]);
                    self.procs[proc_idx].state = ProcState::Waiting(None);
                    return StepOutcome::Waiting;
                }
                // wait_timeout Label Time
                26 => {
                    let t_val = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let inf_a = self.intern("infinity");
                    match t_val {
                        Term::Atom(a) if a == inf_a => {
                            jump_lbl!(instr.args[0]);
                            self.procs[proc_idx].state = ProcState::Waiting(None);
                            return StepOutcome::Waiting;
                        }
                        Term::Int(0) => {
                            self.procs[proc_idx].recv_deadline = None;
                        }
                        Term::Int(ms) if ms > 0 => {
                            let now = Instant::now();
                            let dl = match self.procs[proc_idx].recv_deadline {
                                Some(d) => d,
                                None => {
                                    let d = now + Duration::from_millis(ms as u64);
                                    self.procs[proc_idx].recv_deadline = Some(d);
                                    d
                                }
                            };
                            if now >= dl {
                                self.procs[proc_idx].recv_deadline = None;
                            } else {
                                jump_lbl!(instr.args[0]);
                                self.procs[proc_idx].state = ProcState::Waiting(Some(dl));
                                return StepOutcome::Waiting;
                            }
                        }
                        _ => raise_now!(self.make_error("timeout_value")),
                    }
                }
                // timeout
                22 => {
                    self.procs[proc_idx].recv_pos = 0;
                    self.procs[proc_idx].recv_deadline = None;
                    self.procs[proc_idx].state = ProcState::Runnable;
                }
                // Comparisons: is_lt(39), is_ge(40), is_eq(41), is_ne(42), is_eq_exact(43), is_ne_exact(44)
                39..=44 => {
                    let a = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let b = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let pass = match instr.op {
                        39 => term_cmp(&a, &b, false) == Ordering::Less,
                        40 => term_cmp(&a, &b, false) != Ordering::Less,
                        41 => term_eq_arith(&a, &b),
                        42 => !term_eq_arith(&a, &b),
                        43 => term_eq_exact(&a, &b),
                        44 => !term_eq_exact(&a, &b),
                        _ => false,
                    };
                    if !pass { jump_lbl!(instr.args[0]); }
                }
                // Type tests 45..=57, 77, 114, 115, 129, 156
                45 => { if !self.resolve_val(proc_idx, mod_id, &instr.args[1]).is_integer() { jump_lbl!(instr.args[0]); } }
                46 => { if !matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::Float(_)) { jump_lbl!(instr.args[0]); } }
                47 => { if !self.resolve_val(proc_idx, mod_id, &instr.args[1]).is_number() { jump_lbl!(instr.args[0]); } }
                48 => { if !matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::Atom(_)) { jump_lbl!(instr.args[0]); } }
                49 => { if !matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::Pid(_)) { jump_lbl!(instr.args[0]); } }
                50 => { if !matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::Ref(_)) { jump_lbl!(instr.args[0]); } }
                51 => { jump_lbl!(instr.args[0]); } // is_port
                52 => { if !matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::Nil) { jump_lbl!(instr.args[0]); } }
                53 => {
                    match self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        Term::Bin(b) if b.bit_len % 8 == 0 => {}
                        _ => jump_lbl!(instr.args[0]),
                    }
                }
                55 => { if !matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::Nil | Term::Cons(_)) { jump_lbl!(instr.args[0]); } }
                56 => { if !matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::Cons(_)) { jump_lbl!(instr.args[0]); } }
                57 => { if !matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::Tuple(_)) { jump_lbl!(instr.args[0]); } }
                // test_arity Fail Reg Arity
                58 => {
                    let ar = match instr.args[2] { Arg::U(n) => n, _ => 0 };
                    match self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        Term::Tuple(v) if v.len() == ar => {}
                        _ => jump_lbl!(instr.args[0]),
                    }
                }
                // select_val Arg Fail List
                59 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    let mut matched = false;
                    if let Arg::List(items) = &instr.args[2] {
                        let mut i = 0;
                        while i + 1 < items.len() {
                            let cand = self.resolve_val(proc_idx, mod_id, &items[i]);
                            if term_eq_exact(&v, &cand) {
                                jump_lbl!(items[i + 1]);
                                matched = true;
                                break;
                            }
                            i += 2;
                        }
                    }
                    if !matched { jump_lbl!(instr.args[1]); }
                }
                // select_tuple_arity Tuple Fail List
                60 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    let mut matched = false;
                    if let Term::Tuple(elems) = v {
                        if let Arg::List(items) = &instr.args[2] {
                            let mut i = 0;
                            while i + 1 < items.len() {
                                if let Arg::U(ar) = items[i] {
                                    if ar == elems.len() {
                                        jump_lbl!(items[i + 1]);
                                        matched = true;
                                        break;
                                    }
                                }
                                i += 2;
                            }
                        }
                    }
                    if !matched { jump_lbl!(instr.args[1]); }
                }
                // jump Label
                61 => { jump_lbl!(instr.args[0]); }
                // catch Reg Fail
                62 => {
                    let fail_pc = match instr.args[1] {
                        Arg::F(lbl) => self.modules[mod_id].labels[lbl],
                        _ => 0,
                    };
                    self.store_val(proc_idx, &instr.args[0], Term::CatchTag { is_try: false, mod_id, fail_pc });
                }
                // catch_end Reg
                63 => {
                    self.store_val(proc_idx, &instr.args[0], Term::Nil);
                }
                // move Src Dst
                64 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    self.store_val(proc_idx, &instr.args[1], v);
                }
                // get_list Src Head Tail
                65 => {
                    if let Term::Cons(pair) = self.resolve_val(proc_idx, mod_id, &instr.args[0]) {
                        let (h, t) = (pair.0.clone(), pair.1.clone());
                        self.store_val(proc_idx, &instr.args[1], h);
                        self.store_val(proc_idx, &instr.args[2], t);
                    }
                }
                // get_tuple_element Src Idx Dst
                66 => {
                    let idx = match instr.args[1] { Arg::U(i) => i, _ => 0 };
                    if let Term::Tuple(v) = self.resolve_val(proc_idx, mod_id, &instr.args[0]) {
                        self.store_val(proc_idx, &instr.args[2], v[idx].clone());
                    }
                }
                // put_list H T Dst
                69 => {
                    let h = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    let t = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    self.store_val(proc_idx, &instr.args[2], Term::cons(h, t));
                }
                // badmatch Val
                72 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    raise_now!(self.make_error_tuple("badmatch", v));
                }
                // if_end
                73 => { raise_now!(self.make_error("if_clause")); }
                // case_end Val
                74 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    raise_now!(self.make_error_tuple("case_clause", v));
                }
                // call_fun Arity
                75 => {
                    budget = budget.saturating_sub(1);
                    let arity = match instr.args[0] { Arg::U(a) => a, _ => 0 };
                    let fun_term = self.procs[proc_idx].x[arity].clone();
                    let args: Vec<Term> = self.procs[proc_idx].x[..arity].to_vec();
                    match self.call_fun_sync(proc_idx, &fun_term, &args) {
                        Ok(v) => self.procs[proc_idx].x[0] = v,
                        Err(e) => raise_now!(e),
                    }
                }
                // call_fun2 Tag Arity Func
                178 => {
                    budget = budget.saturating_sub(1);
                    let arity = match instr.args[1] { Arg::U(a) => a, _ => 0 };
                    let fun_term = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let args: Vec<Term> = self.procs[proc_idx].x[..arity].to_vec();
                    match self.call_fun_sync(proc_idx, &fun_term, &args) {
                        Ok(v) => self.procs[proc_idx].x[0] = v,
                        Err(e) => raise_now!(e),
                    }
                }
                // is_function Fail Reg
                77 => { if !matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::Fun(_)) { jump_lbl!(instr.args[0]); } }
                // is_boolean Fail Reg
                114 => {
                    let t_a = self.intern("true");
                    let f_a = self.intern("false");
                    match self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        Term::Atom(a) if a == t_a || a == f_a => {}
                        _ => jump_lbl!(instr.args[0]),
                    }
                }
                // is_function2 Fail Reg Arity
                115 => {
                    let want = match self.resolve_val(proc_idx, mod_id, &instr.args[2]) { Term::Int(n) => n as usize, _ => usize::MAX };
                    match self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        Term::Fun(fv) => {
                            let ar = match fv.as_ref() { FunVal::Local { arity, .. } => *arity, FunVal::Export { arity, .. } => *arity };
                            if ar != want { jump_lbl!(instr.args[0]); }
                        }
                        _ => jump_lbl!(instr.args[0]),
                    }
                }
                // is_bitstr Fail Reg
                129 => { if !matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::Bin(_)) { jump_lbl!(instr.args[0]); } }
                // Floating point ops 96..=102
                96 | 97 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    if let Some(fv) = v.as_f64() {
                        self.store_val(proc_idx, &instr.args[1], Term::Float(fv));
                    } else {
                        raise_now!(self.make_error("badarith"));
                    }
                }
                98..=101 => {
                    let a = self.resolve_val(proc_idx, mod_id, &instr.args[1]).as_f64().unwrap_or(f64::NAN);
                    let b = self.resolve_val(proc_idx, mod_id, &instr.args[2]).as_f64().unwrap_or(f64::NAN);
                    let r = match instr.op { 98 => a + b, 99 => a - b, 100 => a * b, _ => a / b };
                    if !r.is_finite() { raise_now!(self.make_error("badarith")); }
                    self.store_val(proc_idx, &instr.args[3], Term::Float(r));
                }
                102 => {
                    let a = self.resolve_val(proc_idx, mod_id, &instr.args[1]).as_f64().unwrap_or(f64::NAN);
                    self.store_val(proc_idx, &instr.args[2], Term::Float(-a));
                }
                // try Reg Fail
                104 => {
                    let fail_pc = match instr.args[1] {
                        Arg::F(lbl) => self.modules[mod_id].labels[lbl],
                        _ => 0,
                    };
                    self.store_val(proc_idx, &instr.args[0], Term::CatchTag { is_try: true, mod_id, fail_pc });
                }
                // try_end / try_case Reg
                105 | 106 => {
                    self.store_val(proc_idx, &instr.args[0], Term::Nil);
                }
                // try_case_end Val
                107 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    raise_now!(self.make_error_tuple("try_clause", v));
                }
                // raise Stack Reason
                108 => {
                    let reason = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    raise_now!(Exc { class: self.intern("error"), reason });
                }
                // apply Arity / apply_last Arity Dealloc
                112 | 113 => {
                    budget = budget.saturating_sub(1);
                    let arity = match instr.args[0] { Arg::U(a) => a, _ => 0 };
                    let m_term = self.procs[proc_idx].x[arity].clone();
                    let f_term = self.procs[proc_idx].x[arity + 1].clone();
                    let args: Vec<Term> = self.procs[proc_idx].x[..arity].to_vec();
                    let (m_a, f_a) = match (m_term, f_term) {
                        (Term::Atom(m), Term::Atom(f)) => (m, f),
                        _ => raise_now!(self.make_error("badarg")),
                    };
                    if let Some(res) = kylix_bif::try_bif(self, proc_idx, m_a, f_a, &args) {
                        if matches!(self.procs[proc_idx].state, ProcState::Waiting(_) | ProcState::WaitingIo(_)) {
                            self.procs[proc_idx].pc = pc;
                            return StepOutcome::Waiting;
                        }
                        match res {
                            Ok(v) => {
                                self.procs[proc_idx].x[0] = v;
                                if instr.op == 113 {
                                    if let Arg::U(dealloc) = instr.args[1] {
                                        self.do_deallocate(proc_idx, dealloc);
                                    }
                                    if let Some(out) = self.do_return(proc_idx, barrier_depth) {
                                        return out;
                                    }
                                }
                            }
                            Err(e) => raise_now!(e),
                        }
                    } else if let Some(target_mod) = self.ensure_module(m_a) {
                        if let Some(&lbl) = self.modules[target_mod].exports.get(&(f_a, arity)) {
                            if instr.op == 113 {
                                if let Arg::U(dealloc) = instr.args[1] {
                                    self.do_deallocate(proc_idx, dealloc);
                                }
                            } else {
                                let ret_pc = self.procs[proc_idx].pc;
                                self.procs[proc_idx].cp = Some((mod_id, ret_pc));
                            }
                            self.procs[proc_idx].mod_id = target_mod;
                            self.procs[proc_idx].pc = self.modules[target_mod].labels[lbl];
                        } else {
                            raise_now!(self.make_undef_args(m_a, f_a, &args));
                        }
                    } else {
                        raise_now!(self.make_undef_args(m_a, f_a, &args));
                    }
                }
                // Maps: put_map_assoc(154), put_map_exact(155), is_map(156), has_map_fields(157), get_map_elements(158)
                154 | 155 => {
                    let src = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let exact = instr.op == 155;
                    let mut m = match src {
                        Term::Map(map) => (*map).clone(),
                        other => {
                            if let Arg::F(0) = instr.args[0] {
                                raise_now!(self.make_error_tuple("badmap", other));
                            }
                            jump_lbl!(instr.args[0]);
                            continue;
                        }
                    };
                    let mut failed = None;
                    if let Arg::List(items) = &instr.args[4] {
                        let mut i = 0;
                        while i + 1 < items.len() {
                            let k = self.resolve_val(proc_idx, mod_id, &items[i]);
                            let v = self.resolve_val(proc_idx, mod_id, &items[i + 1]);
                            let ok = OrdTerm(k.clone());
                            if exact && !m.contains_key(&ok) {
                                failed = Some(k);
                                break;
                            }
                            m.insert(ok, v);
                            i += 2;
                        }
                    }
                    if let Some(bad_k) = failed {
                        if let Arg::F(0) = instr.args[0] {
                            raise_now!(self.make_error_tuple("badkey", bad_k));
                        }
                        jump_lbl!(instr.args[0]);
                    } else {
                        self.store_val(proc_idx, &instr.args[2], Term::Map(Rc::new(m)));
                    }
                }
                156 => { if !matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::Map(_)) { jump_lbl!(instr.args[0]); } }
                157 => {
                    let src = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let mut ok = false;
                    if let Term::Map(map) = src {
                        ok = true;
                        if let Arg::List(keys) = &instr.args[2] {
                            for ka in keys {
                                let k = self.resolve_val(proc_idx, mod_id, ka);
                                if !map.contains_key(&OrdTerm(k)) { ok = false; break; }
                            }
                        }
                    }
                    if !ok { jump_lbl!(instr.args[0]); }
                }
                158 => {
                    let src = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let mut ok = false;
                    let mut extracted = Vec::new();
                    if let Term::Map(map) = src {
                        ok = true;
                        if let Arg::List(items) = &instr.args[2] {
                            let mut i = 0;
                            while i + 1 < items.len() {
                                let k = self.resolve_val(proc_idx, mod_id, &items[i]);
                                if let Some(val) = map.get(&OrdTerm(k)) {
                                    extracted.push((items[i + 1].clone(), val.clone()));
                                } else {
                                    ok = false;
                                    break;
                                }
                                i += 2;
                            }
                        }
                    }
                    if ok {
                        for (dst, val) in extracted {
                            self.store_val(proc_idx, &dst, val);
                        }
                    } else {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // is_tagged_tuple Fail Reg Arity Atom
                159 => {
                    let ar = match instr.args[2] { Arg::U(n) => n, _ => 0 };
                    let tag = self.resolve_val(proc_idx, mod_id, &instr.args[3]);
                    match self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        Term::Tuple(v) if v.len() == ar && term_eq_exact(&v[0], &tag) => {}
                        _ => jump_lbl!(instr.args[0]),
                    }
                }
                // build_stacktrace
                160 => {
                    // x[0] already holds cooked stacktrace list
                }
                // raw_raise
                161 => {
                    let class = match self.procs[proc_idx].x[0] {
                        Term::Atom(a) => a,
                        _ => self.intern("error"),
                    };
                    let reason = self.procs[proc_idx].x[1].clone();
                    raise_now!(Exc { class, reason });
                }
                // get_hd / get_tl
                162 => {
                    if let Term::Cons(pair) = self.resolve_val(proc_idx, mod_id, &instr.args[0]) {
                        self.store_val(proc_idx, &instr.args[1], pair.0.clone());
                    }
                }
                163 => {
                    if let Term::Cons(pair) = self.resolve_val(proc_idx, mod_id, &instr.args[0]) {
                        self.store_val(proc_idx, &instr.args[1], pair.1.clone());
                    }
                }
                // put_tuple2 Dst List
                164 => {
                    let mut elems = Vec::new();
                    if let Arg::List(items) = &instr.args[1] {
                        for item in items {
                            elems.push(self.resolve_val(proc_idx, mod_id, item));
                        }
                    }
                    self.store_val(proc_idx, &instr.args[0], Term::tuple(elems));
                }
                // swap R1 R2
                169 => {
                    let v1 = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    let v2 = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    self.store_val(proc_idx, &instr.args[0], v2);
                    self.store_val(proc_idx, &instr.args[1], v1);
                }
                // make_fun3 FunIdx Dst EnvList
                171 => {
                    let fun_idx = match instr.args[0] { Arg::U(i) => i, _ => 0 };
                    let fe = self.modules[mod_id].lambdas[fun_idx].clone();
                    let mut env = Vec::new();
                    if let Arg::List(items) = &instr.args[2] {
                        for item in items {
                            env.push(self.resolve_val(proc_idx, mod_id, item));
                        }
                    }
                    let user_arity = fe.arity.saturating_sub(fe.num_free);
                    let fv = FunVal::Local {
                        module: self.modules[mod_id].name,
                        entry_label: fe.label,
                        arity: user_arity,
                        env,
                    };
                    self.store_val(proc_idx, &instr.args[1], Term::Fun(Rc::new(fv)));
                }
                // badrecord Val
                180 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    raise_now!(self.make_error_tuple("badrecord", v));
                }
                // update_record Hint Size Src Dst Updates=[Idx1Based, Val, ...]
                181 => {
                    if let Term::Tuple(v) = self.resolve_val(proc_idx, mod_id, &instr.args[2]) {
                        let mut nv = (*v).clone();
                        if let Arg::List(items) = &instr.args[4] {
                            let mut i = 0;
                            while i + 1 < items.len() {
                                let idx = match items[i] { Arg::U(k) => k - 1, _ => 0 };
                                let val = self.resolve_val(proc_idx, mod_id, &items[i + 1]);
                                nv[idx] = val;
                                i += 2;
                            }
                        }
                        self.store_val(proc_idx, &instr.args[3], Term::tuple(nv));
                    }
                }
                // ============================================================
                // Binary / Bitstring Creation & Matching
                // ============================================================
                // bs_create_bin Fail Alloc Live Unit Dst OpList
                177 => {
                    match self.exec_bs_create_bin(proc_idx, mod_id, &instr.args[5]) {
                        Ok(bin) => self.store_val(proc_idx, &instr.args[4], Term::Bin(bin)),
                        Err(e) => {
                            if let Arg::F(0) = instr.args[0] { raise_now!(e); }
                            jump_lbl!(instr.args[0]);
                        }
                    }
                }
                // bs_start_match3 / bs_start_match4 Fail Bin Live Dst
                166 | 170 => {
                    match self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        Term::Bin(b) => {
                            let ctx = Term::MatchCtx(Rc::new(RefCell::new(BinMatchCtx { bin: b, bit_pos: 0 })));
                            self.store_val(proc_idx, &instr.args[3], ctx);
                        }
                        Term::MatchCtx(c) => {
                            self.store_val(proc_idx, &instr.args[3], Term::MatchCtx(c));
                        }
                        _ => jump_lbl!(instr.args[0]),
                    }
                }
                // bs_get_position Ctx Dst Live
                167 => {
                    if let Term::MatchCtx(c) = self.resolve_val(proc_idx, mod_id, &instr.args[0]) {
                        let pos = c.borrow().bit_pos as i128;
                        self.store_val(proc_idx, &instr.args[1], Term::Int(pos));
                    }
                }
                // bs_set_position Ctx Pos
                168 => {
                    let pos = match self.resolve_val(proc_idx, mod_id, &instr.args[1]) { Term::Int(n) => n as usize, _ => 0 };
                    if let Term::MatchCtx(c) = self.resolve_val(proc_idx, mod_id, &instr.args[0]) {
                        c.borrow_mut().bit_pos = pos;
                    }
                }
                // bs_get_tail Ctx Dst Live
                165 => {
                    if let Term::MatchCtx(c) = self.resolve_val(proc_idx, mod_id, &instr.args[0]) {
                        let b = c.borrow();
                        let rem = b.bin.bit_len.saturating_sub(b.bit_pos);
                        let sub = BinVal {
                            bytes: b.bin.bytes.clone(),
                            bit_offset: b.bin.bit_offset + b.bit_pos,
                            bit_len: rem,
                        };
                        drop(b);
                        self.store_val(proc_idx, &instr.args[1], Term::Bin(sub));
                    }
                }
                // bs_test_tail2 Fail Ctx Bits
                121 => {
                    let want = match instr.args[2] { Arg::U(n) => n, _ => 0 };
                    let ok = if let Term::MatchCtx(c) = self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        let b = c.borrow();
                        b.bin.bit_len.saturating_sub(b.bit_pos) == want
                    } else { false };
                    if !ok { jump_lbl!(instr.args[0]); }
                }
                // bs_match_string Fail Ctx Bits StrOffset
                132 => {
                    let bits = match instr.args[2] { Arg::U(n) => n, _ => 0 };
                    let off = match instr.args[3] { Arg::U(n) => n, _ => 0 };
                    let ok = if let Term::MatchCtx(c) = self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        let mut b = c.borrow_mut();
                        if b.bit_pos + bits <= b.bin.bit_len {
                            let str_bytes = &self.modules[mod_id].strings[off..];
                            let mut eq = true;
                            for i in 0..bits {
                                let got = b.bin.get_bit(b.bit_pos + i);
                                let exp = ((str_bytes[i / 8] >> (7 - (i % 8))) & 1) != 0;
                                if got != exp { eq = false; break; }
                            }
                            if eq { b.bit_pos += bits; }
                            eq
                        } else { false }
                    } else { false };
                    if !ok { jump_lbl!(instr.args[0]); }
                }
                // bs_get_integer2(117) / bs_get_float2(118) / bs_get_binary2(119): Fail Ctx Live Size Unit Flags Dst
                117 | 118 | 119 => {
                    let sz_term = self.resolve_val(proc_idx, mod_id, &instr.args[3]);
                    let unit = match instr.args[4] { Arg::U(u) => u, _ => 1 };
                    let flags = match instr.args[5] { Arg::U(f) => f, _ => 0 };
                    let little = (flags & 0x02) != 0 || (flags & 0x10) != 0;
                    let signed = (flags & 0x04) != 0;
                    let all_a = self.intern("all");
                    let ctx_term = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let res: Option<Term> = if let Term::MatchCtx(c) = ctx_term {
                        let mut b = c.borrow_mut();
                        let total_bits = match sz_term {
                            Term::Atom(a) if a == all_a => {
                                let rem = b.bin.bit_len - b.bit_pos;
                                if unit > 0 && rem % unit == 0 { Some(rem) } else { None }
                            }
                            Term::Int(n) if n >= 0 => Some((n as usize) * unit),
                            _ => None,
                        };
                        match total_bits {
                            Some(nbits) if b.bit_pos + nbits <= b.bin.bit_len => {
                                let out = match instr.op {
                                    117 => bs_read_int(&b.bin, b.bit_pos, nbits, little, signed),
                                    118 => bs_read_float(&b.bin, b.bit_pos, nbits, little),
                                    _ => Some(Term::Bin(BinVal {
                                        bytes: b.bin.bytes.clone(),
                                        bit_offset: b.bin.bit_offset + b.bit_pos,
                                        bit_len: nbits,
                                    })),
                                };
                                if out.is_some() { b.bit_pos += nbits; }
                                out
                            }
                            _ => None,
                        }
                    } else { None };
                    if let Some(v) = res {
                        self.store_val(proc_idx, &instr.args[6], v);
                    } else {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // bs_skip_bits2 Fail Ctx Size Unit Flags
                120 => {
                    let sz_term = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let unit = match instr.args[3] { Arg::U(u) => u, _ => 1 };
                    let ok = if let (Term::MatchCtx(c), Term::Int(n)) = (self.resolve_val(proc_idx, mod_id, &instr.args[1]), sz_term) {
                        if n >= 0 {
                            let nbits = (n as usize) * unit;
                            let mut b = c.borrow_mut();
                            if b.bit_pos + nbits <= b.bin.bit_len { b.bit_pos += nbits; true } else { false }
                        } else { false }
                    } else { false };
                    if !ok { jump_lbl!(instr.args[0]); }
                }
                // bs_get_utf8(138) / bs_get_utf16(140) / bs_get_utf32(142): Fail Ctx Live Flags Dst
                138 | 140 | 142 => {
                    let flags = match instr.args[3] { Arg::U(f) => f, _ => 0 };
                    let little = (flags & 0x02) != 0 || (flags & 0x10) != 0;
                    let res = if let Term::MatchCtx(c) = self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        let mut b = c.borrow_mut();
                        match instr.op {
                            138 => bs_read_utf8(&mut b),
                            140 => bs_read_utf16(&mut b, little),
                            _ => bs_read_utf32(&mut b, little),
                        }
                    } else { None };
                    if let Some(cp) = res {
                        self.store_val(proc_idx, &instr.args[4], Term::Int(cp as i128));
                    } else {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // bs_match Fail Ctx List (OTP 26+ fused match)
                182 => {
                    if !self.exec_bs_match(proc_idx, mod_id, &instr.args[1], &instr.args[2]) {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // ============================================================
                // OTP 29 Native Records (EEP-79): opcodes 186..=191
                // ============================================================
                // is_any_native_record Fail Reg
                186 => {
                    if !matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::NativeRec(_)) {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // is_native_record Fail Rec Mod Name
                187 => {
                    let rec = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let m = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let n = self.resolve_val(proc_idx, mod_id, &instr.args[3]);
                    match (rec, m, n) {
                        (Term::NativeRec(r), Term::Atom(ma), Term::Atom(na)) if r.module == ma && r.name == na => {}
                        _ => jump_lbl!(instr.args[0]),
                    }
                }
                // get_record_elements Fail Rec List=[Field, Dst, ...]
                188 => {
                    let rec = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let mut ok = false;
                    let mut out = Vec::new();
                    if let Term::NativeRec(r) = rec {
                        ok = true;
                        if let Arg::List(items) = &instr.args[2] {
                            let mut i = 0;
                            while i + 1 < items.len() {
                                if let Term::Atom(fa) = self.resolve_val(proc_idx, mod_id, &items[i]) {
                                    if let Some(v) = r.fields.get(&fa) {
                                        out.push((items[i + 1].clone(), v.clone()));
                                    } else { ok = false; break; }
                                } else { ok = false; break; }
                                i += 2;
                            }
                        }
                    }
                    if ok {
                        for (dst, v) in out { self.store_val(proc_idx, &dst, v); }
                    } else {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // put_record Fail Id Src Dst Live Updates=[Field, Val, ...]
                189 => {
                    let id_term = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let src = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let mut updates = Vec::new();
                    if let Arg::List(items) = &instr.args[5] {
                        let mut i = 0;
                        while i + 1 < items.len() {
                            if let Term::Atom(fa) = self.resolve_val(proc_idx, mod_id, &items[i]) {
                                let v = self.resolve_val(proc_idx, mod_id, &items[i + 1]);
                                updates.push((fa, v));
                            }
                            i += 2;
                        }
                    }
                    let (target_mod, target_name) = match id_term {
                        Term::Atom(na) => (self.modules[mod_id].name, na),
                        Term::Tuple(v) if v.len() == 2 => match (&v[0], &v[1]) {
                            (Term::Atom(ma), Term::Atom(na)) => (*ma, *na),
                            _ => raise_now!(self.make_error("badrecord")),
                        },
                        _ => raise_now!(self.make_error("badrecord")),
                    };
                    let res = match src {
                        Term::Nil => {
                            // Create new native record from definition
                            if let Some(tmid) = self.ensure_module(target_mod) {
                                if let Some(def) = self.modules[tmid].native_records.get(&target_name).cloned() {
                                    let mut fields = BTreeMap::new();
                                    let upd_map: HashMap<AtomId, Term> = updates.into_iter().collect();
                                    let mut missing = None;
                                    for (fname, default_opt) in &def.fields {
                                        if let Some(v) = upd_map.get(fname) {
                                            fields.insert(*fname, v.clone());
                                        } else if let Some(dv) = default_opt {
                                            fields.insert(*fname, dv.clone());
                                        } else {
                                            missing = Some(*fname);
                                            break;
                                        }
                                    }
                                    if let Some(mf) = missing {
                                        Err(self.make_error_tuple("novalue", Term::Atom(mf)))
                                    } else {
                                        Ok(Term::NativeRec(Rc::new(NativeRecVal {
                                            module: target_mod,
                                            name: target_name,
                                            exported: def.exported,
                                            fields,
                                        })))
                                    }
                                } else {
                                    Err(self.make_error_tuple("badrecord", Term::Atom(target_name)))
                                }
                            } else {
                                Err(self.make_error_tuple("badrecord", Term::Atom(target_name)))
                            }
                        }
                        Term::NativeRec(r) => {
                            if r.module == target_mod && r.name == target_name {
                                let mut fields = r.fields.clone();
                                for (fa, v) in updates { fields.insert(fa, v); }
                                Ok(Term::NativeRec(Rc::new(NativeRecVal {
                                    module: r.module,
                                    name: r.name,
                                    exported: r.exported,
                                    fields,
                                })))
                            } else {
                                Err(self.make_error_tuple("badrecord", Term::NativeRec(r)))
                            }
                        }
                        other => Err(self.make_error_tuple("badrecord", other)),
                    };
                    match res {
                        Ok(nr) => self.store_val(proc_idx, &instr.args[3], nr),
                        Err(e) => {
                            if let Arg::F(0) = instr.args[0] { raise_now!(e); }
                            jump_lbl!(instr.args[0]);
                        }
                    }
                }
                // is_record_accessible Fail Rec Scope
                190 => {
                    let rec = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let scope = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let ext_a = self.intern("external");
                    let cur_mod = self.modules[mod_id].name;
                    let ok = match rec {
                        Term::NativeRec(r) => {
                            if matches!(scope, Term::Atom(a) if a == ext_a) {
                                r.exported
                            } else {
                                r.exported || r.module == cur_mod
                            }
                        }
                        _ => false,
                    };
                    if !ok { jump_lbl!(instr.args[0]); }
                }
                // get_record_field Fail Rec Id Field Dst
                191 => {
                    let rec = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let id_t = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let field = self.resolve_val(proc_idx, mod_id, &instr.args[3]);
                    let (tm, tn) = match id_t {
                        Term::Atom(na) => (self.modules[mod_id].name, na),
                        Term::Tuple(v) if v.len() == 2 => match (&v[0], &v[1]) {
                            (Term::Atom(ma), Term::Atom(na)) => (*ma, *na),
                            _ => (0, 0),
                        },
                        _ => (0, 0),
                    };
                    let val_opt = match (&rec, field) {
                        (Term::NativeRec(r), Term::Atom(fa)) if r.module == tm && r.name == tn => {
                            r.fields.get(&fa).cloned()
                        }
                        _ => None,
                    };
                    if let Some(v) = val_opt {
                        self.store_val(proc_idx, &instr.args[4], v);
                    } else {
                        if let Arg::F(0) = instr.args[0] {
                            raise_now!(self.make_error_tuple("badrecord", rec));
                        }
                        jump_lbl!(instr.args[0]);
                    }
                }
                other => {
                    raise_now!(self.make_error(&format!("unimplemented_opcode_{}", other)));
                }
            }
        }
        StepOutcome::Yield
    }

    fn do_deallocate(&mut self, proc_idx: usize, _n: usize) {
        let p = &mut self.procs[proc_idx];
        p.y_stack.truncate(p.cur_base);
        if let Some(fr) = p.frames.pop() {
            p.cp = fr.saved_cp;
            p.cur_base = fr.base;
            p.cur_size = fr.size;
        }
    }

    fn do_return(&mut self, proc_idx: usize, barrier_depth: Option<usize>) -> Option<StepOutcome> {
        let p = &mut self.procs[proc_idx];
        if let Some((rmod, rpc)) = p.cp.take() {
            p.mod_id = rmod;
            p.pc = rpc;
            None
        } else if barrier_depth.is_some() {
            Some(StepOutcome::BarrierReturn(p.x[0].clone()))
        } else {
            Some(StepOutcome::Done(p.x[0].clone()))
        }
    }

    fn exec_bs_create_bin(&mut self, proc_idx: usize, mod_id: usize, op_list: &Arg) -> Result<BinVal, Exc> {
        let items = match op_list {
            Arg::List(v) => v,
            _ => return Err(self.make_error("badarg")),
        };
        let mut bw = BitWriter::new();
        let mut i = 0;
        let all_a = self.intern("all");
        let lit_a = self.intern("little");
        let nat_a = self.intern("native");
        while i + 5 < items.len() {
            let kind = match self.resolve_val(proc_idx, mod_id, &items[i]) {
                Term::Atom(a) => self.atoms.get(a).to_string(),
                _ => return Err(self.make_error("badarg")),
            };
            let unit = match items[i + 2] { Arg::U(u) => u, _ => 1 };
            let flags_t = self.resolve_val(proc_idx, mod_id, &items[i + 3]);
            let mut little = false;
            if let Some(fl) = flags_t.to_vec() {
                for f in fl {
                    if let Term::Atom(a) = f {
                        if a == lit_a || a == nat_a { little = true; }
                    }
                }
            }
            let val = self.resolve_val(proc_idx, mod_id, &items[i + 4]);
            let sz = self.resolve_val(proc_idx, mod_id, &items[i + 5]);
            match kind.as_str() {
                "string" => {
                    let off = match items[i + 4] { Arg::U(o) => o, _ => 0 };
                    let len = match sz { Term::Int(n) => n as usize, _ => 0 };
                    let slice = &self.modules[mod_id].strings[off..off + len];
                    bw.push_bytes(slice);
                }
                "integer" => {
                    let nbits = match sz { Term::Int(n) if n >= 0 => (n as usize) * unit, _ => return Err(self.make_error("badarg")) };
                    let bi = val.as_bigint().ok_or_else(|| self.make_error("badarg"))?;
                    bw.push_int(&bi, nbits, little);
                }
                "float" => {
                    let nbits = match sz { Term::Int(n) if n >= 0 => (n as usize) * unit, _ => return Err(self.make_error("badarg")) };
                    let fv = val.as_f64().ok_or_else(|| self.make_error("badarg"))?;
                    match nbits {
                        64 => {
                            let bytes = if little { fv.to_le_bytes() } else { fv.to_be_bytes() };
                            bw.push_bytes(&bytes);
                        }
                        32 => {
                            let f32v = fv as f32;
                            let bytes = if little { f32v.to_le_bytes() } else { f32v.to_be_bytes() };
                            bw.push_bytes(&bytes);
                        }
                        _ => return Err(self.make_error("badarg")),
                    }
                }
                "binary" | "append" | "private_append" => {
                    let b = match val { Term::Bin(b) => b, _ => return Err(self.make_error("badarg")) };
                    let nbits = match sz {
                        Term::Atom(a) if a == all_a => {
                            if unit > 0 && b.bit_len % unit != 0 { return Err(self.make_error("badarg")); }
                            b.bit_len
                        }
                        Term::Int(n) if n >= 0 => {
                            let nb = (n as usize) * unit;
                            if nb > b.bit_len { return Err(self.make_error("badarg")); }
                            nb
                        }
                        _ => return Err(self.make_error("badarg")),
                    };
                    bw.push_bin(&b, nbits);
                }
                "utf8" => {
                    let cp = match val { Term::Int(n) if n >= 0 => n as u32, _ => return Err(self.make_error("badarg")) };
                    let ch = char::from_u32(cp).ok_or_else(|| self.make_error("badarg"))?;
                    let mut buf = [0u8; 4];
                    bw.push_bytes(ch.encode_utf8(&mut buf).as_bytes());
                }
                "utf16" => {
                    let cp = match val { Term::Int(n) if n >= 0 => n as u32, _ => return Err(self.make_error("badarg")) };
                    let ch = char::from_u32(cp).ok_or_else(|| self.make_error("badarg"))?;
                    let mut buf = [0u16; 2];
                    for &mut u in ch.encode_utf16(&mut buf) {
                        let bytes = if little { u.to_le_bytes() } else { u.to_be_bytes() };
                        bw.push_bytes(&bytes);
                    }
                }
                "utf32" => {
                    let cp = match val { Term::Int(n) if n >= 0 => n as u32, _ => return Err(self.make_error("badarg")) };
                    let _ = char::from_u32(cp).ok_or_else(|| self.make_error("badarg"))?;
                    let bytes = if little { cp.to_le_bytes() } else { cp.to_be_bytes() };
                    bw.push_bytes(&bytes);
                }
                _ => return Err(self.make_error("badarg")),
            }
            i += 6;
        }
        Ok(bw.finish())
    }

    fn exec_bs_match(&mut self, proc_idx: usize, mod_id: usize, ctx_arg: &Arg, cmds_arg: &Arg) -> bool {
        let items = match cmds_arg { Arg::List(v) => v, _ => return false };
        let ctx_t = self.resolve_val(proc_idx, mod_id, ctx_arg);
        let c = match ctx_t { Term::MatchCtx(c) => c, _ => return false };
        let mut i = 0;
        let lit_a = self.intern("little");
        let nat_a = self.intern("native");
        let sig_a = self.intern("signed");
        while i < items.len() {
            let cmd = match self.resolve_val(proc_idx, mod_id, &items[i]) {
                Term::Atom(a) => self.atoms.get(a).to_string(),
                _ => return false,
            };
            i += 1;
            match cmd.as_str() {
                "ensure_at_least" => {
                    let stride = match items[i] { Arg::U(n) => n, _ => 0 };
                    let unit = match items[i + 1] { Arg::U(n) => n, _ => 1 };
                    i += 2;
                    let b = c.borrow();
                    let rem = b.bin.bit_len.saturating_sub(b.bit_pos);
                    if rem < stride || (unit > 0 && (rem - stride) % unit != 0) { return false; }
                }
                "ensure_exactly" => {
                    let stride = match items[i] { Arg::U(n) => n, _ => 0 };
                    i += 1;
                    let b = c.borrow();
                    if b.bin.bit_len.saturating_sub(b.bit_pos) != stride { return false; }
                }
                "skip" => {
                    let stride = match items[i] { Arg::U(n) => n, _ => 0 };
                    i += 1;
                    let mut b = c.borrow_mut();
                    if b.bit_pos + stride > b.bin.bit_len { return false; }
                    b.bit_pos += stride;
                }
                "integer" | "binary" => {
                    let _live = &items[i];
                    let flags_t = self.resolve_val(proc_idx, mod_id, &items[i + 1]);
                    let sz = match items[i + 2] { Arg::U(n) => n, _ => 0 };
                    let unit = match items[i + 3] { Arg::U(n) => n, _ => 1 };
                    let dst = items[i + 4].clone();
                    i += 5;
                    let mut little = false;
                    let mut signed = false;
                    if let Some(fl) = flags_t.to_vec() {
                        for f in fl {
                            if let Term::Atom(a) = f {
                                if a == lit_a || a == nat_a { little = true; }
                                if a == sig_a { signed = true; }
                            }
                        }
                    }
                    let nbits = sz * unit;
                    let val = {
                        let mut b = c.borrow_mut();
                        if b.bit_pos + nbits > b.bin.bit_len { return false; }
                        let v = if cmd == "integer" {
                            bs_read_int(&b.bin, b.bit_pos, nbits, little, signed)
                        } else {
                            Some(Term::Bin(BinVal {
                                bytes: b.bin.bytes.clone(),
                                bit_offset: b.bin.bit_offset + b.bit_pos,
                                bit_len: nbits,
                            }))
                        };
                        if v.is_some() { b.bit_pos += nbits; }
                        v
                    };
                    if let Some(v) = val { self.store_val(proc_idx, &dst, v); } else { return false; }
                }
                "get_tail" => {
                    let _live = &items[i];
                    let _unit = &items[i + 1];
                    let dst = items[i + 2].clone();
                    i += 3;
                    let sub = {
                        let b = c.borrow();
                        let rem = b.bin.bit_len.saturating_sub(b.bit_pos);
                        BinVal { bytes: b.bin.bytes.clone(), bit_offset: b.bin.bit_offset + b.bit_pos, bit_len: rem }
                    };
                    self.store_val(proc_idx, &dst, Term::Bin(sub));
                }
                "=:=" => {
                    let _live = &items[i];
                    let nbits = match items[i + 1] { Arg::U(n) => n, _ => 0 };
                    let want = self.resolve_val(proc_idx, mod_id, &items[i + 2]);
                    i += 3;
                    let mut b = c.borrow_mut();
                    if b.bit_pos + nbits > b.bin.bit_len { return false; }
                    let got = bs_read_int(&b.bin, b.bit_pos, nbits, false, false);
                    if let Some(g) = got {
                        if term_eq_exact(&g, &want) { b.bit_pos += nbits; } else { return false; }
                    } else { return false; }
                }
                _ => return false,
            }
        }
        true
    }
}

enum StepOutcome {
    Yield,
    Waiting,
    Done(Term),
    BarrierReturn(Term),
    UncaughtExc(Exc),
}

// ============================================================================
// 7. Bit-Level Binary Writer & Reader Helpers
// ============================================================================

struct BitWriter {
    bytes: Vec<u8>,
    bit_len: usize,
}

impl BitWriter {
    fn new() -> Self { Self { bytes: Vec::new(), bit_len: 0 } }

    fn push_bit(&mut self, bit: bool) {
        let byte_idx = self.bit_len / 8;
        let bit_idx = 7 - (self.bit_len % 8);
        if byte_idx >= self.bytes.len() { self.bytes.push(0); }
        if bit { self.bytes[byte_idx] |= 1 << bit_idx; }
        self.bit_len += 1;
    }

    fn push_bytes(&mut self, slice: &[u8]) {
        if self.bit_len % 8 == 0 {
            self.bytes.extend_from_slice(slice);
            self.bit_len += slice.len() * 8;
        } else {
            for &b in slice {
                for k in (0..8).rev() {
                    self.push_bit(((b >> k) & 1) != 0);
                }
            }
        }
    }

    fn push_bin(&mut self, bin: &BinVal, nbits: usize) {
        if self.bit_len % 8 == 0 && bin.bit_offset % 8 == 0 && nbits % 8 == 0 {
            let start = bin.bit_offset / 8;
            let len = nbits / 8;
            self.bytes.extend_from_slice(&bin.bytes[start..start + len]);
            self.bit_len += nbits;
        } else {
            for i in 0..nbits {
                self.push_bit(bin.get_bit(i));
            }
        }
    }

    fn push_int(&mut self, bi: &BigInt, nbits: usize, little: bool) {
        if nbits == 0 { return; }
        // Convert signed BigInt to two's complement bits of width nbits
        let mut bits = vec![false; nbits];
        let mut cur = if bi.neg {
            // two's complement mod 2^nbits = 2^nbits - |bi|
            let modulus = BigInt::from_i128(1).shl(nbits);
            let (_, rem) = bi.abs().div_rem(&modulus).unwrap();
            if rem.is_zero() { BigInt::zero() } else { modulus.sub(&rem) }
        } else {
            bi.clone()
        };
        for i in 0..nbits {
            bits[i] = cur.get_bit(i);
        }
        let _ = &mut cur;
        if little && nbits % 8 == 0 {
            let nbytes = nbits / 8;
            for b in 0..nbytes {
                for k in (0..8).rev() {
                    self.push_bit(bits[b * 8 + k]);
                }
            }
        } else {
            for i in (0..nbits).rev() {
                self.push_bit(bits[i]);
            }
        }
    }

    fn finish(self) -> BinVal {
        BinVal { bytes: Rc::new(self.bytes), bit_offset: 0, bit_len: self.bit_len }
    }
}

fn bs_read_int(bin: &BinVal, bit_pos: usize, nbits: usize, little: bool, signed: bool) -> Option<Term> {
    if nbits == 0 { return Some(Term::Int(0)); }
    let mut raw_bits = vec![false; nbits];
    if little && nbits % 8 == 0 {
        let nbytes = nbits / 8;
        for b in 0..nbytes {
            for k in 0..8 {
                raw_bits[b * 8 + (7 - k)] = bin.get_bit(bit_pos + b * 8 + k);
            }
        }
    } else {
        for i in 0..nbits {
            raw_bits[nbits - 1 - i] = bin.get_bit(bit_pos + i);
        }
    }
    // raw_bits[0] is LSB, raw_bits[nbits-1] is MSB
    let is_neg = signed && raw_bits[nbits - 1];
    let mut bi = BigInt::zero();
    for i in 0..nbits {
        if raw_bits[i] { bi.set_bit(i); }
    }
    if is_neg {
        let modulus = BigInt::from_i128(1).shl(nbits);
        bi = bi.sub(&modulus);
    }
    Some(Term::from_bigint(bi))
}

fn bs_read_float(bin: &BinVal, bit_pos: usize, nbits: usize, little: bool) -> Option<Term> {
    if nbits == 64 {
        let mut arr = [0u8; 8];
        for i in 0..8 {
            let mut b = 0u8;
            for k in 0..8 {
                if bin.get_bit(bit_pos + i * 8 + k) { b |= 1 << (7 - k); }
            }
            arr[i] = b;
        }
        let f = if little { f64::from_le_bytes(arr) } else { f64::from_be_bytes(arr) };
        if f.is_finite() { Some(Term::Float(f)) } else { None }
    } else if nbits == 32 {
        let mut arr = [0u8; 4];
        for i in 0..4 {
            let mut b = 0u8;
            for k in 0..8 {
                if bin.get_bit(bit_pos + i * 8 + k) { b |= 1 << (7 - k); }
            }
            arr[i] = b;
        }
        let f = if little { f32::from_le_bytes(arr) as f64 } else { f32::from_be_bytes(arr) as f64 };
        if f.is_finite() { Some(Term::Float(f)) } else { None }
    } else {
        None
    }
}

fn bs_read_byte(b: &BinMatchCtx, byte_off: usize) -> Option<u8> {
    let bp = b.bit_pos + byte_off * 8;
    if bp + 8 > b.bin.bit_len { return None; }
    let mut v = 0u8;
    for k in 0..8 {
        if b.bin.get_bit(bp + k) { v |= 1 << (7 - k); }
    }
    Some(v)
}

fn bs_read_utf8(b: &mut BinMatchCtx) -> Option<u32> {
    let b0 = bs_read_byte(b, 0)?;
    let (len, mut cp) = if b0 < 0x80 {
        (1, b0 as u32)
    } else if b0 & 0xE0 == 0xC0 {
        (2, (b0 & 0x1F) as u32)
    } else if b0 & 0xF0 == 0xE0 {
        (3, (b0 & 0x0F) as u32)
    } else if b0 & 0xF8 == 0xF0 {
        (4, (b0 & 0x07) as u32)
    } else {
        return None;
    };
    for i in 1..len {
        let bx = bs_read_byte(b, i)?;
        if bx & 0xC0 != 0x80 { return None; }
        cp = (cp << 6) | ((bx & 0x3F) as u32);
    }
    let _ = char::from_u32(cp)?;
    b.bit_pos += len * 8;
    Some(cp)
}

fn bs_read_utf16(b: &mut BinMatchCtx, little: bool) -> Option<u32> {
    let a0 = bs_read_byte(b, 0)?;
    let a1 = bs_read_byte(b, 1)?;
    let u0 = if little { u16::from_le_bytes([a0, a1]) } else { u16::from_be_bytes([a0, a1]) };
    if (0xD800..=0xDBFF).contains(&u0) {
        let a2 = bs_read_byte(b, 2)?;
        let a3 = bs_read_byte(b, 3)?;
        let u1 = if little { u16::from_le_bytes([a2, a3]) } else { u16::from_be_bytes([a2, a3]) };
        if !(0xDC00..=0xDFFF).contains(&u1) { return None; }
        let cp = 0x10000 + (((u0 as u32 - 0xD800) << 10) | (u1 as u32 - 0xDC00));
        b.bit_pos += 32;
        Some(cp)
    } else {
        let _ = char::from_u32(u0 as u32)?;
        b.bit_pos += 16;
        Some(u0 as u32)
    }
}

fn bs_read_utf32(b: &mut BinMatchCtx, little: bool) -> Option<u32> {
    let mut arr = [0u8; 4];
    for i in 0..4 { arr[i] = bs_read_byte(b, i)?; }
    let cp = if little { u32::from_le_bytes(arr) } else { u32::from_be_bytes(arr) };
    let _ = char::from_u32(cp)?;
    b.bit_pos += 32;
    Some(cp)
}

// ============================================================================
// 8. CLI Entrypoint (`kylix_vm -pa <dir> -run <mod> <fun> [args...]`)
// ============================================================================

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let mut paths: Vec<PathBuf> = vec![PathBuf::from(".")];
    let mut run_mod: Option<String> = None;
    let mut run_fun: Option<String> = None;
    let mut run_args: Vec<String> = Vec::new();
    let mut print_res = false;
    let mut keepalive = false;
    let mut sname: Option<String> = None;
    let mut cookie: Option<String> = None;
    let mut cli_args: HashMap<String, Vec<String>> = HashMap::new();
    let mut i = 0;

    while i < args.len() {
        match args[i].as_str() {
            "--version" | "-v" => {
                println!("Kylix VM 1.0.0 (Rust BEAM OTP 29)");
                return;
            }
            "-pa" | "-pz" => {
                if i + 1 < args.len() {
                    let flag = args[i].trim_start_matches('-').to_string();
                    cli_args.entry(flag).or_default().push(args[i + 1].clone());
                    paths.push(PathBuf::from(&args[i + 1]));
                    i += 2;
                } else { i += 1; }
            }
            "-noshell" | "-noinput" => { i += 1; }
            "-keepalive" => { keepalive = true; i += 1; }
            "-sname" | "-name" => {
                if i + 1 < args.len() { sname = Some(args[i + 1].clone()); i += 2; } else { i += 1; }
            }
            "-setcookie" => {
                if i + 1 < args.len() { cookie = Some(args[i + 1].clone()); i += 2; } else { i += 1; }
            }
            "-print" => { print_res = true; i += 1; }
            "-run" => {
                if i + 2 < args.len() {
                    run_mod = Some(args[i + 1].clone());
                    run_fun = Some(args[i + 2].clone());
                    i += 3;
                    while i < args.len() && !args[i].starts_with('-') {
                        run_args.push(args[i].clone());
                        i += 1;
                    }
                } else {
                    eprintln!("kylix_vm: -run requires <module> <function>");
                    std::process::exit(1);
                }
            }
            "-main" => {
                if i + 1 < args.len() {
                    run_mod = Some(args[i + 1].clone());
                    run_fun = Some("main".to_string());
                    i += 2;
                    while i < args.len() {
                        run_args.push(args[i].clone());
                        i += 1;
                    }
                } else {
                    eprintln!("kylix_vm: -main requires <module>");
                    std::process::exit(1);
                }
            }
            arg if arg.starts_with('-') && i + 1 < args.len() && !args[i + 1].starts_with('-') => {
                cli_args.entry(arg[1..].to_string()).or_default().push(args[i + 1].clone());
                i += 2;
            }
            _ => { i += 1; }
        }
    }

    let (m_name, f_name) = match (run_mod, run_fun) {
        (Some(m), Some(f)) => (m, f),
        _ => {
            eprintln!("Usage: kylix_vm [-pa <dir> ...] (-run <mod> <fun> [args...] | -main <mod> [args...])");
            std::process::exit(1);
        }
    };

    // Installed OTP applications follow explicit user paths in a stable order.
    if let Some(root) = env::var_os("KYLIX_OTP_LIB") {
        let mut libs: Vec<_> = fs::read_dir(root).expect("invalid KYLIX_OTP_LIB")
            .flatten().map(|e| e.path().join("ebin")).filter(|p| p.is_dir()).collect();
        libs.sort();
        paths.extend(libs);
    }
    let mut vm = Vm::new(paths);
    vm.keepalive = keepalive;
    vm.cli_args = cli_args;
    vm.plain_args = run_args.clone();
    if let Some(sn) = sname {
        vm.node_name = if sn.contains('@') { sn } else { format!("{}@localhost", sn) };
    }
    if let Some(ck) = cookie { vm.cookie = ck; }
    if let Some(cp) = env::var_os("KYLIX_JINTERFACE") {
        vm.dist = Some(kylix_dist::Dist::start(&vm.node_name, &vm.cookie, cp)
            .unwrap_or_else(|err| { eprintln!("JInterface startup: {err}"); std::process::exit(1) }));
    }
    let m_atom = vm.intern(&m_name);
    let f_atom = vm.intern(&f_name);

    let call_args: Vec<Term> = if f_name == "main" {
        vec![Term::list(run_args.iter().map(|s| Term::string(s)).collect())]
    } else if run_args.is_empty() {
        vec![]
    } else {
        vec![Term::list(run_args.iter().map(|s| Term::string(s)).collect())]
    };

    let root_pid = match vm.spawn_mfa(m_atom, f_atom, &call_args) {
        Ok(pid) => pid,
        Err(e) => {
            eprintln!("kylix_vm boot error: {}:{}", vm.atoms.get(e.class), kylix_bif::format_term(&e.reason, &vm.atoms));
            std::process::exit(1);
        }
    };

    match vm.run_scheduler(root_pid) {
        Ok(val) => {
            if let Some(code) = vm.halted {
                std::process::exit(code);
            }
            if print_res {
                println!("{}", kylix_bif::format_term(&val, &vm.atoms));
            }
        }
        Err(e) => {
            if let Some(ref u) = vm.last_undef {
                eprintln!("kylix_vm runtime error: {}:{} (undef: {})", vm.atoms.get(e.class), kylix_bif::format_term(&e.reason, &vm.atoms), u);
            } else {
                eprintln!("kylix_vm runtime error: {}:{}", vm.atoms.get(e.class), kylix_bif::format_term(&e.reason, &vm.atoms));
            }
            std::process::exit(1);
        }
    }
}
