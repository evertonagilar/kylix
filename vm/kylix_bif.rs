// ============================================================================
// Kylix VM - File 2 of 2: BIFs, ETF Codec, MD5, I/O, ETS & Runtime Modules
// Pure Rust std, zero external crates, Erlang/OTP 29 compatible.
// ============================================================================

use crate::*;
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::rc::Rc;

// ============================================================================
// 1. Main BIF Dispatch
// ============================================================================

pub fn try_bif(
    vm: &mut Vm,
    proc_idx: usize,
    mod_atom: AtomId,
    fun_atom: AtomId,
    args: &[Term],
) -> Option<Result<Term, Exc>> {
    let m = vm.atoms.get(mod_atom).to_string();
    let f = vm.atoms.get(fun_atom).to_string();
    match m.as_str() {
        "erlang" => bif_erlang(vm, proc_idx, &f, args),
        "lists" => bif_lists(vm, proc_idx, &f, args),
        "maps" => bif_maps(vm, proc_idx, &f, args),
        "sets" => bif_sets(vm, proc_idx, &f, args),
        "binary" => bif_binary(vm, &f, args),
        "unicode" => bif_unicode(vm, &f, args),
        "string" => bif_string(vm, &f, args),
        "proplists" => bif_proplists(vm, &f, args),
        "filename" => bif_filename(vm, &f, args),
        "file" => bif_file(vm, &f, args),
        "filelib" => bif_filelib(vm, &f, args),
        "io" => bif_io(vm, &f, args),
        "io_lib" => bif_io_lib(vm, &f, args),
        "math" => bif_math(vm, &f, args),
        "code" => bif_code(vm, &f, args),
        "ets" => bif_ets(vm, &f, args),
        "os" => bif_os(vm, &f, args),
        "timer" => bif_timer(vm, &f, args),
        _ => None,
    }
}

fn b_atom(vm: &mut Vm, b: bool) -> Term {
    Term::Atom(vm.intern(if b { "true" } else { "false" }))
}

fn is_true(vm: &AtomTable, t: &Term) -> Option<bool> {
    if let Term::Atom(a) = t {
        match vm.get(*a) {
            "true" => Some(true),
            "false" => Some(false),
            _ => None,
        }
    } else { None }
}

// ============================================================================
// 2. erlang:* BIFs
// ============================================================================

fn bif_erlang(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        // Unary arithmetic & logic
        ("+", 1) => {
            if args[0].is_number() { Ok(args[0].clone()) } else { Err(vm.make_error("badarith")) }
        }
        ("-", 1) => match &args[0] {
            Term::Int(n) => Ok(n.checked_neg().map(Term::Int).unwrap_or_else(|| Term::from_bigint(BigInt::from_i128(*n).neg()))),
            Term::BigInt(b) => Ok(Term::from_bigint(b.neg())),
            Term::Float(x) => Ok(Term::Float(-x)),
            _ => Err(vm.make_error("badarith")),
        },
        ("bnot", 1) => match &args[0] {
            Term::Int(n) => Ok(Term::Int(!n)),
            Term::BigInt(b) => Ok(Term::from_bigint(b.neg().sub(&BigInt::from_i128(1)))),
            _ => Err(vm.make_error("badarith")),
        },
        ("not", 1) => match is_true(&vm.atoms, &args[0]) {
            Some(b) => Ok(b_atom(vm, !b)),
            None => Err(vm.make_error("badarg")),
        },

        // Binary arithmetic
        ("+", 2) => arith_bin(vm, &args[0], &args[1], '+'),
        ("-", 2) => arith_bin(vm, &args[0], &args[1], '-'),
        ("*", 2) => arith_bin(vm, &args[0], &args[1], '*'),
        ("/", 2) => match (args[0].as_f64(), args[1].as_f64()) {
            (Some(a), Some(b)) if b != 0.0 => {
                let r = a / b;
                if r.is_finite() { Ok(Term::Float(r)) } else { Err(vm.make_error("badarith")) }
            }
            _ => Err(vm.make_error("badarith")),
        },
        ("div", 2) => match (args[0].as_bigint(), args[1].as_bigint()) {
            (Some(a), Some(b)) => match a.div_rem(&b) {
                Some((q, _)) => Ok(Term::from_bigint(q)),
                None => Err(vm.make_error("badarith")),
            },
            _ => Err(vm.make_error("badarith")),
        },
        ("rem", 2) => match (args[0].as_bigint(), args[1].as_bigint()) {
            (Some(a), Some(b)) => match a.div_rem(&b) {
                Some((_, r)) => Ok(Term::from_bigint(r)),
                None => Err(vm.make_error("badarith")),
            },
            _ => Err(vm.make_error("badarith")),
        },
        ("band", 2) => bitwise_bin(vm, &args[0], &args[1], '&'),
        ("bor", 2) => bitwise_bin(vm, &args[0], &args[1], '|'),
        ("bxor", 2) => bitwise_bin(vm, &args[0], &args[1], '^'),
        ("bsl", 2) => bitshift(vm, &args[0], &args[1], true),
        ("bsr", 2) => bitshift(vm, &args[0], &args[1], false),

        // Boolean operators
        ("and", 2) => match (is_true(&vm.atoms, &args[0]), is_true(&vm.atoms, &args[1])) {
            (Some(a), Some(b)) => Ok(b_atom(vm, a && b)),
            _ => Err(vm.make_error("badarg")),
        },
        ("or", 2) => match (is_true(&vm.atoms, &args[0]), is_true(&vm.atoms, &args[1])) {
            (Some(a), Some(b)) => Ok(b_atom(vm, a || b)),
            _ => Err(vm.make_error("badarg")),
        },
        ("xor", 2) => match (is_true(&vm.atoms, &args[0]), is_true(&vm.atoms, &args[1])) {
            (Some(a), Some(b)) => Ok(b_atom(vm, a ^ b)),
            _ => Err(vm.make_error("badarg")),
        },

        // Comparisons
        ("==", 2) => Ok(b_atom(vm, term_eq_arith(&args[0], &args[1]))),
        ("/=", 2) => Ok(b_atom(vm, !term_eq_arith(&args[0], &args[1]))),
        ("=:=", 2) => Ok(b_atom(vm, term_eq_exact(&args[0], &args[1]))),
        ("=/=", 2) => Ok(b_atom(vm, !term_eq_exact(&args[0], &args[1]))),
        ("<", 2) => Ok(b_atom(vm, term_cmp(&args[0], &args[1], false) == Ordering::Less)),
        ("=<", 2) => Ok(b_atom(vm, term_cmp(&args[0], &args[1], false) != Ordering::Greater)),
        (">", 2) => Ok(b_atom(vm, term_cmp(&args[0], &args[1], false) == Ordering::Greater)),
        (">=", 2) => Ok(b_atom(vm, term_cmp(&args[0], &args[1], false) != Ordering::Less)),

        // List operators ++ and --
        ("++", 2) => match args[0].to_vec() {
            Some(mut lhs) => {
                let mut acc = args[1].clone();
                while let Some(v) = lhs.pop() { acc = Term::cons(v, acc); }
                Ok(acc)
            }
            None => Err(vm.make_error("badarg")),
        },
        ("--", 2) => match (args[0].to_vec(), args[1].to_vec()) {
            (Some(mut lhs), Some(rhs)) => {
                for r in rhs {
                    if let Some(pos) = lhs.iter().position(|x| term_eq_exact(x, &r)) {
                        lhs.remove(pos);
                    }
                }
                Ok(Term::list(lhs))
            }
            _ => Err(vm.make_error("badarg")),
        },

        // Type tests (including OTP 29 is_integer/3 & is_record/1,2,3)
        ("is_atom", 1) => Ok(b_atom(vm, matches!(args[0], Term::Atom(_)))),
        ("is_boolean", 1) => Ok(b_atom(vm, is_true(&vm.atoms, &args[0]).is_some())),
        ("is_integer", 1) => Ok(b_atom(vm, args[0].is_integer())),
        ("is_integer", 3) => {
            if args[0].is_integer() && args[1].is_integer() && args[2].is_integer() {
                let ok = cmp_numbers(&args[0], &args[1]) != Ordering::Less
                    && cmp_numbers(&args[0], &args[2]) != Ordering::Greater;
                Ok(b_atom(vm, ok))
            } else if !args[1].is_integer() || !args[2].is_integer() {
                Err(vm.make_error("badarg"))
            } else {
                Ok(b_atom(vm, false))
            }
        }
        ("is_float", 1) => Ok(b_atom(vm, matches!(args[0], Term::Float(_)))),
        ("is_number", 1) => Ok(b_atom(vm, args[0].is_number())),
        ("is_list", 1) => Ok(b_atom(vm, matches!(args[0], Term::Nil | Term::Cons(_)))),
        ("is_tuple", 1) => Ok(b_atom(vm, matches!(args[0], Term::Tuple(_)))),
        ("is_map", 1) => Ok(b_atom(vm, matches!(args[0], Term::Map(_)))),
        ("is_binary", 1) => Ok(b_atom(vm, matches!(&args[0], Term::Bin(b) if b.bit_len % 8 == 0))),
        ("is_bitstring", 1) => Ok(b_atom(vm, matches!(args[0], Term::Bin(_)))),
        ("is_pid", 1) => Ok(b_atom(vm, matches!(args[0], Term::Pid(_)))),
        ("is_reference", 1) => Ok(b_atom(vm, matches!(args[0], Term::Ref(_)))),
        ("is_port", 1) => Ok(b_atom(vm, false)),
        ("is_function", 1) => Ok(b_atom(vm, matches!(args[0], Term::Fun(_)))),
        ("is_function", 2) => match (&args[0], &args[1]) {
            (Term::Fun(fv), Term::Int(n)) if *n >= 0 => {
                let ar = match &**fv { FunVal::Local { arity, .. } => *arity, FunVal::Export { arity, .. } => *arity };
                Ok(b_atom(vm, ar == *n as usize))
            }
            (_, Term::Int(n)) if *n >= 0 => Ok(b_atom(vm, false)),
            _ => Err(vm.make_error("badarg")),
        },
        ("is_record", 1) => Ok(b_atom(vm, matches!(args[0], Term::NativeRec(_)))),
        ("is_record", 2) => match (&args[0], &args[1]) {
            (Term::Tuple(v), Term::Atom(a)) => Ok(b_atom(vm, !v.is_empty() && matches!(v[0], Term::Atom(t) if t == *a))),
            (Term::NativeRec(r), Term::Atom(a)) => Ok(b_atom(vm, r.name == *a)),
            (_, Term::Atom(_)) => Ok(b_atom(vm, false)),
            _ => Err(vm.make_error("badarg")),
        },
        ("is_record", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Tuple(v), Term::Atom(a), Term::Int(sz)) if *sz >= 0 => {
                Ok(b_atom(vm, v.len() == *sz as usize && !v.is_empty() && matches!(v[0], Term::Atom(t) if t == *a)))
            }
            (Term::NativeRec(r), Term::Atom(m), Term::Atom(n)) => {
                Ok(b_atom(vm, r.module == *m && r.name == *n))
            }
            (_, Term::Atom(_), Term::Int(sz)) if *sz >= 0 => Ok(b_atom(vm, false)),
            (_, Term::Atom(_), Term::Atom(_)) => Ok(b_atom(vm, false)),
            _ => Err(vm.make_error("badarg")),
        },

        // Numeric BIFs
        ("abs", 1) => match &args[0] {
            Term::Int(n) => Ok(n.checked_abs().map(Term::Int).unwrap_or_else(|| Term::from_bigint(BigInt::from_i128(*n).abs()))),
            Term::BigInt(b) => Ok(Term::from_bigint(b.abs())),
            Term::Float(x) => Ok(Term::Float(x.abs())),
            _ => Err(vm.make_error("badarg")),
        },
        ("float", 1) => match args[0].as_f64() {
            Some(f) if f.is_finite() => Ok(Term::Float(f)),
            _ => Err(vm.make_error("badarg")),
        },
        ("round", 1) => match &args[0] {
            Term::Int(_) | Term::BigInt(_) => Ok(args[0].clone()),
            Term::Float(x) => Ok(Term::Int(x.round() as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("trunc", 1) => match &args[0] {
            Term::Int(_) | Term::BigInt(_) => Ok(args[0].clone()),
            Term::Float(x) => Ok(Term::Int(x.trunc() as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("ceil", 1) => match &args[0] {
            Term::Int(_) | Term::BigInt(_) => Ok(args[0].clone()),
            Term::Float(x) => Ok(Term::Int(x.ceil() as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("floor", 1) => match &args[0] {
            Term::Int(_) | Term::BigInt(_) => Ok(args[0].clone()),
            Term::Float(x) => Ok(Term::Int(x.floor() as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("min", 2) => {
            if term_cmp(&args[0], &args[1], false) != Ordering::Greater { Ok(args[0].clone()) } else { Ok(args[1].clone()) }
        }
        ("max", 2) => {
            if term_cmp(&args[0], &args[1], false) != Ordering::Less { Ok(args[0].clone()) } else { Ok(args[1].clone()) }
        }

        // List / Tuple / Map / Binary structural BIFs
        ("hd", 1) => match &args[0] {
            Term::Cons(p) => Ok(p.0.clone()),
            _ => Err(vm.make_error("badarg")),
        },
        ("tl", 1) => match &args[0] {
            Term::Cons(p) => Ok(p.1.clone()),
            _ => Err(vm.make_error("badarg")),
        },
        ("length", 1) => {
            let mut n = 0i128;
            let mut cur = &args[0];
            loop {
                match cur {
                    Term::Nil => break Ok(Term::Int(n)),
                    Term::Cons(p) => { n += 1; cur = &p.1; }
                    _ => break Err(vm.make_error("badarg")),
                }
            }
        }
        ("tuple_size", 1) => match &args[0] {
            Term::Tuple(v) => Ok(Term::Int(v.len() as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("element", 2) => match (&args[0], &args[1]) {
            (Term::Int(idx), Term::Tuple(v)) if *idx >= 1 && (*idx as usize) <= v.len() => {
                Ok(v[*idx as usize - 1].clone())
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("setelement", 3) => match (&args[0], &args[1]) {
            (Term::Int(idx), Term::Tuple(v)) if *idx >= 1 && (*idx as usize) <= v.len() => {
                let mut nv = (**v).clone();
                nv[*idx as usize - 1] = args[2].clone();
                Ok(Term::tuple(nv))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("tuple_to_list", 1) => match &args[0] {
            Term::Tuple(v) => Ok(Term::list((**v).clone())),
            _ => Err(vm.make_error("badarg")),
        },
        ("list_to_tuple", 1) => match args[0].to_vec() {
            Some(v) => Ok(Term::tuple(v)),
            None => Err(vm.make_error("badarg")),
        },
        ("map_size", 1) => match &args[0] {
            Term::Map(m) => Ok(Term::Int(m.len() as i128)),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("is_map_key", 2) => match &args[1] {
            Term::Map(m) => Ok(b_atom(vm, m.contains_key(&OrdTerm(args[0].clone())))),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("map_get", 2) => match &args[1] {
            Term::Map(m) => match m.get(&OrdTerm(args[0].clone())) {
                Some(v) => Ok(v.clone()),
                None => Err(vm.make_error_tuple("badkey", args[0].clone())),
            },
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("byte_size", 1) => match &args[0] {
            Term::Bin(b) => Ok(Term::Int(((b.bit_len + 7) / 8) as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("bit_size", 1) => match &args[0] {
            Term::Bin(b) => Ok(Term::Int(b.bit_len as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("size", 1) => match &args[0] {
            Term::Tuple(v) => Ok(Term::Int(v.len() as i128)),
            Term::Bin(b) => Ok(Term::Int((b.bit_len / 8) as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("binary_part", 2) => match (&args[0], &args[1]) {
            (Term::Bin(b), Term::Tuple(t)) if t.len() == 2 => {
                binary_part_impl(vm, b, &t[0], &t[1])
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("binary_part", 3) => match &args[0] {
            Term::Bin(b) => binary_part_impl(vm, b, &args[1], &args[2]),
            _ => Err(vm.make_error("badarg")),
        },
        ("split_binary", 2) => match (&args[0], &args[1]) {
            (Term::Bin(b), Term::Int(n)) if b.bit_len % 8 == 0 && *n >= 0 && (*n as usize) * 8 <= b.bit_len => {
                let split_bits = (*n as usize) * 8;
                let left = BinVal { bytes: b.bytes.clone(), bit_offset: b.bit_offset, bit_len: split_bits };
                let right = BinVal { bytes: b.bytes.clone(), bit_offset: b.bit_offset + split_bits, bit_len: b.bit_len - split_bits };
                Ok(Term::tuple(vec![Term::Bin(left), Term::Bin(right)]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("iolist_to_binary", 1) | ("list_to_binary", 1) => {
            let mut buf = Vec::new();
            match collect_iolist(&args[0], &mut buf) {
                Ok(()) => Ok(Term::Bin(BinVal::from_bytes(buf))),
                Err(()) => Err(vm.make_error("badarg")),
            }
        }
        ("iolist_size", 1) => {
            let mut buf = Vec::new();
            match collect_iolist(&args[0], &mut buf) {
                Ok(()) => Ok(Term::Int(buf.len() as i128)),
                Err(()) => Err(vm.make_error("badarg")),
            }
        }
        ("list_to_bitstring", 1) => {
            match collect_bitlist(&args[0]) {
                Ok(b) => Ok(Term::Bin(b)),
                Err(()) => Err(vm.make_error("badarg")),
            }
        }
        ("binary_to_list", 1) => match &args[0] {
            Term::Bin(b) if b.bit_len % 8 == 0 => {
                let bytes = b.to_bytes_aligned();
                Ok(Term::list(bytes.into_iter().map(|x| Term::Int(x as i128)).collect()))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("atom_to_list", 1) => match &args[0] {
            Term::Atom(a) => Ok(Term::string(vm.atoms.get(*a))),
            _ => Err(vm.make_error("badarg")),
        },
        ("list_to_atom", 1) => match args[0].to_string_lossy() {
            Some(s) => Ok(Term::Atom(vm.intern(&s))),
            None => Err(vm.make_error("badarg")),
        },
        ("list_to_existing_atom", 1) => match args[0].to_string_lossy() {
            Some(s) => match vm.atoms.lookup(&s) {
                Some(a) => Ok(Term::Atom(a)),
                None => Err(vm.make_error("badarg")),
            },
            None => Err(vm.make_error("badarg")),
        },
        ("atom_to_binary", 1) | ("atom_to_binary", 2) => match &args[0] {
            Term::Atom(a) => Ok(Term::Bin(BinVal::from_bytes(vm.atoms.get(*a).as_bytes().to_vec()))),
            _ => Err(vm.make_error("badarg")),
        },
        ("binary_to_atom", 1) | ("binary_to_atom", 2) => match &args[0] {
            Term::Bin(b) if b.bit_len % 8 == 0 => {
                match String::from_utf8(b.to_bytes_aligned()) {
                    Ok(s) => Ok(Term::Atom(vm.intern(&s))),
                    Err(_) => Err(vm.make_error("badarg")),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("integer_to_list", 1) => match args[0].as_bigint() {
            Some(bi) => Ok(Term::string(&bi.to_radix_string(10))),
            None => Err(vm.make_error("badarg")),
        },
        ("integer_to_list", 2) => match (args[0].as_bigint(), &args[1]) {
            (Some(bi), Term::Int(base)) if *base >= 2 && *base <= 36 => {
                Ok(Term::string(&bi.to_radix_string(*base as u32)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("integer_to_binary", 1) => match args[0].as_bigint() {
            Some(bi) => Ok(Term::Bin(BinVal::from_bytes(bi.to_radix_string(10).into_bytes()))),
            None => Err(vm.make_error("badarg")),
        },
        ("list_to_integer", 1) => match args[0].to_string_lossy() {
            Some(s) => match BigInt::from_radix_str(&s, 10) {
                Some(bi) => Ok(Term::from_bigint(bi)),
                None => Err(vm.make_error("badarg")),
            },
            None => Err(vm.make_error("badarg")),
        },
        ("list_to_integer", 2) => match (args[0].to_string_lossy(), &args[1]) {
            (Some(s), Term::Int(base)) if *base >= 2 && *base <= 36 => {
                match BigInt::from_radix_str(&s, *base as u32) {
                    Some(bi) => Ok(Term::from_bigint(bi)),
                    None => Err(vm.make_error("badarg")),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("binary_to_integer", 1) => match &args[0] {
            Term::Bin(b) if b.bit_len % 8 == 0 => {
                match String::from_utf8(b.to_bytes_aligned()).ok().and_then(|s| BigInt::from_radix_str(&s, 10)) {
                    Some(bi) => Ok(Term::from_bigint(bi)),
                    None => Err(vm.make_error("badarg")),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("float_to_list", 1) => match &args[0] {
            Term::Float(x) => Ok(Term::string(&format!("{:.20e}", x))),
            _ => Err(vm.make_error("badarg")),
        },
        ("list_to_float", 1) => match args[0].to_string_lossy().and_then(|s| s.parse::<f64>().ok()) {
            Some(f) if f.is_finite() => Ok(Term::Float(f)),
            _ => Err(vm.make_error("badarg")),
        },

        // Crypto & ETF
        ("md5", 1) => {
            let mut buf = Vec::new();
            match collect_iolist(&args[0], &mut buf) {
                Ok(()) => Ok(Term::Bin(BinVal::from_bytes(md5_bytes(&buf).to_vec()))),
                Err(()) => Err(vm.make_error("badarg")),
            }
        }
        ("term_to_binary", 1) | ("term_to_binary", 2) => {
            let bytes = encode_etf(&args[0], &vm.atoms);
            Ok(Term::Bin(BinVal::from_bytes(bytes)))
        }
        ("binary_to_term", 1) | ("binary_to_term", 2) => match &args[0] {
            Term::Bin(b) if b.bit_len % 8 == 0 => {
                let bytes = b.to_bytes_aligned();
                match decode_etf(&bytes, &mut vm.atoms) {
                    Ok(t) => { sync_atom_names_tl(&vm.atoms); Ok(t) }
                    Err(_) => Err(vm.make_error("badarg")),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },

        // Funs & Apply
        ("make_fun", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Atom(m), Term::Atom(fn_a), Term::Int(a)) if *a >= 0 => {
                Ok(Term::Fun(Rc::new(FunVal::Export { module: *m, func: *fn_a, arity: *a as usize })))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("apply", 2) => match args[1].to_vec() {
            Some(arg_list) => vm.call_fun_sync(proc_idx, &args[0], &arg_list),
            None => Err(vm.make_error("badarg")),
        },
        ("apply", 3) => match (&args[0], &args[1], args[2].to_vec()) {
            (Term::Atom(m), Term::Atom(fn_a), Some(arg_list)) => {
                let ft = Term::Fun(Rc::new(FunVal::Export { module: *m, func: *fn_a, arity: arg_list.len() }));
                vm.call_fun_sync(proc_idx, &ft, &arg_list)
            }
            _ => Err(vm.make_error("badarg")),
        },

        // Exceptions
        ("error", 1) => Err(Exc { class: vm.intern("error"), reason: args[0].clone() }),
        ("error", 2) | ("error", 3) => Err(Exc { class: vm.intern("error"), reason: args[0].clone() }),
        ("exit", 1) => Err(Exc { class: vm.intern("exit"), reason: args[0].clone() }),
        ("throw", 1) => Err(Exc { class: vm.intern("throw"), reason: args[0].clone() }),
        ("raise", 3) => match &args[0] {
            Term::Atom(c) => Err(Exc { class: *c, reason: args[1].clone() }),
            _ => Err(vm.make_error("badarg")),
        },

        // Processes & Process Dictionary
        ("self", 0) => Ok(Term::Pid(vm.procs[proc_idx].pid)),
        ("make_ref", 0) => {
            let r = vm.next_ref;
            vm.next_ref += 1;
            Ok(Term::Ref(r))
        }
        ("spawn", 1) => match vm.spawn_fun(&args[0]) {
            Ok(pid) => Ok(Term::Pid(pid)),
            Err(e) => Err(e),
        },
        ("spawn", 3) => match (&args[0], &args[1], args[2].to_vec()) {
            (Term::Atom(m), Term::Atom(fn_a), Some(al)) => match vm.spawn_mfa(*m, *fn_a, &al) {
                Ok(pid) => Ok(Term::Pid(pid)),
                Err(e) => Err(e),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("register", 2) => match (&args[0], &args[1]) {
            (Term::Atom(name), Term::Pid(pid)) => {
                vm.registered.insert(*name, *pid);
                Ok(b_atom(vm, true))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("whereis", 1) => match &args[0] {
            Term::Atom(name) => match vm.registered.get(name) {
                Some(&pid) => Ok(Term::Pid(pid)),
                None => Ok(Term::Atom(vm.intern("undefined"))),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("put", 2) => {
            let prev = vm.procs[proc_idx].dict.insert(OrdTerm(args[0].clone()), args[1].clone());
            Ok(prev.unwrap_or_else(|| Term::Atom(vm.intern("undefined"))))
        }
        ("get", 0) => {
            let items: Vec<Term> = vm.procs[proc_idx].dict.iter()
                .map(|(k, v)| Term::tuple(vec![k.0.clone(), v.clone()])).collect();
            Ok(Term::list(items))
        }
        ("get", 1) => {
            Ok(vm.procs[proc_idx].dict.get(&OrdTerm(args[0].clone())).cloned()
                .unwrap_or_else(|| Term::Atom(vm.intern("undefined"))))
        }
        ("erase", 0) => {
            let old = std::mem::take(&mut vm.procs[proc_idx].dict);
            let items: Vec<Term> = old.into_iter().map(|(k, v)| Term::tuple(vec![k.0, v])).collect();
            Ok(Term::list(items))
        }
        ("erase", 1) => {
            let prev = vm.procs[proc_idx].dict.remove(&OrdTerm(args[0].clone()));
            Ok(prev.unwrap_or_else(|| Term::Atom(vm.intern("undefined"))))
        }
        ("node", 0) | ("node", 1) => Ok(Term::Atom(vm.intern("nonode@nohost"))),
        ("system_info", 1) => match &args[0] {
            Term::Atom(a) => match vm.atoms.get(*a) {
                "otp_release" => Ok(Term::string("29")),
                "version" => Ok(Term::string("kylix-vm-1.0.0")),
                _ => Ok(Term::Atom(vm.intern("undefined"))),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("monotonic_time", 0) => Ok(Term::Int(vm.start_time.elapsed().as_nanos() as i128)),
        ("monotonic_time", 1) => match &args[0] {
            Term::Atom(a) => match vm.atoms.get(*a) {
                "millisecond" => Ok(Term::Int(vm.start_time.elapsed().as_millis() as i128)),
                "microsecond" => Ok(Term::Int(vm.start_time.elapsed().as_micros() as i128)),
                "second" => Ok(Term::Int(vm.start_time.elapsed().as_secs() as i128)),
                _ => Ok(Term::Int(vm.start_time.elapsed().as_nanos() as i128)),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("halt", 0) => { vm.halted = Some(0); Ok(Term::Atom(vm.intern("ok"))) }
        ("halt", 1) => {
            let code = match &args[0] { Term::Int(n) => *n as i32, _ => 0 };
            vm.halted = Some(code);
            Ok(Term::Atom(vm.intern("ok")))
        }

        // module_info
        ("get_module_info", 1) => match &args[0] {
            Term::Atom(m) => {
                if let Some(mid) = vm.ensure_module(*m) {
                    let mod_a = vm.intern("module");
                    let exp_a = vm.intern("exports");
                    let attr_a = vm.intern("attributes");
                    let comp_a = vm.intern("compile");
                    let md5_a = vm.intern("md5");
                    let exps: Vec<Term> = vm.modules[mid].exports.keys()
                        .map(|(f, a)| Term::tuple(vec![Term::Atom(*f), Term::Int(*a as i128)])).collect();
                    let attrs = vm.modules[mid].attrs.clone();
                    let cinf = vm.modules[mid].compile_info.clone();
                    let md5 = Term::Bin(BinVal::from_bytes(vm.modules[mid].md5.clone()));
                    Ok(Term::list(vec![
                        Term::tuple(vec![Term::Atom(mod_a), Term::Atom(*m)]),
                        Term::tuple(vec![Term::Atom(exp_a), Term::list(exps)]),
                        Term::tuple(vec![Term::Atom(attr_a), attrs]),
                        Term::tuple(vec![Term::Atom(comp_a), cinf]),
                        Term::tuple(vec![Term::Atom(md5_a), md5]),
                    ]))
                } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("get_module_info", 2) => match (&args[0], &args[1]) {
            (Term::Atom(m), Term::Atom(key)) => {
                if let Some(mid) = vm.ensure_module(*m) {
                    match vm.atoms.get(*key) {
                        "module" => Ok(Term::Atom(*m)),
                        "exports" => {
                            let exps: Vec<Term> = vm.modules[mid].exports.keys()
                                .map(|(f, a)| Term::tuple(vec![Term::Atom(*f), Term::Int(*a as i128)])).collect();
                            Ok(Term::list(exps))
                        }
                        "attributes" => Ok(vm.modules[mid].attrs.clone()),
                        "compile" => Ok(vm.modules[mid].compile_info.clone()),
                        "md5" => Ok(Term::Bin(BinVal::from_bytes(vm.modules[mid].md5.clone()))),
                        _ => Err(vm.make_error("badarg")),
                    }
                } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn arith_bin(vm: &mut Vm, a: &Term, b: &Term, op: char) -> Result<Term, Exc> {
    if matches!(a, Term::Float(_)) || matches!(b, Term::Float(_)) {
        match (a.as_f64(), b.as_f64()) {
            (Some(x), Some(y)) => {
                let r = match op { '+' => x + y, '-' => x - y, '*' => x * y, _ => 0.0 };
                if r.is_finite() { Ok(Term::Float(r)) } else { Err(vm.make_error("badarith")) }
            }
            _ => Err(vm.make_error("badarith")),
        }
    } else if let (Term::Int(x), Term::Int(y)) = (a, b) {
        let opt = match op {
            '+' => x.checked_add(*y),
            '-' => x.checked_sub(*y),
            '*' => x.checked_mul(*y),
            _ => None,
        };
        if let Some(r) = opt {
            Ok(Term::Int(r))
        } else {
            let bx = BigInt::from_i128(*x);
            let by = BigInt::from_i128(*y);
            let r = match op { '+' => bx.add(&by), '-' => bx.sub(&by), _ => bx.mul(&by) };
            Ok(Term::from_bigint(r))
        }
    } else if let (Some(bx), Some(by)) = (a.as_bigint(), b.as_bigint()) {
        let r = match op { '+' => bx.add(&by), '-' => bx.sub(&by), _ => bx.mul(&by) };
        Ok(Term::from_bigint(r))
    } else {
        Err(vm.make_error("badarith"))
    }
}

fn bitwise_bin(vm: &mut Vm, a: &Term, b: &Term, op: char) -> Result<Term, Exc> {
    if let (Term::Int(x), Term::Int(y)) = (a, b) {
        Ok(Term::Int(match op { '&' => x & y, '|' => x | y, _ => x ^ y }))
    } else if let (Some(bx), Some(by)) = (a.as_bigint(), b.as_bigint()) {
        // BigInt bitwise via two's complement
        let nbits = bx.bit_len().max(by.bit_len()) + 2;
        let to_tc = |v: &BigInt| -> Vec<bool> {
            let m = if v.neg {
                let modulus = BigInt::from_i128(1).shl(nbits);
                let (_, rem) = v.abs().div_rem(&modulus).unwrap();
                if rem.is_zero() { BigInt::zero() } else { modulus.sub(&rem) }
            } else { v.clone() };
            (0..nbits).map(|i| m.get_bit(i)).collect()
        };
        let ba = to_tc(&bx);
        let bb = to_tc(&by);
        let mut res = BigInt::zero();
        for i in 0..nbits {
            let bit = match op { '&' => ba[i] && bb[i], '|' => ba[i] || bb[i], _ => ba[i] ^ bb[i] };
            if bit { res.set_bit(i); }
        }
        if res.get_bit(nbits - 1) {
            res = res.sub(&BigInt::from_i128(1).shl(nbits));
        }
        Ok(Term::from_bigint(res))
    } else {
        Err(vm.make_error("badarith"))
    }
}

fn bitshift(vm: &mut Vm, a: &Term, b: &Term, left: bool) -> Result<Term, Exc> {
    let (bi, shift) = match (a.as_bigint(), b) {
        (Some(bi), Term::Int(s)) => (bi, *s),
        _ => return Err(vm.make_error("badarith")),
    };
    let s = if left { shift } else { -shift };
    if s >= 0 {
        Ok(Term::from_bigint(bi.shl(s as usize)))
    } else {
        let rsh = (-s) as usize;
        if bi.neg {
            // Arithmetic right shift for negative integers: floor(bi / 2^rsh)
            let mut q = bi.shr_trunc(rsh);
            // If any shifted-out bit was 1, subtract 1
            let mut has_rem = false;
            for i in 0..rsh.min(bi.bit_len()) {
                if bi.get_bit(i) { has_rem = true; break; }
            }
            if has_rem { q = q.sub(&BigInt::from_i128(1)); }
            Ok(Term::from_bigint(q))
        } else {
            Ok(Term::from_bigint(bi.shr_trunc(rsh)))
        }
    }
}

fn binary_part_impl(vm: &mut Vm, b: &BinVal, pos_t: &Term, len_t: &Term) -> Result<Term, Exc> {
    if b.bit_len % 8 != 0 { return Err(vm.make_error("badarg")); }
    let byte_len = (b.bit_len / 8) as i128;
    let (pos, len) = match (pos_t, len_t) {
        (Term::Int(p), Term::Int(l)) => (*p, *l),
        _ => return Err(vm.make_error("badarg")),
    };
    let (start, size) = if len < 0 { (pos + len, -len) } else { (pos, len) };
    if start < 0 || start + size > byte_len {
        return Err(vm.make_error("badarg"));
    }
    Ok(Term::Bin(BinVal {
        bytes: b.bytes.clone(),
        bit_offset: b.bit_offset + (start as usize) * 8,
        bit_len: (size as usize) * 8,
    }))
}

fn collect_iolist(t: &Term, out: &mut Vec<u8>) -> Result<(), ()> {
    match t {
        Term::Nil => Ok(()),
        Term::Bin(b) => {
            if b.bit_len % 8 != 0 { return Err(()); }
            out.extend_from_slice(&b.to_bytes_aligned());
            Ok(())
        }
        Term::Int(n) if *n >= 0 && *n <= 255 => {
            out.push(*n as u8);
            Ok(())
        }
        Term::Cons(p) => {
            collect_iolist(&p.0, out)?;
            collect_iolist(&p.1, out)
        }
        _ => Err(()),
    }
}

fn collect_bitlist(t: &Term) -> Result<BinVal, ()> {
    let mut bw_bytes = Vec::new();
    let mut bit_len = 0usize;
    fn push_bit(bytes: &mut Vec<u8>, bl: &mut usize, bit: bool) {
        let idx = *bl / 8;
        let b = 7 - (*bl % 8);
        if idx >= bytes.len() { bytes.push(0); }
        if bit { bytes[idx] |= 1 << b; }
        *bl += 1;
    }
    fn walk(t: &Term, bytes: &mut Vec<u8>, bl: &mut usize) -> Result<(), ()> {
        match t {
            Term::Nil => Ok(()),
            Term::Int(n) if *n >= 0 && *n <= 255 => {
                if *bl % 8 == 0 {
                    bytes.push(*n as u8);
                    *bl += 8;
                } else {
                    for k in (0..8).rev() { push_bit(bytes, bl, ((*n as u8 >> k) & 1) != 0); }
                }
                Ok(())
            }
            Term::Bin(b) => {
                if *bl % 8 == 0 && b.bit_offset % 8 == 0 && b.bit_len % 8 == 0 {
                    let s = b.bit_offset / 8;
                    bytes.extend_from_slice(&b.bytes[s..s + b.bit_len / 8]);
                    *bl += b.bit_len;
                } else {
                    for i in 0..b.bit_len { push_bit(bytes, bl, b.get_bit(i)); }
                }
                Ok(())
            }
            Term::Cons(p) => { walk(&p.0, bytes, bl)?; walk(&p.1, bytes, bl) }
            _ => Err(()),
        }
    }
    walk(t, &mut bw_bytes, &mut bit_len)?;
    Ok(BinVal { bytes: Rc::new(bw_bytes), bit_offset: 0, bit_len })
}

// ============================================================================
// 3. Stdlib Runtime BIFs (lists, maps, sets, binary, unicode, string, file...)
// ============================================================================

fn bif_lists(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("reverse", 1) => match args[0].to_vec() {
            Some(mut v) => { v.reverse(); Ok(Term::list(v)) }
            None => Err(vm.make_error("badarg")),
        },
        ("reverse", 2) => match args[0].to_vec() {
            Some(v) => {
                let mut acc = args[1].clone();
                for item in v { acc = Term::cons(item, acc); }
                Ok(acc)
            }
            None => Err(vm.make_error("badarg")),
        },
        ("append", 1) => match args[0].to_vec() {
            Some(lists) => {
                let mut out = Vec::new();
                for l in lists {
                    match l.to_vec() {
                        Some(v) => out.extend(v),
                        None => return Some(Err(vm.make_error("badarg"))),
                    }
                }
                Ok(Term::list(out))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("append", 2) => bif_erlang(vm, proc_idx, "++", args).unwrap(),
        ("member", 2) => match args[1].to_vec() {
            Some(v) => Ok(b_atom(vm, v.iter().any(|x| term_eq_exact(x, &args[0])))),
            None => Err(vm.make_error("badarg")),
        },
        ("keymember", 3) => match (&args[1], args[2].to_vec()) {
            (Term::Int(pos), Some(v)) if *pos >= 1 => {
                let idx = *pos as usize - 1;
                let found = v.iter().any(|x| matches!(x, Term::Tuple(t) if t.len() > idx && term_eq_arith(&t[idx], &args[0])));
                Ok(b_atom(vm, found))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("keyfind", 3) => match (&args[1], args[2].to_vec()) {
            (Term::Int(pos), Some(v)) if *pos >= 1 => {
                let idx = *pos as usize - 1;
                for x in v {
                    if let Term::Tuple(ref t) = x {
                        if t.len() > idx && term_eq_arith(&t[idx], &args[0]) {
                            return Some(Ok(x));
                        }
                    }
                }
                Ok(b_atom(vm, false))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("keysort", 2) => match (&args[0], args[1].to_vec()) {
            (Term::Int(pos), Some(mut v)) if *pos >= 1 => {
                let idx = *pos as usize - 1;
                v.sort_by(|a, b| match (a, b) {
                    (Term::Tuple(ta), Term::Tuple(tb)) if ta.len() > idx && tb.len() > idx => {
                        term_cmp(&ta[idx], &tb[idx], false)
                    }
                    _ => Ordering::Equal,
                });
                Ok(Term::list(v))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("sort", 1) => match args[0].to_vec() {
            Some(mut v) => {
                v.sort_by(|a, b| term_cmp(a, b, false));
                Ok(Term::list(v))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("usort", 1) => match args[0].to_vec() {
            Some(mut v) => {
                v.sort_by(|a, b| term_cmp(a, b, false));
                v.dedup_by(|a, b| term_eq_arith(a, b));
                Ok(Term::list(v))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("seq", 2) => match (&args[0], &args[1]) {
            (Term::Int(a), Term::Int(b)) => {
                let v: Vec<Term> = (*a..=*b).map(Term::Int).collect();
                Ok(Term::list(v))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("zip", 2) => match (args[0].to_vec(), args[1].to_vec()) {
            (Some(a), Some(b)) if a.len() == b.len() => {
                let v: Vec<Term> = a.into_iter().zip(b).map(|(x, y)| Term::tuple(vec![x, y])).collect();
                Ok(Term::list(v))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("split", 2) => match (&args[0], args[1].to_vec()) {
            (Term::Int(n), Some(v)) if *n >= 0 && (*n as usize) <= v.len() => {
                let (l, r) = v.split_at(*n as usize);
                Ok(Term::tuple(vec![Term::list(l.to_vec()), Term::list(r.to_vec())]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("sublist", 2) => match (args[0].to_vec(), &args[1]) {
            (Some(v), Term::Int(n)) if *n >= 0 => {
                let k = (*n as usize).min(v.len());
                Ok(Term::list(v[..k].to_vec()))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("flatten", 1) => {
            fn flat(t: &Term, out: &mut Vec<Term>) {
                match t {
                    Term::Nil => {}
                    Term::Cons(p) => { flat(&p.0, out); flat(&p.1, out); }
                    other => out.push(other.clone()),
                }
            }
            let mut out = Vec::new();
            flat(&args[0], &mut out);
            Ok(Term::list(out))
        }
        ("join", 2) => match args[1].to_vec() {
            Some(v) => {
                let mut out = Vec::new();
                for (i, item) in v.into_iter().enumerate() {
                    if i > 0 { out.push(args[0].clone()); }
                    out.push(item);
                }
                Ok(Term::list(out))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("sum", 1) => match args[0].to_vec() {
            Some(v) => {
                let mut acc = Term::Int(0);
                for x in v {
                    acc = match arith_bin(vm, &acc, &x, '+') { Ok(r) => r, Err(e) => return Some(Err(e)) };
                }
                Ok(acc)
            }
            None => Err(vm.make_error("badarg")),
        },
        ("duplicate", 2) => match &args[0] {
            Term::Int(n) if *n >= 0 => Ok(Term::list(vec![args[1].clone(); *n as usize])),
            _ => Err(vm.make_error("badarg")),
        },
        ("delete", 2) => match args[1].to_vec() {
            Some(mut v) => {
                if let Some(p) = v.iter().position(|x| term_eq_exact(x, &args[0])) { v.remove(p); }
                Ok(Term::list(v))
            }
            None => Err(vm.make_error("badarg")),
        },
        // Higher-order list functions (re-entrant VM calls!)
        ("map", 2) => match args[1].to_vec() {
            Some(v) => {
                let mut out = Vec::with_capacity(v.len());
                for item in v {
                    match vm.call_fun_sync(proc_idx, &args[0], &[item]) {
                        Ok(r) => out.push(r),
                        Err(e) => return Some(Err(e)),
                    }
                }
                Ok(Term::list(out))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("foreach", 2) => match args[1].to_vec() {
            Some(v) => {
                for item in v {
                    if let Err(e) = vm.call_fun_sync(proc_idx, &args[0], &[item]) {
                        return Some(Err(e));
                    }
                }
                Ok(Term::Atom(vm.intern("ok")))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("foldl", 3) => match args[2].to_vec() {
            Some(v) => {
                let mut acc = args[1].clone();
                for item in v {
                    match vm.call_fun_sync(proc_idx, &args[0], &[item, acc]) {
                        Ok(r) => acc = r,
                        Err(e) => return Some(Err(e)),
                    }
                }
                Ok(acc)
            }
            None => Err(vm.make_error("badarg")),
        },
        ("foldr", 3) => match args[2].to_vec() {
            Some(v) => {
                let mut acc = args[1].clone();
                for item in v.into_iter().rev() {
                    match vm.call_fun_sync(proc_idx, &args[0], &[item, acc]) {
                        Ok(r) => acc = r,
                        Err(e) => return Some(Err(e)),
                    }
                }
                Ok(acc)
            }
            None => Err(vm.make_error("badarg")),
        },
        ("mapfoldl", 3) => match args[2].to_vec() {
            Some(v) => {
                let mut acc = args[1].clone();
                let mut out = Vec::with_capacity(v.len());
                for item in v {
                    match vm.call_fun_sync(proc_idx, &args[0], &[item, acc]) {
                        Ok(Term::Tuple(t)) if t.len() == 2 => {
                            out.push(t[0].clone());
                            acc = t[1].clone();
                        }
                        Ok(other) => return Some(Err(vm.make_error_tuple("badmatch", other))),
                        Err(e) => return Some(Err(e)),
                    }
                }
                Ok(Term::tuple(vec![Term::list(out), acc]))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("filter", 2) => match args[1].to_vec() {
            Some(v) => {
                let mut out = Vec::new();
                for item in v {
                    match vm.call_fun_sync(proc_idx, &args[0], &[item.clone()]) {
                        Ok(r) => match is_true(&vm.atoms, &r) {
                            Some(true) => out.push(item),
                            Some(false) => {}
                            None => return Some(Err(vm.make_error("badarg"))),
                        },
                        Err(e) => return Some(Err(e)),
                    }
                }
                Ok(Term::list(out))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("all", 2) => match args[1].to_vec() {
            Some(v) => {
                for item in v {
                    match vm.call_fun_sync(proc_idx, &args[0], &[item]) {
                        Ok(r) => match is_true(&vm.atoms, &r) {
                            Some(true) => {}
                            Some(false) => return Some(Ok(b_atom(vm, false))),
                            None => return Some(Err(vm.make_error("badarg"))),
                        },
                        Err(e) => return Some(Err(e)),
                    }
                }
                Ok(b_atom(vm, true))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("any", 2) => match args[1].to_vec() {
            Some(v) => {
                for item in v {
                    match vm.call_fun_sync(proc_idx, &args[0], &[item]) {
                        Ok(r) => match is_true(&vm.atoms, &r) {
                            Some(true) => return Some(Ok(b_atom(vm, true))),
                            Some(false) => {}
                            None => return Some(Err(vm.make_error("badarg"))),
                        },
                        Err(e) => return Some(Err(e)),
                    }
                }
                Ok(b_atom(vm, false))
            }
            None => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_maps(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("new", 0) => Ok(Term::Map(Rc::new(BTreeMap::new()))),
        ("size", 1) => match &args[0] {
            Term::Map(m) => Ok(Term::Int(m.len() as i128)),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("get", 2) => match &args[1] {
            Term::Map(m) => match m.get(&OrdTerm(args[0].clone())) {
                Some(v) => Ok(v.clone()),
                None => Err(vm.make_error_tuple("badkey", args[0].clone())),
            },
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("get", 3) => match &args[1] {
            Term::Map(m) => Ok(m.get(&OrdTerm(args[0].clone())).cloned().unwrap_or_else(|| args[2].clone())),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("find", 2) => match &args[1] {
            Term::Map(m) => match m.get(&OrdTerm(args[0].clone())) {
                Some(v) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), v.clone()])),
                None => Ok(Term::Atom(vm.intern("error"))),
            },
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("put", 3) => match &args[2] {
            Term::Map(m) => {
                let mut nm = (**m).clone();
                nm.insert(OrdTerm(args[0].clone()), args[1].clone());
                Ok(Term::Map(Rc::new(nm)))
            }
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("remove", 2) => match &args[1] {
            Term::Map(m) => {
                let mut nm = (**m).clone();
                nm.remove(&OrdTerm(args[0].clone()));
                Ok(Term::Map(Rc::new(nm)))
            }
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("is_key", 2) => match &args[1] {
            Term::Map(m) => Ok(b_atom(vm, m.contains_key(&OrdTerm(args[0].clone())))),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("keys", 1) => match &args[0] {
            Term::Map(m) => Ok(Term::list(m.keys().map(|k| k.0.clone()).collect())),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("values", 1) => match &args[0] {
            Term::Map(m) => Ok(Term::list(m.values().cloned().collect())),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("to_list", 1) => match &args[0] {
            Term::Map(m) => Ok(Term::list(m.iter().map(|(k, v)| Term::tuple(vec![k.0.clone(), v.clone()])).collect())),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("from_list", 1) => match args[0].to_vec() {
            Some(items) => {
                let mut m = BTreeMap::new();
                for it in items {
                    match it {
                        Term::Tuple(t) if t.len() == 2 => { m.insert(OrdTerm(t[0].clone()), t[1].clone()); }
                        _ => return Some(Err(vm.make_error("badarg"))),
                    }
                }
                Ok(Term::Map(Rc::new(m)))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("iterator", 1) | ("iterator", 2) => match &args[0] {
            Term::Map(m) => {
                let pairs: Vec<Term> = m.iter().map(|(k, v)| Term::tuple(vec![k.0.clone(), v.clone()])).collect();
                Ok(Term::list(pairs))
            }
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("next", 1) => match &args[0] {
            Term::Nil => Ok(Term::Atom(vm.intern("none"))),
            Term::Cons(p) => match &p.0 {
                Term::Tuple(kv) if kv.len() == 2 => {
                    Ok(Term::tuple(vec![kv[0].clone(), kv[1].clone(), p.1.clone()]))
                }
                _ => Err(vm.make_error("badarg")),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("filter", 2) => match &args[1] {
            Term::Map(m) => {
                let entries: Vec<(Term, Term)> = m.iter().map(|(k, v)| (k.0.clone(), v.clone())).collect();
                let mut nm = BTreeMap::new();
                for (k, v) in entries {
                    match vm.call_fun_sync(proc_idx, &args[0], &[k.clone(), v.clone()]) {
                        Ok(r) => if is_true(&vm.atoms, &r) == Some(true) { nm.insert(OrdTerm(k), v); },
                        Err(e) => return Some(Err(e)),
                    }
                }
                Ok(Term::Map(Rc::new(nm)))
            }
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("fold", 3) => match &args[2] {
            Term::Map(m) => {
                let entries: Vec<(Term, Term)> = m.iter().map(|(k, v)| (k.0.clone(), v.clone())).collect();
                let mut acc = args[1].clone();
                for (k, v) in entries {
                    match vm.call_fun_sync(proc_idx, &args[0], &[k, v, acc]) {
                        Ok(r) => acc = r,
                        Err(e) => return Some(Err(e)),
                    }
                }
                Ok(acc)
            }
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        _ => return None,
    })
}

fn bif_sets(vm: &mut Vm, _proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    // Represent sets cleanly as Erlang maps #{Elem => []} (same as OTP 24+ sets v2!)
    Some(match (f, args.len()) {
        ("new", 0) => Ok(Term::Map(Rc::new(BTreeMap::new()))),
        ("from_list", 1) => match args[0].to_vec() {
            Some(v) => {
                let mut m = BTreeMap::new();
                for e in v { m.insert(OrdTerm(e), Term::Nil); }
                Ok(Term::Map(Rc::new(m)))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("to_list", 1) => match &args[0] {
            Term::Map(m) => Ok(Term::list(m.keys().map(|k| k.0.clone()).collect())),
            _ => Err(vm.make_error("badarg")),
        },
        ("is_element", 2) => match &args[1] {
            Term::Map(m) => Ok(b_atom(vm, m.contains_key(&OrdTerm(args[0].clone())))),
            _ => Err(vm.make_error("badarg")),
        },
        ("add_element", 2) => match &args[1] {
            Term::Map(m) => {
                let mut nm = (**m).clone();
                nm.insert(OrdTerm(args[0].clone()), Term::Nil);
                Ok(Term::Map(Rc::new(nm)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("union", 2) => match (&args[0], &args[1]) {
            (Term::Map(a), Term::Map(b)) => {
                let mut nm = (**a).clone();
                for (k, v) in b.iter() { nm.insert(k.clone(), v.clone()); }
                Ok(Term::Map(Rc::new(nm)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("intersection", 2) => match (&args[0], &args[1]) {
            (Term::Map(a), Term::Map(b)) => {
                let mut nm = BTreeMap::new();
                for (k, v) in a.iter() {
                    if b.contains_key(k) { nm.insert(k.clone(), v.clone()); }
                }
                Ok(Term::Map(Rc::new(nm)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("subtract", 2) => match (&args[0], &args[1]) {
            (Term::Map(a), Term::Map(b)) => {
                let mut nm = BTreeMap::new();
                for (k, v) in a.iter() {
                    if !b.contains_key(k) { nm.insert(k.clone(), v.clone()); }
                }
                Ok(Term::Map(Rc::new(nm)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_binary(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("encode_unsigned", 1) => match args[0].as_bigint() {
            Some(bi) if !bi.neg => Ok(Term::Bin(BinVal::from_bytes(bi.to_be_unsigned_bytes()))),
            _ => Err(vm.make_error("badarg")),
        },
        ("copy", 2) => match (&args[0], &args[1]) {
            (Term::Bin(b), Term::Int(n)) if b.bit_len % 8 == 0 && *n >= 0 => {
                let src = b.to_bytes_aligned();
                let mut out = Vec::with_capacity(src.len() * (*n as usize));
                for _ in 0..(*n as usize) { out.extend_from_slice(&src); }
                Ok(Term::Bin(BinVal::from_bytes(out)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_unicode(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("characters_to_list", 1) => match term_to_utf8_string(&args[0]) {
            Ok(s) => Ok(Term::string(&s)),
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("characters_to_binary", 1) => match term_to_utf8_string(&args[0]) {
            Ok(s) => Ok(Term::Bin(BinVal::from_bytes(s.into_bytes()))),
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("characters_to_binary", 3) => match term_to_utf8_string(&args[0]) {
            Ok(s) => {
                let bytes = match &args[2] {
                    Term::Atom(a) if vm.atoms.get(*a) == "utf8" => s.into_bytes(),
                    Term::Tuple(t) if t.len() == 2 => {
                        let enc = match &t[0] { Term::Atom(a) => vm.atoms.get(*a), _ => "utf8" };
                        let little = matches!(&t[1], Term::Atom(a) if vm.atoms.get(*a) == "little");
                        let mut out = Vec::new();
                        match enc {
                            "utf16" => {
                                for u in s.encode_utf16() {
                                    out.extend_from_slice(&if little { u.to_le_bytes() } else { u.to_be_bytes() });
                                }
                            }
                            "utf32" => {
                                for ch in s.chars() {
                                    let cp = ch as u32;
                                    out.extend_from_slice(&if little { cp.to_le_bytes() } else { cp.to_be_bytes() });
                                }
                            }
                            _ => out.extend_from_slice(s.as_bytes()),
                        }
                        out
                    }
                    _ => s.into_bytes(),
                };
                Ok(Term::Bin(BinVal::from_bytes(bytes)))
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn term_to_utf8_string(t: &Term) -> Result<String, ()> {
    let mut s = String::new();
    fn walk(t: &Term, out: &mut String) -> Result<(), ()> {
        match t {
            Term::Nil => Ok(()),
            Term::Int(n) => {
                let ch = char::from_u32(*n as u32).ok_or(())?;
                out.push(ch);
                Ok(())
            }
            Term::Bin(b) => {
                if b.bit_len % 8 != 0 { return Err(()); }
                let st = String::from_utf8(b.to_bytes_aligned()).map_err(|_| ())?;
                out.push_str(&st);
                Ok(())
            }
            Term::Cons(p) => { walk(&p.0, out)?; walk(&p.1, out) }
            _ => Err(()),
        }
    }
    walk(t, &mut s)?;
    Ok(s)
}

fn bif_string(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("split", 2) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1])) {
            (Ok(s), Ok(pat)) => {
                let parts: Vec<Term> = s.splitn(2, &pat).map(Term::string).collect();
                Ok(Term::list(parts))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("split", 3) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1]), &args[2]) {
            (Ok(s), Ok(pat), Term::Atom(a)) if vm.atoms.get(*a) == "all" => {
                let parts: Vec<Term> = s.split(&pat).map(Term::string).collect();
                Ok(Term::list(parts))
            }
            (Ok(s), Ok(pat), _) => {
                let parts: Vec<Term> = s.splitn(2, &pat).map(Term::string).collect();
                Ok(Term::list(parts))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("replace", 3) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1]), term_to_utf8_string(&args[2])) {
            (Ok(s), Ok(pat), Ok(rep)) => Ok(Term::string(&s.replacen(&pat, &rep, 1))),
            _ => Err(vm.make_error("badarg")),
        },
        ("replace", 4) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1]), term_to_utf8_string(&args[2])) {
            (Ok(s), Ok(pat), Ok(rep)) => Ok(Term::string(&s.replace(&pat, &rep))),
            _ => Err(vm.make_error("badarg")),
        },
        ("find", 2) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1])) {
            (Ok(s), Ok(pat)) => match s.find(&pat) {
                Some(idx) => Ok(Term::string(&s[idx..])),
                None => Ok(Term::Atom(vm.intern("nomatch"))),
            },
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_proplists(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("get_value", 2) | ("get_value", 3) => {
            let def = if args.len() == 3 { args[2].clone() } else { Term::Atom(vm.intern("undefined")) };
            match args[1].to_vec() {
                Some(list) => {
                    for item in list {
                        if let Term::Tuple(t) = &item {
                            if t.len() == 2 && term_eq_exact(&t[0], &args[0]) {
                                return Some(Ok(t[1].clone()));
                            }
                        } else if term_eq_exact(&item, &args[0]) {
                            return Some(Ok(b_atom(vm, true)));
                        }
                    }
                    Ok(def)
                }
                None => Err(vm.make_error("badarg")),
            }
        }
        _ => return None,
    })
}

fn bif_filename(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("dirname", 1) => match term_to_utf8_string(&args[0]) {
            Ok(s) => {
                let p = Path::new(&s).parent().map(|d| d.to_string_lossy().to_string()).unwrap_or_default();
                let res = if p.is_empty() { ".".to_string() } else { p };
                Ok(Term::string(&res))
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("basename", 1) => match term_to_utf8_string(&args[0]) {
            Ok(s) => {
                let b = Path::new(&s).file_name().map(|x| x.to_string_lossy().to_string()).unwrap_or_default();
                Ok(Term::string(&b))
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("join", 2) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1])) {
            (Ok(a), Ok(b)) => {
                let joined = if a == "." { b } else { Path::new(&a).join(&b).to_string_lossy().to_string() };
                Ok(Term::string(&joined))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("join", 1) => match args[0].to_vec() {
            Some(parts) => {
                let mut pb = PathBuf::new();
                for p in parts {
                    match term_to_utf8_string(&p) {
                        Ok(s) => pb.push(s),
                        Err(()) => return Some(Err(vm.make_error("badarg"))),
                    }
                }
                Ok(Term::string(&pb.to_string_lossy()))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("absname", 1) => match term_to_utf8_string(&args[0]) {
            Ok(s) => {
                let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
                Ok(Term::string(&cwd.join(s).to_string_lossy()))
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_file(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("read_file", 1) => match term_to_utf8_string(&args[0]) {
            Ok(path) => match fs::read(&path) {
                Ok(bytes) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Bin(BinVal::from_bytes(bytes))])),
                Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enoent"))])),
            },
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("write_file", 2) => match term_to_utf8_string(&args[0]) {
            Ok(path) => {
                let mut buf = Vec::new();
                match collect_iolist(&args[1], &mut buf) {
                    Ok(()) => match fs::write(&path, &buf) {
                        Ok(()) => Ok(Term::Atom(vm.intern("ok"))),
                        Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("eacces"))])),
                    },
                    Err(()) => Err(vm.make_error("badarg")),
                }
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_filelib(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("is_regular", 1) => match term_to_utf8_string(&args[0]) {
            Ok(p) => Ok(b_atom(vm, Path::new(&p).is_file())),
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("ensure_dir", 1) => match term_to_utf8_string(&args[0]) {
            Ok(p) => {
                if let Some(parent) = Path::new(&p).parent() {
                    if !parent.as_os_str().is_empty() {
                        let _ = fs::create_dir_all(parent);
                    }
                }
                Ok(Term::Atom(vm.intern("ok")))
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_io(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("format", 1) => {
            if let Ok(s) = term_to_utf8_string(&args[0]) { print!("{}", s); }
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("format", 2) => {
            if let (Ok(fmt), Some(fargs)) = (term_to_utf8_string(&args[0]), args[1].to_vec()) {
                print!("{}", format_io(&fmt, &fargs, &vm.atoms));
            }
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("format", 3) => {
            let is_err = matches!(&args[0], Term::Atom(a) if vm.atoms.get(*a) == "standard_error");
            if let (Ok(fmt), Some(fargs)) = (term_to_utf8_string(&args[1]), args[2].to_vec()) {
                let s = format_io(&fmt, &fargs, &vm.atoms);
                if is_err { eprint!("{}", s); } else { print!("{}", s); }
            }
            Ok(Term::Atom(vm.intern("ok")))
        }
        _ => return None,
    })
}

fn bif_io_lib(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("format", 2) => match (term_to_utf8_string(&args[0]), args[1].to_vec()) {
            (Ok(fmt), Some(fargs)) => Ok(Term::string(&format_io(&fmt, &fargs, &vm.atoms))),
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_math(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("pow", 2) => match (args[0].as_f64(), args[1].as_f64()) {
            (Some(a), Some(b)) => Ok(Term::Float(a.powf(b))),
            _ => Err(vm.make_error("badarg")),
        },
        ("sqrt", 1) => match args[0].as_f64() {
            Some(a) if a >= 0.0 => Ok(Term::Float(a.sqrt())),
            _ => Err(vm.make_error("badarith")),
        },
        _ => return None,
    })
}

fn bif_code(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("ensure_loaded", 1) => match &args[0] {
            Term::Atom(m) => {
                if vm.ensure_module(*m).is_some() {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("module")), Term::Atom(*m)]))
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("nofile"))]))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("load_binary", 3) => match (&args[0], &args[2]) {
            (Term::Atom(m), Term::Bin(b)) if b.bit_len % 8 == 0 => {
                match vm.load_module_bytes(&b.to_bytes_aligned()) {
                    Ok(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("module")), Term::Atom(*m)])),
                    Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badfile"))])),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("add_patha", 1) => match term_to_utf8_string(&args[0]) {
            Ok(p) => { vm.code_paths.insert(0, PathBuf::from(p)); Ok(b_atom(vm, true)) }
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("lib_dir", 1) => match &args[0] {
            Term::Atom(app) => {
                let app_name = vm.atoms.get(*app).to_string();
                let root = Path::new("/usr/local/lib/erlang/lib");
                if let Ok(rd) = fs::read_dir(root) {
                    let prefix = format!("{}-", app_name);
                    for entry in rd.flatten() {
                        let name = entry.file_name().to_string_lossy().to_string();
                        if name.starts_with(&prefix) {
                            return Some(Ok(Term::string(&entry.path().to_string_lossy())));
                        }
                    }
                }
                Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("bad_name"))]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_ets(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("new", 2) => match (&args[0], args[1].to_vec()) {
            (Term::Atom(name), Some(opts)) => {
                let mut named = false;
                let mut keypos = 1usize;
                let mut is_bag = false;
                for o in opts {
                    match o {
                        Term::Atom(a) if vm.atoms.get(a) == "named_table" => named = true,
                        Term::Atom(a) if vm.atoms.get(a) == "bag" || vm.atoms.get(a) == "duplicate_bag" => is_bag = true,
                        Term::Tuple(t) if t.len() == 2 => {
                            if let (Term::Atom(k), Term::Int(p)) = (&t[0], &t[1]) {
                                if vm.atoms.get(*k) == "keypos" { keypos = *p as usize; }
                            }
                        }
                        _ => {}
                    }
                }
                let id = vm.next_ets;
                vm.next_ets += 1;
                vm.ets_tables.insert(id, EtsTable { id, name: *name, keypos, is_bag, rows: Vec::new() });
                if named {
                    vm.ets_by_name.insert(*name, id);
                    Ok(Term::Atom(*name))
                } else {
                    Ok(Term::Ref(id))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("insert", 2) => {
            let tid = resolve_ets_id(vm, &args[0]);
            if let Some(id) = tid {
                let items = match &args[1] {
                    Term::Tuple(_) => vec![args[1].clone()],
                    _ => args[1].to_vec().unwrap_or_default(),
                };
                if let Some(tab) = vm.ets_tables.get_mut(&id) {
                    let kp = tab.keypos - 1;
                    for row in items {
                        if !tab.is_bag {
                            if let Term::Tuple(rt) = &row {
                                if rt.len() > kp {
                                    let k = &rt[kp];
                                    tab.rows.retain(|r| !matches!(r, Term::Tuple(t) if t.len() > kp && term_eq_exact(&t[kp], k)));
                                }
                            }
                        }
                        tab.rows.push(row);
                    }
                    Ok(b_atom(vm, true))
                } else { Err(vm.make_error("badarg")) }
            } else { Err(vm.make_error("badarg")) }
        }
        ("lookup", 2) => {
            let tid = resolve_ets_id(vm, &args[0]);
            if let Some(id) = tid {
                if let Some(tab) = vm.ets_tables.get(&id) {
                    let kp = tab.keypos - 1;
                    let matches: Vec<Term> = tab.rows.iter()
                        .filter(|r| matches!(r, Term::Tuple(t) if t.len() > kp && term_eq_exact(&t[kp], &args[1])))
                        .cloned().collect();
                    Ok(Term::list(matches))
                } else { Err(vm.make_error("badarg")) }
            } else { Err(vm.make_error("badarg")) }
        }
        ("delete", 1) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                if let Some(tab) = vm.ets_tables.remove(&id) {
                    vm.ets_by_name.remove(&tab.name);
                }
                Ok(b_atom(vm, true))
            } else { Err(vm.make_error("badarg")) }
        }
        ("delete", 2) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                if let Some(tab) = vm.ets_tables.get_mut(&id) {
                    let kp = tab.keypos - 1;
                    tab.rows.retain(|r| !matches!(r, Term::Tuple(t) if t.len() > kp && term_eq_exact(&t[kp], &args[1])));
                    Ok(b_atom(vm, true))
                } else { Err(vm.make_error("badarg")) }
            } else { Err(vm.make_error("badarg")) }
        }
        ("tab2list", 1) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                if let Some(tab) = vm.ets_tables.get(&id) {
                    Ok(Term::list(tab.rows.clone()))
                } else { Err(vm.make_error("badarg")) }
            } else { Err(vm.make_error("badarg")) }
        }
        _ => return None,
    })
}

fn resolve_ets_id(vm: &Vm, t: &Term) -> Option<u64> {
    match t {
        Term::Ref(id) => Some(*id),
        Term::Atom(name) => vm.ets_by_name.get(name).copied(),
        _ => None,
    }
}

fn bif_os(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("getenv", 1) => match term_to_utf8_string(&args[0]) {
            Ok(k) => match std::env::var(&k) {
                Ok(v) => Ok(Term::string(&v)),
                Err(_) => Ok(b_atom(vm, false)),
            },
            Err(()) => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_timer(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("sleep", 1) => match &args[0] {
            Term::Int(ms) if *ms >= 0 => {
                std::thread::sleep(std::time::Duration::from_millis(*ms as u64));
                Ok(Term::Atom(vm.intern("ok")))
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

// ============================================================================
// 4. Erlang External Term Format (ETF) Encoder & Decoder (OTP 29 Deterministic)
// ============================================================================

pub fn encode_etf(term: &Term, atoms: &AtomTable) -> Vec<u8> {
    let mut out = vec![131u8];
    encode_etf_inner(term, atoms, &mut out);
    out
}

fn encode_etf_inner(term: &Term, atoms: &AtomTable, out: &mut Vec<u8>) {
    match term {
        Term::Int(n) => {
            if *n >= 0 && *n <= 255 {
                out.push(97); // SMALL_INTEGER_EXT
                out.push(*n as u8);
            } else if *n >= i32::MIN as i128 && *n <= i32::MAX as i128 {
                out.push(98); // INTEGER_EXT
                out.extend_from_slice(&(*n as i32).to_be_bytes());
            } else {
                encode_etf_bigint(&BigInt::from_i128(*n), out);
            }
        }
        Term::BigInt(bi) => encode_etf_bigint(bi, out),
        Term::Float(f) => {
            out.push(70); // NEW_FLOAT_EXT
            out.extend_from_slice(&f.to_be_bytes());
        }
        Term::Atom(a) => {
            let s = atoms.get(*a).as_bytes();
            if s.len() <= 255 {
                out.push(119); // SMALL_ATOM_UTF8_EXT
                out.push(s.len() as u8);
            } else {
                out.push(118); // ATOM_UTF8_EXT
                out.extend_from_slice(&(s.len() as u16).to_be_bytes());
            }
            out.extend_from_slice(s);
        }
        Term::Nil => out.push(106), // NIL_EXT
        Term::Cons(_) => {
            // Check if proper byte-string of length 1..=65535 -> STRING_EXT (107)
            let mut bytes = Vec::new();
            let mut is_str = true;
            let mut cur = term;
            while let Term::Cons(p) = cur {
                if let Term::Int(c) = p.0 {
                    if (0..=255).contains(&c) && bytes.len() < 65535 {
                        bytes.push(c as u8);
                        cur = &p.1;
                        continue;
                    }
                }
                is_str = false;
                break;
            }
            if is_str && matches!(cur, Term::Nil) && !bytes.is_empty() {
                out.push(107); // STRING_EXT
                out.extend_from_slice(&(bytes.len() as u16).to_be_bytes());
                out.extend_from_slice(&bytes);
                return;
            }
            // Proper or improper list -> LIST_EXT (108)
            let mut elems = Vec::new();
            let mut cur2 = term;
            while let Term::Cons(p) = cur2 {
                elems.push(&p.0);
                cur2 = &p.1;
            }
            out.push(108);
            out.extend_from_slice(&(elems.len() as u32).to_be_bytes());
            for e in elems { encode_etf_inner(e, atoms, out); }
            encode_etf_inner(cur2, atoms, out);
        }
        Term::Tuple(v) => {
            if v.len() <= 255 {
                out.push(104); // SMALL_TUPLE_EXT
                out.push(v.len() as u8);
            } else {
                out.push(105); // LARGE_TUPLE_EXT
                out.extend_from_slice(&(v.len() as u32).to_be_bytes());
            }
            for e in v.iter() { encode_etf_inner(e, atoms, out); }
        }
        Term::Bin(b) => {
            let raw = b.to_bytes_aligned();
            if b.bit_len % 8 == 0 {
                out.push(109); // BINARY_EXT
                out.extend_from_slice(&(raw.len() as u32).to_be_bytes());
                out.extend_from_slice(&raw);
            } else {
                out.push(77); // BIT_BINARY_EXT
                out.extend_from_slice(&(raw.len() as u32).to_be_bytes());
                out.push((b.bit_len % 8) as u8);
                out.extend_from_slice(&raw);
            }
        }
        Term::Map(m) => {
            out.push(116); // MAP_EXT (BTreeMap keys already sorted in deterministic canonical order!)
            out.extend_from_slice(&(m.len() as u32).to_be_bytes());
            for (k, v) in m.iter() {
                encode_etf_inner(&k.0, atoms, out);
                encode_etf_inner(v, atoms, out);
            }
        }
        _ => out.push(106),
    }
}

fn encode_etf_bigint(bi: &BigInt, out: &mut Vec<u8>) {
    let le = bi.to_le_bytes();
    let sign = if bi.neg { 1u8 } else { 0u8 };
    if le.len() <= 255 {
        out.push(110); // SMALL_BIG_EXT
        out.push(le.len() as u8);
    } else {
        out.push(111); // LARGE_BIG_EXT
        out.extend_from_slice(&(le.len() as u32).to_be_bytes());
    }
    out.push(sign);
    out.extend_from_slice(&le);
}

pub fn decode_etf(data: &[u8], atoms: &mut AtomTable) -> Result<Term, String> {
    if data.is_empty() || data[0] != 131 {
        return Err("invalid ETF magic byte".into());
    }
    let mut pos = 1usize;
    decode_etf_inner(data, &mut pos, atoms)
}

fn decode_etf_inner(d: &[u8], p: &mut usize, atoms: &mut AtomTable) -> Result<Term, String> {
    if *p >= d.len() { return Err("ETF EOF".into()); }
    let tag = d[*p];
    *p += 1;
    match tag {
        97 => { let v = d[*p] as i128; *p += 1; Ok(Term::Int(v)) }
        98 => {
            let v = i32::from_be_bytes([d[*p], d[*p+1], d[*p+2], d[*p+3]]) as i128;
            *p += 4;
            Ok(Term::Int(v))
        }
        70 => {
            let f = f64::from_be_bytes([d[*p], d[*p+1], d[*p+2], d[*p+3], d[*p+4], d[*p+5], d[*p+6], d[*p+7]]);
            *p += 8;
            Ok(Term::Float(f))
        }
        100 | 118 => {
            let len = u16::from_be_bytes([d[*p], d[*p+1]]) as usize;
            *p += 2;
            let s = std::str::from_utf8(&d[*p..*p+len]).map_err(|_| "bad atom utf8")?;
            *p += len;
            Ok(Term::Atom(atoms.intern(s)))
        }
        115 | 119 => {
            let len = d[*p] as usize;
            *p += 1;
            let s = std::str::from_utf8(&d[*p..*p+len]).map_err(|_| "bad small atom utf8")?;
            *p += len;
            Ok(Term::Atom(atoms.intern(s)))
        }
        106 => Ok(Term::Nil),
        107 => {
            let len = u16::from_be_bytes([d[*p], d[*p+1]]) as usize;
            *p += 2;
            let slice = &d[*p..*p+len];
            *p += len;
            Ok(Term::list(slice.iter().map(|&b| Term::Int(b as i128)).collect()))
        }
        108 => {
            let len = u32::from_be_bytes([d[*p], d[*p+1], d[*p+2], d[*p+3]]) as usize;
            *p += 4;
            let mut elems = Vec::with_capacity(len);
            for _ in 0..len { elems.push(decode_etf_inner(d, p, atoms)?); }
            let mut tail = decode_etf_inner(d, p, atoms)?;
            for e in elems.into_iter().rev() { tail = Term::cons(e, tail); }
            Ok(tail)
        }
        104 => {
            let ar = d[*p] as usize;
            *p += 1;
            let mut elems = Vec::with_capacity(ar);
            for _ in 0..ar { elems.push(decode_etf_inner(d, p, atoms)?); }
            Ok(Term::tuple(elems))
        }
        105 => {
            let ar = u32::from_be_bytes([d[*p], d[*p+1], d[*p+2], d[*p+3]]) as usize;
            *p += 4;
            let mut elems = Vec::with_capacity(ar);
            for _ in 0..ar { elems.push(decode_etf_inner(d, p, atoms)?); }
            Ok(Term::tuple(elems))
        }
        109 => {
            let len = u32::from_be_bytes([d[*p], d[*p+1], d[*p+2], d[*p+3]]) as usize;
            *p += 4;
            let slice = d[*p..*p+len].to_vec();
            *p += len;
            Ok(Term::Bin(BinVal::from_bytes(slice)))
        }
        77 => {
            let len = u32::from_be_bytes([d[*p], d[*p+1], d[*p+2], d[*p+3]]) as usize;
            *p += 4;
            let bits = d[*p] as usize;
            *p += 1;
            let slice = d[*p..*p+len].to_vec();
            *p += len;
            let bit_len = if len == 0 { 0 } else { (len - 1) * 8 + bits };
            Ok(Term::Bin(BinVal { bytes: Rc::new(slice), bit_offset: 0, bit_len }))
        }
        110 => {
            let n = d[*p] as usize;
            *p += 1;
            let neg = d[*p] != 0;
            *p += 1;
            let bi = BigInt::from_le_unsigned(neg, &d[*p..*p+n]);
            *p += n;
            Ok(Term::from_bigint(bi))
        }
        111 => {
            let n = u32::from_be_bytes([d[*p], d[*p+1], d[*p+2], d[*p+3]]) as usize;
            *p += 4;
            let neg = d[*p] != 0;
            *p += 1;
            let bi = BigInt::from_le_unsigned(neg, &d[*p..*p+n]);
            *p += n;
            Ok(Term::from_bigint(bi))
        }
        116 => {
            let n = u32::from_be_bytes([d[*p], d[*p+1], d[*p+2], d[*p+3]]) as usize;
            *p += 4;
            let mut m = BTreeMap::new();
            sync_atom_names_tl(atoms);
            for _ in 0..n {
                let k = decode_etf_inner(d, p, atoms)?;
                let v = decode_etf_inner(d, p, atoms)?;
                sync_atom_names_tl(atoms);
                m.insert(OrdTerm(k), v);
            }
            Ok(Term::Map(Rc::new(m)))
        }
        _ => Err(format!("unsupported ETF tag {}", tag)),
    }
}

// ============================================================================
// 5. Pure Rust RFC 1321 MD5
// ============================================================================

pub fn md5_bytes(input: &[u8]) -> [u8; 16] {
    const S: [u32; 64] = [
        7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,
        5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,
        4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,
        6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21,
    ];
    const K: [u32; 64] = [
        0xd76aa478,0xe8c7b756,0x242070db,0xc1bdceee,0xf57c0faf,0x4787c62a,0xa8304613,0xfd469501,
        0x698098d8,0x8b44f7af,0xffff5bb1,0x895cd7be,0x6b901122,0xfd987193,0xa679438e,0x49b40821,
        0xf61e2562,0xc040b340,0x265e5a51,0xe9b6c7aa,0xd62f105d,0x02441453,0xd8a1e681,0xe7d3fbc8,
        0x21e1cde6,0xc33707d6,0xf4d50d87,0x455a14ed,0xa9e3e905,0xfcefa3f8,0x676f02d9,0x8d2a4c8a,
        0xfffa3942,0x8771f681,0x6d9d6122,0xfde5380c,0xa4beea44,0x4bdecfa9,0xf6bb4b60,0xbebfbc70,
        0x289b7ec6,0xeaa127fa,0xd4ef3085,0x04881d05,0xd9d4d039,0xe6db99e5,0x1fa27cf8,0xc4ac5665,
        0xf4292244,0x432aff97,0xab9423a7,0xfc93a039,0x655b59c3,0x8f0ccc92,0xffeff47d,0x85845dd1,
        0x6fa87e4f,0xfe2ce6e0,0xa3014314,0x4e0811a1,0xf7537e82,0xbd3af235,0x2ad7d2bb,0xeb86d391,
    ];
    let mut msg = input.to_vec();
    let bit_len = (input.len() as u64).wrapping_mul(8);
    msg.push(0x80);
    while msg.len() % 64 != 56 { msg.push(0); }
    msg.extend_from_slice(&bit_len.to_le_bytes());

    let (mut a0, mut b0, mut c0, mut d0): (u32, u32, u32, u32) = (0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476);
    for chunk in msg.chunks_exact(64) {
        let mut m = [0u32; 16];
        for i in 0..16 {
            m[i] = u32::from_le_bytes([chunk[4*i], chunk[4*i+1], chunk[4*i+2], chunk[4*i+3]]);
        }
        let (mut a, mut b, mut c, mut d) = (a0, b0, c0, d0);
        for i in 0..64 {
            let (f, g) = match i {
                0..=15 => ((b & c) | ((!b) & d), i),
                16..=31 => ((d & b) | ((!d) & c), (5 * i + 1) % 16),
                32..=47 => (b ^ c ^ d, (3 * i + 5) % 16),
                _ => (c ^ (b | (!d)), (7 * i) % 16),
            };
            let f = f.wrapping_add(a).wrapping_add(K[i]).wrapping_add(m[g]);
            a = d;
            d = c;
            c = b;
            b = b.wrapping_add(f.rotate_left(S[i]));
        }
        a0 = a0.wrapping_add(a);
        b0 = b0.wrapping_add(b);
        c0 = c0.wrapping_add(c);
        d0 = d0.wrapping_add(d);
    }
    let mut out = [0u8; 16];
    out[0..4].copy_from_slice(&a0.to_le_bytes());
    out[4..8].copy_from_slice(&b0.to_le_bytes());
    out[8..12].copy_from_slice(&c0.to_le_bytes());
    out[12..16].copy_from_slice(&d0.to_le_bytes());
    out
}

// Minimal stub for legacy OTP 27 compressed LitT (OTP 28/29 uses uncompressed LitT)
pub fn zlib_decompress(_data: &[u8]) -> Result<Vec<u8>, String> {
    Err("compressed LitT (OTP <=27) not supported; use OTP 28/29 uncompressed LitT".into())
}

// ============================================================================
// 6. Erlang Term Formatter & io:format
// ============================================================================

pub fn format_term(t: &Term, atoms: &AtomTable) -> String {
    match t {
        Term::Int(n) => n.to_string(),
        Term::BigInt(b) => b.to_radix_string(10),
        Term::Float(f) => format!("{:?}", f),
        Term::Atom(a) => {
            let s = atoms.get(*a);
            if s.chars().next().map(|c| c.is_ascii_lowercase()).unwrap_or(false)
                && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '@')
            {
                s.to_string()
            } else {
                format!("'{}'", s)
            }
        }
        Term::Nil => "[]".into(),
        Term::Cons(_) => {
            if let Some(s) = t.to_string_lossy() {
                if !s.is_empty() && s.chars().all(|c| (32..=126).contains(&(c as u32))) {
                    return format!("\"{}\"", s);
                }
            }
            let mut out = String::from("[");
            let mut cur = t;
            let mut first = true;
            while let Term::Cons(p) = cur {
                if !first { out.push(','); }
                first = false;
                out.push_str(&format_term(&p.0, atoms));
                cur = &p.1;
            }
            if !matches!(cur, Term::Nil) {
                out.push('|');
                out.push_str(&format_term(cur, atoms));
            }
            out.push(']');
            out
        }
        Term::Tuple(v) => {
            let inner: Vec<String> = v.iter().map(|e| format_term(e, atoms)).collect();
            format!("{{{}}}", inner.join(","))
        }
        Term::Bin(b) => {
            let bytes = b.to_bytes_aligned();
            let parts: Vec<String> = bytes.iter().map(|x| x.to_string()).collect();
            format!("<<{}>>", parts.join(","))
        }
        Term::Map(m) => {
            let parts: Vec<String> = m.iter()
                .map(|(k, v)| format!("{} => {}", format_term(&k.0, atoms), format_term(v, atoms)))
                .collect();
            format!("#{{{}}}", parts.join(","))
        }
        Term::NativeRec(r) => {
            let parts: Vec<String> = r.fields.iter()
                .map(|(k, v)| format!("{} = {}", atoms.get(*k), format_term(v, atoms)))
                .collect();
            format!("#{}:{}{{{}}}", atoms.get(r.module), atoms.get(r.name), parts.join(","))
        }
        Term::Pid(p) => format!("<0.{}.0>", p),
        Term::Ref(r) => format!("#Ref<0.0.0.{}>", r),
        Term::Fun(_) => "#Fun<kylix>".into(),
        _ => "#Internal".into(),
    }
}

fn format_io(fmt: &str, args: &[Term], atoms: &AtomTable) -> String {
    let mut out = String::new();
    let chars: Vec<char> = fmt.chars().collect();
    let mut i = 0;
    let mut ai = 0;
    while i < chars.len() {
        if chars[i] == '~' && i + 1 < chars.len() {
            i += 1;
            // Skip optional width/precision/modifiers (-0-9.)
            while i < chars.len() && (chars[i].is_ascii_digit() || chars[i] == '-' || chars[i] == '.') {
                i += 1;
            }
            if i < chars.len() {
                match chars[i] {
                    'n' => out.push('\n'),
                    '~' => out.push('~'),
                    'p' | 'w' | 'P' | 'W' => {
                        if ai < args.len() { out.push_str(&format_term(&args[ai], atoms)); ai += 1; }
                    }
                    's' => {
                        if ai < args.len() {
                            match term_to_utf8_string(&args[ai]) {
                                Ok(s) => out.push_str(&s),
                                Err(()) => out.push_str(&format_term(&args[ai], atoms)),
                            }
                            ai += 1;
                        }
                    }
                    other => { out.push('~'); out.push(other); }
                }
                i += 1;
            }
        } else {
            out.push(chars[i]);
            i += 1;
        }
    }
    out
}
