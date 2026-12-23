// ============================================================================
// Kylix VM - File 2 of 2: BIFs, ETF Codec, MD5, I/O, ETS & Runtime Modules
// Pure Rust std, zero external crates, Erlang/OTP 29 compatible.
// ============================================================================

use crate::*;
use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, Shutdown, SocketAddr, TcpListener, TcpStream, ToSocketAddrs};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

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
    if vm.dist.is_some() && m == "net_adm" && f == "ping" {
        return bif_net_adm(vm, &f, args);
    }
    // Use the original pure Erlang implementations when supplied. The bootstrap
    // VM still works without any installed libraries.
    if vm.otp_libs && (matches!(m.as_str(),
            "queue" | "orddict" | "gb_trees" | "proplists" | "base64" | "calendar" | "uri_string"
            | "json" | "io_lib" | "rand" | "sets" | "filename" | "filelib" | "httpd_util"
            | "sys" | "qlc" | "proc_lib" | "timer" | "gen_server" | "supervisor"
            | "mnesia" | "gen_tcp" | "error_logger" | "net_adm" | "inet_parse" | "inet")
        || (m == "string" && f != "list_to_float")
        || (m == "file" && f != "native_name_encoding")
        || (m == "binary" && f == "replace")
        || (m == "lists" && !matches!((f.as_str(), args.len()),
            ("member", 2) | ("reverse", 2) | ("keymember", 3) | ("keysearch", 3) | ("keyfind", 3)))
        || (m == "maps" && !matches!((f.as_str(), args.len()),
            ("find", 2) | ("from_list", 1) | ("from_keys", 2) | ("get", 2) | ("is_key", 2)
            | ("keys", 1) | ("merge", 2) | ("put", 3) | ("remove", 2) | ("take", 2)
            | ("to_list", 1) | ("update", 3) | ("values", 1))))
        && vm.ensure_module(mod_atom).is_some() {
        return None;
    }
    match m.as_str() {
        "prim_tty" => bif_prim_tty(vm, &f, args),
        "prim_buffer" => bif_prim_buffer(vm, &f, args),
        "prim_inet" => bif_prim_inet(vm, &f, args),
        "prim_file" => bif_prim_file(vm, &f, args),
        "prim_socket" => match (f.as_str(), args.len()) {
            ("enc_sockaddr", 1) => {
                let sa = Term::tuple(vec![Term::Atom(vm.intern("sockaddr")), args[0].clone()]);
                Some(Err(vm.make_error_tuple("invalid", sa)))
            }
            _ => None,
        },
        "socket_registry" => match (f.as_str(), args.len()) {
            ("which_sockets", 1) => Some(Ok(Term::Nil)),
            _ => None,
        },
        "erl_debugger" => match (f.as_str(), args.len()) {
            ("supported", 0) => Some(Ok(b_atom(vm, false))),
            _ => None,
        },
        "net_kernel" if f == "dflag_unicode_io" && args.len() == 1 => match &args[0] {
            Term::Pid(_) => Some(Ok(b_atom(vm, true))),
            _ => Some(Err(vm.make_error("badarg"))),
        },
        "erl_prim_loader" => bif_erl_prim_loader(vm, &f, args),
        "seq_trace" => bif_seq_trace(vm, &f, args),
        "zstd" => bif_zstd(vm, &f, args),
        "zlib" => bif_zlib(vm, &f, args),
        "erlang" => bif_erlang(vm, proc_idx, &f, args),
        "erts_internal" => match (f.as_str(), args.len()) {
            ("cmp_term", 2) => Some(Ok(Term::Int(term_cmp(&args[0], &args[1], true) as i128))),
            ("map_next", 3) => Some(map_next(vm, &args[0], &args[1], &args[2])),
            ("list_to_integer", 2) => match args[1] {
                Term::Int(base) if (2..=36).contains(&base) =>
                    Some(Ok(number_prefix(vm, &args[0], Some(base as u32)))),
                _ => Some(Err(vm.make_error("badarg"))),
            },
            ("dynamic_node_name", 0) => Some(Ok(b_atom(vm, false))),
            ("dynamic_node_name", 1) => match is_true(&vm.atoms, &args[0]) {
                Some(_) => Some(Ok(b_atom(vm, false))),
                None => Some(Err(vm.make_error("badarg"))),
            },
            ("new_connection", 1) | ("dflag_unicode_io", 1) => Some(Err(vm.make_error("badarg"))),
            ("abort_pending_connection", 2) | ("is_system_process", 1) | ("scheduler_wall_time", 1) => Some(Ok(b_atom(vm, false))),
            ("get_dflags", 0) => Some(Ok(Term::tuple(vec![
                Term::Atom(vm.intern("erts_dflags")),
                Term::Int(468283523004),
                Term::Int(17230663572),
                Term::Int(468283523004),
                Term::Int(8396866),
                Term::Int(8192),
            ]))),
            ("beamfile_module_md5", 1) => match &args[0] {
                Term::Bin(b) if b.bit_len % 8 == 0 =>
                    Some(Ok(Term::Bin(BinVal::from_bytes(md5_bytes(&b.to_bytes_aligned()).to_vec())))),
                _ => Some(Err(vm.make_error("badarg"))),
            },
            ("beamfile_chunk", 2) => match &args[0] {
                Term::Bin(_) => Some(Ok(Term::Atom(vm.intern("undefined")))),
                _ => Some(Err(vm.make_error("badarg"))),
            },
            _ => None,
        },
        "lists" => bif_lists(vm, proc_idx, &f, args),
        "maps" => bif_maps(vm, proc_idx, &f, args),
        "sets" => bif_sets(vm, proc_idx, &f, args),
        "binary" => bif_binary(vm, &f, args),
        "unicode" => bif_unicode(vm, &f, args),
        "string" => bif_string(vm, &f, args),
        "proplists" => bif_proplists(vm, &f, args),
        "filename" => bif_filename(vm, &f, args),
        "file" => bif_file(vm, &f, args),
        "filelib" => bif_filelib(vm, proc_idx, &f, args),
        "io" => bif_io(vm, &f, args),
        "io_lib" => bif_io_lib(vm, &f, args),
        "math" => bif_math(vm, &f, args),
        "code" => bif_code(vm, &f, args),
        "ets" => bif_ets(vm, proc_idx, &f, args),
        "os" => bif_os(vm, &f, args),
        "timer" => bif_timer(vm, proc_idx, &f, args),
        "application" => bif_application(vm, proc_idx, &f, args),
        "gen_server" => bif_gen_server(vm, proc_idx, &f, args),
        "supervisor" => bif_supervisor(vm, proc_idx, &f, args),
        "proc_lib" => bif_proc_lib(vm, proc_idx, &f, args),
        "gen_tcp" => bif_gen_tcp(vm, proc_idx, &f, args),
        "inet" => bif_inet(vm, proc_idx, &f, args),
        "inet_parse" => bif_inet_parse(vm, &f, args),
        "mnesia" => bif_mnesia(vm, proc_idx, &f, args),
        "qlc" => bif_qlc(vm, proc_idx, &f, args),
        "calendar" => bif_calendar(vm, &f, args),
        "base64" => bif_base64(vm, &f, args),
        "crypto" => bif_crypto(vm, &f, args),
        "re" => bif_re(vm, &f, args),
        "persistent_term" => bif_persistent_term(vm, &f, args),
        "atomics" => bif_atomics(vm, &f, args),
        "counters" => bif_counters(vm, &f, args),
        "queue" => bif_queue(vm, proc_idx, &f, args),
        "gb_trees" => bif_gb_trees(vm, &f, args),
        "orddict" => bif_orddict(vm, &f, args),
        "rand" => bif_rand(vm, &f, args),
        "error_logger" => bif_error_logger(vm, &f, args),
        "init" => bif_init(vm, &f, args),
        "net_adm" => bif_net_adm(vm, &f, args),
        "httpd_util" => bif_httpd_util(vm, &f, args),
        "uri_string" => bif_uri_string(vm, &f, args),
        "json" => bif_json(vm, &f, args),
        "sys" => bif_sys(vm, &f, args),
        "erts_debug" => bif_erts_debug(vm, &f, args),
        "asn1rt_nif" => bif_asn1rt_nif(vm, &f, args),
        "records" => bif_records(vm, &f, args),
        "socket" => bif_socket(vm, &f, args),
        "trace" => bif_trace(vm, &f, args),
        "erl_ddll" => bif_erl_ddll(vm, &f, args),
        "net" => bif_net(vm, &f, args),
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
        ("is_port", 1) => Ok(b_atom(vm, matches!(args[0], Term::Port(_)))),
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
        ("iolist_to_binary", 1) => {
            if !matches!(args[0], Term::Bin(_) | Term::Nil | Term::Cons(_)) {
                return Some(Err(vm.make_error("badarg")));
            }
            let mut buf = Vec::new();
            match collect_iolist(&args[0], &mut buf) {
                Ok(()) => Ok(Term::Bin(BinVal::from_bytes(buf))),
                Err(()) => Err(vm.make_error("badarg")),
            }
        }
        ("list_to_binary", 1) => {
            if !matches!(args[0], Term::Nil | Term::Cons(_)) {
                return Some(Err(vm.make_error("badarg")));
            }
            let mut buf = Vec::new();
            match collect_iolist(&args[0], &mut buf) {
                Ok(()) => Ok(Term::Bin(BinVal::from_bytes(buf))),
                Err(()) => Err(vm.make_error("badarg")),
            }
        }
        ("iolist_size", 1) => {
            if !matches!(args[0], Term::Bin(_) | Term::Nil | Term::Cons(_)) {
                return Some(Err(vm.make_error("badarg")));
            }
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
        ("make_tuple", 2) => match args[0] {
            Term::Int(n) if (0..=0xffffff).contains(&n) => Ok(Term::tuple(vec![args[1].clone(); n as usize])),
            _ => Err(vm.make_error("badarg")),
        },
        ("binary_to_list", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Bin(b), Term::Int(i), Term::Int(j)) if b.bit_len % 8 == 0
                && *i > 0 && *j >= *i && *j <= (b.bit_len / 8) as i128 => {
                let bytes = b.to_bytes_aligned();
                Ok(Term::list(bytes[*i as usize - 1..*j as usize].iter().map(|&c| Term::Int(c as i128)).collect()))
            }
            _ => Err(vm.make_error("badarg")),
        },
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
        ("integer_to_binary", 2) => match (args[0].as_bigint(), &args[1]) {
            (Some(bi), Term::Int(base)) if *base >= 2 && *base <= 36 => {
                Ok(Term::Bin(BinVal::from_bytes(bi.to_radix_string(*base as u32).into_bytes())))
            }
            _ => Err(vm.make_error("badarg")),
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
        ("binary_to_integer", 2) => match (&args[0], &args[1]) {
            (Term::Bin(b), Term::Int(base)) if b.bit_len % 8 == 0 && (2..=36).contains(base) => {
                match String::from_utf8(b.to_bytes_aligned()).ok().and_then(|s| BigInt::from_radix_str(&s, *base as u32)) {
                    Some(bi) => Ok(Term::from_bigint(bi)),
                    None => Err(vm.make_error("badarg")),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("unique_integer", 0) => {
            let n = vm.next_ref as i128;
            vm.next_ref += 1;
            Ok(Term::Int(n))
        }
        ("unique_integer", 1) => match args[0].to_vec() {
            Some(opts) => {
                for o in &opts {
                    match o {
                        Term::Atom(a) if matches!(vm.atoms.get(*a), "positive" | "monotonic") => {}
                        _ => return Some(Err(vm.make_error("badarg"))),
                    }
                }
                let n = vm.next_ref as i128;
                vm.next_ref += 1;
                Ok(Term::Int(n))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("pid_to_list", 1) => match &args[0] {
            Term::Pid(p) => Ok(Term::string(&format!("<0.{}.0>", p))),
            _ => Err(vm.make_error("badarg")),
        },
        ("fun_to_list", 1) => match &args[0] {
            Term::Fun(_) => Ok(Term::string(&format_term(&args[0], &vm.atoms))),
            _ => Err(vm.make_error("badarg")),
        },
        ("port_to_list", 1) => match &args[0] {
            Term::Port(p) => Ok(Term::string(&format!("#Port<0.{}>", p))),
            _ => Err(vm.make_error("badarg")),
        },
        ("ref_to_list", 1) => match &args[0] {
            Term::Ref(r) => Ok(Term::string(&format!("#Ref<0.0.0.{}>", r))),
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
        ("error", 1) | ("nif_error", 1 | 2) => Err(Exc { class: vm.intern("error"), reason: args[0].clone() }),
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
        ("spawn_monitor", 1) => {
            let me = vm.procs[proc_idx].pid;
            match vm.spawn_fun(&args[0]) {
                Ok(cpid) => {
                    let r = vm.monitor_proc(me, cpid);
                    Ok(Term::tuple(vec![Term::Pid(cpid), Term::Ref(r)]))
                }
                Err(e) => Err(e),
            }
        }
        ("spawn_monitor", 3) => match (&args[0], &args[1], args[2].to_vec()) {
            (Term::Atom(m), Term::Atom(fun), Some(a)) => {
                let me = vm.procs[proc_idx].pid;
                match vm.spawn_mfa(*m, *fun, &a) {
                    Ok(cpid) => {
                        let r = vm.monitor_proc(me, cpid);
                        Ok(Term::tuple(vec![Term::Pid(cpid), Term::Ref(r)]))
                    }
                    Err(e) => Err(e),
                }
            }
            _ => Err(vm.make_error("badarg")),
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
                if vm.atoms.get(*name) == "undefined" || vm.registered.contains_key(name) {
                    return Some(Err(vm.make_error("badarg")));
                }
                if let Some(&idx) = vm.pid_to_idx.get(pid) {
                    if matches!(vm.procs[idx].state, ProcState::Exited(_)) || vm.procs[idx].name.is_some() {
                        return Some(Err(vm.make_error("badarg")));
                    }
                    vm.registered.insert(*name, *pid);
                    vm.procs[idx].name = Some(*name);
                    Ok(b_atom(vm, true))
                } else {
                    Err(vm.make_error("badarg"))
                }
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
        ("unregister", 1) => match &args[0] {
            Term::Atom(name) => {
                if let Some(pid) = vm.registered.remove(name) {
                    if let Some(&idx) = vm.pid_to_idx.get(&pid) {
                        if vm.procs[idx].name == Some(*name) {
                            vm.procs[idx].name = None;
                        }
                    }
                    Ok(b_atom(vm, true))
                } else {
                    Err(vm.make_error("badarg"))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("registered", 0) => {
            let names: Vec<Term> = vm.registered.keys().map(|&a| Term::Atom(a)).collect();
            Ok(Term::list(names))
        }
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
        ("function_exported", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Atom(m), Term::Atom(fun), Term::Int(ar)) if *ar >= 0 => {
                let exported = if let Some(mid) = vm.ensure_module(*m) {
                    vm.modules[mid].exports.contains_key(&(*fun, *ar as usize))
                } else {
                    false
                };
                Ok(b_atom(vm, exported))
            }
            _ => Err(vm.make_error("badarg")),
        },
        // Process links, monitors, flags, timers, distribution
        ("link", 1) => match &args[0] {
            Term::Pid(target) => {
                let me = vm.procs[proc_idx].pid;
                vm.link_procs(me, *target);
                Ok(b_atom(vm, true))
            }
            Term::Port(_) => Ok(b_atom(vm, true)),
            _ => Err(vm.make_error("badarg")),
        },
        ("unlink", 1) => match &args[0] {
            Term::Pid(target) => {
                let me = vm.procs[proc_idx].pid;
                vm.unlink_procs(me, *target);
                Ok(b_atom(vm, true))
            }
            Term::Port(_) => Ok(b_atom(vm, true)),
            _ => Err(vm.make_error("badarg")),
        },
        ("monitor", 2 | 3) => {
            let valid_type = matches!(&args[0], Term::Atom(a) if matches!(vm.atoms.get(*a), "process" | "port" | "time_offset"));
            if !valid_type {
                return Some(Err(vm.make_error("badarg")));
            }
            if matches!(&args[0], Term::Atom(a) if vm.atoms.get(*a) == "time_offset") {
                if !matches!(&args[1], Term::Atom(b) if vm.atoms.get(*b) == "clock_service") {
                    return Some(Err(vm.make_error("badarg")));
                }
                let r = vm.next_ref;
                vm.next_ref += 1;
                return Some(Ok(Term::Ref(r)));
            }
            let watcher = vm.procs[proc_idx].pid;
            let mut is_alias = false;
            let mut custom_tag: Option<Term> = None;
            if args.len() == 3 {
                match args[2].to_vec() {
                    Some(opts) => {
                        for o in &opts {
                            if let Term::Tuple(t) = o {
                                if t.len() == 2 {
                                    if let Term::Atom(a) = t[0] {
                                        match vm.atoms.get(a) {
                                            "alias" => is_alias = true,
                                            "tag" => custom_tag = Some(t[1].clone()),
                                            _ => {}
                                        }
                                    }
                                }
                            }
                        }
                    }
                    None => return Some(Err(vm.make_error("badarg"))),
                }
            }
            let target_pid = match &args[1] {
                Term::Pid(p) => Some(*p),
                Term::Atom(name) => vm.registered.get(name).copied(),
                Term::Tuple(v) if v.len() == 2 && matches!((&v[0], &v[1]), (Term::Atom(_), Term::Atom(_))) => {
                    if let Term::Atom(name) = v[0] { vm.registered.get(&name).copied() } else { None }
                }
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            let r = match target_pid {
                Some(tp) => vm.monitor_proc_with_tag(watcher, tp, custom_tag),
                None => {
                    let r = vm.next_ref;
                    vm.next_ref += 1;
                    let down = custom_tag.unwrap_or_else(|| Term::Atom(vm.intern("DOWN")));
                    let proc_a = Term::Atom(vm.intern("process"));
                    let noproc = Term::Atom(vm.intern("noproc"));
                    let msg = Term::tuple(vec![down, Term::Ref(r), proc_a, args[1].clone(), noproc]);
                    let _ = vm.send_msg(&Term::Pid(watcher), msg);
                    r
                }
            };
            if is_alias {
                vm.aliases.insert(r, watcher);
            }
            Ok(Term::Ref(r))
        }
        ("alias", 0) | ("alias", 1) => {
            let r = vm.next_ref;
            vm.next_ref += 1;
            let me = vm.procs[proc_idx].pid;
            vm.aliases.insert(r, me);
            Ok(Term::Ref(r))
        }
        ("unalias", 1) => match args[0] {
            Term::Ref(r) => {
                let ok = vm.aliases.remove(&r).is_some();
                Ok(b_atom(vm, ok))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("demonitor", 1) | ("demonitor", 2) => match &args[0] {
            Term::Ref(r) => {
                let watcher = vm.procs[proc_idx].pid;
                vm.demonitor_proc(watcher, *r);
                if args.len() == 2 {
                    // flush option: remove matching DOWN message if present
                    let down_a = vm.intern("DOWN");
                    vm.procs[proc_idx].mailbox.retain(|m| {
                        !matches!(m, Term::Tuple(v) if v.len() == 5 && matches!(v[0], Term::Atom(a) if a == down_a) && matches!(v[1], Term::Ref(rr) if rr == *r))
                    });
                }
                Ok(b_atom(vm, true))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("spawn_link", 1) => {
            let me = vm.procs[proc_idx].pid;
            match vm.spawn_fun(&args[0]) {
                Ok(cpid) => { vm.link_procs(me, cpid); Ok(Term::Pid(cpid)) }
                Err(e) => Err(e),
            }
        }
        ("spawn_link", 3) => match (&args[0], &args[1], args[2].to_vec()) {
            (Term::Atom(m), Term::Atom(fun), Some(a)) => {
                let me = vm.procs[proc_idx].pid;
                match vm.spawn_mfa(*m, *fun, &a) {
                    Ok(cpid) => { vm.link_procs(me, cpid); Ok(Term::Pid(cpid)) }
                    Err(e) => Err(e),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("spawn_opt", 2) => match args[1].to_vec() {
            Some(opts) => {
                let me = vm.procs[proc_idx].pid;
                let link = opts.iter().any(|o| matches!(o, Term::Atom(a) if vm.atoms.get(*a) == "link"));
                let mut mon = false;
                let mut mon_alias = false;
                for o in &opts {
                    if matches!(o, Term::Atom(a) if vm.atoms.get(*a) == "monitor") { mon = true; }
                    if let Term::Tuple(t) = o {
                        if t.len() == 2 && matches!(t[0], Term::Atom(a) if vm.atoms.get(a) == "monitor") {
                            mon = true;
                            if t[1].to_vec().map_or(false, |mo| mo.iter().any(|x| matches!(x, Term::Tuple(at) if at.len() == 2 && matches!(at[0], Term::Atom(a) if vm.atoms.get(a) == "alias")))) {
                                mon_alias = true;
                            }
                        }
                    }
                }
                match vm.spawn_fun(&args[0]) {
                    Ok(cpid) => {
                        if link { vm.link_procs(me, cpid); }
                        if mon {
                            let r = vm.monitor_proc(me, cpid);
                            if mon_alias { vm.aliases.insert(r, me); }
                            Ok(Term::tuple(vec![Term::Pid(cpid), Term::Ref(r)]))
                        } else {
                            Ok(Term::Pid(cpid))
                        }
                    }
                    Err(e) => Err(e),
                }
            }
            None => Err(vm.make_error("badarg")),
        },
        ("spawn_opt", 4) => match (&args[0], &args[1], args[2].to_vec(), args[3].to_vec()) {
            (Term::Atom(m), Term::Atom(fun), Some(a), Some(opts)) => {
                let me = vm.procs[proc_idx].pid;
                let link = opts.iter().any(|o| matches!(o, Term::Atom(a) if vm.atoms.get(*a) == "link"));
                let mut mon = false;
                let mut mon_alias = false;
                for o in &opts {
                    if matches!(o, Term::Atom(a) if vm.atoms.get(*a) == "monitor") { mon = true; }
                    if let Term::Tuple(t) = o {
                        if t.len() == 2 && matches!(t[0], Term::Atom(a) if vm.atoms.get(a) == "monitor") {
                            mon = true;
                            if t[1].to_vec().map_or(false, |mo| mo.iter().any(|x| matches!(x, Term::Tuple(at) if at.len() == 2 && matches!(at[0], Term::Atom(a) if vm.atoms.get(a) == "alias")))) {
                                mon_alias = true;
                            }
                        }
                    }
                }
                match vm.spawn_mfa(*m, *fun, &a) {
                    Ok(cpid) => {
                        if link { vm.link_procs(me, cpid); }
                        if mon {
                            let r = vm.monitor_proc(me, cpid);
                            if mon_alias { vm.aliases.insert(r, me); }
                            Ok(Term::tuple(vec![Term::Pid(cpid), Term::Ref(r)]))
                        } else {
                            Ok(Term::Pid(cpid))
                        }
                    }
                    Err(e) => Err(e),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("hibernate", 0) => Ok(Term::Atom(vm.intern("ok"))),
        ("exit", 2) => match &args[0] {
            Term::Pid(target) => {
                let me = vm.procs[proc_idx].pid;
                vm.deliver_exit_signal(me, *target, args[1].clone());
                Ok(b_atom(vm, true))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("process_flag", 2) => match &args[0] {
            Term::Atom(k) if vm.atoms.get(*k) == "trap_exit" => {
                let old = vm.procs[proc_idx].trap_exit;
                if let Some(b) = is_true(&vm.atoms, &args[1]) {
                    vm.procs[proc_idx].trap_exit = b;
                    Ok(b_atom(vm, old))
                } else { Err(vm.make_error("badarg")) }
            }
            Term::Atom(k) if vm.atoms.get(*k) == "monitor_nodes" => {
                match is_true(&vm.atoms, &args[1]) {
                    Some(_) => Ok(Term::Int(0)),
                    None => Err(vm.make_error("badarg")),
                }
            }
            Term::Tuple(v) if v.len() == 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "monitor_nodes") => {
                match is_true(&vm.atoms, &args[1]) {
                    Some(_) => Ok(Term::Int(0)),
                    None => Err(vm.make_error("badarg")),
                }
            }
            _ => Ok(Term::Atom(vm.intern("normal"))),
        },
        ("is_process_alive", 1) => match &args[0] {
            Term::Pid(p) => {
                let alive = vm.pid_to_idx.get(p)
                    .map(|&i| !matches!(vm.procs[i].state, ProcState::Exited(_)))
                    .unwrap_or(false);
                Ok(b_atom(vm, alive))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("is_alive", 0) => Ok(b_atom(vm, vm.dist.is_some())),
        ("processes", 0) => {
            let pids: Vec<Term> = vm.procs.iter()
                .filter(|p| !matches!(p.state, ProcState::Exited(_)))
                .map(|p| Term::Pid(p.pid))
                .collect();
            Ok(Term::list(pids))
        }
        ("list_to_pid", 1) => match term_to_utf8_string(&args[0]) {
            Ok(s) => {
                let inner = s.strip_prefix('<').and_then(|x| x.strip_suffix('>'));
                let parts: Vec<&str> = inner.map(|x| x.split('.').collect()).unwrap_or_default();
                if parts.len() == 3 {
                    if let (Ok(0u64), Ok(n), Ok(0u64)) = (parts[0].parse::<u64>(), parts[1].parse::<u64>(), parts[2].parse::<u64>()) {
                        return Some(Ok(Term::Pid(n)));
                    }
                }
                Err(vm.make_error("badarg"))
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("memory", 0) => {
            let kv = |vm: &mut Vm, k: &str, v: i128| Term::tuple(vec![Term::Atom(vm.intern(k)), Term::Int(v)]);
            let lst = vec![
                kv(vm, "total", 1048576),
                kv(vm, "processes", 262144),
                kv(vm, "processes_used", 262144),
                kv(vm, "system", 786432),
                kv(vm, "atom", 65536),
                kv(vm, "atom_used", 32768),
                kv(vm, "binary", 16384),
                kv(vm, "code", 131072),
                kv(vm, "ets", 16384),
            ];
            Ok(Term::list(lst))
        }
        ("memory", 1) => {
            let lookup_mem = |k: &str| -> Option<i128> {
                match k {
                    "total" => Some(1048576),
                    "processes" | "processes_used" => Some(262144),
                    "system" => Some(786432),
                    "atom" => Some(65536),
                    "atom_used" => Some(32768),
                    "binary" | "ets" => Some(16384),
                    "code" => Some(131072),
                    _ => None,
                }
            };
            match &args[0] {
                Term::Atom(a) => match lookup_mem(vm.atoms.get(*a)) {
                    Some(v) => Ok(Term::Int(v)),
                    None => Err(vm.make_error("badarg")),
                },
                other => match other.to_vec() {
                    Some(ks) => {
                        let mut out = Vec::new();
                        for kt in ks {
                            match kt {
                                Term::Atom(a) => match lookup_mem(vm.atoms.get(a)) {
                                    Some(v) => out.push(Term::tuple(vec![Term::Atom(a), Term::Int(v)])),
                                    None => return Some(Err(vm.make_error("badarg"))),
                                },
                                _ => return Some(Err(vm.make_error("badarg"))),
                            }
                        }
                        Ok(Term::list(out))
                    }
                    None => Err(vm.make_error("badarg")),
                },
            }
        }
        ("port_info", 2) => match (&args[0], &args[1]) {
            (Term::Port(_), Term::Atom(a)) if vm.atoms.get(*a) == "connected" => {
                Ok(Term::tuple(vec![Term::Atom(*a), Term::Pid(vm.procs[proc_idx].pid)]))
            }
            (Term::Port(_), Term::Atom(_)) => Ok(Term::Atom(vm.intern("undefined"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("process_display", 2) => match (&args[0], &args[1]) {
            (Term::Pid(p), Term::Atom(a)) if vm.pid_to_idx.contains_key(p) && vm.atoms.get(*a) == "backtrace" =>
                Ok(b_atom(vm, true)),
            _ => Err(vm.make_error("badarg")),
        },
        ("process_info", 1) => match &args[0] {
            Term::Pid(p) => match vm.pid_to_idx.get(p).copied() {
                Some(i) if !matches!(vm.procs[i].state, ProcState::Exited(_)) => {
                    let mq = vm.procs[i].mailbox.len() as i128;
                    let te = vm.procs[i].trap_exit;
                    let links: Vec<Term> = vm.procs[i].links.iter().map(|&x| Term::Pid(x)).collect();
                    let name_opt = vm.procs[i].name;
                    let mut out = Vec::new();
                    if let Some(nm) = name_opt {
                        out.push(Term::tuple(vec![Term::Atom(vm.intern("registered_name")), Term::Atom(nm)]));
                    }
                    out.push(Term::tuple(vec![Term::Atom(vm.intern("status")), Term::Atom(vm.intern("running"))]));
                    out.push(Term::tuple(vec![Term::Atom(vm.intern("message_queue_len")), Term::Int(mq)]));
                    out.push(Term::tuple(vec![Term::Atom(vm.intern("links")), Term::list(links)]));
                    out.push(Term::tuple(vec![Term::Atom(vm.intern("trap_exit")), b_atom(vm, te)]));
                    out.push(Term::tuple(vec![Term::Atom(vm.intern("heap_size")), Term::Int(4096)]));
                    out.push(Term::tuple(vec![Term::Atom(vm.intern("stack_size")), Term::Int(64)]));
                    out.push(Term::tuple(vec![Term::Atom(vm.intern("reductions")), Term::Int(100)]));
                    Ok(Term::list(out))
                }
                _ => Ok(Term::Atom(vm.intern("undefined"))),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("process_info", 2) => {
            let pid = match &args[0] {
                Term::Pid(p) => *p,
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            let idx_opt = vm.pid_to_idx.get(&pid).copied()
                .filter(|&i| !matches!(vm.procs[i].state, ProcState::Exited(_)));
            let get_item = |vm: &mut Vm, i: usize, item: AtomId, in_list: bool| -> Term {
                match vm.atoms.get(item) {
                    "message_queue_len" => {
                        let n = vm.procs[i].mailbox.len() as i128;
                        Term::tuple(vec![Term::Atom(item), Term::Int(n)])
                    }
                    "messages" => {
                        let ms: Vec<Term> = vm.procs[i].mailbox.iter().cloned().collect();
                        Term::tuple(vec![Term::Atom(item), Term::list(ms)])
                    }
                    "registered_name" => match vm.procs[i].name {
                        Some(nm) => Term::tuple(vec![Term::Atom(item), Term::Atom(nm)]),
                        None if in_list => Term::tuple(vec![Term::Atom(item), Term::Nil]),
                        None => Term::Nil,
                    },
                    "trap_exit" => Term::tuple(vec![Term::Atom(item), b_atom(vm, vm.procs[i].trap_exit)]),
                    "links" => {
                        let ls: Vec<Term> = vm.procs[i].links.iter().map(|&x| Term::Pid(x)).collect();
                        Term::tuple(vec![Term::Atom(item), Term::list(ls)])
                    }
                    "memory" | "total_heap_size" | "heap_size" | "stack_size" => {
                        Term::tuple(vec![Term::Atom(item), Term::Int(4096)])
                    }
                    "reductions" => Term::tuple(vec![Term::Atom(item), Term::Int(100)]),
                    "initial_call" | "current_function" => {
                        let m = vm.modules.get(vm.procs[i].mod_id).map(|md| md.name).unwrap_or_else(|| vm.intern("erlang"));
                        let f_a = vm.intern("apply");
                        Term::tuple(vec![Term::Atom(item), Term::tuple(vec![Term::Atom(m), Term::Atom(f_a), Term::Int(0)])])
                    }
                    "dictionary" => {
                        let d: Vec<Term> = vm.procs[i].dict.iter().map(|(k, v)| Term::tuple(vec![k.0.clone(), v.clone()])).collect();
                        Term::tuple(vec![Term::Atom(item), Term::list(d)])
                    }
                    "status" => Term::tuple(vec![Term::Atom(item), Term::Atom(vm.intern("running"))]),
                    "group_leader" => Term::tuple(vec![Term::Atom(item), Term::Pid(vm.procs[i].pid)]),
                    "priority" => Term::tuple(vec![Term::Atom(item), Term::Atom(vm.intern("normal"))]),
                    "error_handler" => Term::tuple(vec![Term::Atom(item), Term::Atom(vm.intern("error_handler"))]),
                    "current_stacktrace" | "monitors" | "monitored_by" => {
                        Term::tuple(vec![Term::Atom(item), Term::Nil])
                    }
                    _ => Term::tuple(vec![Term::Atom(item), Term::Atom(vm.intern("undefined"))]),
                }
            };
            match &args[1] {
                Term::Atom(item) => match idx_opt {
                    Some(i) => Ok(get_item(vm, i, *item, false)),
                    None => Ok(Term::Atom(vm.intern("undefined"))),
                },
                Term::Nil | Term::Cons(_) => {
                    let Some(items) = args[1].to_vec() else { return Some(Err(vm.make_error("badarg"))); };
                    let mut atom_items = Vec::with_capacity(items.len());
                    for it in items {
                        if let Term::Atom(a) = it { atom_items.push(a); }
                        else { return Some(Err(vm.make_error("badarg"))); }
                    }
                    match idx_opt {
                        Some(i) => {
                            let mut out = Vec::with_capacity(atom_items.len());
                            for a in atom_items { out.push(get_item(vm, i, a, true)); }
                            Ok(Term::list(out))
                        }
                        None => Ok(Term::Atom(vm.intern("undefined"))),
                    }
                }
                _ => Err(vm.make_error("badarg")),
            }
        }
        ("send_after", 3 | 4) | ("start_timer", 3 | 4) => match &args[0] {
            Term::Int(ms) if *ms >= 0 => {
                let ref_id = vm.next_ref;
                vm.next_ref += 1;
                vm.timers.push(VmTimer {
                    ref_id,
                    dest: args[1].clone(),
                    msg: args[2].clone(),
                    deadline: Instant::now() + Duration::from_millis(*ms as u64),
                    interval: None,
                    is_timer_msg: f == "start_timer",
                });
                Ok(Term::Ref(ref_id))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("read_timer", 1) | ("read_timer", 2) => match &args[0] {
            Term::Ref(r) => {
                if let Some(t) = vm.timers.iter().find(|t| t.ref_id == *r) {
                    let rem = t.deadline.saturating_duration_since(Instant::now()).as_millis() as i128;
                    Ok(Term::Int(rem))
                } else {
                    Ok(b_atom(vm, false))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("cancel_timer", 1) | ("cancel_timer", 2) => match &args[0] {
            Term::Ref(r) => {
                let mut async_opt = false;
                let mut info_opt = true;
                if args.len() == 2 {
                    match args[1].to_vec() {
                        Some(opts) => {
                            for o in &opts {
                                if let Term::Tuple(t) = o {
                                    if t.len() == 2 {
                                        if let Term::Atom(a) = t[0] {
                                            match (vm.atoms.get(a), is_true(&vm.atoms, &t[1])) {
                                                ("async", Some(b)) => async_opt = b,
                                                ("info", Some(b)) => info_opt = b,
                                                _ => return Some(Err(vm.make_error("badarg"))),
                                            }
                                        } else { return Some(Err(vm.make_error("badarg"))); }
                                    } else { return Some(Err(vm.make_error("badarg"))); }
                                } else { return Some(Err(vm.make_error("badarg"))); }
                            }
                        }
                        None => return Some(Err(vm.make_error("badarg"))),
                    }
                }
                let result = if let Some(pos) = vm.timers.iter().position(|t| t.ref_id == *r) {
                    let t = vm.timers.remove(pos);
                    let rem = t.deadline.saturating_duration_since(Instant::now()).as_millis() as i128;
                    Term::Int(rem)
                } else {
                    b_atom(vm, false)
                };
                if !info_opt {
                    Ok(Term::Atom(vm.intern("ok")))
                } else if async_opt {
                    let me = vm.procs[proc_idx].pid;
                    let msg = Term::tuple(vec![Term::Atom(vm.intern("cancel_timer")), Term::Ref(*r), result]);
                    let _ = vm.send_msg(&Term::Pid(me), msg);
                    Ok(Term::Atom(vm.intern("ok")))
                } else {
                    Ok(result)
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("monitor_node", 2 | 3) => match (&args[0], is_true(&vm.atoms, &args[1])) {
            (Term::Atom(n), Some(_)) => {
                if vm.node_name == "nonode@nohost" && vm.atoms.get(*n) != "nonode@nohost" {
                    Err(vm.make_error("notalive"))
                } else {
                    Ok(b_atom(vm, true))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("send", 2) => {
            let valid = match &args[0] {
                Term::Pid(_) | Term::Atom(_) | Term::Port(_) => true,
                Term::Tuple(v) if v.len() == 2 && matches!((&v[0], &v[1]), (Term::Atom(_), Term::Atom(_))) => true,
                _ => false,
            };
            if !valid {
                return Some(Err(vm.make_error("badarg")));
            }
            let _ = vm.send_msg(&args[0], args[1].clone());
            Ok(args[1].clone())
        }
        ("send", 3) => {
            let _ = vm.send_msg(&args[0], args[1].clone());
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("node", 0) => {
            let s = vm.node_name.clone();
            Ok(Term::Atom(vm.intern(&s)))
        }
        ("node", 1) => {
            let s = vm.node_name.clone();
            Ok(Term::Atom(vm.intern(&s)))
        }
        ("nodes", 0) => {
            vm.poll_dist();
            let peers = vm.dist.as_ref().map(|d| d.peers.clone()).unwrap_or_default();
            Ok(Term::list(peers.iter().map(|n| Term::Atom(vm.intern(n))).collect()))
        },
        ("nodes", 1) => match &args[0] {
            Term::Atom(a) if vm.atoms.get(*a) == "this" => {
                let n = vm.node_name.clone();
                Ok(Term::list(vec![Term::Atom(vm.intern(&n))]))
            }
            Term::Atom(_) | Term::Nil | Term::Cons(_) => Ok(Term::Nil),
            _ => Err(vm.make_error("badarg")),
        },
        ("nodes", 2) => match (&args[0], &args[1]) {
            (Term::Atom(_) | Term::Nil | Term::Cons(_), Term::Map(_)) => Ok(Term::Nil),
            _ => Err(vm.make_error("badarg")),
        },
        ("term_to_iovec", 1) | ("term_to_iovec", 2) => {
            let bytes = encode_etf(&args[0], &vm.atoms);
            Ok(Term::list(vec![Term::Bin(BinVal::from_bytes(bytes))]))
        }
        ("iolist_to_iovec", 1) => {
            let mut buf = Vec::new();
            if collect_iolist(&args[0], &mut buf).is_ok() {
                if buf.is_empty() {
                    Ok(Term::Nil)
                } else {
                    Ok(Term::list(vec![Term::Bin(BinVal::from_bytes(buf))]))
                }
            } else {
                Err(vm.make_error("badarg"))
            }
        }
        ("get_cookie", 0) => {
            let s = vm.cookie.clone();
            Ok(Term::Atom(vm.intern(&s)))
        }
        ("set_cookie", 2) => {
            if let Term::Atom(a) = args[1] {
                vm.cookie = vm.atoms.get(a).to_string();
            }
            Ok(b_atom(vm, true))
        }
        ("setnode", 2) | ("dflag_unicode_io", 1) => Err(vm.make_error("badarg")),
        ("port_set_data", 2) => match &args[0] {
            Term::Port(id) => {
                vm.port_data.insert(*id, args[1].clone());
                Ok(b_atom(vm, true))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("port_get_data", 1) => match &args[0] {
            Term::Port(id) => Ok(vm.port_data.get(id).cloned().unwrap_or_else(|| Term::Atom(vm.intern("undefined")))),
            _ => Err(vm.make_error("badarg")),
        },
        ("yield", 0) => Ok(b_atom(vm, true)),
        ("module_loaded", 1) => match &args[0] {
            Term::Atom(m) => Ok(b_atom(vm, vm.mod_by_name.contains_key(m))),
            _ => Err(vm.make_error("badarg")),
        },
        ("disconnect_node", 1) => match &args[0] {
            Term::Atom(_) => Ok(Term::Atom(vm.intern("ignored"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("system_flag", 2) => match &args[0] {
            Term::Atom(a) if vm.atoms.get(*a) == "system_logger" => Ok(Term::Atom(vm.intern("logger"))),
            Term::Atom(_) => Ok(Term::Atom(vm.intern("undefined"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("group_leader", 0) => Ok(Term::Pid(vm.procs[proc_idx].pid)),
        ("group_leader", 2) => match (&args[0], &args[1]) {
            (Term::Pid(_), Term::Pid(_)) => Ok(b_atom(vm, true)),
            _ => Err(vm.make_error("badarg")),
        },
        ("date", 0) => match current_datetime_tuple() {
            Term::Tuple(v) if v.len() == 2 => Ok(v[0].clone()),
            _ => Err(vm.make_error("badarg")),
        },
        ("time", 0) => match current_datetime_tuple() {
            Term::Tuple(v) if v.len() == 2 => Ok(v[1].clone()),
            _ => Err(vm.make_error("badarg")),
        },
        ("dt_spread_tag", 1) => Ok(b_atom(vm, true)),
        ("dt_restore_tag", 1) => match &args[0] {
            Term::Atom(a) if vm.atoms.get(*a) == "true" => Ok(b_atom(vm, true)),
            _ => Err(vm.make_error("badarg")),
        },
        ("dt_get_tag", 0) | ("dt_put_tag", 1) => Ok(Term::Atom(vm.intern("undefined"))),
        ("display", 1) => {
            let s = format_term(&args[0], &vm.atoms);
            println!("{}", s);
            Ok(b_atom(vm, true))
        }
        ("display_nl", 0) => {
            println!();
            Ok(b_atom(vm, true))
        }
        ("display_string", 1) => {
            let mut buf = Vec::new();
            if collect_iolist(&args[0], &mut buf).is_ok() {
                print!("{}", String::from_utf8_lossy(&buf));
                Ok(b_atom(vm, true))
            } else {
                Err(vm.make_error("badarg"))
            }
        }
        ("display_string", 2) => {
            let dev = match &args[0] {
                Term::Atom(a) if matches!(vm.atoms.get(*a), "stdout" | "stderr") => vm.atoms.get(*a),
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            let mut buf = Vec::new();
            if collect_iolist(&args[1], &mut buf).is_ok() {
                if dev == "stderr" {
                    eprint!("{}", String::from_utf8_lossy(&buf));
                } else {
                    print!("{}", String::from_utf8_lossy(&buf));
                }
                Ok(b_atom(vm, true))
            } else {
                Err(vm.make_error("badarg"))
            }
        }
        ("system_info", 1) => match &args[0] {
            Term::Atom(k) => match vm.atoms.get(*k) {
                "otp_release" => Ok(Term::string("29")),
                "version" => Ok(Term::string("17.1.4")),
                "machine" => Ok(Term::string("BEAM")),
                "system_version" => Ok(Term::string("Erlang/OTP 29 [erts-17.1.4] [64-bit] [smp:4:4]\n")),
                "schedulers" | "schedulers_online" | "logical_processors" | "logical_processors_available" => Ok(Term::Int(4)),
                "process_count" => Ok(Term::Int(vm.procs.iter().filter(|p| !matches!(p.state, ProcState::Exited(_))).count() as i128)),
                "process_limit" => Ok(Term::Int(262144)),
                "port_count" => Ok(Term::Int(vm.sockets.len() as i128)),
                "port_limit" => Ok(Term::Int(65536)),
                "wordsize" => Ok(Term::Int(8)),
                "system_architecture" => Ok(Term::string("x86_64-pc-linux-gnu")),
                "smp_support" | "threads" => Ok(b_atom(vm, true)),
                _ => Ok(Term::Atom(vm.intern("undefined"))),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("timestamp", 0) => {
            let d = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
            let secs = d.as_secs() as i128;
            let mega = secs / 1_000_000;
            let rem_s = secs % 1_000_000;
            let micro = d.subsec_micros() as i128;
            Ok(Term::tuple(vec![Term::Int(mega), Term::Int(rem_s), Term::Int(micro)]))
        }
        ("convert_time_unit", 3) => {
            let scale = |t: &Term| match t {
                Term::Int(n) if *n > 0 => Some(*n),
                Term::Atom(a) => match vm.atoms.get(*a) {
                    "native" | "nanosecond" => Some(1_000_000_000),
                    "microsecond" => Some(1_000_000),
                    "millisecond" => Some(1_000),
                    "second" => Some(1),
                    _ => None,
                },
                _ => None,
            };
            match (&args[0], scale(&args[1]), scale(&args[2])) {
                (Term::Int(n), Some(from), Some(to)) => n.checked_mul(to)
                    .map(|v| Term::Int(v.div_euclid(from))).ok_or_else(|| vm.make_error("system_limit")),
                _ => Err(vm.make_error("badarg")),
            }
        }
        ("system_time", 0) => {
            let ns = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos() as i128;
            Ok(Term::Int(ns))
        }
        ("system_time", 1) => {
            let d = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
            let v = match &args[0] {
                Term::Atom(u) => match vm.atoms.get(*u) {
                    "second" | "seconds" => d.as_secs() as i128,
                    "millisecond" | "milli_seconds" => d.as_millis() as i128,
                    "microsecond" | "micro_seconds" => d.as_micros() as i128,
                    _ => d.as_nanos() as i128,
                },
                Term::Int(n) if *n > 0 => (d.as_nanos() as i128 * *n) / 1_000_000_000,
                _ => d.as_nanos() as i128,
            };
            Ok(Term::Int(v))
        }
        ("time_offset", 0) => {
            let sys = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos() as i128;
            let mono = vm.start_time.elapsed().as_nanos() as i128;
            Ok(Term::Int(sys - mono))
        }
        ("time_offset", 1) => {
            let sys = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos() as i128;
            let mono = vm.start_time.elapsed().as_nanos() as i128;
            let diff = sys - mono;
            let v = match &args[0] {
                Term::Atom(u) => match vm.atoms.get(*u) {
                    "second" | "seconds" => diff / 1_000_000_000,
                    "millisecond" | "milli_seconds" => diff / 1_000_000,
                    "microsecond" | "micro_seconds" => diff / 1_000,
                    "nanosecond" | "nano_seconds" | "native" | "perf_counter" => diff,
                    _ => return Some(Err(vm.make_error("badarg"))),
                },
                Term::Int(n) if *n > 0 => (diff * *n) / 1_000_000_000,
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            Ok(Term::Int(v))
        }
        ("monotonic_time", 0) => {
            Ok(Term::Int(vm.start_time.elapsed().as_nanos() as i128))
        }
        ("monotonic_time", 1) => {
            let d = vm.start_time.elapsed();
            let v = match &args[0] {
                Term::Atom(u) => match vm.atoms.get(*u) {
                    "second" | "seconds" => d.as_secs() as i128,
                    "millisecond" | "milli_seconds" => d.as_millis() as i128,
                    "microsecond" | "micro_seconds" => d.as_micros() as i128,
                    _ => d.as_nanos() as i128,
                },
                Term::Int(n) if *n > 0 => (d.as_nanos() as i128 * *n) / 1_000_000_000,
                _ => d.as_nanos() as i128,
            };
            Ok(Term::Int(v))
        }
        // The VM uses UTC for both local and universal clocks.
        ("localtime_to_universaltime", 1 | 2) | ("universaltime_to_localtime", 1) => {
            match datetime_to_gregorian_secs(&args[0]) {
                Some(_) => Ok(args[0].clone()),
                None => Err(vm.make_error("badarg")),
            }
        }
        ("localtime", 0) | ("universaltime", 0) => Ok(current_datetime_tuple()),
        ("posixtime_to_universaltime", 1) => match &args[0] {
            Term::Int(s) => Ok(epoch_secs_to_datetime(*s as i64)),
            _ => Err(vm.make_error("badarg")),
        },
        ("universaltime_to_posixtime", 1) => match datetime_to_gregorian_secs(&args[0]) {
            Some(g) => Ok(Term::Int(g - 62167219200)),
            None => Err(vm.make_error("badarg")),
        },
        ("statistics", 1) => {
            let ms = vm.start_time.elapsed().as_millis() as i128;
            Ok(Term::tuple(vec![Term::Int(ms), Term::Int(0)]))
        }
        ("garbage_collect", 0) | ("garbage_collect", 2) => Ok(b_atom(vm, true)),
        // Legacy phash uses the atom table hash and a one-based range.
        ("phash", 2) => match (&args[0], &args[1]) {
            (Term::Atom(a), Term::Int(n)) if (1..=4_294_967_296).contains(n) => {
                let mut h = 0u32;
                for c in vm.atoms.get(*a).chars() {
                    let mut bytes = [0;4];
                    let encoded = if (c as u32) <= 255 {
                        bytes[0] = c as u8;
                        &bytes[..1]
                    } else { c.encode_utf8(&mut bytes).as_bytes() };
                    for &b in encoded {
                        h = (h << 4).wrapping_add(b as u32);
                        let high = h & 0xf0000000;
                        h ^= high | (high >> 24);
                    }
                }
                Ok(Term::Int(1 + (h as i128) % n))
            }
            (Term::Int(v), Term::Int(n)) if (1..=4_294_967_296).contains(n) => {
                let h = (v.unsigned_abs() as u32).wrapping_mul(2788898427u32);
                Ok(Term::Int(1 + (h as i128) % n))
            }
            (_, Term::Int(n)) if (1..=4_294_967_296).contains(n) => {
                let bytes = encode_etf(&args[0], &vm.atoms);
                let mut h: u32 = 0;
                for b in bytes { h = h.wrapping_mul(268435459).wrapping_add(b as u32); }
                Ok(Term::Int(1 + ((h & 0x7ffffff) as i128) % n))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("phash2", 1) | ("phash2", 2) => {
            let range = if args.len() == 2 {
                match args[1] { Term::Int(n) if n > 0 => n as u64, _ => 134217728 }
            } else { 134217728 };
            let bytes = encode_etf(&args[0], &vm.atoms);
            let mut h: u64 = 14695981039346656037;
            for b in bytes { h ^= b as u64; h = h.wrapping_mul(1099511628211); }
            Ok(Term::Int((h % range) as i128))
        }
        ("binary_to_existing_atom", 1) | ("binary_to_existing_atom", 2) => match &args[0] {
            Term::Bin(b) if b.bit_len % 8 == 0 => {
                let s = String::from_utf8_lossy(&b.to_bytes_aligned()).to_string();
                if let Some(&id) = vm.atoms.by_name.get(&s) {
                    Ok(Term::Atom(id))
                } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("get_keys", 0) => {
            let ks: Vec<Term> = vm.procs[proc_idx].dict.keys().map(|k| k.0.clone()).collect();
            Ok(Term::list(ks))
        }
        ("get_keys", 1) => {
            let ks: Vec<Term> = vm.procs[proc_idx].dict.iter()
                .filter(|(_, v)| term_eq_exact(v, &args[0]))
                .map(|(k, _)| k.0.clone()).collect();
            Ok(Term::list(ks))
        }
        ("float_to_list", 2) => match args[0] {
            Term::Float(x) => Ok(Term::string(&format!("{}", x))),
            _ => Err(vm.make_error("badarg")),
        },
        ("float_to_binary", 1) | ("float_to_binary", 2) => match args[0] {
            Term::Float(x) => Ok(Term::Bin(BinVal::from_bytes(format!("{}", x).into_bytes()))),
            _ => Err(vm.make_error("badarg")),
        },
        ("append_element", 2) => match &args[0] {
            Term::Tuple(v) => {
                let mut nv = (**v).clone();
                nv.push(args[1].clone());
                Ok(Term::tuple(nv))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("delete_element", 2) => match (&args[0], &args[1]) {
            (Term::Int(i), Term::Tuple(v)) if *i >= 1 && (*i as usize) <= v.len() => {
                let mut nv = (**v).clone();
                nv.remove(*i as usize - 1);
                Ok(Term::tuple(nv))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("fun_info_mfa", 1) => match &args[0] {
            Term::Fun(fv) => {
                let (m, f_atom, ar) = match &**fv {
                    FunVal::Export { module, func, arity } => (*module, *func, *arity),
                    FunVal::Local { module, entry_label, arity, .. } => (
                        *module,
                        vm.intern(&format!("-fun/{}-", entry_label)),
                        *arity,
                    ),
                };
                Ok(Term::tuple(vec![Term::Atom(m), Term::Atom(f_atom), Term::Int(ar as i128)]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("ports", 0) => {
            let mut ids: Vec<u64> = vm.file_handles.keys().chain(vm.sockets.keys()).copied().collect();
            ids.sort_unstable();
            ids.dedup();
            Ok(Term::list(ids.into_iter().map(Term::Port).collect()))
        }
        ("fun_info", 1) => match &args[0] {
            Term::Fun(fv) => {
                let pid = vm.procs[proc_idx].pid;
                let items = match &**fv {
                    FunVal::Local { module, arity, entry_label, env } => {
                        let name = vm.intern(&format!("-fun/{}-", entry_label));
                        vec![
                            Term::tuple(vec![Term::Atom(vm.intern("pid")), Term::Pid(pid)]),
                            Term::tuple(vec![Term::Atom(vm.intern("module")), Term::Atom(*module)]),
                            Term::tuple(vec![Term::Atom(vm.intern("new_index")), Term::Int(*entry_label as i128)]),
                            Term::tuple(vec![Term::Atom(vm.intern("new_uniq")), Term::Bin(BinVal::from_bytes(vec![0; 16]))]),
                            Term::tuple(vec![Term::Atom(vm.intern("index")), Term::Int(*entry_label as i128)]),
                            Term::tuple(vec![Term::Atom(vm.intern("uniq")), Term::Int(*entry_label as i128)]),
                            Term::tuple(vec![Term::Atom(vm.intern("name")), Term::Atom(name)]),
                            Term::tuple(vec![Term::Atom(vm.intern("arity")), Term::Int(*arity as i128)]),
                            Term::tuple(vec![Term::Atom(vm.intern("env")), Term::list(env.clone())]),
                            Term::tuple(vec![Term::Atom(vm.intern("type")), Term::Atom(vm.intern("local"))]),
                        ]
                    }
                    FunVal::Export { module, func, arity } => {
                        vec![
                            Term::tuple(vec![Term::Atom(vm.intern("module")), Term::Atom(*module)]),
                            Term::tuple(vec![Term::Atom(vm.intern("name")), Term::Atom(*func)]),
                            Term::tuple(vec![Term::Atom(vm.intern("arity")), Term::Int(*arity as i128)]),
                            Term::tuple(vec![Term::Atom(vm.intern("env")), Term::Nil]),
                            Term::tuple(vec![Term::Atom(vm.intern("type")), Term::Atom(vm.intern("external"))]),
                        ]
                    }
                };
                Ok(Term::list(items))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("fun_info", 2) => match (&args[0], &args[1]) {
            (Term::Fun(fv), Term::Atom(k)) => {
                let (m, ar) = match &**fv {
                    FunVal::Local { module, arity, .. } => (*module, *arity),
                    FunVal::Export { module, arity, .. } => (*module, *arity),
                };
                match vm.atoms.get(*k) {
                    "arity" => Ok(Term::tuple(vec![Term::Atom(*k), Term::Int(ar as i128)])),
                    "module" => Ok(Term::tuple(vec![Term::Atom(*k), Term::Atom(m)])),
                    "name" => {
                        let n = match &**fv {
                            FunVal::Local { entry_label, .. } => vm.intern(&format!("-fun/{}-", entry_label)),
                            FunVal::Export { func, .. } => *func,
                        };
                        Ok(Term::tuple(vec![Term::Atom(*k), Term::Atom(n)]))
                    }
                    "env" => {
                        let e = match &**fv {
                            FunVal::Local { env, .. } => Term::list(env.clone()),
                            FunVal::Export { .. } => Term::Nil,
                        };
                        Ok(Term::tuple(vec![Term::Atom(*k), e]))
                    }
                    "pid" => {
                        let v = match &**fv {
                            FunVal::Local { .. } => Term::Pid(vm.procs[proc_idx].pid),
                            FunVal::Export { .. } => Term::Atom(vm.intern("undefined")),
                        };
                        Ok(Term::tuple(vec![Term::Atom(*k), v]))
                    }
                    "type" => {
                        let t = if matches!(&**fv, FunVal::Local { .. }) { "local" } else { "external" };
                        Ok(Term::tuple(vec![Term::Atom(*k), Term::Atom(vm.intern(t))]))
                    }
                    "index" | "new_index" | "uniq" => {
                        let v = match &**fv {
                            FunVal::Local { entry_label, .. } => Term::Int(*entry_label as i128),
                            FunVal::Export { .. } => Term::Atom(vm.intern("undefined")),
                        };
                        Ok(Term::tuple(vec![Term::Atom(*k), v]))
                    }
                    "new_uniq" => {
                        let v = match &**fv {
                            FunVal::Local { .. } => Term::Bin(BinVal::from_bytes(vec![0; 16])),
                            FunVal::Export { .. } => Term::Atom(vm.intern("undefined")),
                        };
                        Ok(Term::tuple(vec![Term::Atom(*k), v]))
                    }
                    _ => Err(vm.make_error("badarg")),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("open_port", 2) => {
            if args[1].to_vec().is_none() {
                return Some(Err(vm.make_error("badarg")));
            }
            match &args[0] {
                Term::Tuple(v) if v.len() == 2 => match &v[0] {
                    Term::Atom(a) if matches!(vm.atoms.get(*a), "spawn" | "spawn_driver" | "spawn_executable") => {
                        match term_to_utf8_string(&v[1]) {
                            Ok(name) if name == "ram_file_drv" => {
                                let id = vm.next_port;
                                vm.next_port += 1;
                                Ok(Term::Port(id))
                            }
                            Ok(_) => Err(vm.make_error("enoent")),
                            Err(()) => Err(vm.make_error("badarg")),
                        }
                    }
                    _ => Err(vm.make_error("badarg")),
                },
                Term::Tuple(v) if v.len() == 3 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "fd") => {
                    Err(vm.make_error("badarg"))
                }
                _ => Err(vm.make_error("badarg")),
            }
        }
        ("port_connect", 2) => match (&args[0], &args[1]) {
            (Term::Port(_), Term::Pid(pid)) => {
                let alive = vm.pid_to_idx.get(pid)
                    .map(|&i| !matches!(vm.procs[i].state, ProcState::Exited(_)))
                    .unwrap_or(false);
                if alive { Ok(b_atom(vm, true)) } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("port_close", 1) => match &args[0] {
            Term::Port(id) => { vm.sockets.remove(id); vm.file_handles.remove(id); Ok(b_atom(vm, true)) }
            _ => Ok(b_atom(vm, true)),
        },
        ("trace", 3) | ("trace_pattern", 3) => Ok(Term::Int(0)),
        ("trace_info", 2) => Ok(Term::tuple(vec![args[1].clone(), Term::Atom(vm.intern("undefined"))])),
        ("decode_packet", 3) => bif_decode_packet(vm, &args[0], &args[1], &args[2]),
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
        ("keyfind" | "keysearch", 3) => match (&args[1], args[2].to_vec()) {
            (Term::Int(pos), Some(v)) if *pos >= 1 => {
                let idx = *pos as usize - 1;
                for x in v {
                    if let Term::Tuple(ref t) = x {
                        if t.len() > idx && term_eq_arith(&t[idx], &args[0]) {
                            if f == "keysearch" {
                                return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("value")),x])));
                            }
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
            fn flat_list(t: &Term, out: &mut Vec<Term>) -> bool {
                let mut cur = t;
                loop {
                    match cur {
                        Term::Nil => return true,
                        Term::Cons(p) => {
                            match &p.0 {
                                Term::Nil => {}
                                Term::Cons(_) => {
                                    if !flat_list(&p.0, out) { return false; }
                                }
                                other => out.push(other.clone()),
                            }
                            cur = &p.1;
                        }
                        _ => return false,
                    }
                }
            }
            let mut out = Vec::new();
            if flat_list(&args[0], &mut out) {
                Ok(Term::list(out))
            } else {
                Err(vm.make_error("function_clause"))
            }
        }
        ("last", 1) => match args[0].to_vec() {
            Some(v) if !v.is_empty() => Ok(v.into_iter().last().unwrap()),
            _ => Err(vm.make_error("function_clause")),
        },
        ("zipwith", 3) => match (args[1].to_vec(), args[2].to_vec()) {
            (Some(v1), Some(v2)) if v1.len() == v2.len() => {
                let mut out = Vec::with_capacity(v1.len());
                for (a, b) in v1.into_iter().zip(v2.into_iter()) {
                    match vm.call_fun_sync(proc_idx, &args[0], &[a, b]) {
                        Ok(v) => out.push(v),
                        Err(e) => return Some(Err(e)),
                    }
                }
                Ok(Term::list(out))
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("suffix", 2) => match (args[0].to_vec(), args[1].to_vec()) {
            (Some(suf), Some(lst)) => {
                let ok = suf.len() <= lst.len()
                    && lst[lst.len() - suf.len()..].iter().zip(suf.iter()).all(|(a, b)| term_eq_exact(a, b));
                Ok(b_atom(vm, ok))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("nth", 2) => match (&args[0], args[1].to_vec()) {
            (Term::Int(n), Some(v)) if *n >= 1 && (*n as usize) <= v.len() => Ok(v[*n as usize - 1].clone()),
            _ => Err(vm.make_error("function_clause")),
        },
        ("seq", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Int(a), Term::Int(b), Term::Int(step)) if *step != 0 => {
                let mut out = Vec::new();
                let mut cur = *a;
                if *step > 0 {
                    while cur <= *b { out.push(Term::Int(cur)); cur += *step; }
                } else {
                    while cur >= *b { out.push(Term::Int(cur)); cur += *step; }
                }
                Ok(Term::list(out))
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("concat", 1) => match args[0].to_vec() {
            Some(v) => {
                let mut s = String::new();
                for item in v {
                    match item {
                        Term::Atom(a) => s.push_str(vm.atoms.get(a)),
                        Term::Int(n) => s.push_str(&n.to_string()),
                        Term::Float(f) => s.push_str(&format!("{}", f)),
                        other => {
                            if let Ok(st) = term_to_utf8_string(&other) { s.push_str(&st); }
                        }
                    }
                }
                Ok(Term::string(&s))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("filtermap", 2) => match args[1].to_vec() {
            Some(v) => {
                let mut out = Vec::new();
                for item in v {
                    match vm.call_fun_sync(proc_idx, &args[0], &[item.clone()]) {
                        Ok(r) => {
                            if is_true(&vm.atoms, &r) == Some(true) {
                                out.push(item);
                            } else if let Term::Tuple(t) = r {
                                if t.len() == 2 && is_true(&vm.atoms, &t[0]) == Some(true) {
                                    out.push(t[1].clone());
                                }
                            }
                        }
                        Err(e) => return Some(Err(e)),
                    }
                }
                Ok(Term::list(out))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("dropwhile", 2) => match args[1].to_vec() {
            Some(v) => {
                let mut idx = 0;
                while idx < v.len() {
                    match vm.call_fun_sync(proc_idx, &args[0], &[v[idx].clone()]) {
                        Ok(r) if is_true(&vm.atoms, &r) == Some(true) => idx += 1,
                        Ok(_) => break,
                        Err(e) => return Some(Err(e)),
                    }
                }
                Ok(Term::list(v[idx..].to_vec()))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("keydelete", 3) => match (&args[1], args[2].to_vec()) {
            (Term::Int(n), Some(mut v)) if *n >= 1 => {
                let pos = (*n - 1) as usize;
                if let Some(i) = v.iter().position(|t| matches!(t, Term::Tuple(tv) if tv.len() > pos && term_eq_arith(&tv[pos], &args[0]))) {
                    v.remove(i);
                }
                Ok(Term::list(v))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("keyreplace", 4) => match (&args[1], args[2].to_vec()) {
            (Term::Int(n), Some(mut v)) if *n >= 1 => {
                let pos = (*n - 1) as usize;
                if let Some(i) = v.iter().position(|t| matches!(t, Term::Tuple(tv) if tv.len() > pos && term_eq_arith(&tv[pos], &args[0]))) {
                    v[i] = args[3].clone();
                }
                Ok(Term::list(v))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("keystore", 4) => match (&args[1], args[2].to_vec()) {
            (Term::Int(n), Some(mut v)) if *n >= 1 => {
                let pos = (*n - 1) as usize;
                if let Some(i) = v.iter().position(|t| matches!(t, Term::Tuple(tv) if tv.len() > pos && term_eq_arith(&tv[pos], &args[0]))) {
                    v[i] = args[3].clone();
                } else {
                    v.push(args[3].clone());
                }
                Ok(Term::list(v))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("keytake", 3) => match (&args[1], args[2].to_vec()) {
            (Term::Int(n), Some(mut v)) if *n >= 1 => {
                let pos = (*n - 1) as usize;
                if let Some(i) = v.iter().position(|t| matches!(t, Term::Tuple(tv) if tv.len() > pos && term_eq_arith(&tv[pos], &args[0]))) {
                    let elem = v.remove(i);
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("value")), elem, Term::list(v)]))
                } else {
                    Ok(b_atom(vm, false))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("prefix", 2) => match (args[0].to_vec(), args[1].to_vec()) {
            (Some(a), Some(b)) => {
                let ok = a.len() <= b.len() && a.iter().zip(b.iter()).all(|(x, y)| term_eq_exact(x, y));
                Ok(b_atom(vm, ok))
            }
            _ => Err(vm.make_error("badarg")),
        },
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

// OTP maps:next/1 requests a chain of triples followed by 'none' or a
// continuation [Path | Map]. Bound the chain size for large maps.
fn map_next(vm: &mut Vm, path: &Term, map: &Term, mode: &Term) -> Result<Term, Exc> {
    let Term::Map(entries) = map else { return Err(vm.make_error("badarg")); };
    if !matches!(mode, Term::Atom(a) if vm.atoms.get(*a) == "iterator") {
        return Err(vm.make_error("badarg"));
    }
    let mut items = Vec::new();
    let mut tail = Term::Atom(vm.intern("none"));
    const BATCH: usize = 32;
    if let Term::Int(i) = path {
        if *i < 0 || *i > entries.len() as i128 { return Err(vm.make_error("badarg")); }
        for (k,v) in entries.iter().skip(*i as usize).take(BATCH) {
            items.push((k.0.clone(),v.clone()));
        }
        let next = *i as usize + items.len();
        if next < entries.len() { tail = Term::cons(Term::Int(next as i128),map.clone()); }
    } else {
        let mut rest = path;
        while let Term::Cons(cell) = rest {
            if items.len() == BATCH {
                tail = Term::cons(rest.clone(), map.clone());
                break;
            }
            let Some(v) = entries.get(&OrdTerm(cell.0.clone())) else { return Err(vm.make_error("badarg")); };
            items.push((cell.0.clone(), v.clone()));
            rest = &cell.1;
        }
        if !matches!(rest, Term::Nil | Term::Cons(_)) { return Err(vm.make_error("badarg")); }
    }
    for (k,v) in items.into_iter().rev() { tail = Term::tuple(vec![k,v,tail]); }
    Ok(tail)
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
        ("from_keys", 2) => match args[0].to_vec() {
            Some(keys) => Ok(Term::Map(Rc::new(keys.into_iter()
                .map(|k| (OrdTerm(k),args[1].clone())).collect()))),
            None => Err(vm.make_error("badarg")),
        },
        ("update", 3) if matches!(&args[2], Term::Map(m) if !m.contains_key(&OrdTerm(args[0].clone()))) =>
            Err(vm.make_error_tuple("badkey", args[0].clone())),
        ("put" | "update", 3) => match &args[2] {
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
        ("is_iterator_valid", 1) => {
            let valid = match &args[0] {
                Term::Atom(a) if vm.atoms.get(*a) == "none" => true,
                Term::Nil => true,
                Term::Cons(c) => matches!(&c.0, Term::Tuple(kv) if kv.len() == 2),
                _ => false,
            };
            Ok(b_atom(vm, valid))
        }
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
        ("merge", 2) => match (&args[0], &args[1]) {
            (Term::Map(a), Term::Map(b)) => {
                let mut nm = (**a).clone();
                for (k, v) in b.iter() { nm.insert(k.clone(), v.clone()); }
                Ok(Term::Map(Rc::new(nm)))
            }
            (Term::Map(_), bad) | (bad, _) => Err(vm.make_error_tuple("badmap", bad.clone())),
        },
        ("take", 2) => match &args[1] {
            Term::Map(m) => {
                let mut nm = (**m).clone();
                match nm.remove(&OrdTerm(args[0].clone())) {
                    Some(v) => Ok(Term::tuple(vec![v, Term::Map(Rc::new(nm))])),
                    None => Ok(Term::Atom(vm.intern("error"))),
                }
            }
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("with", 2) => match (args[0].to_vec(), &args[1]) {
            (Some(ks), Term::Map(m)) => {
                let mut nm = BTreeMap::new();
                for k in ks {
                    if let Some(v) = m.get(&OrdTerm(k.clone())) { nm.insert(OrdTerm(k), v.clone()); }
                }
                Ok(Term::Map(Rc::new(nm)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("without", 2) => match (args[0].to_vec(), &args[1]) {
            (Some(ks), Term::Map(m)) => {
                let mut nm = (**m).clone();
                for k in ks { nm.remove(&OrdTerm(k)); }
                Ok(Term::Map(Rc::new(nm)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("map", 2) => match &args[1] {
            Term::Map(m) => {
                let entries: Vec<(Term, Term)> = m.iter().map(|(k, v)| (k.0.clone(), v.clone())).collect();
                let mut nm = BTreeMap::new();
                for (k, v) in entries {
                    match vm.call_fun_sync(proc_idx, &args[0], &[k.clone(), v]) {
                        Ok(nv) => { nm.insert(OrdTerm(k), nv); }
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
        ("del_element", 2) => match &args[1] {
            Term::Map(m) => {
                let mut nm = (**m).clone();
                nm.remove(&OrdTerm(args[0].clone()));
                Ok(Term::Map(Rc::new(nm)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("size", 1) => match &args[0] {
            Term::Map(m) => Ok(Term::Int(m.len() as i128)),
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

// Shared binary search primitives used by the OTP binary and string modules.
fn binary_search_bif(vm: &mut Vm, f: &str, args: &[Term]) -> Result<Term, Exc> {
    let pattern = &args[if f == "compile_pattern" { 0 } else { 1 }];
    let raw = match pattern {
        Term::Tuple(t) if t.len() == 2 && matches!(t[0], Term::Atom(a) if vm.atoms.get(a) == "kylix_pattern") => &t[1],
        other => other,
    };
    let items = match raw {
        Term::Bin(_) => vec![raw.clone()],
        _ => raw.to_vec().ok_or_else(|| vm.make_error("badarg"))?,
    };
    if items.is_empty() { return Err(vm.make_error("badarg")); }
    let mut patterns = Vec::new();
    for item in items {
        match item {
            Term::Bin(b) if b.bit_len > 0 && b.bit_len % 8 == 0 => patterns.push(b.to_bytes_aligned()),
            _ => return Err(vm.make_error("badarg")),
        }
    }
    if f == "compile_pattern" {
        return Ok(Term::tuple(vec![Term::Atom(vm.intern("kylix_pattern")),raw.clone()]));
    }
    let data = match &args[0] {
        Term::Bin(b) if b.bit_len % 8 == 0 => b.to_bytes_aligned(),
        _ => return Err(vm.make_error("badarg")),
    };
    let (mut start, mut end) = (0, data.len());
    let mut global = f == "matches";
    let (mut trim,mut trim_all) = (false,false);
    if let Some(options) = args.get(2) {
        for opt in options.to_vec().ok_or_else(|| vm.make_error("badarg"))? {
            match opt {
                Term::Atom(a) if f == "split" => match vm.atoms.get(a) {
                    "global" => global = true,
                    "trim" => trim = true,
                    "trim_all" => trim_all = true,
                    _ => return Err(vm.make_error("badarg")),
                },
                Term::Tuple(t) if t.len() == 2 && matches!(t[0], Term::Atom(a) if vm.atoms.get(a) == "scope") => {
                    if let Term::Tuple(range) = &t[1] {
                        if let [Term::Int(pos), Term::Int(len)] = range.as_slice() {
                            if let Some(last) = pos.checked_add(*len) {
                                let (a,b) = ((*pos).min(last),(*pos).max(last));
                                if a >= 0 && b <= data.len() as i128 {
                                    (start,end) = (a as usize,b as usize);
                                    continue;
                                }
                            }
                        }
                    }
                    return Err(vm.make_error("badarg"));
                }
                _ => return Err(vm.make_error("badarg")),
            }
        }
    }
    let mut out = Vec::new();
    let mut prev = 0;
    let bin = |s: &[u8]| Term::Bin(BinVal::from_bytes(s.to_vec()));
    while start < end {
        let size = patterns.iter().filter(|pat| data[start..end].starts_with(pat))
            .map(Vec::len).max().unwrap_or(0);
        if size == 0 { start += 1; continue; }
        if f == "split" {
            if !trim_all || start > prev { out.push(bin(&data[prev..start])); }
        } else {
            let position = Term::tuple(vec![Term::Int(start as i128), Term::Int(size as i128)]);
            if f == "match" { return Ok(position); }
            out.push(position);
        }
        start += size;
        prev = start;
        if !global { break; }
    }
    if f == "match" { return Ok(Term::Atom(vm.intern("nomatch"))); }
    if f == "split" {
        if !trim_all || prev < data.len() { out.push(bin(&data[prev..])); }
        if trim {
            while matches!(out.last(),Some(Term::Bin(b)) if b.bit_len == 0) { out.pop(); }
        }
    }
    Ok(Term::list(out))
}

fn bif_binary(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("list_to_bin", 1) => {
            let mut bytes = Vec::new();
            match collect_iolist(&args[0], &mut bytes) {
                Ok(()) => Ok(Term::Bin(BinVal::from_bytes(bytes))),
                Err(()) => Err(vm.make_error("badarg")),
            }
        }
        ("referenced_byte_size", 1) => match &args[0] {
            Term::Bin(b) => Ok(Term::Int(b.bytes.len() as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("encode_unsigned" | "decode_unsigned", 1 | 2) => {
            let little = match args.get(1) {
                None => false,
                Some(Term::Atom(a)) if vm.atoms.get(*a) == "big" => false,
                Some(Term::Atom(a)) if vm.atoms.get(*a) == "little" => true,
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            if f == "encode_unsigned" {
                match args[0].as_bigint() {
                    Some(n) if !n.neg => Ok(Term::Bin(BinVal::from_bytes(
                        if little { n.to_le_bytes() } else { n.to_be_unsigned_bytes() }))),
                    _ => Err(vm.make_error("badarg")),
                }
            } else {
                match &args[0] {
                    Term::Bin(b) if b.bit_len % 8 == 0 => {
                        let mut bytes = b.to_bytes_aligned();
                        if little { bytes.reverse(); }
                        Ok(Term::from_bigint(BigInt::from_be_unsigned(&bytes)))
                    }
                    _ => Err(vm.make_error("badarg")),
                }
            }
        }
        ("longest_common_prefix" | "longest_common_suffix", 1) => {
            let bins = args[0].to_vec().and_then(|items| items.iter().map(|v| match v {
                Term::Bin(b) if b.bit_len % 8 == 0 => Some(b.to_bytes_aligned()),
                _ => None,
            }).collect::<Option<Vec<_>>>());
            match bins {
                Some(mut bins) if !bins.is_empty() => {
                    if f == "longest_common_suffix" { for b in &mut bins { b.reverse(); } }
                    let n = bins[1..].iter().fold(bins[0].len(), |n,b|
                        bins[0][..n].iter().zip(b).take_while(|(x,y)| x == y).count());
                    Ok(Term::Int(n as i128))
                }
                _ => Err(vm.make_error("badarg")),
            }
        }
        ("copy", 1) => Ok(args[0].clone()),
        ("copy", 2) => match (&args[0], &args[1]) {
            (Term::Bin(b), Term::Int(n)) if b.bit_len % 8 == 0 && *n >= 0 => {
                let src = b.to_bytes_aligned();
                let mut out = Vec::with_capacity(src.len() * (*n as usize));
                for _ in 0..(*n as usize) { out.extend_from_slice(&src); }
                Ok(Term::Bin(BinVal::from_bytes(out)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("at", 2) => match (&args[0], &args[1]) {
            (Term::Bin(b), Term::Int(i)) if b.bit_len % 8 == 0 && *i >= 0 => {
                let bytes = b.to_bytes_aligned();
                if (*i as usize) < bytes.len() { Ok(Term::Int(bytes[*i as usize] as i128)) } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("first", 1) => match &args[0] {
            Term::Bin(b) if b.bit_len >= 8 => Ok(Term::Int(b.to_bytes_aligned()[0] as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("last", 1) => match &args[0] {
            Term::Bin(b) if b.bit_len >= 8 && b.bit_len % 8 == 0 => {
                let bytes = b.to_bytes_aligned();
                Ok(Term::Int(*bytes.last().unwrap() as i128))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("part", 2) => match (&args[0], &args[1]) {
            (Term::Bin(b), Term::Tuple(t)) if t.len() == 2 => binary_part_impl(vm,b,&t[0],&t[1]),
            _ => Err(vm.make_error("badarg")),
        },
        ("part", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Bin(b), Term::Int(pos), Term::Int(len)) if b.bit_len % 8 == 0 => {
                let bytes = b.to_bytes_aligned();
                let (s, e) = if *len >= 0 { (*pos, *pos + *len) } else { (*pos + *len, *pos) };
                if s >= 0 && e >= s && (e as usize) <= bytes.len() {
                    Ok(Term::Bin(BinVal::from_bytes(bytes[s as usize..e as usize].to_vec())))
                } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("compile_pattern", 1) | ("match" | "matches" | "split", 2 | 3) =>
            binary_search_bif(vm, f, args),
        ("replace", 3) | ("replace", 4) => match (&args[0], &args[1], &args[2]) {
            (Term::Bin(b), Term::Bin(pat), Term::Bin(rep)) => {
                let hay = b.to_bytes_aligned();
                let p = pat.to_bytes_aligned();
                let r = rep.to_bytes_aligned();
                let opts = if args.len() == 4 { args[3].to_vec().unwrap_or_default() } else { vec![] };
                let global = opts.iter().any(|o| matches!(o, Term::Atom(a) if vm.atoms.get(*a) == "global"));
                let mut out = Vec::new();
                if p.is_empty() {
                    out = hay;
                } else {
                    let mut i = 0;
                    let mut done = false;
                    while i < hay.len() {
                        if !done && i + p.len() <= hay.len() && &hay[i..i + p.len()] == p.as_slice() {
                            out.extend_from_slice(&r);
                            i += p.len();
                            if !global { done = true; }
                        } else {
                            out.push(hay[i]);
                            i += 1;
                        }
                    }
                }
                Ok(Term::Bin(BinVal::from_bytes(out)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("encode_hex", 1) | ("encode_hex", 2) => match &args[0] {
            Term::Bin(b) if b.bit_len % 8 == 0 => {
                let lower = if args.len() == 2 {
                    match &args[1] {
                        Term::Atom(a) if vm.atoms.get(*a) == "lowercase" => true,
                        Term::Atom(a) if vm.atoms.get(*a) == "uppercase" => false,
                        _ => return Some(Err(vm.make_error("badarg"))),
                    }
                } else {
                    false
                };
                let hex_chars: &[u8; 16] = if lower { b"0123456789abcdef" } else { b"0123456789ABCDEF" };
                let raw = b.to_bytes_aligned();
                let mut out = Vec::with_capacity(raw.len() * 2);
                for byte in raw {
                    out.push(hex_chars[(byte >> 4) as usize]);
                    out.push(hex_chars[(byte & 0x0f) as usize]);
                }
                Ok(Term::Bin(BinVal::from_bytes(out)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("decode_hex", 1) => match &args[0] {
            Term::Bin(b) if b.bit_len % 8 == 0 => {
                let raw = b.to_bytes_aligned();
                if raw.len() % 2 != 0 {
                    return Some(Err(vm.make_error("badarg")));
                }
                let mut out = Vec::with_capacity(raw.len() / 2);
                for pair in raw.chunks_exact(2) {
                    let hi = (pair[0] as char).to_digit(16);
                    let lo = (pair[1] as char).to_digit(16);
                    match (hi, lo) {
                        (Some(h), Some(l)) => out.push(((h << 4) | l) as u8),
                        _ => return Some(Err(vm.make_error("badarg"))),
                    }
                }
                Ok(Term::Bin(BinVal::from_bytes(out)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn decode_unicode_input(term: &Term, in_latin1: bool, out: &mut String) -> Result<(), (bool, Term)> {
    match term {
        Term::Nil => Ok(()),
        Term::Int(cp) if *cp >= 0 && *cp <= 0x10FFFF => {
            if let Some(ch) = char::from_u32(*cp as u32) {
                out.push(ch);
                Ok(())
            } else {
                Err((false, Term::list(vec![term.clone()])))
            }
        }
        Term::Bin(b) if b.bit_len % 8 == 0 => {
            let bytes = b.to_bytes_aligned();
            if in_latin1 {
                for byte in bytes {
                    out.push(char::from(byte));
                }
                Ok(())
            } else {
                match std::str::from_utf8(&bytes) {
                    Ok(s) => out.push_str(s),
                    Err(e) => {
                        let valid = e.valid_up_to();
                        if valid > 0 {
                            if let Ok(s) = std::str::from_utf8(&bytes[..valid]) {
                                out.push_str(s);
                            }
                        }
                        let rest = Term::Bin(BinVal::from_bytes(bytes[valid..].to_vec()));
                        return Err((e.error_len().is_none(), rest));
                    }
                }
                Ok(())
            }
        }
        Term::Cons(_) => {
            let mut cur = term;
            loop {
                match cur {
                    Term::Nil => return Ok(()),
                    Term::Cons(cell) => {
                        decode_unicode_input(&cell.0, in_latin1, out)?;
                        cur = &cell.1;
                    }
                    other => return decode_unicode_input(other, in_latin1, out),
                }
            }
        }
        _ => Err((false, term.clone())),
    }
}

fn bif_unicode(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("bin_is_7bit", 1) => match &args[0] {
            Term::Bin(b) if b.bit_len % 8 == 0 => Ok(b_atom(vm, b.to_bytes_aligned().is_ascii())),
            _ => Err(vm.make_error("badarg")),
        },
        ("characters_to_list", 1) | ("characters_to_list", 2) => {
            if !matches!(args[0], Term::Bin(_) | Term::Nil | Term::Cons(_)) {
                return Some(Err(vm.make_error("badarg")));
            }
            let in_latin1 = args.len() == 2 && matches!(&args[1], Term::Atom(a) if vm.atoms.get(*a) == "latin1");
            let mut s = String::new();
            match decode_unicode_input(&args[0], in_latin1, &mut s) {
                Ok(()) => Ok(Term::string(&s)),
                Err((incomplete, rest)) => {
                    let tag = if incomplete { "incomplete" } else { "error" };
                    Ok(Term::tuple(vec![Term::Atom(vm.intern(tag)), Term::string(&s), rest]))
                }
            }
        }
        ("characters_to_binary", 1) | ("characters_to_binary", 2) | ("characters_to_binary", 3) => {
            if !matches!(args[0], Term::Bin(_) | Term::Nil | Term::Cons(_)) {
                return Some(Err(vm.make_error("badarg")));
            }
            let in_latin1 = args.len() >= 2 && matches!(&args[1], Term::Atom(a) if vm.atoms.get(*a) == "latin1");
            let mut s = String::new();
            match decode_unicode_input(&args[0], in_latin1, &mut s) {
                Ok(()) => {
                    if args.len() < 3 {
                        Ok(Term::Bin(BinVal::from_bytes(s.into_bytes())))
                    } else {
                        match &args[2] {
                            Term::Atom(a) if matches!(vm.atoms.get(*a), "utf8" | "unicode") => {
                                Ok(Term::Bin(BinVal::from_bytes(s.into_bytes())))
                            }
                            Term::Atom(a) if vm.atoms.get(*a) == "latin1" => {
                                let mut out = Vec::with_capacity(s.len());
                                for (idx, ch) in s.char_indices() {
                                    if (ch as u32) <= 255 {
                                        out.push(ch as u8);
                                    } else {
                                        let rest = Term::Bin(BinVal::from_bytes(s[idx..].as_bytes().to_vec()));
                                        return Some(Ok(Term::tuple(vec![
                                            Term::Atom(vm.intern("error")),
                                            Term::Bin(BinVal::from_bytes(out)),
                                            rest,
                                        ])));
                                    }
                                }
                                Ok(Term::Bin(BinVal::from_bytes(out)))
                            }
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
                                Ok(Term::Bin(BinVal::from_bytes(out)))
                            }
                            _ => Err(vm.make_error("badarg")),
                        }
                    }
                }
                Err((incomplete, rest)) => {
                    let tag = if incomplete { "incomplete" } else { "error" };
                    Ok(Term::tuple(vec![
                        Term::Atom(vm.intern(tag)),
                        Term::Bin(BinVal::from_bytes(s.into_bytes())),
                        rest,
                    ]))
                }
            }
        }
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

// OTP's string module consumes a numeric prefix and keeps the unparsed tail.
fn number_prefix(vm: &mut Vm, input: &Term, radix: Option<u32>) -> Term {
    let error = |vm: &mut Vm, name| {
        let reason = Term::Atom(vm.intern(name));
        if radix.is_some() { reason } else { Term::tuple(vec![Term::Atom(vm.intern("error")),reason]) }
    };
    let Some(chars) = input.to_vec() else { return error(vm,"not_a_list"); };
    let text: String = chars.iter().map_while(|t| match t {
        Term::Int(n) if (0..128).contains(n) => Some(*n as u8 as char),
        _ => None,
    }).collect();
    let bytes = text.as_bytes();
    let sign = |i| usize::from(matches!(bytes.get(i),Some(b'+' | b'-')));
    let mut end = sign(0);
    let first = end;
    let base = radix.unwrap_or(10);
    while end < bytes.len() && (bytes[end] as char).is_digit(base) { end += 1; }
    if first == end { return error(vm, if radix.is_some() { "no_integer" } else { "no_float" }); }
    let value = if radix.is_some() {
        Term::from_bigint(BigInt::from_radix_str(&text[..end],base).unwrap())
    } else {
        if !matches!(bytes.get(end),Some(b'.' | b',')) { return error(vm,"no_float"); }
        end += 1;
        let frac = end;
        while end < bytes.len() && bytes[end].is_ascii_digit() { end += 1; }
        if frac == end { return error(vm,"no_float"); }
        if matches!(bytes.get(end),Some(b'e' | b'E')) {
            let exp = end + 1 + sign(end + 1);
            let mut next = exp;
            while next < bytes.len() && bytes[next].is_ascii_digit() { next += 1; }
            if next > exp { end = next; }
        }
        match text[..end].replace(',',".").parse::<f64>() {
            Ok(v) if v.is_finite() => Term::Float(v),
            _ => return error(vm,"no_float"),
        }
    };
    Term::tuple(vec![value,Term::list(chars[end..].to_vec())])
}

fn bif_string(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    let wrap_like = |orig: &Term, s: String| -> Term {
        if matches!(orig, Term::Bin(_)) { Term::Bin(BinVal::from_bytes(s.into_bytes())) } else { Term::string(&s) }
    };
    Some(match (f, args.len()) {
        ("list_to_float", 1) => Ok(number_prefix(vm, &args[0], None)),
        ("len", 1) => match term_to_utf8_string(&args[0]) {
            Ok(s) => Ok(Term::Int(s.chars().count() as i128)),
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("substr", 2) | ("sub_string", 2) => match (term_to_utf8_string(&args[0]), &args[1]) {
            (Ok(s), Term::Int(start)) if *start >= 1 => {
                let chars: Vec<char> = s.chars().collect();
                let st = (*start as usize - 1).min(chars.len());
                let res: String = chars[st..].iter().collect();
                Ok(Term::string(&res))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("substr", 3) => match (term_to_utf8_string(&args[0]), &args[1], &args[2]) {
            (Ok(s), Term::Int(start), Term::Int(len)) if *start >= 1 && *len >= 0 => {
                let chars: Vec<char> = s.chars().collect();
                let st = (*start as usize - 1).min(chars.len());
                let en = (st + *len as usize).min(chars.len());
                let res: String = chars[st..en].iter().collect();
                Ok(Term::string(&res))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("sub_string", 3) => match (term_to_utf8_string(&args[0]), &args[1], &args[2]) {
            (Ok(s), Term::Int(start), Term::Int(stop)) if *start >= 1 && *stop >= *start => {
                let chars: Vec<char> = s.chars().collect();
                let st = (*start as usize - 1).min(chars.len());
                let en = (*stop as usize).min(chars.len());
                let res: String = chars[st..en].iter().collect();
                Ok(Term::string(&res))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("slice", 2) | ("slice", 3) => match (term_to_utf8_string(&args[0]), &args[1]) {
            (Ok(s), Term::Int(start)) if *start >= 0 => {
                let chars: Vec<char> = s.chars().collect();
                let st = (*start as usize).min(chars.len());
                let en = if args.len() == 3 {
                    match &args[2] {
                        Term::Int(l) if *l >= 0 => (st + *l as usize).min(chars.len()),
                        _ => chars.len(),
                    }
                } else { chars.len() };
                let res: String = chars[st..en].iter().collect();
                Ok(wrap_like(&args[0], res))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("to_lower", 1) | ("lowercase", 1) => match &args[0] {
            Term::Int(c) => {
                let ch = char::from_u32(*c as u32).map(|ch| ch.to_lowercase().next().unwrap_or(ch) as i128).unwrap_or(*c);
                Ok(Term::Int(ch))
            }
            _ => match term_to_utf8_string(&args[0]) {
                Ok(s) => Ok(wrap_like(&args[0], s.to_lowercase())),
                Err(()) => Err(vm.make_error("badarg")),
            },
        },
        ("to_upper", 1) | ("uppercase", 1) => match &args[0] {
            Term::Int(c) => {
                let ch = char::from_u32(*c as u32).map(|ch| ch.to_uppercase().next().unwrap_or(ch) as i128).unwrap_or(*c);
                Ok(Term::Int(ch))
            }
            _ => match term_to_utf8_string(&args[0]) {
                Ok(s) => Ok(wrap_like(&args[0], s.to_uppercase())),
                Err(()) => Err(vm.make_error("badarg")),
            },
        },
        ("strip", 1) | ("trim", 1) => match term_to_utf8_string(&args[0]) {
            Ok(s) => Ok(wrap_like(&args[0], s.trim().to_string())),
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("trim", 2) => match (term_to_utf8_string(&args[0]), &args[1]) {
            (Ok(s), Term::Atom(d)) => {
                let r = match vm.atoms.get(*d) {
                    "leading" => s.trim_start(),
                    "trailing" => s.trim_end(),
                    _ => s.trim(),
                };
                Ok(wrap_like(&args[0], r.to_string()))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("trim", 3) => match (term_to_utf8_string(&args[0]), &args[1], term_to_utf8_string(&args[2])) {
            (Ok(s), Term::Atom(d), Ok(cs)) => {
                let chars: Vec<char> = cs.chars().collect();
                let r = match vm.atoms.get(*d) {
                    "leading" => s.trim_start_matches(|c| chars.contains(&c)),
                    "trailing" => s.trim_end_matches(|c| chars.contains(&c)),
                    _ => s.trim_matches(|c| chars.contains(&c)),
                };
                Ok(wrap_like(&args[0], r.to_string()))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("chr", 2) => match (term_to_utf8_string(&args[0]), &args[1]) {
            (Ok(s), Term::Int(ch)) => {
                let target = char::from_u32(*ch as u32).unwrap_or('\0');
                let pos = s.chars().position(|c| c == target).map(|i| (i + 1) as i128).unwrap_or(0);
                Ok(Term::Int(pos))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("str", 2) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1])) {
            (Ok(s), Ok(sub)) => {
                let pos = s.find(&sub).map(|bi| (s[..bi].chars().count() + 1) as i128).unwrap_or(0);
                Ok(Term::Int(pos))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("left", 2) => match (term_to_utf8_string(&args[0]), &args[1]) {
            (Ok(s), Term::Int(n)) if *n >= 0 => {
                let mut cs: Vec<char> = s.chars().take(*n as usize).collect();
                while cs.len() < *n as usize { cs.push(' '); }
                Ok(Term::string(&cs.into_iter().collect::<String>()))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("right", 2) => match (term_to_utf8_string(&args[0]), &args[1]) {
            (Ok(s), Term::Int(n)) if *n >= 0 => {
                let cs: Vec<char> = s.chars().collect();
                let mut res = Vec::new();
                if cs.len() < *n as usize {
                    for _ in 0..(*n as usize - cs.len()) { res.push(' '); }
                    res.extend(cs);
                } else {
                    res.extend_from_slice(&cs[cs.len() - *n as usize..]);
                }
                Ok(Term::string(&res.into_iter().collect::<String>()))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("tokens", 2) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1])) {
            (Ok(s), Ok(seps)) => {
                let sep_chars: Vec<char> = seps.chars().collect();
                let toks: Vec<Term> = s.split(|c| sep_chars.contains(&c))
                    .filter(|p| !p.is_empty())
                    .map(Term::string).collect();
                Ok(Term::list(toks))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("join", 2) => match (args[0].to_vec(), term_to_utf8_string(&args[1])) {
            (Some(list), Ok(sep)) => {
                let parts: Vec<String> = list.iter().filter_map(|t| term_to_utf8_string(t).ok()).collect();
                Ok(Term::string(&parts.join(&sep)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("split", 2) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1])) {
            (Ok(s), Ok(pat)) => {
                let parts: Vec<Term> = s.splitn(2, &pat).map(|p| wrap_like(&args[0], p.to_string())).collect();
                Ok(Term::list(parts))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("split", 3) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1]), &args[2]) {
            (Ok(s), Ok(pat), Term::Atom(a)) if vm.atoms.get(*a) == "all" => {
                let parts: Vec<Term> = s.split(&pat).map(|p| wrap_like(&args[0], p.to_string())).collect();
                Ok(Term::list(parts))
            }
            (Ok(s), Ok(pat), _) => {
                let parts: Vec<Term> = s.splitn(2, &pat).map(|p| wrap_like(&args[0], p.to_string())).collect();
                Ok(Term::list(parts))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("replace", 3) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1]), term_to_utf8_string(&args[2])) {
            (Ok(s), Ok(pat), Ok(rep)) => {
                if let Some(pos) = s.find(&pat) {
                    let parts = vec![wrap_like(&args[0], s[..pos].to_string()), wrap_like(&args[2], rep), wrap_like(&args[0], s[pos + pat.len()..].to_string())];
                    Ok(Term::list(parts))
                } else {
                    Ok(Term::list(vec![args[0].clone()]))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("replace", 4) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1]), term_to_utf8_string(&args[2]), &args[3]) {
            (Ok(s), Ok(pat), Ok(rep), Term::Atom(w)) if vm.atoms.get(*w) == "all" => {
                let segs: Vec<&str> = s.split(&pat).collect();
                let mut out = Vec::new();
                for (i, seg) in segs.iter().enumerate() {
                    if i > 0 { out.push(wrap_like(&args[2], rep.clone())); }
                    out.push(wrap_like(&args[0], (*seg).to_string()));
                }
                Ok(Term::list(out))
            }
            (Ok(s), Ok(pat), Ok(rep), _) => {
                if let Some(pos) = s.find(&pat) {
                    let parts = vec![wrap_like(&args[0], s[..pos].to_string()), wrap_like(&args[2], rep), wrap_like(&args[0], s[pos + pat.len()..].to_string())];
                    Ok(Term::list(parts))
                } else {
                    Ok(Term::list(vec![args[0].clone()]))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("find", 2) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1])) {
            (Ok(s), Ok(pat)) => match s.find(&pat) {
                Some(idx) => Ok(wrap_like(&args[0], s[idx..].to_string())),
                None => Ok(Term::Atom(vm.intern("nomatch"))),
            },
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_proplists(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("is_defined", 2) => match args[1].to_vec() {
            Some(list) => {
                let found = list.iter().any(|item| match item {
                    Term::Tuple(t) if t.len() >= 1 => term_eq_exact(&t[0], &args[0]),
                    other => term_eq_exact(other, &args[0]),
                });
                Ok(b_atom(vm, found))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("lookup", 2) => match args[1].to_vec() {
            Some(list) => {
                for item in list {
                    match &item {
                        Term::Tuple(t) if t.len() >= 1 && term_eq_exact(&t[0], &args[0]) => return Some(Ok(item)),
                        other if term_eq_exact(other, &args[0]) => return Some(Ok(Term::tuple(vec![args[0].clone(), b_atom(vm, true)]))),
                        _ => {}
                    }
                }
                Ok(Term::Atom(vm.intern("none")))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("delete", 2) => match args[1].to_vec() {
            Some(list) => {
                let kept: Vec<Term> = list.into_iter().filter(|item| match item {
                    Term::Tuple(t) if t.len() >= 1 => !term_eq_exact(&t[0], &args[0]),
                    other => !term_eq_exact(other, &args[0]),
                }).collect();
                Ok(Term::list(kept))
            }
            None => Err(vm.make_error("badarg")),
        },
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
        ("split", 1) => match term_to_utf8_string(&args[0]) {
            Ok(s) => {
                let is_bin = matches!(args[0], Term::Bin(_));
                let mut parts: Vec<Term> = Vec::new();
                if s.starts_with('/') {
                    parts.push(if is_bin { Term::Bin(BinVal::from_bytes(b"/".to_vec())) } else { Term::string("/") });
                }
                for seg in s.split('/').filter(|x| !x.is_empty()) {
                    parts.push(if is_bin { Term::Bin(BinVal::from_bytes(seg.as_bytes().to_vec())) } else { Term::string(seg) });
                }
                Ok(Term::list(parts))
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("extension", 1) => match term_to_utf8_string(&args[0]) {
            Ok(s) => {
                let ext = Path::new(&s).extension().map(|e| format!(".{}", e.to_string_lossy())).unwrap_or_default();
                let res = if matches!(args[0], Term::Bin(_)) { Term::Bin(BinVal::from_bytes(ext.into_bytes())) } else { Term::string(&ext) };
                Ok(res)
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("rootname", 1) => match term_to_utf8_string(&args[0]) {
            Ok(s) => {
                let p = Path::new(&s);
                let res_s = match (p.parent(), p.file_stem()) {
                    (Some(par), Some(st)) if !par.as_os_str().is_empty() => par.join(st).to_string_lossy().to_string(),
                    (_, Some(st)) => st.to_string_lossy().to_string(),
                    _ => s,
                };
                let res = if matches!(args[0], Term::Bin(_)) { Term::Bin(BinVal::from_bytes(res_s.into_bytes())) } else { Term::string(&res_s) };
                Ok(res)
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn io_err_to_posix_atom(e: &std::io::Error) -> &'static str {
    match e.raw_os_error() {
        Some(1) => "eperm",
        Some(2) => "enoent",
        Some(13) => "eacces",
        Some(17) => "eexist",
        Some(20) => "enotdir",
        Some(21) => "eisdir",
        Some(22) => "einval",
        Some(28) => "enospc",
        Some(30) => "erofs",
        Some(39) => "eexist",
        _ => match e.kind() {
            std::io::ErrorKind::NotFound => "enoent",
            std::io::ErrorKind::PermissionDenied => "eacces",
            std::io::ErrorKind::AlreadyExists => "eexist",
            _ => "enoent",
        },
    }
}

fn bif_file(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("native_name_encoding", 0) => Ok(Term::Atom(vm.intern("utf8"))),
        ("read_file", 1) => match term_to_utf8_string(&args[0]) {
            Ok(path) => match fs::read(&path) {
                Ok(bytes) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Bin(BinVal::from_bytes(bytes))])),
                Err(e) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(io_err_to_posix_atom(&e)))])),
            },
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("write_file", 2) => match term_to_utf8_string(&args[0]) {
            Ok(path) => {
                let mut buf = Vec::new();
                match collect_iolist(&args[1], &mut buf) {
                    Ok(()) => match fs::write(&path, &buf) {
                        Ok(()) => Ok(Term::Atom(vm.intern("ok"))),
                        Err(e) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(io_err_to_posix_atom(&e)))])),
                    },
                    Err(()) => Err(vm.make_error("badarg")),
                }
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("get_cwd", 0) => match std::env::current_dir() {
            Ok(p) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string(&p.to_string_lossy())])),
            Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enoent"))])),
        },
        ("list_dir", 1) => {
            let p_res = match &args[0] {
                Term::Atom(a) => Ok(vm.atoms.get(*a).to_string()),
                other => term_to_utf8_string(other),
            };
            match p_res {
                Ok(path) => match fs::read_dir(&path) {
                    Ok(rd) => {
                        let mut names = Vec::new();
                        for e in rd.flatten() {
                            names.push(Term::string(&e.file_name().to_string_lossy()));
                        }
                        Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::list(names)]))
                    }
                    Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enoent"))])),
                },
                Err(()) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
            }
        }
        ("make_dir", 1) => {
            let p_res = match &args[0] {
                Term::Atom(a) => Ok(vm.atoms.get(*a).to_string()),
                other => term_to_utf8_string(other),
            };
            match p_res {
                Ok(p) => match fs::create_dir(&p) {
                    Ok(()) => Ok(Term::Atom(vm.intern("ok"))),
                    Err(e) => {
                        let err_a = io_err_to_posix_atom(&e);
                        Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(err_a))]))
                    }
                },
                Err(()) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
            }
        }
        ("read_link" | "read_link_all", 1) => {
            let p_res = match &args[0] {
                Term::Atom(a) => Ok(vm.atoms.get(*a).to_string()),
                other => term_to_utf8_string(other),
            };
            match p_res {
                Ok(p) => match fs::read_link(&p) {
                    Ok(target) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string(&target.to_string_lossy())])),
                    Err(e) => {
                        let err_a = match e.kind() {
                            std::io::ErrorKind::NotFound => "enoent",
                            _ => "einval",
                        };
                        Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(err_a))]))
                    }
                },
                Err(()) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
            }
        }
        ("del_dir", 1) => match term_to_utf8_string(&args[0]) {
            Ok(p) => match fs::remove_dir(&p) {
                Ok(()) => Ok(Term::Atom(vm.intern("ok"))),
                Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enoent"))])),
            },
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("delete", 1) => match term_to_utf8_string(&args[0]) {
            Ok(p) => match fs::remove_file(&p) {
                Ok(()) => Ok(Term::Atom(vm.intern("ok"))),
                Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enoent"))])),
            },
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("copy", 2) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1])) {
            (Ok(src), Ok(dst)) => match fs::copy(&src, &dst) {
                Ok(n) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(n as i128)])),
                Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enoent"))])),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("read_file_info" | "read_link_info", 1 | 2) => {
            let p_res = match &args[0] {
                Term::Atom(a) => Ok(vm.atoms.get(*a).to_string()),
                other => term_to_utf8_string(other),
            };
            match p_res {
            Ok(p) => {
                let meta_res = if f == "read_link_info" { fs::symlink_metadata(&p) } else { fs::metadata(&p) };
                match meta_res {
                    Ok(meta) => {
                        let ftype = if meta.file_type().is_symlink() { "symlink" } else if meta.is_dir() { "directory" } else if meta.is_file() { "regular" } else { "other" };
                        let mtime = meta.modified().ok()
                            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                            .map(|d| epoch_secs_to_datetime(d.as_secs() as i64))
                            .unwrap_or_else(current_datetime_tuple);
                        let mode_val: i128 = {
                            #[cfg(unix)]
                            {
                                use std::os::unix::fs::PermissionsExt;
                                meta.permissions().mode() as i128
                            }
                            #[cfg(not(unix))]
                            { 0o644 }
                        };
                        let rec = Term::tuple(vec![
                            Term::Atom(vm.intern("file_info")),
                            Term::Int(meta.len() as i128),
                            Term::Atom(vm.intern(ftype)),
                            Term::Atom(vm.intern("read_write")),
                            mtime.clone(),
                            mtime.clone(),
                            mtime,
                            Term::Int(mode_val),
                            Term::Int(1),
                            Term::Int(0),
                            Term::Int(0),
                            Term::Int(0),
                            Term::Int(0),
                            Term::Int(0),
                        ]);
                        Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), rec]))
                    }
                    Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enoent"))])),
                }
            }
            Err(()) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
        }
        }
        ("open", 2) => {
            let p_res = match &args[0] {
                Term::Atom(a) => Ok(vm.atoms.get(*a).to_string()),
                other => term_to_utf8_string(other),
            };
            match (p_res, args[1].to_vec()) {
                (Ok(path), Some(modes)) => {
                    let mut read = false;
                    let mut write = false;
                    let mut append = false;
                    for m in modes {
                        if let Term::Atom(a) = m {
                            match vm.atoms.get(a) {
                                "read" => read = true,
                                "write" => write = true,
                                "append" => { write = true; append = true; }
                                _ => {}
                            }
                        }
                    }
                    if !read && !write { read = true; }
                    let mut oo = OpenOptions::new();
                    oo.read(read).write(write).create(write).append(append).truncate(!read && write && !append);
                    match oo.open(&path) {
                        Ok(file) => {
                            let id = vm.next_port;
                            vm.next_port += 1;
                            vm.file_handles.insert(id, file);
                            Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Port(id)]))
                        }
                        Err(e) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(io_err_to_posix_atom(&e)))])),
                    }
                }
                _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
            }
        }
        ("close", 1) => {
            if let Term::Port(id) = args[0] { vm.file_handles.remove(&id); }
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("write", 2) => match &args[0] {
            Term::Port(id) => {
                let mut buf = Vec::new();
                if collect_iolist(&args[1], &mut buf).is_err() { return Some(Err(vm.make_error("badarg"))); }
                if let Some(fh) = vm.file_handles.get_mut(id) {
                    match fh.write_all(&buf) {
                        Ok(()) => Ok(Term::Atom(vm.intern("ok"))),
                        Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("eio"))])),
                    }
                } else { Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("ebadf"))])) }
            }
            _ => Ok(Term::Atom(vm.intern("ok"))),
        },
        ("read", 2) => match (&args[0], &args[1]) {
            (Term::Port(id), Term::Int(n)) if *n >= 0 => {
                if let Some(fh) = vm.file_handles.get_mut(id) {
                    let mut buf = vec![0u8; *n as usize];
                    match fh.read(&mut buf) {
                        Ok(0) => Ok(Term::Atom(vm.intern("eof"))),
                        Ok(k) => {
                            buf.truncate(k);
                            Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Bin(BinVal::from_bytes(buf))]))
                        }
                        Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("eio"))])),
                    }
                } else { Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("ebadf"))])) }
            }
            _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
        },
        ("pread", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Port(id), Term::Int(pos), Term::Int(len)) if *pos >= 0 && *len >= 0 => {
                if let Some(fh) = vm.file_handles.get_mut(id) {
                    let _ = fh.seek(SeekFrom::Start(*pos as u64));
                    let mut buf = vec![0u8; *len as usize];
                    match fh.read(&mut buf) {
                        Ok(0) => Ok(Term::Atom(vm.intern("eof"))),
                        Ok(k) => {
                            buf.truncate(k);
                            Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Bin(BinVal::from_bytes(buf))]))
                        }
                        Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("eio"))])),
                    }
                } else { Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("ebadf"))])) }
            }
            _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
        },
        ("read_line", 1) => match &args[0] {
            Term::Port(id) => {
                if let Some(fh) = vm.file_handles.get_mut(id) {
                    let mut buf = Vec::new();
                    let mut byte = [0u8; 1];
                    loop {
                        match fh.read(&mut byte) {
                            Ok(0) => break,
                            Ok(_) => {
                                buf.push(byte[0]);
                                if byte[0] == b'\n' { break; }
                            }
                            Err(_) => return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("eio"))]))),
                        }
                    }
                    if buf.is_empty() {
                        Ok(Term::Atom(vm.intern("eof")))
                    } else {
                        Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Bin(BinVal::from_bytes(buf))]))
                    }
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("ebadf"))]))
                }
            }
            _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
        },
        ("pwrite", 3) => match (&args[0], &args[1]) {
            (Term::Port(id), Term::Int(pos)) if *pos >= 0 => {
                let mut buf = Vec::new();
                if collect_iolist(&args[2], &mut buf).is_err() {
                    return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])));
                }
                if let Some(fh) = vm.file_handles.get_mut(id) {
                    let _ = fh.seek(SeekFrom::Start(*pos as u64));
                    match fh.write_all(&buf) {
                        Ok(()) => Ok(Term::Atom(vm.intern("ok"))),
                        Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("eio"))])),
                    }
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("ebadf"))]))
                }
            }
            _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
        },
        ("pread", 2) => match (&args[0], args[1].to_vec()) {
            (Term::Port(id), Some(locs)) => {
                let eof_a = vm.intern("eof");
                if let Some(fh) = vm.file_handles.get_mut(id) {
                    let mut out = Vec::new();
                    for loc in locs {
                        let Term::Tuple(t) = loc else {
                            return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])));
                        };
                        if t.len() != 2 {
                            return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])));
                        }
                        let (Term::Int(pos), Term::Int(len)) = (&t[0], &t[1]) else {
                            return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])));
                        };
                        if *pos < 0 || *len < 0 {
                            return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])));
                        }
                        let _ = fh.seek(SeekFrom::Start(*pos as u64));
                        let mut buf = vec![0u8; *len as usize];
                        match fh.read(&mut buf) {
                            Ok(0) => out.push(Term::Atom(eof_a)),
                            Ok(k) => { buf.truncate(k); out.push(Term::Bin(BinVal::from_bytes(buf))); }
                            Err(_) => return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("eio"))]))),
                        }
                    }
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::list(out)]))
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("ebadf"))]))
                }
            }
            _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
        },
        ("pwrite", 2) => match (&args[0], args[1].to_vec()) {
            (Term::Port(id), Some(locs)) => {
                if let Some(fh) = vm.file_handles.get_mut(id) {
                    for loc in locs {
                        let Term::Tuple(t) = loc else {
                            return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])));
                        };
                        if t.len() != 2 {
                            return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])));
                        }
                        let Term::Int(pos) = t[0] else {
                            return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])));
                        };
                        if pos < 0 {
                            return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])));
                        }
                        let mut buf = Vec::new();
                        if collect_iolist(&t[1], &mut buf).is_err() {
                            return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])));
                        }
                        let _ = fh.seek(SeekFrom::Start(pos as u64));
                        if fh.write_all(&buf).is_err() {
                            return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("eio"))])));
                        }
                    }
                    Ok(Term::Atom(vm.intern("ok")))
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("ebadf"))]))
                }
            }
            _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
        },
        ("set_cwd", 1) => {
            let p_res = match &args[0] {
                Term::Atom(a) => Ok(vm.atoms.get(*a).to_string()),
                other => term_to_utf8_string(other),
            };
            match p_res {
                Ok(p) => match std::env::set_current_dir(&p) {
                    Ok(()) => Ok(Term::Atom(vm.intern("ok"))),
                    Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enoent"))])),
                },
                Err(()) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
            }
        }
        ("rename", 2) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1])) {
            (Ok(src), Ok(dst)) => match fs::rename(&src, &dst) {
                Ok(()) => Ok(Term::Atom(vm.intern("ok"))),
                Err(e) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(io_err_to_posix_atom(&e)))])),
            },
            _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
        },
        ("format_error", 1) => {
            let msg = match &args[0] {
                Term::Atom(a) => match vm.atoms.get(*a) {
                    "enoent" => "no such file or directory".to_string(),
                    "eexist" => "file already exists".to_string(),
                    "eacces" => "permission denied".to_string(),
                    "enotdir" => "not a directory".to_string(),
                    "eisdir" => "illegal operation on a directory".to_string(),
                    "einval" => "invalid argument".to_string(),
                    "badarg" => "bad argument".to_string(),
                    "enotsup" => "operation not supported".to_string(),
                    other => format!("unknown POSIX error: {}", other),
                },
                other => format!("unknown POSIX error: {}", format_term(other, &vm.atoms)),
            };
            Ok(Term::string(&msg))
        }
        ("path_eval", 2) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enoent"))])),
        ("altname", 1) =>
            Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enotsup"))])),
        ("get_cwd", 1) =>
            Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))])),
        ("list_dir_all", 1) => return bif_file(vm, "list_dir", args),
        ("del_dir_r", 1) => {
            let p_res = match &args[0] {
                Term::Atom(a) => Ok(vm.atoms.get(*a).to_string()),
                other => term_to_utf8_string(other),
            };
            match p_res {
                Ok(p) => match fs::remove_dir_all(&p) {
                    Ok(()) => Ok(Term::Atom(vm.intern("ok"))),
                    Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enoent"))])),
                },
                Err(()) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
            }
        }
        ("delete", 2) => return bif_file(vm, "delete", &args[..1]),
        ("copy", 3) => return bif_file(vm, "copy", &args[..2]),
        ("make_link", 2) => {
            let s1 = match &args[0] { Term::Atom(a) => Ok(vm.atoms.get(*a).to_string()), o => term_to_utf8_string(o) };
            let s2 = match &args[1] { Term::Atom(a) => Ok(vm.atoms.get(*a).to_string()), o => term_to_utf8_string(o) };
            match (s1, s2) {
                (Ok(a), Ok(b)) => match fs::hard_link(&a, &b) {
                    Ok(()) => Ok(Term::Atom(vm.intern("ok"))),
                    Err(e) => {
                        let ea = if e.kind() == std::io::ErrorKind::AlreadyExists { "eexist" } else { "enoent" };
                        Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(ea))]))
                    }
                },
                _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
            }
        }
        ("make_symlink", 2) => {
            let s1 = match &args[0] { Term::Atom(a) => Ok(vm.atoms.get(*a).to_string()), o => term_to_utf8_string(o) };
            let s2 = match &args[1] { Term::Atom(a) => Ok(vm.atoms.get(*a).to_string()), o => term_to_utf8_string(o) };
            match (s1, s2) {
                (Ok(a), Ok(b)) => {
                    #[cfg(unix)]
                    let res = std::os::unix::fs::symlink(&a, &b);
                    #[cfg(not(unix))]
                    let res: std::io::Result<()> = Err(std::io::Error::new(std::io::ErrorKind::Unsupported, "enotsup"));
                    match res {
                        Ok(()) => Ok(Term::Atom(vm.intern("ok"))),
                        Err(e) => {
                            let ea = if e.kind() == std::io::ErrorKind::AlreadyExists { "eexist" } else { "enoent" };
                            Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(ea))]))
                        }
                    }
                }
                _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
            }
        }
        ("change_mode" | "change_group", 2) | ("change_owner", 2 | 3) => {
            let p_res = match &args[0] {
                Term::Atom(a) => Ok(vm.atoms.get(*a).to_string()),
                other => term_to_utf8_string(other),
            };
            match p_res {
                Ok(p) if Path::new(&p).exists() => Ok(Term::Atom(vm.intern("ok"))),
                Ok(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enoent"))])),
                Err(()) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
            }
        }
        ("datasync", 1) | ("advise", 4) | ("allocate", 3) => match &args[0] {
            Term::Port(id) if vm.file_handles.contains_key(id) => Ok(Term::Atom(vm.intern("ok"))),
            _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
        },
        ("sync", 1) | ("truncate", 1) | ("write_file_info", 2) => Ok(Term::Atom(vm.intern("ok"))),
        ("position", 2) => match &args[0] {
            Term::Port(id) => {
                if let Some(fh) = vm.file_handles.get_mut(id) {
                    let seek_res = match &args[1] {
                        Term::Atom(a) if vm.atoms.get(*a) == "cur" => fh.seek(SeekFrom::Current(0)),
                        Term::Atom(a) if vm.atoms.get(*a) == "bof" => fh.seek(SeekFrom::Start(0)),
                        Term::Atom(a) if vm.atoms.get(*a) == "eof" => fh.seek(SeekFrom::End(0)),
                        Term::Int(n) if *n >= 0 => fh.seek(SeekFrom::Start(*n as u64)),
                        Term::Tuple(t) if t.len() == 2 => match (&t[0], &t[1]) {
                            (Term::Atom(a), Term::Int(n)) if vm.atoms.get(*a) == "bof" && *n >= 0 => fh.seek(SeekFrom::Start(*n as u64)),
                            (Term::Atom(a), Term::Int(n)) if vm.atoms.get(*a) == "cur" => fh.seek(SeekFrom::Current(*n as i64)),
                            (Term::Atom(a), Term::Int(n)) if vm.atoms.get(*a) == "eof" => fh.seek(SeekFrom::End(*n as i64)),
                            _ => return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))]))),
                        },
                        _ => return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))]))),
                    };
                    match seek_res {
                        Ok(pos) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(pos as i128)])),
                        Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))])),
                    }
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("ebadf"))]))
                }
            }
            _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))])),
        },
        _ => return None,
    })
}

fn bif_filelib(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("is_regular", 1) => match term_to_utf8_string(&args[0]) {
            Ok(p) => Ok(b_atom(vm, Path::new(&p).is_file())),
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("is_dir", 1) => match term_to_utf8_string(&args[0]) {
            Ok(p) => Ok(b_atom(vm, Path::new(&p).is_dir())),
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
        ("last_modified", 1) => match term_to_utf8_string(&args[0]) {
            Ok(p) => match fs::metadata(&p).and_then(|m| m.modified()) {
                Ok(t) => {
                    let secs = t.duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() as i64;
                    Ok(epoch_secs_to_datetime(secs))
                }
                Err(_) => Ok(Term::Int(0)),
            },
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("fold_files", 5) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1]), is_true(&vm.atoms, &args[2])) {
            (Ok(dir), Ok(regex), Some(recursive)) => {
                let mut files = Vec::new();
                collect_files_recursive(Path::new(&dir), recursive, &mut files);
                files.sort();
                let mut acc = args[4].clone();
                for path in files {
                    let fname = path.file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
                    if simple_regex_match(&regex, &fname) {
                        let pterm = Term::string(&path.to_string_lossy());
                        match vm.call_fun_sync(proc_idx, &args[3], &[pterm, acc]) {
                            Ok(nacc) => acc = nacc,
                            Err(e) => return Some(Err(e)),
                        }
                    }
                }
                Ok(acc)
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn collect_files_recursive(dir: &Path, recursive: bool, out: &mut Vec<PathBuf>) {
    if let Ok(rd) = fs::read_dir(dir) {
        for entry in rd.flatten() {
            let p = entry.path();
            if p.is_dir() {
                if recursive { collect_files_recursive(&p, true, out); }
            } else if p.is_file() {
                out.push(p);
            }
        }
    }
}

fn bif_io(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    // In OTP-libs mode, delegate IoDevice calls (except standard_io/standard_error/user/Port)
    // to real OTP io.beam so file_io_server Pids, unknown atoms, and bad devices match OTP.
    if vm.otp_libs && !args.is_empty() {
        let is_std_or_port = match &args[0] {
            Term::Port(_) => true,
            Term::Atom(a) if matches!(vm.atoms.get(*a), "standard_io" | "standard_error" | "user") => true,
            _ => false,
        };
        if !is_std_or_port {
            match (f, args.len()) {
                ("getopts", 1) | ("setopts" | "get_line", 2) => return None,
                ("format" | "fwrite", 3) | ("put_chars" | "requests", 2) if matches!(args[0], Term::Pid(_)) => return None,
                _ => {}
            }
        }
    }
    let io_fmt_str = |vm: &Vm, t: &Term| -> Result<String, ()> {
        match t {
            Term::Atom(a) => Ok(vm.atoms.get(*a).to_string()),
            Term::Nil | Term::Cons(_) | Term::Bin(_) => term_to_utf8_string(t),
            _ => Err(()),
        }
    };
    Some(match (f, args.len()) {
        ("format", 1) | ("fwrite", 1) => {
            if let Ok(s) = io_fmt_str(vm, &args[0]) { print!("{}", s); Ok(Term::Atom(vm.intern("ok"))) }
            else { Err(vm.make_error("badarg")) }
        }
        ("format", 2) | ("fwrite", 2) => {
            if let (Ok(fmt), Some(fargs)) = (io_fmt_str(vm, &args[0]), args[1].to_vec()) {
                print!("{}", format_io(&fmt, &fargs, &vm.atoms));
                Ok(Term::Atom(vm.intern("ok")))
            } else { Err(vm.make_error("badarg")) }
        }
        ("format", 3) | ("fwrite", 3) => {
            let valid_dev = match &args[0] {
                Term::Port(_) | Term::Pid(_) => true,
                Term::Atom(a) if matches!(vm.atoms.get(*a), "standard_io" | "standard_error" | "user") => true,
                _ => false,
            };
            if !valid_dev { return Some(Err(vm.make_error("badarg"))); }
            if let (Ok(fmt), Some(fargs)) = (io_fmt_str(vm, &args[1]), args[2].to_vec()) {
                let s = format_io(&fmt, &fargs, &vm.atoms);
                match &args[0] {
                    Term::Atom(a) if vm.atoms.get(*a) == "standard_error" => eprint!("{}", s),
                    Term::Port(id) => {
                        if let Some(fh) = vm.file_handles.get_mut(id) { let _ = fh.write_all(s.as_bytes()); }
                    }
                    _ => print!("{}", s),
                }
                Ok(Term::Atom(vm.intern("ok")))
            } else { Err(vm.make_error("badarg")) }
        }
        ("put_chars", 1) => {
            let mut buf = Vec::new();
            if collect_iolist(&args[0], &mut buf).is_ok() {
                print!("{}", String::from_utf8_lossy(&buf));
                Ok(Term::Atom(vm.intern("ok")))
            } else if matches!(&args[0], Term::Nil | Term::Cons(_) | Term::Bin(_)) {
                match term_to_utf8_string(&args[0]) {
                    Ok(s) => { print!("{}", s); Ok(Term::Atom(vm.intern("ok"))) }
                    Err(()) => Err(vm.make_error("badarg")),
                }
            } else { Err(vm.make_error("badarg")) }
        }
        ("put_chars", 2) => {
            let valid_dev = match &args[0] {
                Term::Port(_) | Term::Pid(_) => true,
                Term::Atom(a) if matches!(vm.atoms.get(*a), "standard_io" | "standard_error" | "user") => true,
                _ => false,
            };
            if !valid_dev { return Some(Err(vm.make_error("badarg"))); }
            let mut buf = Vec::new();
            let ok = if collect_iolist(&args[1], &mut buf).is_ok() {
                true
            } else if matches!(&args[1], Term::Nil | Term::Cons(_) | Term::Bin(_)) {
                if let Ok(s) = term_to_utf8_string(&args[1]) {
                    buf = s.into_bytes();
                    true
                } else { false }
            } else { false };
            if ok {
                match &args[0] {
                    Term::Port(id) => {
                        if let Some(fh) = vm.file_handles.get_mut(id) { let _ = fh.write_all(&buf); }
                    }
                    _ => print!("{}", String::from_utf8_lossy(&buf)),
                }
                Ok(Term::Atom(vm.intern("ok")))
            } else { Err(vm.make_error("badarg")) }
        }
        ("nl", 0) => { println!(); Ok(Term::Atom(vm.intern("ok"))) }
        ("write", 1) => { print!("{}", format_term(&args[0], &vm.atoms)); Ok(Term::Atom(vm.intern("ok"))) }
        ("columns", 0) | ("rows", 0) | ("get_password", 0) =>
            Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enotsup"))])),
        ("printable_range", 0) => Ok(Term::Atom(vm.intern("latin1"))),
        ("getopts", 0) => {
            let kv = |vm: &mut Vm, k: &str, v: &str| Term::tuple(vec![Term::Atom(vm.intern(k)), Term::Atom(vm.intern(v))]);
            let opts = vec![
                kv(vm, "expand_fun", "false"),
                kv(vm, "echo", "false"),
                kv(vm, "line_history", "false"),
                kv(vm, "log", "none"),
                kv(vm, "binary", "false"),
                kv(vm, "encoding", "unicode"),
                kv(vm, "terminal", "false"),
                kv(vm, "stdout", "false"),
                kv(vm, "stderr", "false"),
                kv(vm, "stdin", "false"),
            ];
            Ok(Term::list(opts))
        }
        ("getopts", 1) => match &args[0] {
            Term::Port(_) | Term::Pid(_) => {
                let kv = |vm: &mut Vm, k: &str, v: &str| Term::tuple(vec![Term::Atom(vm.intern(k)), Term::Atom(vm.intern(v))]);
                Ok(Term::list(vec![kv(vm, "binary", "false"), kv(vm, "encoding", "latin1")]))
            }
            Term::Atom(a) if matches!(vm.atoms.get(*a), "standard_io" | "standard_error" | "user") => {
                let kv = |vm: &mut Vm, k: &str, v: &str| Term::tuple(vec![Term::Atom(vm.intern(k)), Term::Atom(vm.intern(v))]);
                Ok(Term::list(vec![kv(vm, "binary", "false"), kv(vm, "encoding", "unicode")]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("setopts", 1) => match args[0].to_vec() {
            Some(_) => Ok(Term::Atom(vm.intern("ok"))),
            None => Err(vm.make_error("badarg")),
        },
        ("setopts", 2) => {
            let valid_dev = match &args[0] {
                Term::Port(_) | Term::Pid(_) => true,
                Term::Atom(a) if matches!(vm.atoms.get(*a), "standard_io" | "standard_error" | "user") => true,
                _ => false,
            };
            if valid_dev && args[1].to_vec().is_some() {
                Ok(Term::Atom(vm.intern("ok")))
            } else { Err(vm.make_error("badarg")) }
        }
        ("get_line", 2) => match &args[0] {
            Term::Port(id) => {
                if let Some(fh) = vm.file_handles.get_mut(id) {
                    let mut line = Vec::new();
                    let mut b = [0u8; 1];
                    loop {
                        match fh.read(&mut b) {
                            Ok(0) => break,
                            Ok(_) => {
                                line.push(b[0]);
                                if b[0] == b'\n' { break; }
                            }
                            Err(_) => return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("eio"))]))),
                        }
                    }
                    if line.is_empty() {
                        Ok(Term::Atom(vm.intern("eof")))
                    } else {
                        Ok(Term::string(&String::from_utf8_lossy(&line)))
                    }
                } else {
                    Ok(Term::Atom(vm.intern("eof")))
                }
            }
            _ => Ok(Term::Atom(vm.intern("eof"))),
        },
        ("get_line", 1) | ("get_chars", 2) | ("fread", 2) | ("read", 1) =>
            Ok(Term::Atom(vm.intern("eof"))),
        ("parse_erl_exprs", 1) | ("parse_erl_form", 1) | ("scan_erl_exprs", 1) | ("scan_erl_form", 1) =>
            Ok(Term::tuple(vec![Term::Atom(vm.intern("eof")), Term::Int(1)])),
        ("request", 1) => match &args[0] {
            Term::Atom(a) if vm.atoms.get(*a) == "nl" => Ok(Term::Atom(vm.intern("ok"))),
            _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("request"))])),
        },
        ("requests", 1) => match args[0].to_vec() {
            Some(_) => Ok(Term::Atom(vm.intern("ok"))),
            None => Err(vm.make_error("badarg")),
        },
        ("requests", 2) => match args[1].to_vec() {
            Some(_) => Ok(Term::Atom(vm.intern("ok"))),
            None => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_io_lib(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("format", 2) | ("fwrite", 2) => match (term_to_utf8_string(&args[0]), args[1].to_vec()) {
            (Ok(fmt), Some(fargs)) => Ok(Term::list(format_io_parts(&fmt, &fargs, &vm.atoms))),
            _ => Err(vm.make_error("badarg")),
        },
        ("write", 1) => Ok(Term::string(&format_term(&args[0], &vm.atoms))),
        ("printable_list", 1) | ("deep_char_list", 1) => {
            let ok = match args[0].to_vec() {
                Some(items) => items.iter().all(|t| matches!(t, Term::Int(c) if
                    (*c >= 32 && *c <= 126) || *c == 8 || *c == 9 || *c == 10 || *c == 12 || *c == 13 || *c == 27
                    || (*c >= 160 && *c <= 0x10ffff)
                )),
                None => false,
            };
            Ok(b_atom(vm, ok))
        }
        _ => return None,
    })
}

#[cfg(unix)]
#[link(name = "m")]
extern "C" {
    fn erf(x: f64) -> f64;
    fn erfc(x: f64) -> f64;
}

fn bif_math(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    let unary: fn(f64) -> f64 = match (f, args.len()) {
        ("pi", 0) => return Some(Ok(Term::Float(std::f64::consts::PI))),
        ("tau", 0) => return Some(Ok(Term::Float(std::f64::consts::TAU))),
        ("pow" | "atan2" | "fmod", 2) => {
            let (Some(x),Some(y)) = (args[0].as_f64(),args[1].as_f64()) else {
                return Some(Err(vm.make_error("badarg")));
            };
            let result = match f {
                "pow" => x.powf(y),
                "atan2" => x.atan2(y),
                _ => x % y,
            };
            return Some(if result.is_finite() { Ok(Term::Float(result)) } else { Err(vm.make_error("badarith")) });
        }
        ("acos", 1) => f64::acos,
        ("acosh", 1) => f64::acosh,
        ("asin", 1) => f64::asin,
        ("asinh", 1) => f64::asinh,
        ("atan", 1) => f64::atan,
        ("atanh", 1) => f64::atanh,
        ("ceil", 1) => f64::ceil,
        ("cos", 1) => f64::cos,
        ("cosh", 1) => f64::cosh,
        // SAFETY: these libm functions accept all double values by value.
        #[cfg(unix)]
        ("erf", 1) => |x| unsafe { erf(x) },
        #[cfg(unix)]
        ("erfc", 1) => |x| unsafe { erfc(x) },
        ("exp", 1) => f64::exp,
        ("floor", 1) => f64::floor,
        ("log", 1) => f64::ln,
        ("log2", 1) => f64::log2,
        ("log10", 1) => f64::log10,
        ("sin", 1) => f64::sin,
        ("sinh", 1) => f64::sinh,
        ("sqrt", 1) => f64::sqrt,
        ("tan", 1) => f64::tan,
        ("tanh", 1) => f64::tanh,
        _ => return None,
    };
    Some(match args[0].as_f64().map(unary) {
        Some(x) if x.is_finite() => Ok(Term::Float(x)),
        Some(_) => Err(vm.make_error("badarith")),
        None => Err(vm.make_error("badarg")),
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
        ("load_file", 1) => match &args[0] {
            Term::Atom(m) => {
                if vm.otp_libs && matches!(
                    vm.atoms.get(*m),
                    "lists" | "erlang" | "maps" | "io" | "file" | "code" | "ets" | "os" | "string" | "binary" | "math"
                ) {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("sticky_directory"))]))
                } else if vm.ensure_module(*m).is_some() {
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
        ("add_patha", 1) | ("add_path", 1) | ("add_pathz", 1) => match term_to_utf8_string(&args[0]) {
            Ok(p) => {
                if Path::new(&p).is_dir() {
                    if f == "add_patha" { vm.code_paths.insert(0, PathBuf::from(p)); }
                    else { vm.code_paths.push(PathBuf::from(p)); }
                    Ok(b_atom(vm, true))
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("bad_directory"))]))
                }
            }
            Err(()) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("bad_directory"))])),
        },
        ("add_paths", 1) | ("add_pathsa", 1) | ("add_pathsz", 1) => match args[0].to_vec() {
            Some(ps) => {
                for pt in ps {
                    if let Ok(p) = term_to_utf8_string(&pt) {
                        if Path::new(&p).is_dir() {
                            if f == "add_pathsa" { vm.code_paths.insert(0, PathBuf::from(p)); }
                            else { vm.code_paths.push(PathBuf::from(p)); }
                        }
                    }
                }
                Ok(Term::Atom(vm.intern("ok")))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("del_path", 1) => match &args[0] {
            Term::Atom(_) => Ok(b_atom(vm, false)),
            other => match term_to_utf8_string(other) {
                Ok(p) => {
                    let pb = PathBuf::from(&p);
                    let before = vm.code_paths.len();
                    vm.code_paths.retain(|x| x != &pb);
                    Ok(b_atom(vm, vm.code_paths.len() < before))
                }
                Err(()) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("bad_name"))])),
            },
        },
        ("del_paths", 1) => match args[0].to_vec() {
            Some(ps) => {
                for pt in ps {
                    if let Ok(p) = term_to_utf8_string(&pt) {
                        let pb = PathBuf::from(&p);
                        vm.code_paths.retain(|x| x != &pb);
                    }
                }
                Ok(Term::Atom(vm.intern("ok")))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("clear_cache", 0) | ("clash", 0) => Ok(Term::Atom(vm.intern("ok"))),
        ("coverage_support", 0) => Ok(b_atom(vm, true)),
        ("set_coverage_mode", 1) => match &args[0] {
            Term::Atom(a) if matches!(vm.atoms.get(*a), "none" | "function" | "function_counters" | "line" | "line_counters") =>
                Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("stop", 0) => Err(Exc {
            class: vm.intern("exit"),
            reason: Term::tuple(vec![
                Term::Atom(vm.intern("DOWN")),
                Term::Atom(vm.intern("code_server")),
                Term::Atom(vm.intern("stop")),
            ]),
        }),
        ("get_mode", 0) => Ok(Term::Atom(vm.intern("interactive"))),
        ("get_path", 0) => Ok(Term::list(
            vm.code_paths.iter().map(|p| Term::string(&p.to_string_lossy())).collect(),
        )),
        ("root_dir", 0) => Ok(Term::string("/usr/local/lib/erlang")),
        ("lib_dir", 0) => Ok(Term::string("/usr/local/lib/erlang/lib")),
        ("lib_dir", 2) => match (&args[0], &args[1]) {
            (Term::Atom(_), Term::Atom(sub)) => match bif_code(vm, "lib_dir", &args[0..1]) {
                Some(Ok(Term::Tuple(v))) if !v.is_empty() && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "error") =>
                    Ok(Term::Tuple(v)),
                Some(Ok(dir_t)) => match term_to_utf8_string(&dir_t) {
                    Ok(dir) => Ok(Term::string(&PathBuf::from(dir).join(vm.atoms.get(*sub)).to_string_lossy())),
                    Err(()) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("bad_name"))])),
                },
                _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("bad_name"))])),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("compiler_dir", 0) => {
            let comp = Term::Atom(vm.intern("compiler"));
            match bif_code(vm, "lib_dir", &[comp]) {
                Some(Ok(Term::Tuple(_))) => Ok(Term::string("/usr/local/lib/erlang/lib/compiler")),
                Some(res) => res,
                None => Ok(Term::string("/usr/local/lib/erlang/lib/compiler")),
            }
        }
        ("all_available", 0) => {
            let mods: Vec<AtomId> = vm.mod_by_name.keys().copied().collect();
            let mut out = Vec::with_capacity(mods.len());
            for m in mods {
                let name = vm.atoms.get(m).to_string();
                let path = match bif_code(vm, "which", &[Term::Atom(m)]) {
                    Some(Ok(Term::Cons(c))) => Term::Cons(c),
                    _ => Term::string("preloaded"),
                };
                out.push(Term::tuple(vec![Term::string(&name), path, b_atom(vm, true)]));
            }
            Ok(Term::list(out))
        }
        ("module_status", 0) => {
            let loaded_a = vm.intern("loaded");
            let items: Vec<Term> = vm.mod_by_name.keys()
                .map(|&m| Term::tuple(vec![Term::Atom(m), Term::Atom(loaded_a)]))
                .collect();
            Ok(Term::list(items))
        }
        ("module_status", 1) => match &args[0] {
            Term::Atom(m) => {
                let st = if vm.mod_by_name.contains_key(m) { "loaded" } else { "not_loaded" };
                Ok(Term::Atom(vm.intern(st)))
            }
            Term::Nil => Ok(Term::Nil),
            _ => Err(vm.make_error("badarg")),
        },
        ("is_sticky", 1) => match &args[0] {
            Term::Atom(m) => Ok(b_atom(vm, matches!(
                vm.atoms.get(*m),
                "lists" | "erlang" | "maps" | "io" | "file" | "code" | "ets" | "os" | "string" | "binary" | "math"
            ))),
            _ => Err(vm.make_error("badarg")),
        },
        ("is_loaded", 1) => match &args[0] {
            Term::Atom(m) => {
                if vm.mod_by_name.contains_key(m) {
                    let loc = match bif_code(vm, "which", &[Term::Atom(*m)]) {
                        Some(Ok(p @ Term::Cons(_))) => p,
                        _ => Term::Atom(vm.intern("preloaded")),
                    };
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("file")), loc]))
                } else {
                    Ok(b_atom(vm, false))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("replace_path", 2) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("bad_name"))])),
        ("get_coverage_mode", 0) => Ok(Term::Atom(vm.intern("none"))),
        ("get_coverage_mode", 1) => match &args[0] {
            Term::Atom(_) => Ok(Term::Atom(vm.intern("none"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("reset_coverage", 1) | ("get_coverage", 2) | ("get_chunk", 2) => Err(vm.make_error("badarg")),
        ("module_md5", 1) => match &args[0] {
            Term::Atom(_) | Term::Bin(_) => Ok(Term::Atom(vm.intern("undefined"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("soft_purge", 1) | ("stick_mod", 1) | ("unstick_mod", 1) => match &args[0] {
            Term::Atom(_) => Ok(b_atom(vm, true)),
            _ => Err(vm.make_error("badarg")),
        },
        ("stick_dir", 1) | ("unstick_dir", 1) => match term_to_utf8_string(&args[0]) {
            Ok(p) if Path::new(&p).is_dir() => Ok(Term::Atom(vm.intern("ok"))),
            _ => Ok(Term::Atom(vm.intern("error"))),
        },
        ("set_path", 1) => match args[0].to_vec() {
            Some(ps) => {
                let mut new_paths = Vec::new();
                for pt in ps {
                    match term_to_utf8_string(&pt) {
                        Ok(p) => new_paths.push(PathBuf::from(p)),
                        Err(()) => return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("bad_path"))]))),
                    }
                }
                vm.code_paths = new_paths;
                Ok(b_atom(vm, true))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("get_debug_info", 1) => Ok(Term::Atom(vm.intern("none"))),
        ("atomic_load", 1) => match args[0].to_vec() {
            Some(v) if v.is_empty() => Ok(Term::Atom(vm.intern("ok"))),
            Some(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Nil])),
            None => Err(vm.make_error("badarg")),
        },
        ("which", 1) => match &args[0] {
            Term::Atom(m) => {
                let fname = format!("{}.beam", vm.atoms.get(*m));
                for dir in &vm.code_paths {
                    let p = dir.join(&fname);
                    if p.is_file() { return Some(Ok(Term::string(&p.to_string_lossy()))); }
                }
                Ok(Term::Atom(vm.intern("non_existing")))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("where_is_file", 1) => match term_to_utf8_string(&args[0]) {
            Ok(fname) => {
                for dir in &vm.code_paths {
                    let p = dir.join(&fname);
                    if p.is_file() { return Some(Ok(Term::string(&p.to_string_lossy()))); }
                }
                Ok(Term::Atom(vm.intern("non_existing")))
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("get_object_code", 1) => match &args[0] {
            Term::Atom(m) => {
                let fname = format!("{}.beam", vm.atoms.get(*m));
                for dir in &vm.code_paths {
                    let p = dir.join(&fname);
                    if let Ok(bytes) = fs::read(&p) {
                        return Some(Ok(Term::tuple(vec![
                            Term::Atom(*m),
                            Term::Bin(BinVal::from_bytes(bytes)),
                            Term::string(&p.to_string_lossy()),
                        ])));
                    }
                }
                Ok(Term::Atom(vm.intern("error")))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("modified_modules", 0) => Ok(Term::Nil),
        ("load_abs", 1) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("nofile"))])),
        ("load_abs", 2) => match &args[1] {
            Term::Atom(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("nofile"))])),
            _ => Err(vm.make_error("function_clause")),
        },
        ("get_doc", 1) => match &args[0] {
            Term::Atom(m) => {
                fn find_docs_chunk(bytes: &[u8]) -> Option<&[u8]> {
                    if bytes.len() < 12 || &bytes[0..4] != b"FOR1" || &bytes[8..12] != b"BEAM" {
                        return None;
                    }
                    let mut pos = 12usize;
                    while pos + 8 <= bytes.len() {
                        let tag = &bytes[pos..pos + 4];
                        let sz = u32::from_be_bytes([bytes[pos+4], bytes[pos+5], bytes[pos+6], bytes[pos+7]]) as usize;
                        pos += 8;
                        if pos + sz > bytes.len() { break; }
                        if tag == b"Docs" { return Some(&bytes[pos..pos + sz]); }
                        pos += (sz + 3) & !3;
                    }
                    None
                }
                let fname = format!("{}.beam", vm.atoms.get(*m));
                let mut cand_paths: Vec<PathBuf> = vm.code_paths.iter().map(|d| d.join(&fname)).collect();
                if let Ok(rd) = fs::read_dir("/usr/local/lib/erlang/lib") {
                    for e in rd.flatten() {
                        let p = e.path().join("ebin").join(&fname);
                        if p.is_file() { cand_paths.push(p); }
                    }
                }
                for p in cand_paths {
                    if let Ok(bytes) = fs::read(&p) {
                        if let Some(chunk) = find_docs_chunk(&bytes) {
                            if let Ok(doc_term) = decode_etf(chunk, &mut vm.atoms) {
                                return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), doc_term])));
                            }
                        }
                    }
                }
                Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("missing"))]))
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("priv_dir", 1) => match &args[0] {
            Term::Atom(app) => {
                let app_name = vm.atoms.get(*app).to_string();
                if let Ok(cwd) = std::env::current_dir() {
                    let p = cwd.join("priv");
                    if p.is_dir() && app_name == "ems_bus" {
                        return Some(Ok(Term::string(&p.to_string_lossy())));
                    }
                }
                for dir in &vm.code_paths {
                    if let Some(parent) = dir.parent() {
                        if parent.file_name().map(|n| n.to_string_lossy() == app_name).unwrap_or(false) {
                            let priv_p = parent.join("priv");
                            if priv_p.is_dir() { return Some(Ok(Term::string(&priv_p.to_string_lossy()))); }
                        }
                    }
                }
                if let Ok(rd) = fs::read_dir("/usr/local/lib/erlang/lib") {
                    let prefix = format!("{}-", app_name);
                    for entry in rd.flatten() {
                        let p = entry.path();
                        let name = entry.file_name().to_string_lossy().to_string();
                        if p.is_dir() && (name == app_name || name.starts_with(&prefix)) {
                            let priv_p = p.join("priv");
                            if priv_p.is_dir() { return Some(Ok(Term::string(&priv_p.to_string_lossy()))); }
                        }
                    }
                }
                if vm.otp_libs {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("bad_name"))]))
                } else {
                    Ok(Term::string("priv"))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("all_loaded", 0) => {
            let loaded: Vec<Term> = vm.mod_by_name.keys()
                .map(|&m| Term::tuple(vec![Term::Atom(m), Term::string("loaded")]))
                .collect();
            Ok(Term::list(loaded))
        }
        ("objfile_extension", 0) => Ok(Term::string(".beam")),
        ("delete", 1) => Ok(b_atom(vm, true)),
        ("purge", 1) => Ok(b_atom(vm, false)),
        ("ensure_modules_loaded", 1) => match args[0].to_vec() {
            Some(mods) => {
                let mut errs = Vec::new();
                for m in mods {
                    match m {
                        Term::Atom(a) => {
                            if vm.ensure_module(a).is_none() {
                                errs.push(Term::tuple(vec![Term::Atom(a), Term::Atom(vm.intern("nofile"))]));
                            }
                        }
                        _ => return Some(Err(vm.make_error("badarg"))),
                    }
                }
                if errs.is_empty() {
                    Ok(Term::Atom(vm.intern("ok")))
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::list(errs)]))
                }
            }
            None => Err(vm.make_error("badarg")),
        },
        ("lib_dir", 1) => match &args[0] {
            Term::Atom(app) => {
                let app_name = vm.atoms.get(*app).to_string();
                let prefix = format!("{}-", app_name);
                let mut roots: Vec<PathBuf> = Vec::new();
                if let Ok(erl_libs) = std::env::var("ERL_LIBS") {
                    for part in erl_libs.split(':').filter(|s| !s.is_empty()) {
                        roots.push(PathBuf::from(part));
                    }
                }
                if let Some(otp_lib) = std::env::var_os("KYLIX_OTP_LIB") {
                    roots.push(PathBuf::from(otp_lib));
                }
                roots.push(PathBuf::from("/usr/local/lib/erlang/lib"));
                for root in roots {
                    if let Ok(rd) = fs::read_dir(&root) {
                        for entry in rd.flatten() {
                            let path = entry.path();
                            if !path.is_dir() { continue; }
                            let name = entry.file_name().to_string_lossy().to_string();
                            if name == app_name || name.starts_with(&prefix) {
                                return Some(Ok(Term::string(&path.to_string_lossy())));
                            }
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

thread_local! {
    static ETS_DUP_BAGS: std::cell::RefCell<std::collections::HashSet<u64>> =
        std::cell::RefCell::new(std::collections::HashSet::new());
}

fn bif_ets(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("new", 2) => match (&args[0], args[1].to_vec()) {
            (Term::Atom(name), Some(opts)) => {
                let mut named = false;
                let mut keypos = 1usize;
                let mut is_bag = false;
                let mut is_dup_bag = false;
                let mut ordered = false;
                let mut protection = vm.intern("protected");
                for o in opts {
                    match o {
                        Term::Atom(a) if vm.atoms.get(a) == "named_table" => named = true,
                        Term::Atom(a) if vm.atoms.get(a) == "ordered_set" => { ordered = true; is_bag = false; is_dup_bag = false; }
                        Term::Atom(a) if vm.atoms.get(a) == "bag" => { is_bag = true; is_dup_bag = false; ordered = false; }
                        Term::Atom(a) if vm.atoms.get(a) == "duplicate_bag" => { is_bag = true; is_dup_bag = true; ordered = false; }
                        Term::Atom(a) if vm.atoms.get(a) == "set" => { is_bag = false; is_dup_bag = false; ordered = false; }
                        Term::Atom(a) if matches!(vm.atoms.get(a), "public" | "protected" | "private") => protection = a,
                        Term::Tuple(t) if t.len() == 2 => {
                            if let (Term::Atom(k), Term::Int(p)) = (&t[0], &t[1]) {
                                if vm.atoms.get(*k) == "keypos" {
                                    if *p < 1 || *p > 0xffffff { return Some(Err(vm.make_error("badarg"))); }
                                    keypos = *p as usize;
                                }
                            }
                        }
                        _ => {}
                    }
                }
                if named && vm.ets_by_name.contains_key(name) {
                    return Some(Err(vm.make_error("badarg")));
                }
                let id = vm.next_ets;
                vm.next_ets += 1;
                if is_dup_bag {
                    ETS_DUP_BAGS.with(|s| { s.borrow_mut().insert(id); });
                }
                let owner = vm.procs[proc_idx].pid;
                vm.ets_tables.insert(id, EtsTable { id, name: *name, owner, keypos, is_bag, ordered, protection, rows: Vec::new() });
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
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                let items = match &args[1] {
                    Term::Tuple(_) => vec![args[1].clone()],
                    _ => args[1].to_vec().unwrap_or_default(),
                };
                if let Some(tab) = vm.ets_tables.get_mut(&id) {
                    let kp = tab.keypos - 1;
                    let dup_bag = ETS_DUP_BAGS.with(|s| s.borrow().contains(&id));
                    for row in items {
                        if !tab.is_bag {
                            if let Term::Tuple(rt) = &row {
                                if rt.len() > kp {
                                    let k = &rt[kp];
                                    tab.rows.retain(|r| !matches!(r, Term::Tuple(t) if t.len() > kp && term_eq_exact(&t[kp], k)));
                                }
                            }
                        } else if !dup_bag {
                            if tab.rows.iter().any(|r| term_eq_exact(r, &row)) {
                                continue;
                            }
                        }
                        tab.rows.push(row);
                    }
                    Ok(b_atom(vm, true))
                } else { Err(vm.make_error("badarg")) }
            } else { Err(vm.make_error("badarg")) }
        }
        ("insert_new", 2) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                let items = match &args[1] {
                    Term::Tuple(_) => vec![args[1].clone()],
                    _ => args[1].to_vec().unwrap_or_default(),
                };
                if let Some(tab) = vm.ets_tables.get_mut(&id) {
                    let kp = tab.keypos - 1;
                    for row in &items {
                        if let Term::Tuple(rt) = row {
                            if rt.len() > kp {
                                let k = &rt[kp];
                                if tab.rows.iter().any(|r| matches!(r, Term::Tuple(t) if t.len() > kp && term_eq_exact(&t[kp], k))) {
                                    return Some(Ok(b_atom(vm, false)));
                                }
                            }
                        }
                    }
                    for row in items { tab.rows.push(row); }
                    Ok(b_atom(vm, true))
                } else { Err(vm.make_error("badarg")) }
            } else { Err(vm.make_error("badarg")) }
        }
        ("member" | "lookup" | "delete_object", 2) | ("lookup_element", 3 | 4) => {
            let Some(tab) = resolve_ets_id(vm,&args[0]).and_then(|id| vm.ets_tables.get_mut(&id)) else {
                return Some(Err(vm.make_error("badarg")));
            };
            let kp = tab.keypos - 1;
            if f == "delete_object" {
                if !matches!(&args[1],Term::Tuple(t) if t.len() > kp) {
                    return Some(Err(vm.make_error("badarg")));
                }
                tab.rows.retain(|r| !term_eq_exact(r,&args[1]));
                return Some(Ok(b_atom(vm,true)));
            }
            let mut matches = tab.rows.iter().filter(|r| matches!(r, Term::Tuple(t)
                if t.len() > kp && term_cmp(&t[kp],&args[1],!tab.ordered) == std::cmp::Ordering::Equal));
            match f {
                "member" => {
                    let found = matches.next().is_some();
                    Ok(b_atom(vm,found))
                }
                "lookup" => Ok(Term::list(matches.cloned().collect())),
                _ => {
                    let index = match args[2] {
                        Term::Int(i) if i > 0 && i <= 0xffffff => i as usize - 1,
                        _ => return Some(Err(vm.make_error("badarg"))),
                    };
                    let mut values = Vec::new();
                    for row in matches {
                        if let Term::Tuple(t) = row {
                            let Some(value) = t.get(index) else { return Some(Err(vm.make_error("badarg"))); };
                            values.push(value.clone());
                        }
                    }
                    if values.is_empty() { args.get(3).cloned().ok_or_else(|| vm.make_error("badarg")) }
                    else if tab.is_bag { Ok(Term::list(values)) }
                    else { Ok(values.remove(0)) }
                }
            }
        }
        ("whereis", 1) => match args[0] {
            Term::Atom(a) => Ok(match vm.ets_by_name.get(&a) {
                Some(id) => Term::Ref(*id),
                None => Term::Atom(vm.intern("undefined")),
            }),
            _ => Err(vm.make_error("badarg")),
        },
        ("rename", 2) => {
            let Some(id) = resolve_ets_id(vm,&args[0]) else { return Some(Err(vm.make_error("badarg"))); };
            let Term::Atom(name) = args[1] else { return Some(Err(vm.make_error("badarg"))); };
            let Some(tab) = vm.ets_tables.get_mut(&id) else { return Some(Err(vm.make_error("badarg"))); };
            let named = vm.ets_by_name.get(&tab.name) == Some(&id);
            if named {
                if vm.ets_by_name.get(&name).is_some_and(|other| *other != id) {
                    return Some(Err(vm.make_error("badarg")));
                }
                vm.ets_by_name.remove(&tab.name);
                vm.ets_by_name.insert(name,id);
            }
            tab.name = name;
            Ok(if named { Term::Atom(name) } else { Term::Ref(id) })
        }
        ("update_element", 3 | 4) => {
            let Some(tab) = resolve_ets_id(vm,&args[0]).and_then(|id| vm.ets_tables.get_mut(&id)) else {
                return Some(Err(vm.make_error("badarg")));
            };
            if tab.is_bag { return Some(Err(vm.make_error("badarg"))); }
            let kp = tab.keypos - 1;
            let index = tab.rows.iter().position(|r| matches!(r,Term::Tuple(t)
                if t.len() > kp && term_cmp(&t[kp],&args[1],!tab.ordered) == std::cmp::Ordering::Equal));
            let mut row = match index.map(|i| &tab.rows[i]).or_else(|| args.get(3)) {
                Some(Term::Tuple(t)) if t.len() > kp => (**t).clone(),
                None => return Some(Ok(b_atom(vm,false))),
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            if index.is_none() { row[kp] = args[1].clone(); }
            let updates = match &args[2] {
                Term::Tuple(_) => vec![args[2].clone()],
                v => match v.to_vec() {
                    Some(items) => items,
                    None => return Some(Err(vm.make_error("badarg"))),
                },
            };
            for update in updates {
                let Term::Tuple(t) = update else { return Some(Err(vm.make_error("badarg"))); };
                match t.as_slice() {
                    [Term::Int(p),value] if *p > 0 && *p <= row.len() as i128 && *p != tab.keypos as i128 =>
                        row[*p as usize - 1] = value.clone(),
                    _ => return Some(Err(vm.make_error("badarg"))),
                }
            }
            match index {
                Some(i) => tab.rows[i] = Term::tuple(row),
                None => tab.rows.push(Term::tuple(row)),
            }
            Ok(b_atom(vm,true))
        }
        ("take", 2) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                if let Some(tab) = vm.ets_tables.get_mut(&id) {
                    let kp = tab.keypos - 1;
                    let mut taken = Vec::new();
                    tab.rows.retain(|r| {
                        if matches!(r, Term::Tuple(t) if t.len() > kp && term_eq_exact(&t[kp], &args[1])) {
                            taken.push(r.clone());
                            false
                        } else { true }
                    });
                    Ok(Term::list(taken))
                } else { Err(vm.make_error("badarg")) }
            } else { Err(vm.make_error("badarg")) }
        }
        ("update_counter", 3) | ("update_counter", 4) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                let default_pos = vm.ets_tables.get(&id).map(|t| t.keypos + 1).unwrap_or(2);
                let (pos, incr) = match &args[2] {
                    Term::Int(inc) => (default_pos, *inc),
                    Term::Tuple(v) if v.len() >= 2 => {
                        let p = match v[0] { Term::Int(n) => n as usize, _ => default_pos };
                        let i = match v[1] { Term::Int(n) => n, _ => 1 };
                        (p, i)
                    }
                    _ => (default_pos, 1i128),
                };
                if let Some(tab) = vm.ets_tables.get_mut(&id) {
                    let kp = tab.keypos - 1;
                    for r in &mut tab.rows {
                        if let Term::Tuple(t) = r {
                            if t.len() > kp && term_eq_exact(&t[kp], &args[1]) && t.len() >= pos {
                                if let Term::Int(cur) = t[pos - 1] {
                                    let nv = cur + incr;
                                    let mut v = (**t).clone();
                                    v[pos - 1] = Term::Int(nv);
                                    *r = Term::tuple(v);
                                    return Some(Ok(Term::Int(nv)));
                                }
                            }
                        }
                    }
                    if args.len() == 4 {
                        if let Term::Tuple(def) = &args[3] {
                            let mut v = (**def).clone();
                            let nv = if v.len() >= pos {
                                if let Term::Int(cur) = v[pos - 1] {
                                    v[pos - 1] = Term::Int(cur + incr);
                                    cur + incr
                                } else { incr }
                            } else { incr };
                            tab.rows.push(Term::tuple(v));
                            return Some(Ok(Term::Int(nv)));
                        }
                    }
                    Err(vm.make_error("badarg"))
                } else { Err(vm.make_error("badarg")) }
            } else { Err(vm.make_error("badarg")) }
        }
        ("delete", 1) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                let caller = vm.procs[proc_idx].pid;
                if let Some(tab) = vm.ets_tables.get(&id) {
                    if tab.owner != 0 && tab.owner != caller && vm.atoms.get(tab.protection) != "public" {
                        return Some(Err(vm.make_error("badarg")));
                    }
                }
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
        ("delete_all_objects", 1) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                if let Some(tab) = vm.ets_tables.get_mut(&id) {
                    tab.rows.clear();
                    Ok(b_atom(vm, true))
                } else { Err(vm.make_error("badarg")) }
            } else { Err(vm.make_error("badarg")) }
        }
        ("first" | "first_lookup" | "last" | "last_lookup", 1)
        | ("next" | "next_lookup" | "prev" | "prev_lookup", 2) => {
            let Some(tab) = resolve_ets_id(vm,&args[0]).and_then(|id| vm.ets_tables.get(&id)) else {
                return Some(Err(vm.make_error("badarg")));
            };
            let kp = tab.keypos - 1;
            let mut keys: Vec<&Term> = Vec::new();
            for r in &tab.rows {
                if let Term::Tuple(t) = r {
                    if let Some(k) = t.get(kp) {
                        if !keys.iter().any(|ek| term_eq_exact(ek, k)) {
                            keys.push(k);
                        }
                    }
                }
            }
            if tab.ordered { keys.sort_by(|a,b| term_cmp(a,b,false)); }
            if tab.ordered && (f.starts_with("last") || f.starts_with("prev")) { keys.reverse(); }
            let key = if args.len() == 1 {
                keys.first().copied()
            } else if tab.ordered {
                let order = if f.starts_with("prev") { std::cmp::Ordering::Less } else { std::cmp::Ordering::Greater };
                keys.into_iter().find(|k| term_cmp(k,&args[1],false) == order)
            } else {
                let Some(pos) = keys.iter().position(|k| term_eq_exact(k,&args[1])) else {
                    return Some(Err(vm.make_error("badarg")));
                };
                keys.into_iter().skip(pos+1).find(|k| !term_eq_exact(k,&args[1]))
            };
            match key {
                None => Ok(Term::Atom(vm.intern("$end_of_table"))),
                Some(k) if f.ends_with("_lookup") => {
                    let rows = tab.rows.iter().filter(|r| matches!(r,Term::Tuple(t)
                        if t.len() > kp && term_eq_exact(&t[kp],k))).cloned().collect();
                    Ok(Term::tuple(vec![k.clone(),Term::list(rows)]))
                }
                Some(k) => Ok(k.clone()),
            }
        }
        ("info", 1) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                if let Some(tab) = vm.ets_tables.get(&id) {
                    let sz = tab.rows.len() as i128;
                    let nm = tab.name;
                    Ok(Term::list(vec![
                        Term::tuple(vec![Term::Atom(vm.intern("name")), Term::Atom(nm)]),
                        Term::tuple(vec![Term::Atom(vm.intern("size")), Term::Int(sz)]),
                    ]))
                } else { Ok(Term::Atom(vm.intern("undefined"))) }
            } else { Ok(Term::Atom(vm.intern("undefined"))) }
        }
        ("info", 2) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                if let Some(tab) = vm.ets_tables.get(&id) {
                    let sz = tab.rows.len() as i128;
                    let nm = tab.name;
                    let kp = tab.keypos as i128;
                    let prot = tab.protection;
                    let typ = if tab.ordered { "ordered_set" } else if tab.is_bag { "bag" } else { "set" };
                    let named = vm.ets_by_name.get(&nm) == Some(&id);
                    if let Term::Atom(k) = args[1] {
                        match vm.atoms.get(k) {
                            "size" => return Some(Ok(Term::Int(sz))),
                            "name" => return Some(Ok(Term::Atom(nm))),
                            "memory" => return Some(Ok(Term::Int(sz * 64 + 300))),
                            "protection" => return Some(Ok(Term::Atom(prot))),
                            "type" => return Some(Ok(Term::Atom(vm.intern(typ)))),
                            "keypos" => return Some(Ok(Term::Int(kp))),
                            "named_table" => return Some(Ok(b_atom(vm, named))),
                            "id" => return Some(Ok(Term::Ref(id))),
                            "compressed" | "read_concurrency" | "write_concurrency" | "decentralized_counters" =>
                                return Some(Ok(b_atom(vm, false))),
                            _ => return Some(Ok(Term::Atom(vm.intern("undefined")))),
                        }
                    }
                }
            }
            Ok(Term::Atom(vm.intern("undefined")))
        }
        ("all", 0) => {
            let ids: Vec<Term> = vm.ets_tables.iter().map(|(&id, tab)| {
                if vm.ets_by_name.get(&tab.name) == Some(&id) { Term::Atom(tab.name) } else { Term::Ref(id) }
            }).collect();
            Ok(Term::list(ids))
        }
        ("safe_fixtable", 2) => {
            if resolve_ets_id(vm, &args[0]).is_some() && is_true(&vm.atoms, &args[1]).is_some() {
                Ok(b_atom(vm, true))
            } else {
                Err(vm.make_error("badarg"))
            }
        }
        ("is_compiled_ms", 1) => Ok(b_atom(vm, false)),
        ("setopts", 2) => {
            if resolve_ets_id(vm, &args[0]).is_some() && args[1].to_vec().is_some() {
                Ok(b_atom(vm, true))
            } else { Err(vm.make_error("badarg")) }
        }
        ("give_away", 3) => {
            if resolve_ets_id(vm, &args[0]).is_some() && matches!(args[1], Term::Pid(_)) {
                Ok(b_atom(vm, true))
            } else { Err(vm.make_error("badarg")) }
        }
        ("slot", 2) => match (resolve_ets_id(vm, &args[0]), &args[1]) {
            (Some(id), Term::Int(i)) if *i >= 0 => {
                if let Some(tab) = vm.ets_tables.get(&id) {
                    if let Some(row) = tab.rows.get(*i as usize) {
                        Ok(Term::list(vec![row.clone()]))
                    } else {
                        Ok(Term::Atom(vm.intern("$end_of_table")))
                    }
                } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("internal_request_all", 0) => {
            let ids: Vec<Term> = vm.ets_tables.iter().map(|(&id, tab)| {
                if vm.ets_by_name.get(&tab.name) == Some(&id) { Term::Atom(tab.name) } else { Term::Ref(id) }
            }).collect();
            let r = vm.next_ref;
            vm.next_ref += 1;
            let self_pid = vm.procs[proc_idx].pid;
            let msg = Term::tuple(vec![Term::Ref(r), Term::list(ids)]);
            let _ = vm.send_msg(&Term::Pid(self_pid), msg);
            Ok(Term::Ref(r))
        }
        ("match" | "match_object", 1) | ("select" | "select_reverse", 1) => match &args[0] {
            Term::Atom(a) if vm.atoms.get(*a) == "$end_of_table" => Ok(Term::Atom(*a)),
            _ => Err(vm.make_error("badarg")),
        },
        ("match" | "match_object", 3) => match (resolve_ets_id(vm, &args[0]), &args[2]) {
            (Some(id), Term::Int(lim)) if *lim > 0 => {
                let rows = vm.ets_tables.get(&id).map(|t| t.rows.clone()).unwrap_or_default();
                let mut out = Vec::new();
                for r in &rows {
                    let mut binds = BTreeMap::new();
                    if ets_match_pat(vm, &args[1], r, &mut binds) {
                        out.push(if f == "match_object" { r.clone() } else { Term::list(binds.into_values().collect()) });
                    }
                }
                if out.is_empty() {
                    Ok(Term::Atom(vm.intern("$end_of_table")))
                } else {
                    Ok(Term::tuple(vec![Term::list(out), Term::Atom(vm.intern("$end_of_table"))]))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("select" | "select_reverse", 3) => match (resolve_ets_id(vm, &args[0]), &args[2]) {
            (Some(id), Term::Int(lim)) if *lim > 0 => {
                let rows = vm.ets_tables.get(&id).map(|t| t.rows.clone()).unwrap_or_default();
                let mut res = eval_match_spec(vm, &rows, &args[1]);
                if f == "select_reverse" { res.reverse(); }
                res.truncate(*lim as usize);
                if res.is_empty() {
                    Ok(Term::Atom(vm.intern("$end_of_table")))
                } else {
                    Ok(Term::tuple(vec![Term::list(res), Term::Atom(vm.intern("$end_of_table"))]))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("match_spec_compile", 1) => match args[0].to_vec() {
            Some(clauses) if clauses.iter().all(|c| matches!(c, Term::Tuple(t) if t.len() == 3)) =>
                Ok(Term::tuple(vec![Term::Atom(vm.intern("$compiled_ms")), args[0].clone()])),
            _ => Err(vm.make_error("badarg")),
        },
        ("match_spec_run", 2) => match (args[0].to_vec(), &args[1]) {
            (Some(items), Term::Tuple(t)) if t.len() == 2 && matches!(t[0], Term::Atom(a) if vm.atoms.get(a) == "$compiled_ms") => {
                Ok(Term::list(eval_match_spec(vm, &items, &t[1])))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("match_spec_run_r", 3) => match (args[0].to_vec(), &args[1], args[2].to_vec()) {
            (Some(items), Term::Tuple(t), Some(mut acc)) if t.len() == 2 && matches!(t[0], Term::Atom(a) if vm.atoms.get(a) == "$compiled_ms") => {
                let mut res = eval_match_spec(vm, &items, &t[1]);
                res.reverse();
                res.append(&mut acc);
                Ok(Term::list(res))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("select_replace", 2) => match (resolve_ets_id(vm, &args[0]), args[1].to_vec()) {
            (Some(_), Some(_)) => Ok(Term::Int(0)),
            _ => Err(vm.make_error("badarg")),
        },
        ("internal_delete_all" | "internal_select_delete", 2) => match resolve_ets_id(vm, &args[0]) {
            Some(_) => Ok(Term::Int(0)),
            None => Err(vm.make_error("badarg")),
        },
        ("test_ms", 2) => match (&args[0], args[1].to_vec()) {
            (Term::Tuple(_), Some(clauses)) if !clauses.is_empty() && clauses.iter().all(|c| matches!(c, Term::Tuple(t) if t.len() == 3)) => {
                let res = eval_match_spec(vm, std::slice::from_ref(&args[0]), &args[1]);
                let v = res.into_iter().next().unwrap_or_else(|| b_atom(vm, false));
                Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), v]))
            }
            _ => Ok(Term::tuple(vec![
                Term::Atom(vm.intern("error")),
                Term::list(vec![Term::tuple(vec![
                    Term::Atom(vm.intern("error")),
                    Term::string("Match programs are not in a list."),
                ])]),
            ])),
        },
        ("match" | "match_object", 2) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                let rows = vm.ets_tables.get(&id).map(|t| t.rows.clone()).unwrap_or_default();
                let mut out = Vec::new();
                for r in &rows {
                    let mut binds = BTreeMap::new();
                    if ets_match_pat(vm, &args[1], r, &mut binds) {
                        out.push(if f == "match_object" { r.clone() } else { Term::list(binds.into_values().collect()) });
                    }
                }
                Ok(Term::list(out))
            } else { Err(vm.make_error("badarg")) }
        }
        ("match_delete", 2) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                let rows = vm.ets_tables.get(&id).map(|t| t.rows.clone()).unwrap_or_default();
                let kept: Vec<Term> = rows.into_iter().filter(|r| {
                    let mut binds = BTreeMap::new();
                    !ets_match_pat(vm, &args[1], r, &mut binds)
                }).collect();
                if let Some(tab) = vm.ets_tables.get_mut(&id) { tab.rows = kept; }
                Ok(b_atom(vm, true))
            } else { Err(vm.make_error("badarg")) }
        }
        ("select" | "select_count" | "select_reverse", 2) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                let rows = vm.ets_tables.get(&id).map(|t| t.rows.clone()).unwrap_or_default();
                let mut res = eval_match_spec(vm, &rows, &args[1]);
                if f == "select_reverse" { res.reverse(); }
                if f == "select_count" {
                    Ok(Term::Int(res.iter().filter(|r| is_true(&vm.atoms,r) == Some(true)).count() as i128))
                } else { Ok(Term::list(res)) }
            } else { Err(vm.make_error("badarg")) }
        }
        ("select_delete", 2) => {
            if let Some(id) = resolve_ets_id(vm, &args[0]) {
                let rows = vm.ets_tables.get(&id).map(|t| t.rows.clone()).unwrap_or_default();
                let mut deleted = 0i128;
                let mut kept = Vec::new();
                for r in rows {
                    let matched = eval_match_spec(vm, std::slice::from_ref(&r), &args[1]);
                    if matched.iter().any(|m| is_true(&vm.atoms, m) == Some(true)) {
                        deleted += 1;
                    } else {
                        kept.push(r);
                    }
                }
                if let Some(tab) = vm.ets_tables.get_mut(&id) { tab.rows = kept; }
                Ok(Term::Int(deleted))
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
        ("getenv", 0) => {
            let vars: Vec<Term> = std::env::vars()
                .map(|(k, v)| Term::string(&format!("{}={}", k, v)))
                .collect();
            Ok(Term::list(vars))
        }
        ("env", 0) => {
            let vars: Vec<Term> = std::env::vars()
                .map(|(k, v)| Term::tuple(vec![Term::string(&k), Term::string(&v)]))
                .collect();
            Ok(Term::list(vars))
        }
        ("putenv", 2) => match (term_to_utf8_string(&args[0]), term_to_utf8_string(&args[1])) {
            (Ok(k), Ok(v)) if !k.is_empty() && !k.contains('=') => {
                std::env::set_var(&k, &v);
                Ok(b_atom(vm, true))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("unsetenv", 1) => match term_to_utf8_string(&args[0]) {
            Ok(k) if !k.is_empty() && !k.contains('=') => {
                std::env::remove_var(&k);
                Ok(b_atom(vm, true))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("perf_counter", 0) => {
            let ns = vm.start_time.elapsed().as_nanos() as i128;
            Ok(Term::Int(ns))
        }
        ("perf_counter", 1) => {
            let ns = vm.start_time.elapsed().as_nanos() as i128;
            let div = match &args[0] {
                Term::Int(n) if *n > 0 => return Some(Ok(Term::Int((ns * *n) / 1_000_000_000))),
                Term::Atom(a) => match vm.atoms.get(*a) {
                    "native" | "nanosecond" => 1,
                    "microsecond" => 1_000,
                    "millisecond" => 1_000_000,
                    "second" => 1_000_000_000,
                    _ => return Some(Err(vm.make_error("badarg"))),
                },
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            Ok(Term::Int(ns / div))
        }
        ("set_signal", 2) => match (&args[0], &args[1]) {
            (Term::Atom(s), Term::Atom(o)) if matches!(vm.atoms.get(*s), "sighup" | "sigquit" | "sigabrt" | "sigalrm" | "sigterm" | "sigusr1" | "sigusr2" | "sigchld" | "sigstop" | "sigtstp")
                && matches!(vm.atoms.get(*o), "default" | "handle" | "ignore") => Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("version", 0) => {
            let rel = std::fs::read_to_string("/proc/sys/kernel/osrelease").unwrap_or_else(|_| "6.0.0".into());
            let nums: Vec<i128> = rel.trim().split(|c: char| !c.is_ascii_digit()).filter(|s| !s.is_empty()).take(3).filter_map(|s| s.parse().ok()).collect();
            if nums.len() >= 3 {
                Ok(Term::tuple(vec![Term::Int(nums[0]), Term::Int(nums[1]), Term::Int(nums[2])]))
            } else {
                Ok(Term::string(rel.trim()))
            }
        }
        ("find_executable", 1 | 2) => match term_to_utf8_string(&args[0]) {
            Ok(name) => {
                let path_str = if args.len() == 2 {
                    match term_to_utf8_string(&args[1]) { Ok(s) => s, Err(()) => return Some(Err(vm.make_error("badarg"))) }
                } else {
                    std::env::var("PATH").unwrap_or_default()
                };
                for dir in path_str.split(':') {
                    if dir.is_empty() { continue; }
                    let p = Path::new(dir).join(&name);
                    if p.is_file() { return Some(Ok(Term::string(&p.to_string_lossy()))); }
                }
                Ok(b_atom(vm, false))
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("getenv", 1 | 2) => match term_to_utf8_string(&args[0]) {
            Ok(k) => match std::env::var(&k) {
                Ok(v) => Ok(Term::string(&v)),
                Err(_) => Ok(args.get(1).cloned().unwrap_or_else(|| b_atom(vm, false))),
            },
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("system_time", 0 | 1) => return bif_erlang(vm, 0, f, args),
        ("getpid", 0) => Ok(Term::string(&std::process::id().to_string())),
        ("timestamp", 0) => {
            let d = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
            let secs = d.as_secs() as i128;
            let mega = secs / 1_000_000;
            let rem_s = secs % 1_000_000;
            let us = d.subsec_micros() as i128;
            Ok(Term::tuple(vec![Term::Int(mega), Term::Int(rem_s), Term::Int(us)]))
        }
        ("type", 0) => Ok(Term::tuple(vec![Term::Atom(vm.intern("unix")), Term::Atom(vm.intern("linux"))])),
        ("cmd", 1) => match term_to_utf8_string(&args[0]) {
            Ok(cmd) => {
                let out = std::process::Command::new("sh").arg("-c").arg(&cmd).output();
                match out {
                    Ok(o) => Ok(Term::string(&String::from_utf8_lossy(&o.stdout))),
                    Err(_) => Ok(Term::string("")),
                }
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("cmd", 2) => match (term_to_utf8_string(&args[0]), &args[1]) {
            (Ok(cmd), Term::Map(_)) => {
                let out = std::process::Command::new("sh").arg("-c").arg(&cmd).output();
                match out {
                    Ok(o) => Ok(Term::string(&String::from_utf8_lossy(&o.stdout))),
                    Err(_) => Ok(Term::string("")),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_timer(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("sleep", 1) => match &args[0] {
            Term::Int(ms) if *ms <= 0 => Ok(Term::Atom(vm.intern("ok"))),
            Term::Int(ms) => {
                if vm.procs[proc_idx].io_timed_out {
                    vm.procs[proc_idx].io_timed_out = false;
                    Ok(Term::Atom(vm.intern("ok")))
                } else {
                    let dl = Instant::now() + Duration::from_millis(*ms as u64);
                    vm.procs[proc_idx].state = ProcState::WaitingIo(IoWait::Sleep(dl));
                    Ok(Term::Atom(vm.intern("ok")))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("seconds", 1) => match &args[0] {
            Term::Int(s) => Ok(Term::Int(*s * 1000)),
            _ => Err(vm.make_error("badarg")),
        },
        ("now_diff", 2) => {
            fn to_us(t: &Term) -> Option<i128> {
                if let Term::Tuple(v) = t {
                    if v.len() == 3 {
                        if let (Term::Int(a), Term::Int(b), Term::Int(c)) = (&v[0], &v[1], &v[2]) {
                            return Some((*a * 1_000_000 + *b) * 1_000_000 + *c);
                        }
                    }
                }
                None
            }
            match (to_us(&args[0]), to_us(&args[1])) {
                (Some(t2), Some(t1)) => Ok(Term::Int(t2 - t1)),
                _ => Err(vm.make_error("badarg")),
            }
        }
        ("send_interval", 2) => match &args[0] {
            Term::Int(ms) if *ms > 0 => {
                let ref_id = vm.next_ref;
                vm.next_ref += 1;
                let dur = Duration::from_millis(*ms as u64);
                let me = Term::Pid(vm.procs[proc_idx].pid);
                vm.timers.push(VmTimer {
                    ref_id,
                    dest: me,
                    msg: args[1].clone(),
                    deadline: Instant::now() + dur,
                    interval: Some(dur),
                    is_timer_msg: false,
                });
                Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::tuple(vec![Term::Atom(vm.intern("interval")), Term::Ref(ref_id)])]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("cancel", 1) => {
            let rid = match &args[0] {
                Term::Ref(r) => Some(*r),
                Term::Tuple(v) if v.len() == 2 => if let Term::Ref(r) = v[1] { Some(r) } else { None },
                _ => None,
            };
            if let Some(r) = rid { vm.timers.retain(|t| t.ref_id != r); }
            Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Atom(vm.intern("cancel"))]))
        }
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
        Term::Pid(id) => {
            out.push(88); // NEW_PID_EXT
            out.push(119); // SMALL_ATOM_UTF8_EXT
            let node = b"nonode@nohost";
            out.push(node.len() as u8);
            out.extend_from_slice(node);
            out.extend_from_slice(&(*id as u32).to_be_bytes());
            out.extend_from_slice(&0u32.to_be_bytes());
            out.extend_from_slice(&0u32.to_be_bytes());
        }
        Term::Ref(id) => {
            out.push(90); // NEWER_REFERENCE_EXT
            out.extend_from_slice(&3u16.to_be_bytes());
            out.push(119); // SMALL_ATOM_UTF8_EXT
            let node = b"nonode@nohost";
            out.push(node.len() as u8);
            out.extend_from_slice(node);
            out.extend_from_slice(&0u32.to_be_bytes());
            out.extend_from_slice(&(*id as u32).to_be_bytes());
            out.extend_from_slice(&((*id >> 32) as u32).to_be_bytes());
            out.extend_from_slice(&0u32.to_be_bytes());
        }
        Term::Port(id) => {
            out.push(120); // V4_PORT_EXT
            out.push(119); // SMALL_ATOM_UTF8_EXT
            let node = b"nonode@nohost";
            out.push(node.len() as u8);
            out.extend_from_slice(node);
            out.extend_from_slice(&(*id as u64).to_be_bytes());
            out.extend_from_slice(&0u32.to_be_bytes());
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
        80 => {
            if *p + 4 > d.len() { return Err("ETF EOF".into()); }
            *p += 4; // uncompressed size
            let raw = zlib_decompress(&d[*p..])?;
            *p = d.len();
            let mut inner_p = 0usize;
            decode_etf_inner(&raw, &mut inner_p, atoms)
        }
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
        88 => {
            let _node = decode_etf_inner(d, p, atoms)?;
            let id = u32::from_be_bytes([d[*p], d[*p+1], d[*p+2], d[*p+3]]) as u64;
            *p += 12; // id (4) + serial (4) + creation (4)
            Ok(Term::Pid(id))
        }
        90 => {
            let len = u16::from_be_bytes([d[*p], d[*p+1]]) as usize;
            *p += 2;
            let _node = decode_etf_inner(d, p, atoms)?;
            *p += 4; // creation
            let lo = if len >= 1 { u32::from_be_bytes([d[*p], d[*p+1], d[*p+2], d[*p+3]]) as u64 } else { 0 };
            let hi = if len >= 2 { u32::from_be_bytes([d[*p+4], d[*p+5], d[*p+6], d[*p+7]]) as u64 } else { 0 };
            *p += len * 4;
            Ok(Term::Ref(lo | (hi << 32)))
        }
        120 => {
            let _node = decode_etf_inner(d, p, atoms)?;
            let id = u64::from_be_bytes([d[*p], d[*p+1], d[*p+2], d[*p+3], d[*p+4], d[*p+5], d[*p+6], d[*p+7]]);
            *p += 12; // id (8) + creation (4)
            Ok(Term::Port(id))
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
pub fn zlib_decompress(data: &[u8]) -> Result<Vec<u8>, String> {
    if data.len() < 2 { return Err("zlib too short".into()); }
    let cmf = data[0] as u16;
    let flg = data[1] as u16;
    if (cmf & 0x0f) != 8 || (cmf * 256 + flg) % 31 != 0 {
        return Err("invalid zlib header".into());
    }
    let start = if (flg & 0x20) != 0 { 6 } else { 2 };
    if start + 4 > data.len() { return Err("zlib truncated".into()); }
    let out = deflate_inflate(&data[start..data.len() - 4])?;
    let mut s1: u32 = 1;
    let mut s2: u32 = 0;
    for &b in &out {
        s1 = (s1 + b as u32) % 65521;
        s2 = (s2 + s1) % 65521;
    }
    let expected = u32::from_be_bytes([
        data[data.len() - 4],
        data[data.len() - 3],
        data[data.len() - 2],
        data[data.len() - 1],
    ]);
    if ((s2 << 16) | s1) != expected {
        return Err("zlib adler32 mismatch".into());
    }
    Ok(out)
}

fn deflate_inflate(src: &[u8]) -> Result<Vec<u8>, String> {
    struct Bits<'a> { src: &'a [u8], pos: usize, buf: u64, nbits: u32 }
    impl<'a> Bits<'a> {
        fn fill(&mut self) {
            while self.nbits <= 56 && self.pos < self.src.len() {
                self.buf |= (self.src[self.pos] as u64) << self.nbits;
                self.pos += 1;
                self.nbits += 8;
            }
        }
        fn read(&mut self, n: u32) -> Result<u32, String> {
            if n == 0 { return Ok(0); }
            if self.nbits < n { self.fill(); }
            if self.nbits < n { return Err("deflate eof".into()); }
            let v = (self.buf & ((1u64 << n) - 1)) as u32;
            self.buf >>= n;
            self.nbits -= n;
            Ok(v)
        }
        fn align(&mut self) {
            let rem = self.nbits & 7;
            self.buf >>= rem;
            self.nbits -= rem;
        }
        fn read_u16_aligned(&mut self) -> Result<u16, String> {
            let lo = self.read(8)? as u16;
            let hi = self.read(8)? as u16;
            Ok(lo | (hi << 8))
        }
    }
    struct Huff { counts: [u16; 16], syms: Vec<u16> }
    impl Huff {
        fn build(lens: &[u8]) -> Result<Self, String> {
            let mut counts = [0u16; 16];
            for &l in lens {
                if l > 15 { return Err("bad huff len".into()); }
                if l > 0 { counts[l as usize] += 1; }
            }
            let mut offs = [0usize; 16];
            let mut total = 0usize;
            for bits in 1..=15 {
                offs[bits] = total;
                total += counts[bits] as usize;
            }
            let mut syms = vec![0u16; total];
            for (sym, &l) in lens.iter().enumerate() {
                if l > 0 {
                    syms[offs[l as usize]] = sym as u16;
                    offs[l as usize] += 1;
                }
            }
            Ok(Huff { counts, syms })
        }
        fn decode(&self, br: &mut Bits) -> Result<u16, String> {
            let mut code = 0i32;
            let mut first = 0i32;
            let mut index = 0usize;
            for len in 1..=15 {
                code |= br.read(1)? as i32;
                let count = self.counts[len] as i32;
                if code - count < first {
                    return Ok(self.syms[index + (code - first) as usize]);
                }
                index += count as usize;
                first = (first + count) << 1;
                code <<= 1;
            }
            Err("invalid huffman code".into())
        }
    }
    const LEN_BASE: [u16; 29] = [
        3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258,
    ];
    const LEN_EXTRA: [u8; 29] = [
        0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0,
    ];
    const DIST_BASE: [u16; 30] = [
        1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,
        1025,1537,2049,3073,4097,6145,8193,12289,16385,24577,
    ];
    const DIST_EXTRA: [u8; 30] = [
        0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13,
    ];
    const CL_ORDER: [usize; 19] = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];

    let mut br = Bits { src, pos: 0, buf: 0, nbits: 0 };
    let mut out = Vec::new();
    loop {
        let bfinal = br.read(1)?;
        let btype = br.read(2)?;
        if btype == 0 {
            br.align();
            let len = br.read_u16_aligned()?;
            let nlen = br.read_u16_aligned()?;
            if len != !nlen { return Err("deflate stored len mismatch".into()); }
            for _ in 0..len { out.push(br.read(8)? as u8); }
        } else if btype == 1 || btype == 2 {
            let (lit_h, dist_h) = if btype == 1 {
                let mut ll = [0u8; 288];
                for i in 0..=143 { ll[i] = 8; }
                for i in 144..=255 { ll[i] = 9; }
                for i in 256..=279 { ll[i] = 7; }
                for i in 280..=287 { ll[i] = 8; }
                let dl = [5u8; 32];
                (Huff::build(&ll)?, Huff::build(&dl)?)
            } else {
                let hlit = br.read(5)? as usize + 257;
                let hdist = br.read(5)? as usize + 1;
                let hclen = br.read(4)? as usize + 4;
                let mut cl = [0u8; 19];
                for i in 0..hclen { cl[CL_ORDER[i]] = br.read(3)? as u8; }
                let cl_h = Huff::build(&cl)?;
                let mut lens = Vec::with_capacity(hlit + hdist);
                while lens.len() < hlit + hdist {
                    let sym = cl_h.decode(&mut br)?;
                    match sym {
                        0..=15 => lens.push(sym as u8),
                        16 => {
                            let prev = *lens.last().ok_or("deflate rle 16 empty")?;
                            let rep = br.read(2)? as usize + 3;
                            for _ in 0..rep { lens.push(prev); }
                        }
                        17 => {
                            let rep = br.read(3)? as usize + 3;
                            for _ in 0..rep { lens.push(0); }
                        }
                        18 => {
                            let rep = br.read(7)? as usize + 11;
                            for _ in 0..rep { lens.push(0); }
                        }
                        _ => return Err("deflate bad cl sym".into()),
                    }
                }
                (Huff::build(&lens[..hlit])?, Huff::build(&lens[hlit..hlit + hdist])?)
            };
            loop {
                let sym = lit_h.decode(&mut br)?;
                if sym < 256 {
                    out.push(sym as u8);
                } else if sym == 256 {
                    break;
                } else if sym <= 285 {
                    let li = (sym - 257) as usize;
                    let length = LEN_BASE[li] as usize + br.read(LEN_EXTRA[li] as u32)? as usize;
                    let dsym = dist_h.decode(&mut br)? as usize;
                    if dsym >= 30 { return Err("deflate bad dist".into()); }
                    let dist = DIST_BASE[dsym] as usize + br.read(DIST_EXTRA[dsym] as u32)? as usize;
                    if dist == 0 || dist > out.len() { return Err("deflate dist oob".into()); }
                    for _ in 0..length {
                        let b = out[out.len() - dist];
                        out.push(b);
                    }
                } else {
                    return Err("deflate bad sym".into());
                }
            }
        } else {
            return Err("deflate invalid btype".into());
        }
        if bfinal != 0 { break; }
    }
    Ok(out)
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
            if b.bit_len == 0 {
                "<<>>".into()
            } else if b.bit_len % 8 == 0 {
                let bytes = b.to_bytes_aligned();
                let printable = bytes.iter().all(|&x| (32..=126).contains(&x) || matches!(x, b'\n' | b'\r' | b'\t'));
                if printable {
                    let mut out = String::from("<<\"");
                    for &x in &bytes {
                        match x {
                            b'"' => out.push_str("\\\""),
                            b'\\' => out.push_str("\\\\"),
                            b'\n' => out.push_str("\\n"),
                            b'\r' => out.push_str("\\r"),
                            b'\t' => out.push_str("\\t"),
                            _ => out.push(x as char),
                        }
                    }
                    out.push_str("\">>");
                    out
                } else {
                    let parts: Vec<String> = bytes.iter().map(|x| x.to_string()).collect();
                    format!("<<{}>>", parts.join(","))
                }
            } else {
                let bytes = b.to_bytes_aligned();
                let parts: Vec<String> = bytes.iter().map(|x| x.to_string()).collect();
                format!("<<{}>>", parts.join(","))
            }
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
        Term::Port(p) => format!("#Port<0.{}>", p),
        Term::Ref(r) => format!("#Ref<0.0.0.{}>", r),
        Term::Fun(_) => "#Fun<kylix>".into(),
        _ => "#Internal".into(),
    }
}

fn format_int_base(n: i128, base: u32, upper: bool) -> String {
    let neg = n < 0;
    let mut v = n.unsigned_abs();
    if v == 0 { return "0".to_string(); }
    let digits = if upper { b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ" } else { b"0123456789abcdefghijklmnopqrstuvwxyz" };
    let mut buf = Vec::new();
    while v > 0 {
        buf.push(digits[(v % base as u128) as usize] as char);
        v /= base as u128;
    }
    if neg { buf.push('-'); }
    buf.into_iter().rev().collect()
}

fn pad_formatted(s: String, width: Option<i32>, pad: char) -> String {
    if let Some(w) = width {
        let aw = w.unsigned_abs() as usize;
        let len = s.chars().count();
        if len < aw {
            let p: String = std::iter::repeat(pad).take(aw - len).collect();
            return if w < 0 { format!("{}{}", s, p) } else { format!("{}{}", p, s) };
        }
    }
    s
}

fn format_io_parts(fmt: &str, args: &[Term], atoms: &AtomTable) -> Vec<Term> {
    let mut parts: Vec<Term> = Vec::new();
    let chars: Vec<char> = fmt.chars().collect();
    let mut i = 0;
    let mut ai = 0;
    while i < chars.len() {
        if chars[i] == '~' && i + 1 < chars.len() {
            i += 1;
            // Optional field width: -?[0-9]+
            let neg_w = if i < chars.len() && chars[i] == '-' { i += 1; true } else { false };
            let w_start = i;
            while i < chars.len() && chars[i].is_ascii_digit() { i += 1; }
            let width: Option<i32> = if i > w_start {
                let n: i32 = chars[w_start..i].iter().collect::<String>().parse().unwrap_or(0);
                Some(if neg_w { -n } else { n })
            } else { None };
            // Optional .Precision and .PadChar
            let mut prec: Option<usize> = None;
            let mut pad: char = ' ';
            if i < chars.len() && chars[i] == '.' {
                i += 1;
                let p_start = i;
                while i < chars.len() && chars[i].is_ascii_digit() { i += 1; }
                if i > p_start {
                    prec = chars[p_start..i].iter().collect::<String>().parse().ok();
                }
                if i < chars.len() && chars[i] == '.' && i + 1 < chars.len() {
                    i += 1;
                    pad = chars[i];
                    i += 1;
                }
            }
            if i < chars.len() {
                match chars[i] {
                    'n' => parts.push(Term::Int('\n' as i128)),
                    '~' => parts.push(Term::Int('~' as i128)),
                    'p' | 'w' | 'P' | 'W' => {
                        if ai < args.len() {
                            let s = pad_formatted(format_term(&args[ai], atoms), width, pad);
                            parts.push(Term::string(&s));
                            ai += 1;
                        }
                    }
                    's' => {
                        if ai < args.len() {
                            let raw = match term_to_utf8_string(&args[ai]) {
                                Ok(s) => s,
                                Err(()) => format_term(&args[ai], atoms),
                            };
                            let s = pad_formatted(raw, width, pad);
                            parts.push(Term::string(&s));
                            ai += 1;
                        }
                    }
                    'B' | 'b' => {
                        let upper = chars[i] == 'B';
                        if ai < args.len() {
                            let base = prec.unwrap_or(10).clamp(2, 36) as u32;
                            let raw = match &args[ai] {
                                Term::Int(n) => format_int_base(*n, base, upper),
                                other => format_term(other, atoms),
                            };
                            let s = pad_formatted(raw, width, pad);
                            parts.push(Term::string(&s));
                            ai += 1;
                        }
                    }
                    'c' => {
                        if ai < args.len() {
                            if let Term::Int(n) = &args[ai] {
                                let ch = char::from_u32(*n as u32).unwrap_or('?');
                                let cnt = prec.unwrap_or(1);
                                let raw: String = std::iter::repeat(ch).take(cnt).collect();
                                parts.push(Term::string(&pad_formatted(raw, width, pad)));
                            }
                            ai += 1;
                        }
                    }
                    other => {
                        parts.push(Term::Int('~' as i128));
                        parts.push(Term::Int(other as i128));
                    }
                }
                i += 1;
            }
        } else {
            parts.push(Term::Int(chars[i] as i128));
            i += 1;
        }
    }
    parts
}

fn format_io(fmt: &str, args: &[Term], atoms: &AtomTable) -> String {
    let parts = format_io_parts(fmt, args, atoms);
    let mut out = String::new();
    for p in parts {
        match p {
            Term::Int(c) => if let Some(ch) = char::from_u32(c as u32) { out.push(ch); },
            other => if let Ok(s) = term_to_utf8_string(&other) { out.push_str(&s); },
        }
    }
    out
}


// ============================================================================
// 7. ETS/Mnesia Match-Spec Evaluator & Date/Time Helpers
// ============================================================================

fn ets_match_pat(vm: &Vm, pat: &Term, val: &Term, binds: &mut BTreeMap<usize, Term>) -> bool {
    match pat {
        Term::Atom(a) => {
            let s = vm.atoms.get(*a);
            if s == "_" { return true; }
            if let Some(rest) = s.strip_prefix('$') {
                if let Ok(n) = rest.parse::<usize>() {
                    if let Some(prev) = binds.get(&n) {
                        return term_eq_exact(prev, val);
                    }
                    binds.insert(n, val.clone());
                    return true;
                }
            }
            matches!(val, Term::Atom(va) if va == a)
        }
        Term::Tuple(pt) => match val {
            Term::Tuple(vt) if pt.len() == vt.len() => {
                pt.iter().zip(vt.iter()).all(|(p, v)| ets_match_pat(vm, p, v, binds))
            }
            _ => false,
        },
        Term::Cons(pc) => match val {
            Term::Cons(vc) => ets_match_pat(vm, &pc.0, &vc.0, binds) && ets_match_pat(vm, &pc.1, &vc.1, binds),
            _ => false,
        },
        _ => term_eq_exact(pat, val),
    }
}

fn eval_ms_expr(vm: &mut Vm, expr: &Term, row: &Term, binds: &BTreeMap<usize, Term>) -> Term {
    match expr {
        Term::Atom(a) => {
            let s = vm.atoms.get(*a).to_string();
            if s == "$_" { return row.clone(); }
            if s == "$$" { return Term::list(binds.values().cloned().collect()); }
            if let Some(rest) = s.strip_prefix('$') {
                if let Ok(n) = rest.parse::<usize>() {
                    if let Some(v) = binds.get(&n) { return v.clone(); }
                }
            }
            expr.clone()
        }
        Term::Tuple(v) if !v.is_empty() => {
            if let Term::Atom(op_a) = v[0] {
                let op = vm.atoms.get(op_a).to_string();
                match (op.as_str(), v.len()) {
                    ("const", 2) => return v[1].clone(),
                    ("andalso", _) => {
                        for sub in &v[1..] {
                            let r = eval_ms_expr(vm, sub, row, binds);
                            if is_true(&vm.atoms, &r) != Some(true) { return b_atom(vm, false); }
                        }
                        return b_atom(vm, true);
                    }
                    ("orelse", _) => {
                        for sub in &v[1..] {
                            let r = eval_ms_expr(vm, sub, row, binds);
                            if is_true(&vm.atoms, &r) == Some(true) { return b_atom(vm, true); }
                        }
                        return b_atom(vm, false);
                    }
                    ("not", 2) => {
                        let r = eval_ms_expr(vm, &v[1], row, binds);
                        return b_atom(vm, is_true(&vm.atoms, &r) != Some(true));
                    }
                    ("==", 3) => {
                        let a = eval_ms_expr(vm, &v[1], row, binds);
                        let b = eval_ms_expr(vm, &v[2], row, binds);
                        return b_atom(vm, term_eq_arith(&a, &b));
                    }
                    ("=:=", 3) => {
                        let a = eval_ms_expr(vm, &v[1], row, binds);
                        let b = eval_ms_expr(vm, &v[2], row, binds);
                        return b_atom(vm, term_eq_exact(&a, &b));
                    }
                    ("/=", 3) => {
                        let a = eval_ms_expr(vm, &v[1], row, binds);
                        let b = eval_ms_expr(vm, &v[2], row, binds);
                        return b_atom(vm, !term_eq_arith(&a, &b));
                    }
                    ("=/=", 3) => {
                        let a = eval_ms_expr(vm, &v[1], row, binds);
                        let b = eval_ms_expr(vm, &v[2], row, binds);
                        return b_atom(vm, !term_eq_exact(&a, &b));
                    }
                    ("<", 3) => {
                        let a = eval_ms_expr(vm, &v[1], row, binds);
                        let b = eval_ms_expr(vm, &v[2], row, binds);
                        return b_atom(vm, term_cmp(&a, &b, false) == Ordering::Less);
                    }
                    ("=<", 3) => {
                        let a = eval_ms_expr(vm, &v[1], row, binds);
                        let b = eval_ms_expr(vm, &v[2], row, binds);
                        return b_atom(vm, term_cmp(&a, &b, false) != Ordering::Greater);
                    }
                    (">", 3) => {
                        let a = eval_ms_expr(vm, &v[1], row, binds);
                        let b = eval_ms_expr(vm, &v[2], row, binds);
                        return b_atom(vm, term_cmp(&a, &b, false) == Ordering::Greater);
                    }
                    (">=", 3) => {
                        let a = eval_ms_expr(vm, &v[1], row, binds);
                        let b = eval_ms_expr(vm, &v[2], row, binds);
                        return b_atom(vm, term_cmp(&a, &b, false) != Ordering::Less);
                    }
                    _ => {}
                }
            }
            if v.len() == 1 {
                if let Term::Tuple(inner) = &v[0] {
                    let nv: Vec<Term> = inner.iter().map(|e| eval_ms_expr(vm, e, row, binds)).collect();
                    return Term::tuple(nv);
                }
            }
            let nv: Vec<Term> = v.iter().map(|e| eval_ms_expr(vm, e, row, binds)).collect();
            Term::tuple(nv)
        }
        Term::Cons(p) => Term::cons(eval_ms_expr(vm, &p.0, row, binds), eval_ms_expr(vm, &p.1, row, binds)),
        _ => expr.clone(),
    }
}

fn eval_match_spec(vm: &mut Vm, rows: &[Term], spec: &Term) -> Vec<Term> {
    let clauses = spec.to_vec().unwrap_or_default();
    let mut out = Vec::new();
    for row in rows {
        for cl in &clauses {
            if let Term::Tuple(cv) = cl {
                if cv.len() == 3 {
                    let mut binds = BTreeMap::new();
                    if ets_match_pat(vm, &cv[0], row, &mut binds) {
                        let guards = cv[1].to_vec().unwrap_or_default();
                        let ok = guards.iter().all(|g| {
                            let r = eval_ms_expr(vm, g, row, &binds);
                            is_true(&vm.atoms, &r) == Some(true)
                        });
                        if ok {
                            let body = cv[2].to_vec().unwrap_or_default();
                            if let Some(last) = body.last() {
                                out.push(eval_ms_expr(vm, last, row, &binds));
                            }
                            break;
                        }
                    }
                }
            }
        }
    }
    out
}

fn epoch_secs_to_datetime(secs: i64) -> Term {
    let days = secs.div_euclid(86400);
    let rem = secs.rem_euclid(86400);
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let sec = rem % 60;
    // Civil from days (Howard Hinnant algorithm)
    let z = days + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    Term::tuple(vec![
        Term::tuple(vec![Term::Int(year as i128), Term::Int(m as i128), Term::Int(d as i128)]),
        Term::tuple(vec![Term::Int(hour as i128), Term::Int(min as i128), Term::Int(sec as i128)]),
    ])
}

fn current_datetime_tuple() -> Term {
    let secs = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() as i64;
    epoch_secs_to_datetime(secs)
}

fn datetime_to_gregorian_secs(dt: &Term) -> Option<i128> {
    if let Term::Tuple(v) = dt {
        if v.len() == 2 {
            if let (Term::Tuple(d), Term::Tuple(t)) = (&v[0], &v[1]) {
                if d.len() == 3 && t.len() == 3 {
                    if let (Term::Int(y), Term::Int(mo), Term::Int(da), Term::Int(h), Term::Int(mi), Term::Int(s)) =
                        (&d[0], &d[1], &d[2], &t[0], &t[1], &t[2])
                    {
                        let y2 = if *mo <= 2 { *y - 1 } else { *y };
                        let era = if y2 >= 0 { y2 } else { y2 - 399 } / 400;
                        let yoe = y2 - era * 400;
                        let doy = (153 * (if *mo > 2 { *mo - 3 } else { *mo + 9 }) + 2) / 5 + *da - 1;
                        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
                        let days = era * 146097 + doe - 719468 + 719528; // from year 0
                        return Some(days * 86400 + *h * 3600 + *mi * 60 + *s);
                    }
                }
            }
        }
    }
    None
}

// ============================================================================
// 8. OTP Behaviors: application, gen_server, supervisor, proc_lib
// ============================================================================

fn parse_app_file_mod(vm: &mut Vm, app_name: &str) -> Option<(AtomId, Term)> {
    let fname = format!("{}.app", app_name);
    for dir in vm.code_paths.clone() {
        let p = dir.join(&fname);
        if p.is_file() {
            if let Ok(text) = fs::read_to_string(&p) {
                // Find `{mod, {ModName, [...]}}` in .app file
                if let Some(pos) = text.find("{mod,") {
                    let rest = &text[pos + 5..];
                    if let Some(lb) = rest.find('{') {
                        let inner = &rest[lb + 1..];
                        let mod_str: String = inner.chars()
                            .skip_while(|c| c.is_whitespace() || *c == '\'')
                            .take_while(|c| c.is_alphanumeric() || *c == '_')
                            .collect();
                        if !mod_str.is_empty() {
                            let mod_a = vm.intern(&mod_str);
                            return Some((mod_a, Term::Nil));
                        }
                    }
                }
            }
        }
    }
    None
}

fn bif_application(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("start", 1) | ("start", 2) => match &args[0] {
            Term::Atom(app) => {
                if vm.started_apps.contains(app) {
                    return Some(Ok(Term::tuple(vec![
                        Term::Atom(vm.intern("error")),
                        Term::tuple(vec![Term::Atom(vm.intern("already_started")), Term::Atom(*app)]),
                    ])));
                }
                let app_name = vm.atoms.get(*app).to_string();
                if vm.otp_libs {
                    let descriptor = format!("{}.app", app_name);
                    if let Some(dir) = vm.code_paths.iter().find(|d| d.join(&descriptor).is_file()) {
                        if let Ok(deps) = fs::read_to_string(dir.join(format!("{}.deps", descriptor))) {
                            for dep in deps.lines().filter(|s| !matches!(*s, "kernel" | "stdlib")) {
                                let running = vm.started_apps.iter().any(|id| vm.atoms.get(*id) == dep);
                                let installed = vm.code_paths.iter().any(|d| d.join(format!("{}.app", dep)).is_file());
                                if !running || !installed {
                                    return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")),
                                        Term::tuple(vec![Term::Atom(vm.intern("not_started")), Term::Atom(vm.intern(dep))])])));
                                }
                            }
                        }
                    } else if !matches!(app_name.as_str(), "kernel" | "stdlib") {
                        return Some(Ok(Term::tuple(vec![
                            Term::Atom(vm.intern("error")),
                            Term::tuple(vec![Term::string("no such file or directory"), Term::string(&descriptor)]),
                        ])));
                    }
                }
                if args.len() == 2 {
                    let valid_type = matches!(&args[1], Term::Atom(t) if matches!(vm.atoms.get(*t), "permanent" | "transient" | "temporary"));
                    if !valid_type {
                        return Some(Ok(Term::tuple(vec![
                            Term::Atom(vm.intern("error")),
                            Term::tuple(vec![Term::Atom(vm.intern("invalid_restart_type")), args[1].clone()]),
                        ])));
                    }
                }
                vm.started_apps.push(*app);
                if let Some((mod_a, start_args)) = parse_app_file_mod(vm, &app_name) {
                    let start_f = vm.intern("start");
                    let normal_a = Term::Atom(vm.intern("normal"));
                    match vm.call_mfa_sync(proc_idx, mod_a, start_f, &[normal_a, start_args]) {
                        Ok(Term::Tuple(v)) if !v.is_empty() && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "ok") => {
                            Ok(Term::Atom(vm.intern("ok")))
                        }
                        other => {
                            vm.started_apps.retain(|a| a != app);
                            other
                        }
                    }
                } else {
                    Ok(Term::Atom(vm.intern("ok")))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("ensure_all_started", 1) => {
            if let Term::Atom(app) = args[0] {
                if vm.started_apps.contains(&app) {
                    return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")),Term::Nil])));
                }
            }
            match bif_application(vm, proc_idx, "start", args) {
                Some(Ok(Term::Atom(a))) if vm.atoms.get(a) == "ok" => (),
                Some(Ok(Term::Tuple(v))) if v.len() == 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "error") => {
                    return Some(Ok(Term::tuple(vec![
                        Term::Atom(vm.intern("error")),
                        Term::tuple(vec![args[0].clone(), v[1].clone()]),
                    ])));
                }
                other => return other,
            }
            Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::list(vec![args[0].clone()])]))
        }
        ("stop", 1) => match &args[0] {
            Term::Atom(app) => {
                if vm.started_apps.contains(app) {
                    vm.started_apps.retain(|a| a != app);
                    Ok(Term::Atom(vm.intern("ok")))
                } else {
                    Ok(Term::tuple(vec![
                        Term::Atom(vm.intern("error")),
                        Term::tuple(vec![Term::Atom(vm.intern("not_started")), Term::Atom(*app)]),
                    ]))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("unload", 1) => match &args[0] {
            Term::Atom(app) => Ok(Term::tuple(vec![
                Term::Atom(vm.intern("error")),
                Term::tuple(vec![Term::Atom(vm.intern("not_loaded")), Term::Atom(*app)]),
            ])),
            _ => Err(vm.make_error("badarg")),
        },
        ("get_all_env", 0) => Ok(Term::Nil),
        ("get_all_env", 1) => match &args[0] {
            Term::Atom(app) => {
                let items: Vec<Term> = vm.app_env.iter()
                    .filter(|((a, _), _)| a == app)
                    .map(|((_, k), v)| Term::tuple(vec![Term::Atom(*k), v.clone()]))
                    .collect();
                Ok(Term::list(items))
            }
            _ => Ok(Term::Nil),
        },
        ("get_all_key", 0) => Ok(Term::Nil),
        ("get_all_key", 1) | ("get_key", 1)
        | ("get_application", 0) | ("get_application", 1)
        | ("get_supervisor", 1) | ("start_type", 0) => Ok(Term::Atom(vm.intern("undefined"))),
        ("get_key", 2) => match (&args[0], &args[1]) {
            (Term::Atom(app), Term::Atom(key)) if vm.atoms.get(*key) == "vsn" => {
                let v = match vm.atoms.get(*app) {
                    "kernel" => Some("11.0.6"),
                    "stdlib" => Some("8.1.3"),
                    "sasl" => Some("4.4"),
                    "mnesia" => Some("4.25.2"),
                    "inets" => Some("9.8.3"),
                    "ssl" => Some("11.8.1"),
                    "crypto" => Some("5.11"),
                    _ => None,
                };
                match v {
                    Some(s) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string(s)])),
                    None if !vm.otp_libs => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string("1.0.0")])),
                    None => Ok(Term::Atom(vm.intern("undefined"))),
                }
            }
            _ => Ok(Term::Atom(vm.intern("undefined"))),
        },
        ("loaded_applications", 0) => Ok(Term::list(vec![
            Term::tuple(vec![Term::Atom(vm.intern("kernel")), Term::string("ERTS  CXC 138 10"), Term::string("11.0.6")]),
            Term::tuple(vec![Term::Atom(vm.intern("stdlib")), Term::string("ERTS  CXC 138 10"), Term::string("8.1.3")]),
        ])),
        ("which_applications", 0) | ("which_applications", 1) => Ok(Term::list(vec![
            Term::tuple(vec![Term::Atom(vm.intern("stdlib")), Term::string("ERTS  CXC 138 10"), Term::string("8.1.3")]),
            Term::tuple(vec![Term::Atom(vm.intern("kernel")), Term::string("ERTS  CXC 138 10"), Term::string("11.0.6")]),
        ])),
        ("set_env", 1) | ("set_env", 2) => match args[0].to_vec() {
            Some(_) => Ok(Term::Atom(vm.intern("ok"))),
            None => Err(vm.make_error("badarg")),
        },
        ("unset_env", 2) | ("unset_env", 3) => match (&args[0], &args[1]) {
            (Term::Atom(app), Term::Atom(key)) => {
                vm.app_env.remove(&(*app, *key));
                Ok(Term::Atom(vm.intern("ok")))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("get_env", 1) => {
            if let Term::Atom(key) = args[0] {
                let found = vm.app_env.iter().find(|((_, k), _)| *k == key).map(|(_, v)| v.clone());
                if let Some(val) = found {
                    return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), val])));
                }
            }
            Ok(Term::Atom(vm.intern("undefined")))
        }
        ("get_env", 2) => match (&args[0], &args[1]) {
            (Term::Atom(app), Term::Atom(key)) => {
                if let Some(v) = vm.app_env.get(&(*app, *key)).cloned() {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), v]))
                } else {
                    Ok(Term::Atom(vm.intern("undefined")))
                }
            }
            _ => Ok(Term::Atom(vm.intern("undefined"))),
        },
        ("get_env", 3) => match (&args[0], &args[1]) {
            (Term::Atom(app), Term::Atom(key)) => {
                Ok(vm.app_env.get(&(*app, *key)).cloned().unwrap_or_else(|| args[2].clone()))
            }
            _ => Ok(args[2].clone()),
        },
        ("set_env", 3) | ("set_env", 4) => match (&args[0], &args[1]) {
            (Term::Atom(app), Term::Atom(key)) => {
                vm.app_env.insert((*app, *key), args[2].clone());
                Ok(Term::Atom(vm.intern("ok")))
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn resolve_server_pid(vm: &Vm, target: &Term) -> Option<u64> {
    match target {
        Term::Pid(p) => Some(*p),
        Term::Atom(name) => vm.registered.get(name).copied(),
        Term::Tuple(v) if v.len() == 2 => {
            if let Term::Atom(name) = v[0] { vm.registered.get(&name).copied() } else { None }
        }
        _ => None,
    }
}

fn start_gen_server_impl(
    vm: &mut Vm,
    caller_idx: usize,
    reg_name: Option<AtomId>,
    mod_atom: AtomId,
    init_arg: Term,
    do_link: bool,
) -> Result<Term, Exc> {
    if let Some(nm) = reg_name {
        if let Some(&existing) = vm.registered.get(&nm) {
            return Ok(Term::tuple(vec![
                Term::Atom(vm.intern("error")),
                Term::tuple(vec![Term::Atom(vm.intern("already_started")), Term::Pid(existing)]),
            ]));
        }
    }
    let pid = vm.next_pid;
    vm.next_pid += 1;
    let mut proc = Process::new(pid, 0, 0);
    proc.name = reg_name;
    let idx = vm.procs.len();
    vm.procs.push(proc);
    vm.pid_to_idx.insert(pid, idx);
    if let Some(nm) = reg_name {
        vm.registered.insert(nm, pid);
    }
    if do_link {
        let caller_pid = vm.procs[caller_idx].pid;
        vm.link_procs(caller_pid, pid);
    }

    let init_a = vm.intern("init");
    let init_res = vm.call_mfa_sync(idx, mod_atom, init_a, &[init_arg]);
    match init_res {
        Ok(Term::Tuple(v)) if !v.is_empty() => {
            let ok_a = vm.intern("ok");
            let stop_a = vm.intern("stop");
            match v[0] {
                Term::Atom(a) if a == ok_a && v.len() >= 2 => {
                    let state = v[1].clone();
                    let timeout = if v.len() >= 3 {
                        match &v[2] {
                            Term::Int(ms) if *ms >= 0 => Some(Instant::now() + Duration::from_millis(*ms as u64)),
                            _ => None,
                        }
                    } else { None };
                    vm.procs[idx].native = Some(NativeProc::GenServer { module: mod_atom, state, timeout });
                    if !vm.procs[idx].mailbox.is_empty() {
                        vm.procs[idx].state = ProcState::Runnable;
                        vm.run_queue.push_back(idx);
                    } else {
                        vm.procs[idx].state = ProcState::Waiting(timeout);
                    }
                    Ok(Term::tuple(vec![Term::Atom(ok_a), Term::Pid(pid)]))
                }
                Term::Atom(a) if a == stop_a && v.len() >= 2 => {
                    vm.exit_process_idx(idx, v[1].clone());
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), v[1].clone()]))
                }
                _ => {
                    let brv = Term::Atom(vm.intern("bad_return_value"));
                    vm.exit_process_idx(idx, brv);
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Tuple(v)]))
                }
            }
        }
        Ok(other) => {
            let ignore_a = vm.intern("ignore");
            if matches!(other, Term::Atom(a) if a == ignore_a) {
                let norm = Term::Atom(vm.intern("normal"));
                vm.exit_process_idx(idx, norm);
                Ok(Term::Atom(ignore_a))
            } else {
                vm.exit_process_idx(idx, other.clone());
                Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), other]))
            }
        }
        Err(e) => {
            vm.exit_process_idx(idx, e.reason.clone());
            Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), e.reason]))
        }
    }
}

fn gen_call_async(vm: &mut Vm, proc_idx: usize, target: &Term, req: Term, timeout_ms: Option<u64>) -> Result<Term, Exc> {
    let down_a = vm.intern("DOWN");
    if let Some((ref_id, mon_ref, deadline)) = vm.procs[proc_idx].pending_call {
        // Check mailbox for {Ref, Reply} or {'DOWN', MonRef, ...}
        let mut found_reply = None;
        let mut found_down = None;
        for (i, m) in vm.procs[proc_idx].mailbox.iter().enumerate() {
            if let Term::Tuple(v) = m {
                if v.len() == 2 && matches!(v[0], Term::Ref(r) if r == ref_id) {
                    found_reply = Some(i);
                    break;
                }
                if v.len() == 5 && matches!(v[0], Term::Atom(a) if a == down_a) && matches!(v[1], Term::Ref(r) if r == mon_ref) {
                    found_down = Some(i);
                    break;
                }
            }
        }
        if let Some(pos) = found_reply {
            let msg = vm.procs[proc_idx].mailbox.remove(pos).unwrap();
            vm.procs[proc_idx].pending_call = None;
            let me = vm.procs[proc_idx].pid;
            vm.demonitor_proc(me, mon_ref);
            if let Term::Tuple(v) = msg { return Ok(v[1].clone()); }
        }
        if let Some(pos) = found_down {
            let msg = vm.procs[proc_idx].mailbox.remove(pos).unwrap();
            vm.procs[proc_idx].pending_call = None;
            let reason = if let Term::Tuple(v) = msg { v[4].clone() } else { Term::Atom(vm.intern("noproc")) };
            return Err(Exc { class: vm.intern("exit"), reason });
        }
        if let Some(dl) = deadline {
            if Instant::now() >= dl {
                vm.procs[proc_idx].pending_call = None;
                let me = vm.procs[proc_idx].pid;
                vm.demonitor_proc(me, mon_ref);
                return Err(Exc { class: vm.intern("exit"), reason: Term::Atom(vm.intern("timeout")) });
            }
        }
        vm.procs[proc_idx].state = ProcState::Waiting(deadline);
        return Ok(Term::Nil);
    }

    let target_pid = match resolve_server_pid(vm, target) {
        Some(p) => p,
        None => return Err(Exc { class: vm.intern("exit"), reason: Term::Atom(vm.intern("noproc")) }),
    };
    let me = vm.procs[proc_idx].pid;
    let ref_id = vm.next_ref;
    vm.next_ref += 1;
    let mon_ref = vm.monitor_proc(me, target_pid);
    let gcall = Term::Atom(vm.intern("$gen_call"));
    let from = Term::tuple(vec![Term::Pid(me), Term::Ref(ref_id)]);
    let msg = Term::tuple(vec![gcall, from, req]);
    let _ = vm.send_msg(&Term::Pid(target_pid), msg);
    let deadline = timeout_ms.map(|ms| Instant::now() + Duration::from_millis(ms));
    vm.procs[proc_idx].pending_call = Some((ref_id, mon_ref, deadline));
    vm.procs[proc_idx].state = ProcState::Waiting(deadline);
    Ok(Term::Nil)
}

fn bif_gen_server(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("start", 3) | ("start_link", 3) => match &args[0] {
            Term::Atom(m) => start_gen_server_impl(vm, proc_idx, None, *m, args[1].clone(), f == "start_link"),
            _ => Err(vm.make_error("badarg")),
        },
        ("start", 4) | ("start_link", 4) => match (&args[0], &args[1]) {
            (Term::Tuple(nt), Term::Atom(m)) if nt.len() == 2 => {
                let reg = if let Term::Atom(nm) = nt[1] { Some(nm) } else { None };
                start_gen_server_impl(vm, proc_idx, reg, *m, args[2].clone(), f == "start_link")
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("call", 2) => gen_call_async(vm, proc_idx, &args[0], args[1].clone(), Some(5000)),
        ("call", 3) => {
            let t = match &args[2] {
                Term::Int(ms) if *ms >= 0 => Some(*ms as u64),
                _ => None,
            };
            gen_call_async(vm, proc_idx, &args[0], args[1].clone(), t)
        }
        ("cast", 2) => {
            if let Some(pid) = resolve_server_pid(vm, &args[0]) {
                let msg = Term::tuple(vec![Term::Atom(vm.intern("$gen_cast")), args[1].clone()]);
                let _ = vm.send_msg(&Term::Pid(pid), msg);
            }
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("reply", 2) => {
            if let Term::Tuple(fv) = &args[0] {
                if fv.len() == 2 {
                    let _ = vm.send_msg(&fv[0], Term::tuple(vec![fv[1].clone(), args[1].clone()]));
                }
            }
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("stop", 1) | ("stop", 3) => {
            if let Some(pid) = resolve_server_pid(vm, &args[0]) {
                let reason = if args.len() == 3 { args[1].clone() } else { Term::Atom(vm.intern("normal")) };
                if let Some(&idx) = vm.pid_to_idx.get(&pid) {
                    if let Some(NativeProc::GenServer { module, state, .. }) = vm.procs[idx].native.take() {
                        let term_a = vm.intern("terminate");
                        let _ = vm.call_mfa_sync(idx, module, term_a, &[reason.clone(), state]);
                    }
                    vm.exit_process_idx(idx, reason);
                }
            }
            Ok(Term::Atom(vm.intern("ok")))
        }
        _ => return None,
    })
}

pub fn parse_child_spec(vm: &mut Vm, spec: &Term) -> Option<SupChild> {
    let perm_a = vm.intern("permanent");
    let worker_a = vm.intern("worker");
    match spec {
        Term::Tuple(v) if v.len() >= 6 => {
            let id = v[0].clone();
            let (m, f, a) = match &v[1] {
                Term::Tuple(mfa) if mfa.len() == 3 => {
                    if let (Term::Atom(ma), Term::Atom(fa), Some(al)) = (&mfa[0], &mfa[1], mfa[2].to_vec()) {
                        (*ma, *fa, al)
                    } else { return None; }
                }
                _ => return None,
            };
            let restart = if let Term::Atom(a) = v[2] { a } else { perm_a };
            let child_type = if let Term::Atom(a) = v[4] { a } else { worker_a };
            let modules = v[5].clone();
            Some(SupChild { id, start_mfa: (m, f, a), restart, child_type, modules, pid: None })
        }
        Term::Map(map) => {
            let id_k = OrdTerm(Term::Atom(vm.intern("id")));
            let start_k = OrdTerm(Term::Atom(vm.intern("start")));
            let restart_k = OrdTerm(Term::Atom(vm.intern("restart")));
            let type_k = OrdTerm(Term::Atom(vm.intern("type")));
            let mods_k = OrdTerm(Term::Atom(vm.intern("modules")));
            let id = map.get(&id_k)?.clone();
            let (m, f, a) = match map.get(&start_k)? {
                Term::Tuple(mfa) if mfa.len() == 3 => {
                    if let (Term::Atom(ma), Term::Atom(fa), Some(al)) = (&mfa[0], &mfa[1], mfa[2].to_vec()) {
                        (*ma, *fa, al)
                    } else { return None; }
                }
                _ => return None,
            };
            let restart = match map.get(&restart_k) { Some(Term::Atom(a)) => *a, _ => perm_a };
            let child_type = match map.get(&type_k) { Some(Term::Atom(a)) => *a, _ => worker_a };
            let modules = map.get(&mods_k).cloned().unwrap_or_else(|| Term::list(vec![Term::Atom(m)]));
            Some(SupChild { id, start_mfa: (m, f, a), restart, child_type, modules, pid: None })
        }
        _ => None,
    }
}

fn start_supervisor_impl(vm: &mut Vm, caller_idx: usize, reg_name: Option<AtomId>, mod_atom: AtomId, init_arg: Term) -> Result<Term, Exc> {
    if let Some(nm) = reg_name {
        if let Some(&existing) = vm.registered.get(&nm) {
            return Ok(Term::tuple(vec![
                Term::Atom(vm.intern("error")),
                Term::tuple(vec![Term::Atom(vm.intern("already_started")), Term::Pid(existing)]),
            ]));
        }
    }
    let pid = vm.next_pid;
    vm.next_pid += 1;
    let mut proc = Process::new(pid, 0, 0);
    proc.name = reg_name;
    proc.trap_exit = true;
    let idx = vm.procs.len();
    vm.procs.push(proc);
    vm.pid_to_idx.insert(pid, idx);
    if let Some(nm) = reg_name { vm.registered.insert(nm, pid); }
    let caller_pid = vm.procs[caller_idx].pid;
    vm.link_procs(caller_pid, pid);

    let init_a = vm.intern("init");
    let ok_a = vm.intern("ok");
    let one_for_one_a = vm.intern("one_for_one");
    let simple_a = vm.intern("simple_one_for_one");
    let init_res = vm.call_mfa_sync(idx, mod_atom, init_a, &[init_arg]);
    match init_res {
        Ok(Term::Tuple(v)) if v.len() == 2 && matches!(v[0], Term::Atom(a) if a == ok_a) => {
            if let Term::Tuple(inner) = &v[1] {
                if inner.len() == 2 {
                    let strategy = match &inner[0] {
                        Term::Tuple(fv) if !fv.is_empty() => if let Term::Atom(s) = fv[0] { s } else { one_for_one_a },
                        Term::Map(fm) => {
                            let sk = OrdTerm(Term::Atom(vm.intern("strategy")));
                            match fm.get(&sk) { Some(Term::Atom(s)) => *s, _ => one_for_one_a }
                        }
                        _ => one_for_one_a,
                    };
                    let specs = inner[1].to_vec().unwrap_or_default();
                    let mut children = Vec::new();
                    let mut template = None;
                    if strategy == simple_a {
                        if let Some(first) = specs.first() {
                            template = parse_child_spec(vm, first);
                        }
                    } else {
                        for sp in &specs {
                            if let Some(mut c) = parse_child_spec(vm, sp) {
                                let _ = vm.start_sup_child(idx, &mut c, &[]);
                                children.push(c);
                            }
                        }
                    }
                    vm.procs[idx].native = Some(NativeProc::Supervisor { module: mod_atom, strategy, template, children });
                    vm.procs[idx].state = ProcState::Waiting(None);
                    return Ok(Term::tuple(vec![Term::Atom(ok_a), Term::Pid(pid)]));
                }
            }
            Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("bad_supervisor_spec"))]))
        }
        Ok(other) => {
            let norm = Term::Atom(vm.intern("normal"));
            vm.exit_process_idx(idx, norm);
            Ok(other)
        }
        Err(e) => {
            vm.exit_process_idx(idx, e.reason.clone());
            Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), e.reason]))
        }
    }
}

fn bif_supervisor(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("start_link", 2) => match &args[0] {
            Term::Atom(m) => start_supervisor_impl(vm, proc_idx, None, *m, args[1].clone()),
            _ => Err(vm.make_error("badarg")),
        },
        ("start_link", 3) => match (&args[0], &args[1]) {
            (Term::Tuple(nt), Term::Atom(m)) if nt.len() == 2 => {
                let reg = if let Term::Atom(nm) = nt[1] { Some(nm) } else { None };
                start_supervisor_impl(vm, proc_idx, reg, *m, args[2].clone())
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("which_children", 1) => {
            let req = Term::Atom(vm.intern("which_children"));
            gen_call_async(vm, proc_idx, &args[0], req, None)
        }
        ("count_children", 1) => {
            let req = Term::Atom(vm.intern("count_children"));
            gen_call_async(vm, proc_idx, &args[0], req, None)
        }
        ("start_child", 2) => {
            let req = Term::tuple(vec![Term::Atom(vm.intern("start_child")), args[1].clone()]);
            gen_call_async(vm, proc_idx, &args[0], req, None)
        }
        ("terminate_child", 2) => {
            let req = Term::tuple(vec![Term::Atom(vm.intern("terminate_child")), args[1].clone()]);
            gen_call_async(vm, proc_idx, &args[0], req, None)
        }
        ("delete_child", 2) => {
            let req = Term::tuple(vec![Term::Atom(vm.intern("delete_child")), args[1].clone()]);
            gen_call_async(vm, proc_idx, &args[0], req, None)
        }
        ("restart_child", 2) => {
            let req = Term::tuple(vec![Term::Atom(vm.intern("restart_child")), args[1].clone()]);
            gen_call_async(vm, proc_idx, &args[0], req, None)
        }
        _ => return None,
    })
}

fn bif_proc_lib(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("spawn_link", 3) => match (&args[0], &args[1], args[2].to_vec()) {
            (Term::Atom(m), Term::Atom(fun), Some(a)) => {
                let me = vm.procs[proc_idx].pid;
                match vm.spawn_mfa(*m, *fun, &a) {
                    Ok(cpid) => {
                        vm.link_procs(me, cpid);
                        let anc_k = OrdTerm(Term::Atom(vm.intern("$ancestors")));
                        if let Some(&ci) = vm.pid_to_idx.get(&cpid) {
                            vm.procs[ci].dict.insert(anc_k, Term::list(vec![Term::Pid(me)]));
                        }
                        Ok(Term::Pid(cpid))
                    }
                    Err(e) => Err(e),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("start_link", 3) | ("start_link", 4) | ("start_link", 5) => {
            let ack_a = vm.intern("ack");
            let down_a = vm.intern("DOWN");
            if let Some((cpid, mon_ref, deadline)) = vm.procs[proc_idx].pending_call {
                let mut found_ack = None;
                let mut found_down = None;
                for (i, m) in vm.procs[proc_idx].mailbox.iter().enumerate() {
                    if let Term::Tuple(v) = m {
                        if v.len() == 3 && matches!(v[0], Term::Atom(a) if a == ack_a) && matches!(v[1], Term::Pid(p) if p == cpid) {
                            found_ack = Some(i);
                            break;
                        }
                        if v.len() == 5 && matches!(v[0], Term::Atom(a) if a == down_a) && matches!(v[1], Term::Ref(r) if r == mon_ref) {
                            found_down = Some(i);
                            break;
                        }
                    }
                }
                if let Some(pos) = found_ack {
                    let msg = vm.procs[proc_idx].mailbox.remove(pos).unwrap();
                    vm.procs[proc_idx].pending_call = None;
                    let me = vm.procs[proc_idx].pid;
                    vm.demonitor_proc(me, mon_ref);
                    if let Term::Tuple(v) = msg { return Some(Ok(v[2].clone())); }
                }
                if let Some(pos) = found_down {
                    let msg = vm.procs[proc_idx].mailbox.remove(pos).unwrap();
                    vm.procs[proc_idx].pending_call = None;
                    let reason = if let Term::Tuple(v) = msg { v[4].clone() } else { Term::Atom(vm.intern("noproc")) };
                    return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), reason])));
                }
                if let Some(dl) = deadline {
                    if Instant::now() >= dl {
                        vm.procs[proc_idx].pending_call = None;
                        let me = vm.procs[proc_idx].pid;
                        vm.demonitor_proc(me, mon_ref);
                        return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("timeout"))])));
                    }
                }
                vm.procs[proc_idx].state = ProcState::Waiting(deadline);
                return Some(Ok(Term::Nil));
            }
            match (&args[0], &args[1], args[2].to_vec()) {
                (Term::Atom(m), Term::Atom(fun), Some(a)) => {
                    let me = vm.procs[proc_idx].pid;
                    match vm.spawn_mfa(*m, *fun, &a) {
                        Ok(cpid) => {
                            vm.link_procs(me, cpid);
                            let mon_ref = vm.monitor_proc(me, cpid);
                            let anc_k = OrdTerm(Term::Atom(vm.intern("$ancestors")));
                            if let Some(&ci) = vm.pid_to_idx.get(&cpid) {
                                vm.procs[ci].dict.insert(anc_k, Term::list(vec![Term::Pid(me)]));
                            }
                            let deadline = if args.len() >= 4 {
                                match &args[3] {
                                    Term::Int(ms) if *ms >= 0 => Some(Instant::now() + Duration::from_millis(*ms as u64)),
                                    _ => None,
                                }
                            } else { None };
                            vm.procs[proc_idx].pending_call = Some((cpid, mon_ref, deadline));
                            vm.procs[proc_idx].state = ProcState::Waiting(deadline);
                            Ok(Term::Nil)
                        }
                        Err(e) => Err(e),
                    }
                }
                _ => Err(vm.make_error("badarg")),
            }
        }
        ("init_ack", 2) => {
            let me = vm.procs[proc_idx].pid;
            let msg = Term::tuple(vec![Term::Atom(vm.intern("ack")), Term::Pid(me), args[1].clone()]);
            let _ = vm.send_msg(&args[0], msg);
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("init_ack", 1) => {
            let me = vm.procs[proc_idx].pid;
            let anc_k = OrdTerm(Term::Atom(vm.intern("$ancestors")));
            if let Some(Term::Cons(c)) = vm.procs[proc_idx].dict.get(&anc_k).cloned() {
                let msg = Term::tuple(vec![Term::Atom(vm.intern("ack")), Term::Pid(me), args[0].clone()]);
                let _ = vm.send_msg(&c.0, msg);
            }
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("hibernate", 3) => match (&args[0], &args[1], args[2].to_vec()) {
            (Term::Atom(m), Term::Atom(fun), Some(a)) => vm.call_mfa_sync(proc_idx, *m, *fun, &a),
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

// ============================================================================
// 9. Networking: gen_tcp, inet, inet_parse
// ============================================================================

fn parse_ip_tuple(t: &Term) -> Option<IpAddr> {
    if let Term::Tuple(v) = t {
        if v.len() == 4 {
            if let (Term::Int(a), Term::Int(b), Term::Int(c), Term::Int(d)) = (&v[0], &v[1], &v[2], &v[3]) {
                return Some(IpAddr::V4(Ipv4Addr::new(*a as u8, *b as u8, *c as u8, *d as u8)));
            }
        } else if v.len() == 8 {
            let mut segs = [0u16; 8];
            for i in 0..8 {
                if let Term::Int(n) = v[i] { segs[i] = n as u16; } else { return None; }
            }
            return Some(IpAddr::V6(Ipv6Addr::from(segs)));
        }
    }
    None
}

fn ip_to_term(ip: IpAddr) -> Term {
    match ip {
        IpAddr::V4(v4) => {
            let o = v4.octets();
            Term::tuple(vec![Term::Int(o[0] as i128), Term::Int(o[1] as i128), Term::Int(o[2] as i128), Term::Int(o[3] as i128)])
        }
        IpAddr::V6(v6) => {
            let s = v6.segments();
            Term::tuple(s.iter().map(|&x| Term::Int(x as i128)).collect())
        }
    }
}

fn apply_socket_opts(vm: &Vm, sock: &mut SocketState, opts: &[Term]) {
    for opt in opts {
        match opt {
            Term::Atom(a) => match vm.atoms.get(*a) {
                "binary" => sock.binary_mode = true,
                "list" => sock.binary_mode = false,
                _ => {}
            },
            Term::Tuple(v) if v.len() == 2 => {
                if let Term::Atom(k) = v[0] {
                    match vm.atoms.get(k) {
                        "active" => match &v[1] {
                            Term::Atom(a) => match vm.atoms.get(*a) {
                                "true" => sock.active = ActiveMode::True,
                                "false" => sock.active = ActiveMode::False,
                                "once" => sock.active = ActiveMode::Once,
                                _ => {}
                            },
                            Term::Int(n) => {
                                if *n <= 0 { sock.active = ActiveMode::False; }
                                else {
                                    sock.active = match sock.active {
                                        ActiveMode::Count(cur) => ActiveMode::Count(cur + *n as i64),
                                        _ => ActiveMode::Count(*n as i64),
                                    };
                                }
                            }
                            _ => {}
                        },
                        "mode" => {
                            if let Term::Atom(a) = v[1] {
                                sock.binary_mode = vm.atoms.get(a) == "binary";
                            }
                        }
                        "packet" => {
                            if let Term::Atom(a) = v[1] {
                                sock.packet_mode = vm.atoms.get(a).to_string();
                            }
                        }
                        "send_timeout" => {
                            if let Term::Int(ms) = v[1] { sock.send_timeout = Some(ms as u64); }
                        }
                        "nodelay" => {
                            if let SocketKind::Stream { stream, .. } = &sock.kind {
                                if let Some(b) = is_true(&vm.atoms, &v[1]) { let _ = stream.set_nodelay(b); }
                            }
                        }
                        _ => {}
                    }
                }
            }
            _ => {}
        }
    }
}

fn bif_gen_tcp(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("listen", 2) => match (&args[0], args[1].to_vec()) {
            (Term::Int(port), Some(opts)) => {
                let mut ip = IpAddr::V4(Ipv4Addr::new(0, 0, 0, 0));
                let mut bind_port = *port as u16;
                for o in &opts {
                    if let Term::Tuple(v) = o {
                        if v.len() == 2 {
                            if let Term::Atom(k) = v[0] {
                                match vm.atoms.get(k) {
                                    "ip" => if let Some(parsed) = parse_ip_tuple(&v[1]) { ip = parsed; },
                                    "port" => if let Term::Int(p) = v[1] { bind_port = p as u16; },
                                    _ => {}
                                }
                            }
                        }
                    }
                }
                let addr = SocketAddr::new(ip, bind_port);
                match TcpListener::bind(addr) {
                    Ok(listener) => {
                        let _ = listener.set_nonblocking(true);
                        let local = listener.local_addr().ok();
                        let id = vm.next_port;
                        vm.next_port += 1;
                        let mut st = SocketState {
                            id,
                            owner: vm.procs[proc_idx].pid,
                            active: ActiveMode::True,
                            binary_mode: false,
                            packet_mode: "raw".to_string(),
                            send_timeout: None,
                            local_addr: local,
                            peer_addr: None,
                            recv_oct: 0,
                            send_oct: 0,
                            kind: SocketKind::Listener { listener, pending: VecDeque::new() },
                        };
                        apply_socket_opts(vm, &mut st, &opts);
                        vm.sockets.insert(id, st);
                        Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Port(id)]))
                    }
                    Err(e) => {
                        let ea = match e.kind() {
                            std::io::ErrorKind::AddrInUse => "eaddrinuse",
                            std::io::ErrorKind::PermissionDenied => "eacces",
                            _ => "eaddrnotavail",
                        };
                        Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(ea))]))
                    }
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("accept", 1) | ("accept", 2) => match &args[0] {
            Term::Port(lid) => {
                if vm.procs[proc_idx].io_timed_out {
                    vm.procs[proc_idx].io_timed_out = false;
                    return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("timeout"))])));
                }
                vm.poll_sockets();
                let popped = match vm.sockets.get_mut(lid) {
                    Some(SocketState { kind: SocketKind::Listener { pending, .. }, .. }) => pending.pop_front(),
                    _ => return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("closed"))]))),
                };
                if let Some(cid) = popped {
                    if let Some(cs) = vm.sockets.get_mut(&cid) {
                        cs.owner = vm.procs[proc_idx].pid;
                    }
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Port(cid)]))
                } else {
                    let deadline = if args.len() == 2 {
                        match &args[1] {
                            Term::Int(ms) if *ms >= 0 => Some(Instant::now() + Duration::from_millis(*ms as u64)),
                            _ => None,
                        }
                    } else { None };
                    vm.procs[proc_idx].state = ProcState::WaitingIo(IoWait::Accept { port_id: *lid, deadline });
                    Ok(Term::Nil)
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("recv", 2) | ("recv", 3) => match (&args[0], &args[1]) {
            (Term::Port(sid), Term::Int(len)) if *len >= 0 => {
                if vm.procs[proc_idx].io_timed_out {
                    vm.procs[proc_idx].io_timed_out = false;
                    return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("timeout"))])));
                }
                vm.poll_sockets();
                let want = *len as usize;
                let res = if let Some(sock) = vm.sockets.get_mut(sid) {
                    let bin_mode = sock.binary_mode;
                    if let SocketKind::Stream { recv_buf, eof, .. } = &mut sock.kind {
                        if want == 0 && !recv_buf.is_empty() {
                            let bytes = std::mem::take(recv_buf);
                            Some(Ok((bytes, bin_mode)))
                        } else if want > 0 && recv_buf.len() >= want {
                            let bytes: Vec<u8> = recv_buf.drain(..want).collect();
                            Some(Ok((bytes, bin_mode)))
                        } else if *eof {
                            Some(Err("closed"))
                        } else {
                            None
                        }
                    } else { Some(Err("einval")) }
                } else { Some(Err("closed")) };
                match res {
                    Some(Ok((bytes, bin_mode))) => {
                        let data = if bin_mode { Term::Bin(BinVal::from_bytes(bytes)) } else { Term::list(bytes.into_iter().map(|b| Term::Int(b as i128)).collect()) };
                        Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), data]))
                    }
                    Some(Err(ea)) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(ea))])),
                    None => {
                        let deadline = if args.len() == 3 {
                            match &args[2] {
                                Term::Int(ms) if *ms >= 0 => Some(Instant::now() + Duration::from_millis(*ms as u64)),
                                _ => None,
                            }
                        } else { None };
                        vm.procs[proc_idx].state = ProcState::WaitingIo(IoWait::Recv { port_id: *sid, length: want, deadline });
                        Ok(Term::Nil)
                    }
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("send", 2) => match &args[0] {
            Term::Port(sid) => {
                let mut buf = Vec::new();
                if collect_iolist(&args[1], &mut buf).is_err() {
                    return Some(Err(vm.make_error("badarg")));
                }
                if let Some(sock) = vm.sockets.get_mut(sid) {
                    if let SocketKind::Stream { stream, .. } = &mut sock.kind {
                        let mut written = 0;
                        let start = Instant::now();
                        while written < buf.len() {
                            match stream.write(&buf[written..]) {
                                Ok(0) => return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("closed"))]))),
                                Ok(n) => { written += n; sock.send_oct += n as u64; }
                                Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                                    if start.elapsed() > Duration::from_secs(5) {
                                        return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("timeout"))])));
                                    }
                                    std::thread::sleep(Duration::from_millis(1));
                                }
                                Err(_) => return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("closed"))]))),
                            }
                        }
                        return Some(Ok(Term::Atom(vm.intern("ok"))));
                    }
                }
                Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("closed"))]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("close", 1) => {
            if let Term::Port(sid) = args[0] { vm.sockets.remove(&sid); }
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("shutdown", 2) => {
            if let Term::Port(sid) = args[0] {
                if let Some(SocketState { kind: SocketKind::Stream { stream, .. }, .. }) = vm.sockets.get(&sid) {
                    let how = match &args[1] {
                        Term::Atom(a) if vm.atoms.get(*a) == "read" => Shutdown::Read,
                        Term::Atom(a) if vm.atoms.get(*a) == "write" => Shutdown::Write,
                        _ => Shutdown::Both,
                    };
                    let _ = stream.shutdown(how);
                }
            }
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("controlling_process", 2) => match (&args[0], &args[1]) {
            (Term::Port(sid), Term::Pid(new_owner)) => {
                if let Some(sock) = vm.sockets.get_mut(sid) {
                    sock.owner = *new_owner;
                    Ok(Term::Atom(vm.intern("ok")))
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("closed"))]))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("unrecv", 2) => match &args[0] {
            Term::Port(sid) => {
                let mut buf = Vec::new();
                let _ = collect_iolist(&args[1], &mut buf);
                if let Some(SocketState { kind: SocketKind::Stream { recv_buf, .. }, .. }) = vm.sockets.get_mut(sid) {
                    buf.append(recv_buf);
                    *recv_buf = buf;
                }
                Ok(Term::Atom(vm.intern("ok")))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("connect", 3) | ("connect", 4) => match (&args[1], args[2].to_vec()) {
            (Term::Int(port), Some(opts)) => {
                let host_str = if let Some(ip) = parse_ip_tuple(&args[0]) {
                    ip.to_string()
                } else if let Ok(s) = term_to_utf8_string(&args[0]) {
                    s
                } else if let Term::Atom(a) = args[0] {
                    vm.atoms.get(a).to_string()
                } else { return Some(Err(vm.make_error("badarg"))); };
                let addr_str = format!("{}:{}", host_str, *port as u16);
                match TcpStream::connect(&addr_str) {
                    Ok(stream) => {
                        let _ = stream.set_nonblocking(true);
                        let local = stream.local_addr().ok();
                        let peer = stream.peer_addr().ok();
                        let id = vm.next_port;
                        vm.next_port += 1;
                        let mut st = SocketState {
                            id,
                            owner: vm.procs[proc_idx].pid,
                            active: ActiveMode::True,
                            binary_mode: false,
                            packet_mode: "raw".to_string(),
                            send_timeout: None,
                            local_addr: local,
                            peer_addr: peer,
                            recv_oct: 0,
                            send_oct: 0,
                            kind: SocketKind::Stream { stream, recv_buf: Vec::new(), eof: false },
                        };
                        apply_socket_opts(vm, &mut st, &opts);
                        vm.sockets.insert(id, st);
                        Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Port(id)]))
                    }
                    Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("econnrefused"))])),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_inet(vm: &mut Vm, _proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("setopts", 2) => match (&args[0], args[1].to_vec()) {
            (Term::Port(sid), Some(opts)) => {
                if let Some(mut sock) = vm.sockets.remove(sid) {
                    apply_socket_opts(vm, &mut sock, &opts);
                    vm.sockets.insert(*sid, sock);
                    Ok(Term::Atom(vm.intern("ok")))
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))]))
                }
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("getopts", 2) => match (&args[0], args[1].to_vec()) {
            (Term::Port(sid), Some(names)) => {
                if let Some((active, bin_mode, pkt)) = vm.sockets.get(sid).map(|s| (s.active.clone(), s.binary_mode, s.packet_mode.clone())) {
                    let active_v = match active {
                        ActiveMode::False => Term::Atom(vm.intern("false")),
                        ActiveMode::True => Term::Atom(vm.intern("true")),
                        ActiveMode::Once => Term::Atom(vm.intern("once")),
                        ActiveMode::Count(n) => Term::Int(n as i128),
                    };
                    let mut out = Vec::new();
                    for n in names {
                        if let Term::Atom(a) = n {
                            let v = match vm.atoms.get(a) {
                                "active" => active_v.clone(),
                                "mode" => Term::Atom(vm.intern(if bin_mode { "binary" } else { "list" })),
                                "packet" => Term::Atom(vm.intern(&pkt)),
                                "nodelay" | "reuseaddr" => b_atom(vm, true),
                                _ => Term::Int(0),
                            };
                            out.push(Term::tuple(vec![Term::Atom(a), v]));
                        }
                    }
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::list(out)]))
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))]))
                }
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("close", 1) => match &args[0] {
            Term::Port(sid) => { vm.sockets.remove(sid); Ok(Term::Atom(vm.intern("ok"))) }
            _ => Err(vm.make_error("function_clause")),
        },
        ("getfd", 1) => match &args[0] {
            Term::Port(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))])),
            _ => Err(vm.make_error("function_clause")),
        },
        ("getservbyname", 3) => match &args[0] {
            Term::Port(_) => {
                let name = match &args[1] {
                    Term::Atom(a) => Some(vm.atoms.get(*a).to_string()),
                    other => term_to_utf8_string(other).ok(),
                };
                let proto = match &args[2] {
                    Term::Atom(a) => Some(vm.atoms.get(*a).to_string()),
                    other => term_to_utf8_string(other).ok(),
                };
                match (name.as_deref(), proto.as_deref()) {
                    (Some("http"), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(80)])),
                    (Some("https"), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(443)])),
                    (Some("ssh"), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(22)])),
                    (Some("ftp"), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(21)])),
                    (Some("smtp"), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(25)])),
                    (Some("domain"), Some("tcp" | "udp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(53)])),
                    _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))])),
                }
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("getservbyport", 3) => match &args[0] {
            Term::Port(_) => {
                let proto = match &args[2] {
                    Term::Atom(a) => Some(vm.atoms.get(*a).to_string()),
                    other => term_to_utf8_string(other).ok(),
                };
                match (&args[1], proto.as_deref()) {
                    (Term::Int(80), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string("http")])),
                    (Term::Int(443), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string("https")])),
                    (Term::Int(22), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string("ssh")])),
                    (Term::Int(53), Some("tcp" | "udp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string("domain")])),
                    _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))])),
                }
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("gethostname", 1) => match &args[0] {
            Term::Port(_) => {
                let h = std::fs::read_to_string("/etc/hostname").unwrap_or_else(|_| "localhost".into());
                Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string(h.trim())]))
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("get_rc", 0) => Ok(Term::Nil),
        ("getiflist", 0 | 1) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::list(vec![Term::string("lo")])])),
        ("getif", 0 | 1) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Nil])),
        ("getifaddrs", 1) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Nil])),
        ("sockname", 1) => match &args[0] {
            Term::Port(sid) => {
                if let Some(Some(addr)) = vm.sockets.get(sid).map(|s| s.local_addr) {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::tuple(vec![ip_to_term(addr.ip()), Term::Int(addr.port() as i128)])]))
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))]))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("peername", 1) => match &args[0] {
            Term::Port(sid) => {
                if let Some(Some(addr)) = vm.sockets.get(sid).map(|s| s.peer_addr) {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::tuple(vec![ip_to_term(addr.ip()), Term::Int(addr.port() as i128)])]))
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enotconn"))]))
                }
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("port", 1) => match &args[0] {
            Term::Port(sid) => {
                if let Some(Some(addr)) = vm.sockets.get(sid).map(|s| s.local_addr) {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(addr.port() as i128)]))
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))]))
                }
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("ensure_sockaddr", 1) => {
            let sa = Term::tuple(vec![Term::Atom(vm.intern("sockaddr")), args[0].clone()]);
            Err(vm.make_error_tuple("invalid", sa))
        }
        ("open", 8) | ("open_bind", 8) => Err(vm.make_error("function_clause")),
        ("gethostname", 0) => {
            let h = fs::read_to_string("/etc/hostname").unwrap_or_else(|_| "localhost".into()).trim().to_string();
            Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string(&h)]))
        }
        ("getifaddrs", 0) => {
            let lo = Term::tuple(vec![
                Term::string("lo"),
                Term::list(vec![
                    Term::tuple(vec![Term::Atom(vm.intern("flags")), Term::list(vec![Term::Atom(vm.intern("up")), Term::Atom(vm.intern("loopback")), Term::Atom(vm.intern("running"))])]),
                    Term::tuple(vec![Term::Atom(vm.intern("addr")), Term::tuple(vec![Term::Int(127), Term::Int(0), Term::Int(0), Term::Int(1)])]),
                    Term::tuple(vec![Term::Atom(vm.intern("netmask")), Term::tuple(vec![Term::Int(255), Term::Int(0), Term::Int(0), Term::Int(0)])]),
                ]),
            ]);
            Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::list(vec![lo])]))
        }
        ("ntoa", 1) => match parse_ip_tuple(&args[0]) {
            Some(ip) => Ok(Term::string(&ip.to_string())),
            None => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))])),
        },
        ("parse_address", 1) | ("parse_ipv4strict_address", 1) | ("parse_ipv6strict_address", 1) => {
            match term_to_utf8_string(&args[0]) {
                Ok(s) => match s.parse::<IpAddr>() {
                    Ok(ip) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), ip_to_term(ip)])),
                    Err(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))])),
                },
                Err(()) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))])),
            }
        }
        ("getaddr", 2) => {
            let host = match &args[0] {
                Term::Atom(a) => vm.atoms.get(*a).to_string(),
                t => term_to_utf8_string(t).unwrap_or_else(|_| "127.0.0.1".into()),
            };
            if let Ok(ip) = host.parse::<IpAddr>() {
                return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), ip_to_term(ip)])));
            }
            if let Ok(mut it) = (host.as_str(), 0u16).to_socket_addrs() {
                if let Some(sa) = it.next() {
                    return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), ip_to_term(sa.ip())])));
                }
            }
            Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("nxdomain"))]))
        }
        ("format_error", 1) => Ok(Term::string(&format_term(&args[0], &vm.atoms))),
        ("getstat", 1) | ("getstat", 2) => {
            let (ro, so) = match &args[0] {
                Term::Port(sid) => vm.sockets.get(sid).map(|s| (s.recv_oct, s.send_oct)).unwrap_or((0, 0)),
                _ => return Some(Err(vm.make_error("function_clause"))),
            };
            Ok(Term::tuple(vec![
                Term::Atom(vm.intern("ok")),
                Term::list(vec![
                    Term::tuple(vec![Term::Atom(vm.intern("recv_oct")), Term::Int(ro as i128)]),
                    Term::tuple(vec![Term::Atom(vm.intern("send_oct")), Term::Int(so as i128)]),
                ]),
            ]))
        }
        _ => return None,
    })
}

fn bif_inet_parse(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    match (f, args.len()) {
        ("address", 1) => bif_inet(vm, 0, "parse_address", args),
        ("ntoa", 1) => bif_inet(vm, 0, "ntoa", args),
        _ => None,
    }
}

// ============================================================================
// 10. Mnesia (in-memory table engine)
// ============================================================================

fn bif_mnesia(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("create_schema", 1) | ("start", 0) | ("stop", 0) | ("wait_for_tables", 2) => {
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("create_table", 2) => match (&args[0], args[1].to_vec()) {
            (Term::Atom(name), Some(opts)) => {
                let mut rec_name = *name;
                let mut attrs = Vec::new();
                let mut idx_names = Vec::new();
                let mut is_bag = false;
                for o in opts {
                    if let Term::Tuple(v) = o {
                        if v.len() == 2 {
                            if let Term::Atom(k) = v[0] {
                                match vm.atoms.get(k) {
                                    "record_name" => if let Term::Atom(r) = v[1] { rec_name = r; },
                                    "attributes" => {
                                        for a in v[1].to_vec().unwrap_or_default() {
                                            if let Term::Atom(aa) = a { attrs.push(aa); }
                                        }
                                    }
                                    "index" => {
                                        for ix in v[1].to_vec().unwrap_or_default() { idx_names.push(ix); }
                                    }
                                    "type" => if let Term::Atom(t) = v[1] {
                                        let ts = vm.atoms.get(t);
                                        is_bag = ts == "bag" || ts == "duplicate_bag";
                                    },
                                    _ => {}
                                }
                            }
                        }
                    }
                }
                let mut indices = Vec::new();
                for ix in idx_names {
                    match ix {
                        Term::Int(n) => indices.push(n as usize),
                        Term::Atom(a) => {
                            if let Some(pos) = attrs.iter().position(|&x| x == a) {
                                indices.push(pos + 2);
                            }
                        }
                        _ => {}
                    }
                }
                vm.mnesia_tables.entry(*name).or_insert(MnesiaTable {
                    name: *name,
                    record_name: rec_name,
                    attributes: attrs,
                    indices,
                    is_bag,
                    rows: Vec::new(),
                });
                Ok(Term::tuple(vec![Term::Atom(vm.intern("atomic")), Term::Atom(vm.intern("ok"))]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("write", 1) | ("dirty_write", 1) => {
            if let Term::Tuple(v) = &args[0] {
                if v.len() >= 2 {
                    if let Term::Atom(tab_a) = v[0] {
                        return Some(mnesia_write_row(vm, tab_a, args[0].clone()));
                    }
                }
            }
            Err(vm.make_error("badarg"))
        }
        ("write", 2) | ("dirty_write", 2) => match &args[0] {
            Term::Atom(tab_a) => mnesia_write_row(vm, *tab_a, args[1].clone()),
            _ => Err(vm.make_error("badarg")),
        },
        ("read", 2) | ("dirty_read", 2) => match &args[0] {
            Term::Atom(tab_a) => {
                let res = vm.mnesia_tables.get(tab_a).map(|t| {
                    t.rows.iter().filter(|r| matches!(r, Term::Tuple(v) if v.len() >= 2 && term_eq_exact(&v[1], &args[1]))).cloned().collect::<Vec<_>>()
                }).unwrap_or_default();
                Ok(Term::list(res))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("dirty_index_read", 3) => match &args[0] {
            Term::Atom(tab_a) => {
                let rows = if let Some(t) = vm.mnesia_tables.get(tab_a) {
                    let pos = match &args[2] {
                        Term::Int(n) => (*n as usize).saturating_sub(1),
                        Term::Atom(a) => t.attributes.iter().position(|x| x == a).map(|p| p + 1).unwrap_or(1),
                        _ => 1,
                    };
                    t.rows.iter().filter(|r| matches!(r, Term::Tuple(v) if v.len() > pos && term_eq_exact(&v[pos], &args[1]))).cloned().collect::<Vec<_>>()
                } else { Vec::new() };
                Ok(Term::list(rows))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("delete", 1) => match &args[0] {
            Term::Tuple(v) if v.len() == 2 => {
                if let Term::Atom(tab_a) = v[0] {
                    if let Some(t) = vm.mnesia_tables.get_mut(&tab_a) {
                        t.rows.retain(|r| !matches!(r, Term::Tuple(rv) if rv.len() >= 2 && term_eq_exact(&rv[1], &v[1])));
                    }
                    Ok(Term::Atom(vm.intern("ok")))
                } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("delete", 2) | ("dirty_delete", 2) => match &args[0] {
            Term::Atom(tab_a) => {
                if let Some(t) = vm.mnesia_tables.get_mut(tab_a) {
                    t.rows.retain(|r| !matches!(r, Term::Tuple(rv) if rv.len() >= 2 && term_eq_exact(&rv[1], &args[1])));
                }
                Ok(Term::Atom(vm.intern("ok")))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("dirty_first", 1) => match &args[0] {
            Term::Atom(tab_a) => {
                let first = vm.mnesia_tables.get(tab_a).and_then(|t| t.rows.first()).and_then(|r| {
                    if let Term::Tuple(v) = r { v.get(1).cloned() } else { None }
                });
                Ok(first.unwrap_or_else(|| Term::Atom(vm.intern("$end_of_table"))))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("dirty_next", 2) => match &args[0] {
            Term::Atom(tab_a) => {
                let next = vm.mnesia_tables.get(tab_a).and_then(|t| {
                    let pos = t.rows.iter().position(|r| matches!(r, Term::Tuple(v) if v.len() >= 2 && term_eq_exact(&v[1], &args[1])))?;
                    t.rows.get(pos + 1).and_then(|r| if let Term::Tuple(v) = r { v.get(1).cloned() } else { None })
                });
                Ok(next.unwrap_or_else(|| Term::Atom(vm.intern("$end_of_table"))))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("dirty_update_counter", 3) => match (&args[0], &args[2]) {
            (Term::Atom(tab_a), Term::Int(inc)) => {
                let t = vm.mnesia_tables.entry(*tab_a).or_insert(MnesiaTable {
                    name: *tab_a, record_name: *tab_a, attributes: vec![], indices: vec![], is_bag: false, rows: vec![],
                });
                for r in &mut t.rows {
                    if let Term::Tuple(v) = r {
                        if v.len() >= 3 && term_eq_exact(&v[1], &args[1]) {
                            if let Term::Int(cur) = v[2] {
                                let nv = cur + *inc;
                                let mut vv = (**v).clone();
                                vv[2] = Term::Int(nv);
                                *r = Term::tuple(vv);
                                return Some(Ok(Term::Int(nv)));
                            }
                        }
                    }
                }
                let rec_a = t.record_name;
                t.rows.push(Term::tuple(vec![Term::Atom(rec_a), args[1].clone(), Term::Int(*inc)]));
                Ok(Term::Int(*inc))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("clear_table", 1) => {
            if let Term::Atom(tab_a) = args[0] {
                if let Some(t) = vm.mnesia_tables.get_mut(&tab_a) { t.rows.clear(); }
            }
            Ok(Term::tuple(vec![Term::Atom(vm.intern("atomic")), Term::Atom(vm.intern("ok"))]))
        }
        ("table_info", 2) => match (&args[0], &args[1]) {
            (Term::Atom(tab_a), Term::Atom(info)) => {
                let info_s = vm.atoms.get(*info).to_string();
                let tinfo = vm.mnesia_tables.get(tab_a).map(|t| (t.attributes.clone(), t.rows.len(), t.record_name, t.is_bag));
                let res = if let Some((attrs, rlen, rec_name, is_bag)) = tinfo {
                    match info_s.as_str() {
                        "attributes" => Term::list(attrs.iter().map(|&a| Term::Atom(a)).collect()),
                        "size" => Term::Int(rlen as i128),
                        "record_name" => Term::Atom(rec_name),
                        "type" => Term::Atom(vm.intern(if is_bag { "bag" } else { "set" })),
                        "wild_pattern" => {
                            let under = Term::Atom(vm.intern("_"));
                            let mut v = vec![Term::Atom(rec_name)];
                            for _ in 0..attrs.len() { v.push(under.clone()); }
                            Term::tuple(v)
                        }
                        _ => Term::Atom(vm.intern("undefined")),
                    }
                } else { Term::Atom(vm.intern("undefined")) };
                Ok(res)
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("select", 2) => match &args[0] {
            Term::Atom(tab_a) => {
                let rows = vm.mnesia_tables.get(tab_a).map(|t| t.rows.clone()).unwrap_or_default();
                let res = eval_match_spec(vm, &rows, &args[1]);
                Ok(Term::list(res))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("transaction", 1) => match vm.call_fun_sync(proc_idx, &args[0], &[]) {
            Ok(v) => Ok(Term::tuple(vec![Term::Atom(vm.intern("atomic")), v])),
            Err(e) => Ok(Term::tuple(vec![Term::Atom(vm.intern("aborted")), e.reason])),
        },
        ("activity", 2) => vm.call_fun_sync(proc_idx, &args[1], &[]),
        ("table", 1) => match &args[0] {
            Term::Atom(tab_a) => {
                let rows = vm.mnesia_tables.get(tab_a).map(|t| t.rows.clone()).unwrap_or_default();
                Ok(Term::list(rows))
            }
            _ => Ok(Term::Nil),
        },
        _ => return None,
    })
}

fn mnesia_write_row(vm: &mut Vm, tab_a: AtomId, row: Term) -> Result<Term, Exc> {
    let t = vm.mnesia_tables.entry(tab_a).or_insert(MnesiaTable {
        name: tab_a, record_name: tab_a, attributes: vec![], indices: vec![], is_bag: false, rows: vec![],
    });
    if !t.is_bag {
        if let Term::Tuple(rv) = &row {
            if rv.len() >= 2 {
                let k = &rv[1];
                t.rows.retain(|r| !matches!(r, Term::Tuple(v) if v.len() >= 2 && term_eq_exact(&v[1], k)));
            }
        }
    }
    t.rows.push(row);
    Ok(Term::Atom(vm.intern("ok")))
}

// ============================================================================
// 11. Additional Stdlib & OTP Modules (calendar, base64, crypto, re, etc.)
// ============================================================================

fn bif_calendar(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("local_time", 0) | ("universal_time", 0) => Ok(current_datetime_tuple()),
        ("universal_time_to_local_time", 1) => Ok(args[0].clone()),
        ("local_time_to_universal_time_dst", 1) => Ok(Term::list(vec![args[0].clone()])),
        ("now_to_datetime", 1) | ("now_to_universal_time", 1) | ("now_to_local_time", 1) => {
            if let Term::Tuple(v) = &args[0] {
                if v.len() == 3 {
                    if let (Term::Int(m), Term::Int(s)) = (&v[0], &v[1]) {
                        return Some(Ok(epoch_secs_to_datetime((*m * 1_000_000 + *s) as i64)));
                    }
                }
            }
            Err(vm.make_error("badarg"))
        }
        ("datetime_to_gregorian_seconds", 1) => match datetime_to_gregorian_secs(&args[0]) {
            Some(s) => Ok(Term::Int(s)),
            None => Err(vm.make_error("badarg")),
        },
        ("gregorian_seconds_to_datetime", 1) => match args[0] {
            Term::Int(gs) => Ok(epoch_secs_to_datetime((gs - 62167219200) as i64)),
            _ => Err(vm.make_error("badarg")),
        },
        ("seconds_to_daystime", 1) => match args[0] {
            Term::Int(s) => {
                let days = s / 86400;
                let rem = (s % 86400).abs();
                Ok(Term::tuple(vec![Term::Int(days), Term::tuple(vec![Term::Int(rem / 3600), Term::Int((rem % 3600) / 60), Term::Int(rem % 60)])]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("day_of_the_week", 1) => {
            if let Term::Tuple(v) = &args[0] {
                if v.len() == 3 {
                    let dt = Term::tuple(vec![args[0].clone(), Term::tuple(vec![Term::Int(0), Term::Int(0), Term::Int(0)])]);
                    if let Some(gs) = datetime_to_gregorian_secs(&dt) {
                        let days = (gs - 62167219200).div_euclid(86400); // 1970-01-01 = Thursday (4)
                        let dow = ((days + 3).rem_euclid(7)) + 1; // 1=Mon..7=Sun
                        return Some(Ok(Term::Int(dow)));
                    }
                }
            }
            Err(vm.make_error("badarg"))
        }
        _ => return None,
    })
}

fn base64_encode_bytes(data: &[u8]) -> Vec<u8> {
    const T: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = Vec::with_capacity((data.len() + 2) / 3 * 4);
    for chunk in data.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(T[((n >> 18) & 63) as usize]);
        out.push(T[((n >> 12) & 63) as usize]);
        out.push(if chunk.len() > 1 { T[((n >> 6) & 63) as usize] } else { b'=' });
        out.push(if chunk.len() > 2 { T[(n & 63) as usize] } else { b'=' });
    }
    out
}

fn base64_decode_bytes(data: &[u8]) -> Vec<u8> {
    fn val(b: u8) -> Option<u32> {
        match b {
            b'A'..=b'Z' => Some((b - b'A') as u32),
            b'a'..=b'z' => Some((b - b'a' + 26) as u32),
            b'0'..=b'9' => Some((b - b'0' + 52) as u32),
            b'+' | b'-' => Some(62),
            b'/' | b'_' => Some(63),
            _ => None,
        }
    }
    let clean: Vec<u8> = data.iter().copied().filter(|b| !b.is_ascii_whitespace() && *b != b'=').collect();
    let mut out = Vec::with_capacity(clean.len() * 3 / 4);
    for chunk in clean.chunks(4) {
        let mut vals = [0u32; 4];
        let mut cnt = 0;
        for (i, &b) in chunk.iter().enumerate() {
            if let Some(v) = val(b) { vals[i] = v; cnt += 1; }
        }
        if cnt >= 2 { out.push(((vals[0] << 2) | (vals[1] >> 4)) as u8); }
        if cnt >= 3 { out.push((((vals[1] & 0xF) << 4) | (vals[2] >> 2)) as u8); }
        if cnt >= 4 { out.push((((vals[2] & 0x3) << 6) | vals[3]) as u8); }
    }
    out
}

fn bif_base64(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("encode", 1) => {
            let mut buf = Vec::new();
            if collect_iolist(&args[0], &mut buf).is_err() { return Some(Err(vm.make_error("badarg"))); }
            Ok(Term::Bin(BinVal::from_bytes(base64_encode_bytes(&buf))))
        }
        ("decode", 1) => {
            let mut buf = Vec::new();
            if collect_iolist(&args[0], &mut buf).is_err() { return Some(Err(vm.make_error("badarg"))); }
            Ok(Term::Bin(BinVal::from_bytes(base64_decode_bytes(&buf))))
        }
        ("decode_to_string", 1) => {
            let mut buf = Vec::new();
            if collect_iolist(&args[0], &mut buf).is_err() { return Some(Err(vm.make_error("badarg"))); }
            let dec = base64_decode_bytes(&buf);
            Ok(Term::list(dec.into_iter().map(|b| Term::Int(b as i128)).collect()))
        }
        _ => return None,
    })
}

fn sha1_digest(data: &[u8]) -> [u8; 20] {
    let mut h: [u32; 5] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = data.to_vec();
    msg.push(0x80);
    while msg.len() % 64 != 56 { msg.push(0); }
    msg.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 { w[i] = u32::from_be_bytes([chunk[4*i], chunk[4*i+1], chunk[4*i+2], chunk[4*i+3]]); }
        for i in 16..80 { w[i] = (w[i-3] ^ w[i-8] ^ w[i-14] ^ w[i-16]).rotate_left(1); }
        let (mut a, mut b, mut c, mut d, mut e) = (h[0], h[1], h[2], h[3], h[4]);
        for i in 0..80 {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A827999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9EBA1u32),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1BBCDCu32),
                _ => (b ^ c ^ d, 0xCA62C1D6u32),
            };
            let temp = a.rotate_left(5).wrapping_add(f).wrapping_add(e).wrapping_add(k).wrapping_add(w[i]);
            e = d; d = c; c = b.rotate_left(30); b = a; a = temp;
        }
        h[0] = h[0].wrapping_add(a); h[1] = h[1].wrapping_add(b); h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d); h[4] = h[4].wrapping_add(e);
    }
    let mut out = [0u8; 20];
    for i in 0..5 { out[4*i..4*i+4].copy_from_slice(&h[i].to_be_bytes()); }
    out
}

fn sha256_digest(data: &[u8]) -> [u8; 32] {
    const K: [u32; 64] = [
        0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
        0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
        0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
        0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
        0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
        0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
        0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
        0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2,
    ];
    let mut h: [u32; 8] = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = data.to_vec();
    msg.push(0x80);
    while msg.len() % 64 != 56 { msg.push(0); }
    msg.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 { w[i] = u32::from_be_bytes([chunk[4*i], chunk[4*i+1], chunk[4*i+2], chunk[4*i+3]]); }
        for i in 16..64 {
            let s0 = w[i-15].rotate_right(7) ^ w[i-15].rotate_right(18) ^ (w[i-15] >> 3);
            let s1 = w[i-2].rotate_right(17) ^ w[i-2].rotate_right(19) ^ (w[i-2] >> 10);
            w[i] = w[i-16].wrapping_add(s0).wrapping_add(w[i-7]).wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh.wrapping_add(s1).wrapping_add(ch).wrapping_add(K[i]).wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g; g = f; f = e; e = d.wrapping_add(t1);
            d = c; c = b; b = a; a = t1.wrapping_add(t2);
        }
        let vals = [a, b, c, d, e, f, g, hh];
        for i in 0..8 { h[i] = h[i].wrapping_add(vals[i]); }
    }
    let mut out = [0u8; 32];
    for i in 0..8 { out[4*i..4*i+4].copy_from_slice(&h[i].to_be_bytes()); }
    out
}

fn bif_crypto(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("hash", 2) => {
            let mut buf = Vec::new();
            if collect_iolist(&args[1], &mut buf).is_err() { return Some(Err(vm.make_error("badarg"))); }
            let alg = match &args[0] { Term::Atom(a) => vm.atoms.get(*a), _ => return Some(Err(vm.make_error("badarg"))) };
            let out = match alg {
                "sha" | "sha1" => sha1_digest(&buf).to_vec(),
                "sha256" => sha256_digest(&buf).to_vec(),
                "md5" => md5_bytes(&buf).to_vec(),
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            Ok(Term::Bin(BinVal::from_bytes(out)))
        }
        ("mac", 4) => {
            let mac_type = match &args[0] { Term::Atom(a) => vm.atoms.get(*a), _ => return Some(Err(vm.make_error("badarg"))) };
            if mac_type != "hmac" { return Some(Err(vm.make_error("badarg"))); }
            let alg = match &args[1] { Term::Atom(a) => vm.atoms.get(*a), _ => return Some(Err(vm.make_error("badarg"))) };
            let mut key = Vec::new();
            let mut data = Vec::new();
            if collect_iolist(&args[2], &mut key).is_err() || collect_iolist(&args[3], &mut data).is_err() {
                return Some(Err(vm.make_error("badarg")));
            }
            let hash_fn: fn(&[u8]) -> Vec<u8> = match alg {
                "sha256" => |d| sha256_digest(d).to_vec(),
                "sha" | "sha1" => |d| sha1_digest(d).to_vec(),
                "md5" => |d| md5_bytes(d).to_vec(),
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            let block_size = 64usize;
            let mut k = if key.len() > block_size { hash_fn(&key) } else { key };
            k.resize(block_size, 0u8);
            let mut ipad = Vec::with_capacity(block_size + data.len());
            let mut opad = Vec::with_capacity(block_size + 32);
            for &b in &k { ipad.push(b ^ 0x36); opad.push(b ^ 0x5c); }
            ipad.extend_from_slice(&data);
            let inner = hash_fn(&ipad);
            opad.extend_from_slice(&inner);
            Ok(Term::Bin(BinVal::from_bytes(hash_fn(&opad))))
        }
        ("strong_rand_bytes", 1) | ("strong_rand_bytes_nif", 1) => match args[0] {
            Term::Int(n) if n >= 0 => {
                let mut out = vec![0u8; n as usize];
                if let Ok(mut f) = fs::File::open("/dev/urandom") {
                    let _ = f.read_exact(&mut out);
                } else {
                    let mut x = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos() as u64;
                    for b in &mut out { x = x.wrapping_mul(6364136223846793005).wrapping_add(1); *b = (x >> 33) as u8; }
                }
                Ok(Term::Bin(BinVal::from_bytes(out)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("exor", 2) => {
            let mut b1 = Vec::new();
            let mut b2 = Vec::new();
            if collect_iolist(&args[0], &mut b1).is_err() || collect_iolist(&args[1], &mut b2).is_err() || b1.len() != b2.len() {
                return Some(Err(vm.make_error("badarg")));
            }
            let out: Vec<u8> = b1.iter().zip(b2.iter()).map(|(&x, &y)| x ^ y).collect();
            Ok(Term::Bin(BinVal::from_bytes(out)))
        }
        ("hash_equals", 2) => match (&args[0], &args[1]) {
            (Term::Bin(a), Term::Bin(b)) if a.bit_len % 8 == 0 && b.bit_len % 8 == 0 && a.bit_len == b.bit_len => {
                let x = a.to_bytes_aligned();
                let y = b.to_bytes_aligned();
                let mut diff = 0u8;
                for (&u, &v) in x.iter().zip(y.iter()) { diff |= u ^ v; }
                Ok(b_atom(vm, diff == 0))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("hash_info", 1) => match &args[0] {
            Term::Atom(a) => {
                let (sz, blk, nid) = match vm.atoms.get(*a) {
                    "md5" => (16, 64, 4),
                    "sha" | "sha1" => (20, 64, 64),
                    "sha224" => (28, 64, 675),
                    "sha256" => (32, 64, 672),
                    "sha384" => (48, 128, 673),
                    "sha512" => (64, 128, 674),
                    _ => return Some(Err(vm.make_error("badarg"))),
                };
                let mut m = BTreeMap::new();
                m.insert(OrdTerm(Term::Atom(vm.intern("size"))), Term::Int(sz));
                m.insert(OrdTerm(Term::Atom(vm.intern("block_size"))), Term::Int(blk));
                m.insert(OrdTerm(Term::Atom(vm.intern("type"))), Term::Int(nid));
                Ok(Term::Map(Rc::new(m)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("cipher_info", 1) => match &args[0] {
            Term::Atom(a) => {
                let (nid, mode, aead, klen, ivlen, blk) = match vm.atoms.get(*a) {
                    "aes_128_cbc" => (419, "cbc_mode", false, 16, 16, 16),
                    "aes_192_cbc" => (423, "cbc_mode", false, 24, 16, 16),
                    "aes_256_cbc" => (427, "cbc_mode", false, 32, 16, 16),
                    "aes_128_ctr" => (904, "ctr_mode", false, 16, 16, 1),
                    "aes_256_ctr" => (906, "ctr_mode", false, 32, 16, 1),
                    "aes_128_gcm" => (895, "gcm_mode", true, 16, 12, 1),
                    "aes_256_gcm" => (901, "gcm_mode", true, 32, 12, 1),
                    _ => return Some(Err(vm.make_error("badarg"))),
                };
                let mut m = BTreeMap::new();
                m.insert(OrdTerm(Term::Atom(vm.intern("type"))), Term::Int(nid));
                m.insert(OrdTerm(Term::Atom(vm.intern("mode"))), Term::Atom(vm.intern(mode)));
                m.insert(OrdTerm(Term::Atom(vm.intern("prop_aead"))), b_atom(vm, aead));
                m.insert(OrdTerm(Term::Atom(vm.intern("key_length"))), Term::Int(klen));
                m.insert(OrdTerm(Term::Atom(vm.intern("iv_length"))), Term::Int(ivlen));
                m.insert(OrdTerm(Term::Atom(vm.intern("block_size"))), Term::Int(blk));
                Ok(Term::Map(Rc::new(m)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("hash_init", 1) => match &args[0] {
            Term::Atom(a) if matches!(vm.atoms.get(*a), "md5" | "sha" | "sha1" | "sha256") => {
                Ok(Term::tuple(vec![
                    Term::Atom(vm.intern("crypto_hash_state")),
                    Term::Atom(*a),
                    Term::Bin(BinVal::from_bytes(Vec::new())),
                ]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("hash_update", 2) => match &args[0] {
            Term::Tuple(v) if v.len() == 3 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "crypto_hash_state") => {
                if let Term::Bin(ref prev) = v[2] {
                    let mut buf = prev.to_bytes_aligned();
                    if collect_iolist(&args[1], &mut buf).is_err() {
                        return Some(Err(vm.make_error("badarg")));
                    }
                    Ok(Term::tuple(vec![v[0].clone(), v[1].clone(), Term::Bin(BinVal::from_bytes(buf))]))
                } else {
                    Err(vm.make_error("badarg"))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("hash_final", 1) => match &args[0] {
            Term::Tuple(v) if v.len() == 3 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "crypto_hash_state") => {
                let (Term::Atom(alg_id), Term::Bin(ref buf)) = (&v[1], &v[2]) else {
                    return Some(Err(vm.make_error("badarg")));
                };
                let bytes = buf.to_bytes_aligned();
                let out: Vec<u8> = match vm.atoms.get(*alg_id) {
                    "md5" => md5_bytes(&bytes).to_vec(),
                    "sha" | "sha1" => sha1_digest(&bytes).to_vec(),
                    "sha256" => sha256_digest(&bytes).to_vec(),
                    _ => return Some(Err(vm.make_error("badarg"))),
                };
                Ok(Term::Bin(BinVal::from_bytes(out)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("pbkdf2_hmac", 5) => {
            let alg = match &args[0] { Term::Atom(a) => vm.atoms.get(*a), _ => return Some(Err(vm.make_error("badarg"))) };
            let mut pass = Vec::new();
            let mut salt = Vec::new();
            if collect_iolist(&args[1], &mut pass).is_err() || collect_iolist(&args[2], &mut salt).is_err() {
                return Some(Err(vm.make_error("badarg")));
            }
            let (Term::Int(iters), Term::Int(dk_len)) = (&args[3], &args[4]) else {
                return Some(Err(vm.make_error("badarg")));
            };
            if *iters < 1 || *dk_len < 1 { return Some(Err(vm.make_error("badarg"))); }
            let hash_fn: fn(&[u8]) -> Vec<u8> = match alg {
                "sha256" => |d| sha256_digest(d).to_vec(),
                "sha" | "sha1" => |d| sha1_digest(d).to_vec(),
                "md5" => |d| md5_bytes(d).to_vec(),
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            let hmac = |key: &[u8], data: &[u8]| -> Vec<u8> {
                let mut k = if key.len() > 64 { hash_fn(key) } else { key.to_vec() };
                k.resize(64, 0);
                let mut ipad = Vec::with_capacity(64 + data.len());
                let mut opad = Vec::with_capacity(64 + 32);
                for &b in &k { ipad.push(b ^ 0x36); opad.push(b ^ 0x5c); }
                ipad.extend_from_slice(data);
                let inner = hash_fn(&ipad);
                opad.extend_from_slice(&inner);
                hash_fn(&opad)
            };
            let mut dk = Vec::new();
            let mut block_idx = 1u32;
            while dk.len() < *dk_len as usize {
                let mut s_i = salt.clone();
                s_i.extend_from_slice(&block_idx.to_be_bytes());
                let mut u = hmac(&pass, &s_i);
                let mut t = u.clone();
                for _ in 1..*iters {
                    u = hmac(&pass, &u);
                    for (tb, &ub) in t.iter_mut().zip(u.iter()) { *tb ^= ub; }
                }
                dk.extend_from_slice(&t);
                block_idx += 1;
            }
            dk.truncate(*dk_len as usize);
            Ok(Term::Bin(BinVal::from_bytes(dk)))
        }
        ("info_fips", 0) => Ok(Term::Atom(vm.intern("not_supported"))),
        ("version", 0) => Ok(Term::string("5.11")),
        ("info_lib", 0) => Ok(Term::list(vec![Term::tuple(vec![
            Term::Bin(BinVal::from_bytes(b"OpenSSL".to_vec())),
            Term::Int(810549408),
            Term::Bin(BinVal::from_bytes(b"OpenSSL 3.5.10 1 Dec 2026".to_vec())),
        ])])),
        ("rand_plugin_bytes", 2) => match &args[0] {
            Term::Int(n) if *n >= 0 => {
                let mut out = vec![0u8; *n as usize];
                if let Ok(mut f) = fs::File::open("/dev/urandom") {
                    let _ = f.read_exact(&mut out);
                } else {
                    let mut seed = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos() as u64 ^ 0x9e3779b97f4a7c15;
                    for b in out.iter_mut() {
                        seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
                        *b = (seed & 0xff) as u8;
                    }
                }
                Ok(Term::tuple(vec![Term::Bin(BinVal::from_bytes(out)), args[1].clone()]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("rand_plugin_next", 1) => {
            let mut b = [0u8; 8];
            if let Ok(mut f) = fs::File::open("/dev/urandom") {
                let _ = f.read_exact(&mut b);
            } else {
                let s = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos() as u64;
                b = s.to_be_bytes();
            }
            let v = u64::from_be_bytes(b) as i128;
            Ok(Term::tuple(vec![Term::Int(v), args[0].clone()]))
        }
        ("rand_plugin_uniform", 1) => {
            let mut b = [0u8; 8];
            if let Ok(mut f) = fs::File::open("/dev/urandom") {
                let _ = f.read_exact(&mut b);
            }
            let v = (u64::from_be_bytes(b) >> 11) as f64 * (1.0 / ((1u64 << 53) as f64));
            Ok(Term::tuple(vec![Term::Float(v), args[0].clone()]))
        }
        ("rand_plugin_uniform", 2) => match &args[0] {
            Term::Int(max) if *max >= 1 => {
                let mut b = [0u8; 8];
                if let Ok(mut f) = fs::File::open("/dev/urandom") {
                    let _ = f.read_exact(&mut b);
                }
                let r = (u64::from_be_bytes(b) as i128).rem_euclid(*max) + 1;
                Ok(Term::tuple(vec![Term::Int(r), args[1].clone()]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("info", 0) => {
            let mut m = BTreeMap::new();
            m.insert(OrdTerm(Term::Atom(vm.intern("otp_crypto_version"))), Term::string("5.11"));
            m.insert(OrdTerm(Term::Atom(vm.intern("compile_type"))), Term::Atom(vm.intern("normal")));
            m.insert(OrdTerm(Term::Atom(vm.intern("link_type"))), Term::Atom(vm.intern("dynamic")));
            m.insert(OrdTerm(Term::Atom(vm.intern("cryptolib_version_compiled"))), Term::string("OpenSSL 3.5.10 1 Dec 2026"));
            m.insert(OrdTerm(Term::Atom(vm.intern("cryptolib_version_linked"))), Term::string("OpenSSL 3.5.10 1 Dec 2026"));
            m.insert(OrdTerm(Term::Atom(vm.intern("fips_provider_available"))), b_atom(vm, false));
            Ok(Term::Map(Rc::new(m)))
        }
        ("engine_list", 0) => Ok(Term::Nil),
        ("engine_get_all_methods", 0) => Ok(Term::list(vec![
            Term::Atom(vm.intern("engine_method_rsa")),
            Term::Atom(vm.intern("engine_method_dsa")),
            Term::Atom(vm.intern("engine_method_dh")),
            Term::Atom(vm.intern("engine_method_rand")),
            Term::Atom(vm.intern("engine_method_ciphers")),
            Term::Atom(vm.intern("engine_method_digests")),
            Term::Atom(vm.intern("engine_method_pkey_meths")),
            Term::Atom(vm.intern("engine_method_pkey_asn1_meths")),
            Term::Atom(vm.intern("engine_method_ec")),
        ])),
        ("enable_fips_mode", 1) | ("engine_add", 1) | ("engine_get_id", 1) | ("engine_get_name", 1)
        | ("engine_load", 3 | 4) | ("engine_remove", 1) | ("engine_unload", 1 | 2)
        | ("ensure_engine_unloaded", 1 | 2) | ("mod_pow", 3)
        | ("compute_key", 4) | ("crypto_final", 1) | ("crypto_get_data", 1)
        | ("crypto_init", 3 | 4) | ("crypto_one_time", 4 | 5) | ("crypto_one_time_aead", 4 | 7)
        | ("crypto_update", 2) | ("decapsulate_key", 3) | ("encapsulate_key", 2)
        | ("generate_key", 2) | ("hash_final_xof", 2)
        | ("mac_final", 1) | ("mac_finalN", 2) | ("mac_update", 2)
        | ("private_decrypt", 4) | ("private_encrypt", 4) | ("public_decrypt", 4)
        | ("public_encrypt", 4) | ("sign", 4 | 5) | ("verify", 5 | 6)
        | ("mac_init", 2 | 3) => Err(vm.make_error("badarg")),
        ("supports", 0) => {
            let categories = ["hashs", "ciphers", "kems", "public_keys", "macs", "curves", "rsa_opts"];
            let mut out = Vec::new();
            for cat in categories {
                let items: Vec<Term> = crypto_supports_list(cat).iter().map(|s| Term::Atom(vm.intern(s))).collect();
                out.push(Term::tuple(vec![Term::Atom(vm.intern(cat)), Term::list(items)]));
            }
            Ok(Term::list(out))
        }
        ("supports", 1) => match &args[0] {
            Term::Atom(a) => {
                let name = vm.atoms.get(*a);
                let items = crypto_supports_list(name);
                if items.is_empty() {
                    Err(vm.make_error("badarg"))
                } else {
                    Ok(Term::list(items.iter().map(|s| Term::Atom(vm.intern(s))).collect()))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("ec_curves", 0) => {
            let items = crypto_supports_list("ec_curves");
            Ok(Term::list(items.iter().map(|s| Term::Atom(vm.intern(s))).collect()))
        }
        _ => return None,
    })
}

fn crypto_supports_list(cat: &str) -> &'static [&'static str] {
    match cat {
        "hashs" => &[
            "blake2s", "blake2b", "sm3", "shake256", "shake128", "sha3_512", "sha3_384",
            "sha3_256", "sha3_224", "sha512_256", "sha512_224", "sha512", "sha384",
            "sha256", "sha224", "sha", "ripemd160", "md5", "md4",
        ],
        "ciphers" => &[
            "chacha20", "aes_256_ofb", "aes_192_ofb", "aes_128_ofb", "sm4_ctr",
            "sm4_ofb", "sm4_cfb", "sm4_ecb", "sm4_cbc", "blowfish_ecb",
            "blowfish_ofb64", "blowfish_cfb64", "blowfish_cbc", "des_ede3_cfb",
            "des_ecb", "des_cfb", "des_cbc", "rc4", "rc2_cbc", "aes_128_cbc",
            "aes_192_cbc", "aes_256_cbc", "aes_128_cfb128", "aes_192_cfb128",
            "aes_256_cfb128", "aes_128_cfb8", "aes_192_cfb8", "aes_256_cfb8",
            "aes_128_ecb", "aes_192_ecb", "aes_256_ecb", "sm4_gcm", "sm4_ccm",
            "chacha20_poly1305", "aes_256_gcm", "aes_256_ccm", "aes_192_gcm",
            "aes_192_ccm", "aes_128_gcm", "aes_128_ccm", "aes_256_ctr",
            "aes_192_ctr", "aes_128_ctr", "des_ede3_cbc", "aes_cbc", "aes_ccm",
            "aes_cfb128", "aes_cfb8", "aes_ctr", "aes_ecb", "aes_gcm",
        ],
        "kems" => &["mlkem512", "mlkem768", "mlkem1024"],
        "public_keys" => &[
            "slh_dsa_sha2_256f", "slh_dsa_sha2_256s", "slh_dsa_shake_256f", "slh_dsa_shake_256s",
            "slh_dsa_sha2_192f", "slh_dsa_sha2_192s", "slh_dsa_shake_192f", "slh_dsa_shake_192s",
            "slh_dsa_sha2_128f", "slh_dsa_sha2_128s", "slh_dsa_shake_128f", "slh_dsa_shake_128s",
            "mldsa87", "mldsa65", "mldsa44", "rsa", "dss", "dh", "ec_gf2m", "ecdsa", "ecdh",
            "eddsa", "eddh", "srp",
        ],
        "macs" => &["cmac", "hmac", "poly1305"],
        "curves" => &[
            "secp160k1", "secp160r1", "secp160r2", "secp192k1", "secp224k1",
            "secp224r1", "secp256k1", "secp384r1", "secp521r1", "secp192r1",
            "prime192v1", "prime192v2", "prime192v3", "prime239v1", "prime239v2",
            "prime239v3", "secp256r1", "prime256v1", "wtls7", "wtls9", "wtls12",
            "brainpoolP160r1", "brainpoolP160t1", "brainpoolP192r1",
            "brainpoolP192t1", "brainpoolP224r1", "brainpoolP224t1",
            "brainpoolP256r1", "brainpoolP256t1", "brainpoolP320r1",
            "brainpoolP320t1", "brainpoolP384r1", "brainpoolP384t1",
            "brainpoolP512r1", "brainpoolP512t1", "sect163k1", "sect163r1",
            "sect163r2", "sect193r1", "sect193r2", "sect233k1", "sect233r1",
            "sect239k1", "sect283k1", "sect283r1", "sect409k1", "sect409r1",
            "sect571k1", "sect571r1", "c2pnb163v1", "c2pnb163v2", "c2pnb163v3",
            "c2pnb176v1", "c2tnb191v1", "c2tnb191v2", "c2tnb191v3", "c2pnb208w1",
            "c2tnb239v1", "c2tnb239v2", "c2tnb239v3", "c2pnb272w1", "c2pnb304w1",
            "c2tnb359v1", "c2pnb368w1", "c2tnb431r1", "wtls3", "wtls5", "wtls10", "wtls11",
            "secp112r1", "secp112r2", "secp128r1", "secp128r2", "wtls6", "wtls8",
            "sect113r1", "sect113r2", "sect131r1", "sect131r2", "wtls1", "wtls4", "ipsec3",
            "ipsec4", "ed25519", "ed448", "x25519", "x448",
        ],
        "ec_curves" => &[
            "secp160k1", "secp160r1", "secp160r2", "secp192k1", "secp224k1",
            "secp224r1", "secp256k1", "secp384r1", "secp521r1", "secp192r1",
            "prime192v1", "prime192v2", "prime192v3", "prime239v1", "prime239v2",
            "prime239v3", "secp256r1", "prime256v1", "wtls7", "wtls9", "wtls12",
            "brainpoolP160r1", "brainpoolP160t1", "brainpoolP192r1",
            "brainpoolP192t1", "brainpoolP224r1", "brainpoolP224t1",
            "brainpoolP256r1", "brainpoolP256t1", "brainpoolP320r1",
            "brainpoolP320t1", "brainpoolP384r1", "brainpoolP384t1",
            "brainpoolP512r1", "brainpoolP512t1", "sect163k1", "sect163r1",
            "sect163r2", "sect193r1", "sect193r2", "sect233k1", "sect233r1",
            "sect239k1", "sect283k1", "sect283r1", "sect409k1", "sect409r1",
            "sect571k1", "sect571r1", "c2pnb163v1", "c2pnb163v2", "c2pnb163v3",
            "c2pnb176v1", "c2tnb191v1", "c2tnb191v2", "c2tnb191v3", "c2pnb208w1",
            "c2tnb239v1", "c2tnb239v2", "c2tnb239v3", "c2pnb272w1", "c2pnb304w1",
            "c2tnb359v1", "c2pnb368w1", "c2tnb431r1", "wtls3", "wtls5", "wtls10", "wtls11",
            "secp112r1", "secp112r2", "secp128r1", "secp128r2", "wtls6", "wtls8",
            "sect113r1", "sect113r2", "sect131r1", "sect131r2", "wtls1", "wtls4", "ipsec3",
            "ipsec4", "ed25519", "ed448",
        ],
        "rsa_opts" => &[
            "rsa_pkcs1_pss_padding", "rsa_pss_saltlen", "rsa_mgf1_md",
            "rsa_pkcs1_oaep_padding", "rsa_oaep_label", "rsa_oaep_md",
            "signature_md", "rsa_pkcs1_padding", "rsa_x931_padding",
            "rsa_no_padding",
        ],
        _ => &[],
    }
}

fn bif_socket(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("number_of", 0) | ("number_of_monitors", 0) => Ok(Term::Int(0)),
        ("which_sockets", 0) | ("options", 0 | 1 | 2) | ("supports", 0 | 1 | 2) => Ok(Term::Nil),
        ("protocols", 0) => Ok(Term::list(vec![
            Term::tuple(vec![Term::Atom(vm.intern("igmp")), b_atom(vm, true)]),
            Term::tuple(vec![Term::Atom(vm.intern("ip")), b_atom(vm, true)]),
            Term::tuple(vec![Term::Atom(vm.intern("ipv6")), b_atom(vm, true)]),
            Term::tuple(vec![Term::Atom(vm.intern("mptcp")), b_atom(vm, true)]),
            Term::tuple(vec![Term::Atom(vm.intern("sctp")), b_atom(vm, true)]),
            Term::tuple(vec![Term::Atom(vm.intern("tcp")), b_atom(vm, true)]),
            Term::tuple(vec![Term::Atom(vm.intern("udp")), b_atom(vm, true)]),
        ])),
        ("is_supported", 1 | 2) => Ok(b_atom(vm, false)),
        ("protocol", 1) | ("option", 2) => Ok(b_atom(vm, false)),
        ("tables", 0) => Ok(Term::Map(Rc::new(BTreeMap::new()))),
        ("info", 0) => {
            let mut cnt = BTreeMap::new();
            cnt.insert(OrdTerm(Term::Atom(vm.intern("num_cnt_bits"))), Term::Int(64));
            for k in ["num_dinet","num_dinet6","num_dlocal","num_pip","num_psctp","num_ptcp","num_pudp","num_sockets","num_tdgrams","num_tseqpkgs","num_tstreams"] {
                cnt.insert(OrdTerm(Term::Atom(vm.intern(k))), Term::Int(0));
            }
            let mut sctp = BTreeMap::new();
            for k in ["bindx","connectx","peeloff","getladdrs","freeladdrs","getpaddrs","freepaddrs"] {
                sctp.insert(OrdTerm(Term::Atom(vm.intern(k))), b_atom(vm, true));
            }
            let mut backend = BTreeMap::new();
            backend.insert(OrdTerm(Term::Atom(vm.intern("name"))), Term::Atom(vm.intern("unix_essio")));
            backend.insert(OrdTerm(Term::Atom(vm.intern("sctp"))), Term::Map(Rc::new(sctp)));
            let mut m = BTreeMap::new();
            m.insert(OrdTerm(Term::Atom(vm.intern("counters"))), Term::Map(Rc::new(cnt)));
            m.insert(OrdTerm(Term::Atom(vm.intern("debug"))), b_atom(vm, false));
            m.insert(OrdTerm(Term::Atom(vm.intern("use_registry"))), b_atom(vm, true));
            m.insert(OrdTerm(Term::Atom(vm.intern("socket_debug"))), b_atom(vm, false));
            m.insert(OrdTerm(Term::Atom(vm.intern("load_nif_result"))), Term::Atom(vm.intern("ok")));
            m.insert(OrdTerm(Term::Atom(vm.intern("iow"))), b_atom(vm, false));
            m.insert(OrdTerm(Term::Atom(vm.intern("eei"))), b_atom(vm, true));
            m.insert(OrdTerm(Term::Atom(vm.intern("iov_max"))), Term::Int(1024));
            m.insert(OrdTerm(Term::Atom(vm.intern("io_backend"))), Term::Map(Rc::new(backend)));
            Ok(Term::Map(Rc::new(m)))
        }
        ("i", 0 | 1) => Ok(Term::Atom(vm.intern("ok"))),
        ("table", 1) => Err(vm.make_error("badarg")),
        ("open", 2) => Ok(Term::tuple(vec![
            Term::Atom(vm.intern("error")),
            Term::tuple(vec![
                Term::Atom(vm.intern("invalid")),
                Term::tuple(vec![Term::Atom(vm.intern("domain")), args[0].clone()]),
            ]),
        ])),
        ("open", 3) => {
            let detail = Term::tuple(vec![Term::Atom(vm.intern("protocol")), args[2].clone()]);
            Err(vm.make_error_tuple("invalid", detail))
        }
        ("rest_iov", 2) => Err(vm.make_error("function_clause")),
        _ => return None,
    })
}

fn bif_trace(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("session_create", 3) => match &args[0] {
            Term::Atom(name) => {
                let r = vm.next_ref;
                vm.next_ref += 1;
                Ok(Term::tuple(vec![
                    Term::Ref(r),
                    Term::tuple(vec![Term::Atom(*name), Term::Int(0)]),
                ]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("session_info", 1) => Ok(Term::list(vec![
            Term::tuple(vec![Term::Atom(vm.intern("legacy")), Term::Atom(vm.intern("default"))]),
        ])),
        ("delivered", 2) | ("function", 4) | ("info", 3) | ("recv", 3) | ("send", 3)
        | ("session_destroy", 1) | ("system", 3) => Err(vm.make_error("badarg")),
        _ => return None,
    })
}

fn bif_erl_ddll(vm: &mut Vm, f: &str, _args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, _args.len()) {
        ("info", 0) => Ok(Term::Nil),
        ("loaded_drivers", 0) => Ok(Term::tuple(vec![
            Term::Atom(vm.intern("ok")),
            Term::list(vec![
                Term::string("tcp_inet"),
                Term::string("udp_inet"),
                Term::string("sctp_inet"),
                Term::string("ram_file_drv"),
            ]),
        ])),
        ("load", 2) | ("load_driver", 2) => Ok(Term::tuple(vec![
            Term::Atom(vm.intern("error")),
            Term::tuple(vec![Term::Atom(vm.intern("open_error")), Term::Int(-10)]),
        ])),
        ("reload", 2) | ("reload_driver", 2) | ("unload", 1) | ("unload_driver", 1) =>
            Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("not_loaded"))])),
        ("demonitor", 1) | ("format_error", 1) | ("format_error_int", 1) | ("info", 1 | 2)
        | ("monitor", 2) | ("try_load", 3) | ("try_unload", 2) => Err(vm.make_error("badarg")),
        _ => return None,
    })
}

fn bif_net(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("gethostname", 0) => {
            let h = std::fs::read_to_string("/etc/hostname").unwrap_or_else(|_| "localhost".into());
            Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string(h.trim())]))
        }
        ("if_names", 0) => Ok(Term::tuple(vec![
            Term::Atom(vm.intern("ok")),
            Term::list(vec![Term::tuple(vec![Term::Int(1), Term::string("lo")])]),
        ])),
        ("if_index2name", 1) => match args[0] {
            Term::Int(1) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string("lo")])),
            Term::Int(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enxio"))])),
            _ => Err(vm.make_error("badarg")),
        },
        ("getifaddrs", 0) => {
            let flags = Term::list(vec![
                Term::Atom(vm.intern("up")),
                Term::Atom(vm.intern("loopback")),
                Term::Atom(vm.intern("running")),
            ]);
            let mut pkt_addr = BTreeMap::new();
            pkt_addr.insert(OrdTerm(Term::Atom(vm.intern("addr"))), Term::Bin(BinVal::from_bytes(vec![0; 6])));
            pkt_addr.insert(OrdTerm(Term::Atom(vm.intern("family"))), Term::Atom(vm.intern("packet")));
            pkt_addr.insert(OrdTerm(Term::Atom(vm.intern("protocol"))), Term::Int(0));
            pkt_addr.insert(OrdTerm(Term::Atom(vm.intern("hatype"))), Term::Atom(vm.intern("loopback")));
            pkt_addr.insert(OrdTerm(Term::Atom(vm.intern("ifindex"))), Term::Int(1));
            pkt_addr.insert(OrdTerm(Term::Atom(vm.intern("pkttype"))), Term::Atom(vm.intern("host")));
            let mut e1 = BTreeMap::new();
            e1.insert(OrdTerm(Term::Atom(vm.intern("flags"))), flags.clone());
            e1.insert(OrdTerm(Term::Atom(vm.intern("name"))), Term::string("lo"));
            e1.insert(OrdTerm(Term::Atom(vm.intern("addr"))), Term::Map(Rc::new(pkt_addr)));

            let mut v4_addr = BTreeMap::new();
            v4_addr.insert(OrdTerm(Term::Atom(vm.intern("port"))), Term::Int(0));
            v4_addr.insert(OrdTerm(Term::Atom(vm.intern("addr"))), Term::tuple(vec![Term::Int(127), Term::Int(0), Term::Int(0), Term::Int(1)]));
            v4_addr.insert(OrdTerm(Term::Atom(vm.intern("family"))), Term::Atom(vm.intern("inet")));
            let mut v4_mask = BTreeMap::new();
            v4_mask.insert(OrdTerm(Term::Atom(vm.intern("port"))), Term::Int(0));
            v4_mask.insert(OrdTerm(Term::Atom(vm.intern("addr"))), Term::tuple(vec![Term::Int(255), Term::Int(0), Term::Int(0), Term::Int(0)]));
            v4_mask.insert(OrdTerm(Term::Atom(vm.intern("family"))), Term::Atom(vm.intern("inet")));
            let mut e2 = BTreeMap::new();
            e2.insert(OrdTerm(Term::Atom(vm.intern("flags"))), flags.clone());
            e2.insert(OrdTerm(Term::Atom(vm.intern("name"))), Term::string("lo"));
            e2.insert(OrdTerm(Term::Atom(vm.intern("addr"))), Term::Map(Rc::new(v4_addr)));
            e2.insert(OrdTerm(Term::Atom(vm.intern("netmask"))), Term::Map(Rc::new(v4_mask)));

            let mut v6_addr = BTreeMap::new();
            v6_addr.insert(OrdTerm(Term::Atom(vm.intern("port"))), Term::Int(0));
            v6_addr.insert(OrdTerm(Term::Atom(vm.intern("addr"))), Term::tuple(vec![Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(1)]));
            v6_addr.insert(OrdTerm(Term::Atom(vm.intern("family"))), Term::Atom(vm.intern("inet6")));
            v6_addr.insert(OrdTerm(Term::Atom(vm.intern("scope_id"))), Term::Int(0));
            v6_addr.insert(OrdTerm(Term::Atom(vm.intern("flowinfo"))), Term::Int(0));
            let mut v6_mask = BTreeMap::new();
            v6_mask.insert(OrdTerm(Term::Atom(vm.intern("port"))), Term::Int(0));
            v6_mask.insert(OrdTerm(Term::Atom(vm.intern("addr"))), Term::tuple(vec![Term::Int(65535); 8]));
            v6_mask.insert(OrdTerm(Term::Atom(vm.intern("family"))), Term::Atom(vm.intern("inet6")));
            v6_mask.insert(OrdTerm(Term::Atom(vm.intern("scope_id"))), Term::Int(0));
            v6_mask.insert(OrdTerm(Term::Atom(vm.intern("flowinfo"))), Term::Int(0));
            let mut e3 = BTreeMap::new();
            e3.insert(OrdTerm(Term::Atom(vm.intern("flags"))), flags);
            e3.insert(OrdTerm(Term::Atom(vm.intern("name"))), Term::string("lo"));
            e3.insert(OrdTerm(Term::Atom(vm.intern("addr"))), Term::Map(Rc::new(v6_addr)));
            e3.insert(OrdTerm(Term::Atom(vm.intern("netmask"))), Term::Map(Rc::new(v6_mask)));

            Ok(Term::tuple(vec![
                Term::Atom(vm.intern("ok")),
                Term::list(vec![Term::Map(Rc::new(e1)), Term::Map(Rc::new(e2)), Term::Map(Rc::new(e3))]),
            ]))
        }
        ("getifaddrs", 1) => Err(vm.make_error("badarith")),
        ("getservbyname", 1 | 2) | ("getservbyport", 1 | 2) =>
            Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))])),
        ("getaddrinfo", 1 | 2) => {
            let host = term_to_utf8_string(&args[0]).unwrap_or_default();
            if host == "localhost" {
                let mut v6 = BTreeMap::new();
                v6.insert(OrdTerm(Term::Atom(vm.intern("port"))), Term::Int(0));
                v6.insert(OrdTerm(Term::Atom(vm.intern("addr"))), Term::tuple(vec![Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(1)]));
                v6.insert(OrdTerm(Term::Atom(vm.intern("family"))), Term::Atom(vm.intern("inet6")));
                v6.insert(OrdTerm(Term::Atom(vm.intern("scope_id"))), Term::Int(0));
                v6.insert(OrdTerm(Term::Atom(vm.intern("flowinfo"))), Term::Int(0));
                let v6_m = Term::Map(Rc::new(v6));

                let mut v4 = BTreeMap::new();
                v4.insert(OrdTerm(Term::Atom(vm.intern("port"))), Term::Int(0));
                v4.insert(OrdTerm(Term::Atom(vm.intern("addr"))), Term::tuple(vec![Term::Int(127), Term::Int(0), Term::Int(0), Term::Int(1)]));
                v4.insert(OrdTerm(Term::Atom(vm.intern("family"))), Term::Atom(vm.intern("inet")));
                let v4_m = Term::Map(Rc::new(v4));

                let mut out = Vec::new();
                for (fam, addr) in [("inet6", v6_m), ("inet", v4_m)] {
                    for (proto, st) in [("tcp", "stream"), ("udp", "dgram"), ("ip", "raw")] {
                        let mut m = BTreeMap::new();
                        m.insert(OrdTerm(Term::Atom(vm.intern("addr"))), addr.clone());
                        m.insert(OrdTerm(Term::Atom(vm.intern("family"))), Term::Atom(vm.intern(fam)));
                        m.insert(OrdTerm(Term::Atom(vm.intern("protocol"))), Term::Atom(vm.intern(proto)));
                        m.insert(OrdTerm(Term::Atom(vm.intern("socktype"))), Term::Atom(vm.intern(st)));
                        out.push(Term::Map(Rc::new(m)));
                    }
                }
                Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::list(out)]))
            } else {
                Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Nil]))
            }
        }
        ("info", 0) => {
            let mut m = BTreeMap::new();
            m.insert(OrdTerm(Term::Atom(vm.intern("netns"))), b_atom(vm, false));
            m.insert(OrdTerm(Term::Atom(vm.intern("debug"))), b_atom(vm, false));
            m.insert(OrdTerm(Term::Atom(vm.intern("load_nif_result"))), Term::Atom(vm.intern("ok")));
            Ok(Term::Map(Rc::new(m)))
        }
        _ => return None,
    })
}

// Recursive-descent regex engine supporting ^, $, ., [...], \d/\w/\s/\X, (...), (?:...), |, *, +, ?, {m,n}
#[derive(Clone, Debug)]
enum ReNode {
    Empty,
    Any,
    Start,
    End,
    Lit(char),
    Class { neg: bool, ranges: Vec<(char, char)>, singles: Vec<char> },
    Seq(Vec<ReNode>),
    Alt(Vec<ReNode>),
    Rep { inner: Box<ReNode>, min: usize, max: usize },
}

fn parse_regex(pat: &str) -> ReNode {
    let cs: Vec<char> = pat.chars().collect();
    let mut i = 0;
    parse_re_alt(&cs, &mut i)
}

fn parse_re_alt(cs: &[char], i: &mut usize) -> ReNode {
    let mut alts = vec![parse_re_seq(cs, i)];
    while *i < cs.len() && cs[*i] == '|' {
        *i += 1;
        alts.push(parse_re_seq(cs, i));
    }
    if alts.len() == 1 { alts.pop().unwrap() } else { ReNode::Alt(alts) }
}

fn parse_re_seq(cs: &[char], i: &mut usize) -> ReNode {
    let mut items = Vec::new();
    while *i < cs.len() && cs[*i] != '|' && cs[*i] != ')' {
        if let Some(atom) = parse_re_atom(cs, i) {
            let mut node = atom;
            // Parse optional quantifier
            if *i < cs.len() {
                match cs[*i] {
                    '*' => { *i += 1; if *i < cs.len() && cs[*i] == '?' { *i += 1; } node = ReNode::Rep { inner: Box::new(node), min: 0, max: usize::MAX }; }
                    '+' => { *i += 1; if *i < cs.len() && cs[*i] == '?' { *i += 1; } node = ReNode::Rep { inner: Box::new(node), min: 1, max: usize::MAX }; }
                    '?' => { *i += 1; if *i < cs.len() && cs[*i] == '?' { *i += 1; } node = ReNode::Rep { inner: Box::new(node), min: 0, max: 1 }; }
                    '{' => {
                        if let Some(rel) = cs[*i + 1..].iter().position(|&c| c == '}') {
                            let spec: String = cs[*i + 1..*i + 1 + rel].iter().collect();
                            let valid_quant = !spec.is_empty() && spec.chars().all(|c| c.is_ascii_digit() || c == ',' || c == ' ');
                            if valid_quant {
                                *i += rel + 2;
                                if *i < cs.len() && cs[*i] == '?' { *i += 1; }
                                let (min, max) = if let Some((a, b)) = spec.split_once(',') {
                                    let lo = a.trim().parse().unwrap_or(0);
                                    let hi = if b.trim().is_empty() { usize::MAX } else { b.trim().parse().unwrap_or(lo) };
                                    (lo, hi)
                                } else {
                                    let n = spec.trim().parse().unwrap_or(1);
                                    (n, n)
                                };
                                node = ReNode::Rep { inner: Box::new(node), min, max };
                            }
                        }
                    }
                    _ => {}
                }
            }
            items.push(node);
        }
    }
    match items.len() {
        0 => ReNode::Empty,
        1 => items.pop().unwrap(),
        _ => ReNode::Seq(items),
    }
}

fn parse_re_atom(cs: &[char], i: &mut usize) -> Option<ReNode> {
    if *i >= cs.len() { return None; }
    let c = cs[*i];
    *i += 1;
    match c {
        '^' => Some(ReNode::Start),
        '$' => Some(ReNode::End),
        '.' => Some(ReNode::Any),
        '(' => {
            if *i + 1 < cs.len() && cs[*i] == '?' && (cs[*i + 1] == ':' || cs[*i + 1] == 'i' || cs[*i + 1] == 'm') {
                while *i < cs.len() && cs[*i] != ':' && cs[*i] != ')' { *i += 1; }
                if *i < cs.len() && cs[*i] == ':' { *i += 1; }
            }
            let inner = parse_re_alt(cs, i);
            if *i < cs.len() && cs[*i] == ')' { *i += 1; }
            Some(inner)
        }
        '[' => {
            let neg = if *i < cs.len() && cs[*i] == '^' { *i += 1; true } else { false };
            let mut ranges = Vec::new();
            let mut singles = Vec::new();
            while *i < cs.len() && cs[*i] != ']' {
                let ch = if cs[*i] == '\\' && *i + 1 < cs.len() {
                    *i += 2;
                    match cs[*i - 1] {
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        'f' => '\x0c',
                        'v' => '\x0b',
                        other => other,
                    }
                } else {
                    let x = cs[*i];
                    *i += 1;
                    x
                };
                if *i + 1 < cs.len() && cs[*i] == '-' && cs[*i + 1] != ']' {
                    *i += 1;
                    let end_ch = if cs[*i] == '\\' && *i + 1 < cs.len() {
                        *i += 2;
                        cs[*i - 1]
                    } else {
                        let x = cs[*i];
                        *i += 1;
                        x
                    };
                    ranges.push((ch, end_ch));
                } else {
                    singles.push(ch);
                }
            }
            if *i < cs.len() && cs[*i] == ']' { *i += 1; }
            Some(ReNode::Class { neg, ranges, singles })
        }
        '\\' => {
            if *i < cs.len() {
                let esc = cs[*i];
                *i += 1;
                match esc {
                    'd' => Some(ReNode::Class { neg: false, ranges: vec![('0', '9')], singles: vec![] }),
                    'D' => Some(ReNode::Class { neg: true, ranges: vec![('0', '9')], singles: vec![] }),
                    'w' => Some(ReNode::Class { neg: false, ranges: vec![('a', 'z'), ('A', 'Z'), ('0', '9')], singles: vec!['_'] }),
                    'W' => Some(ReNode::Class { neg: true, ranges: vec![('a', 'z'), ('A', 'Z'), ('0', '9')], singles: vec!['_'] }),
                    's' => Some(ReNode::Class { neg: false, ranges: vec![], singles: vec![' ', '\t', '\n', '\r', '\x0b', '\x0c'] }),
                    'S' => Some(ReNode::Class { neg: true, ranges: vec![], singles: vec![' ', '\t', '\n', '\r', '\x0b', '\x0c'] }),
                    'v' => Some(ReNode::Class { neg: false, ranges: vec![], singles: vec!['\n', '\x0b', '\x0c', '\r', '\u{0085}', '\u{2028}', '\u{2029}'] }),
                    'V' => Some(ReNode::Class { neg: true, ranges: vec![], singles: vec!['\n', '\x0b', '\x0c', '\r', '\u{0085}', '\u{2028}', '\u{2029}'] }),
                    'h' => Some(ReNode::Class { neg: false, ranges: vec![], singles: vec![' ', '\t', '\u{00a0}'] }),
                    'H' => Some(ReNode::Class { neg: true, ranges: vec![], singles: vec![' ', '\t', '\u{00a0}'] }),
                    'n' => Some(ReNode::Lit('\n')),
                    'r' => Some(ReNode::Lit('\r')),
                    't' => Some(ReNode::Lit('\t')),
                    'f' => Some(ReNode::Lit('\x0c')),
                    other => Some(ReNode::Lit(other)),
                }
            } else { Some(ReNode::Lit('\\')) }
        }
        other => Some(ReNode::Lit(other)),
    }
}

fn re_match_positions(node: &ReNode, text: &[char], pos: usize, steps: &mut usize) -> Vec<usize> {
    re_match_positions_opts(node, text, pos, steps, false, false)
}

fn re_match_positions_opts(node: &ReNode, text: &[char], pos: usize, steps: &mut usize, caseless: bool, dotall: bool) -> Vec<usize> {
    if *steps > 50_000 { return vec![]; }
    *steps += 1;
    match node {
        ReNode::Empty => vec![pos],
        ReNode::Start => if pos == 0 { vec![pos] } else { vec![] },
        ReNode::End => if pos == text.len() { vec![pos] } else { vec![] },
        ReNode::Any => if pos < text.len() && (dotall || text[pos] != '\n') { vec![pos + 1] } else { vec![] },
        ReNode::Lit(c) => {
            if pos < text.len() && (text[pos] == *c || (caseless && text[pos].to_ascii_lowercase() == c.to_ascii_lowercase())) {
                vec![pos + 1]
            } else {
                vec![]
            }
        }
        ReNode::Class { neg, ranges, singles } => {
            if pos >= text.len() { return vec![]; }
            let ch = text[pos];
            let m = if caseless {
                let cl = ch.to_ascii_lowercase();
                singles.iter().any(|s| s.to_ascii_lowercase() == cl)
                    || ranges.iter().any(|(a, b)| {
                        let al = a.to_ascii_lowercase();
                        let bl = b.to_ascii_lowercase();
                        (ch >= *a && ch <= *b) || (cl >= al && cl <= bl)
                    })
            } else {
                singles.contains(&ch) || ranges.iter().any(|(a, b)| ch >= *a && ch <= *b)
            };
            if if *neg { !m } else { m } { vec![pos + 1] } else { vec![] }
        }
        ReNode::Seq(items) => {
            let mut cur = vec![pos];
            for item in items {
                let mut next = Vec::new();
                for p in cur {
                    for np in re_match_positions_opts(item, text, p, steps, caseless, dotall) {
                        if !next.contains(&np) { next.push(np); }
                    }
                }
                if next.is_empty() { return vec![]; }
                cur = next;
            }
            cur
        }
        ReNode::Alt(alts) => {
            let mut out = Vec::new();
            for a in alts {
                for np in re_match_positions_opts(a, text, pos, steps, caseless, dotall) {
                    if !out.contains(&np) { out.push(np); }
                }
            }
            out
        }
        ReNode::Rep { inner, min, max } => {
            let mut out = Vec::new();
            let mut frontier = vec![pos];
            if *min == 0 { out.push(pos); }
            let cap = (*max).min(text.len().saturating_sub(pos) + 1);
            for k in 1..=cap {
                let mut next = Vec::new();
                for p in &frontier {
                    for np in re_match_positions_opts(inner, text, *p, steps, caseless, dotall) {
                        if np != *p && !next.contains(&np) { next.push(np); }
                    }
                }
                if next.is_empty() { break; }
                if k >= *min {
                    for &np in &next { if !out.contains(&np) { out.push(np); } }
                }
                frontier = next;
            }
            out
        }
    }
}

fn simple_regex_match(pat: &str, text: &str) -> bool {
    let ast = parse_regex(pat);
    let tchars: Vec<char> = text.chars().collect();
    let anchored_start = pat.starts_with('^');
    let mut steps = 0usize;
    if anchored_start {
        !re_match_positions(&ast, &tchars, 0, &mut steps).is_empty()
    } else {
        for start in 0..=tchars.len() {
            if !re_match_positions(&ast, &tchars, start, &mut steps).is_empty() {
                return true;
            }
        }
        false
    }
}

fn bif_re(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("version", 0) => Ok(Term::Bin(BinVal::from_bytes(b"10.48 2026-08-31".to_vec()))),
        ("compile", 1) => match term_to_utf8_string(&args[0]) {
            Ok(p) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::tuple(vec![Term::Atom(vm.intern("re_pattern")), Term::string(&p)])])),
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("compile", 2) => match (term_to_utf8_string(&args[0]), args[1].to_vec()) {
            (Ok(p), Some(_)) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::tuple(vec![Term::Atom(vm.intern("re_pattern")), Term::string(&p)])])),
            _ => Err(vm.make_error("badarg")),
        },
        ("import", 1) => match &args[0] {
            Term::Tuple(v) if v.len() >= 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "re_exported_pattern") =>
                Ok(Term::tuple(vec![Term::Atom(vm.intern("re_pattern")), v[1].clone()])),
            _ => Err(vm.make_error("badarg")),
        },
        ("internal_run", 4) => Err(vm.make_error("badarg")),
        ("run", 2) | ("run", 3) => {
            let Ok(subj) = term_to_utf8_string(&args[0]) else { return Some(Err(vm.make_error("badarg"))); };
            let pat = match &args[1] {
                Term::Tuple(v) if v.len() == 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "re_pattern") =>
                    match term_to_utf8_string(&v[1]) { Ok(p) => p, Err(()) => return Some(Err(vm.make_error("badarg"))) },
                t => match term_to_utf8_string(t) { Ok(p) => p, Err(()) => return Some(Err(vm.make_error("badarg"))) },
            };
            let opts = if args.len() == 3 {
                match args[2].to_vec() { Some(v) => v, None => return Some(Err(vm.make_error("badarg"))) }
            } else { Vec::new() };
            let mut is_global = false;
            let mut caseless = false;
            let mut dotall = false;
            let mut cap_type = "index";
            let mut capture_none = false;
            for o in &opts {
                match o {
                    Term::Atom(a) if vm.atoms.get(*a) == "global" => is_global = true,
                    Term::Atom(a) if vm.atoms.get(*a) == "caseless" => caseless = true,
                    Term::Atom(a) if vm.atoms.get(*a) == "dotall" => dotall = true,
                    Term::Tuple(v) if v.len() >= 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "capture") => {
                        if matches!(v[1], Term::Atom(a) if vm.atoms.get(a) == "none"
                            || (vm.atoms.get(a) == "all_names" && !pat.contains("(?<") && !pat.contains("(?P<")))
                        {
                            capture_none = true;
                        }
                        if v.len() == 3 {
                            if let Term::Atom(t) = v[2] {
                                match vm.atoms.get(t) {
                                    "binary" => cap_type = "binary",
                                    "list" => cap_type = "list",
                                    _ => cap_type = "index",
                                }
                            }
                        }
                    }
                    _ => {}
                }
            }
            let ast = parse_regex(&pat);
            let tchars: Vec<char> = subj.chars().collect();
            let anchored_start = pat.starts_with('^');
            let mut matches: Vec<(usize, usize)> = Vec::new();
            let mut pos = 0usize;
            while pos <= tchars.len() {
                let mut steps = 0usize;
                let ends = re_match_positions_opts(&ast, &tchars, pos, &mut steps, caseless, dotall);
                if let Some(&end) = ends.iter().max() {
                    matches.push((pos, end));
                    if !is_global { break; }
                    pos = if end > pos { end } else { pos + 1 };
                } else {
                    if anchored_start { break; }
                    pos += 1;
                }
            }
            if matches.is_empty() {
                Ok(Term::Atom(vm.intern("nomatch")))
            } else if capture_none {
                Ok(Term::Atom(vm.intern("match")))
            } else {
                let fmt_cap = |(s, e): (usize, usize)| -> Term {
                    let slice: String = tchars[s..e].iter().collect();
                    match cap_type {
                        "binary" => Term::Bin(BinVal::from_bytes(slice.into_bytes())),
                        "list" => Term::string(&slice),
                        _ => {
                            let byte_s: usize = tchars[..s].iter().map(|c| c.len_utf8()).sum();
                            Term::tuple(vec![Term::Int(byte_s as i128), Term::Int(slice.len() as i128)])
                        }
                    }
                };
                if is_global {
                    let list: Vec<Term> = matches.into_iter().map(|m| Term::list(vec![fmt_cap(m)])).collect();
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("match")), Term::list(list)]))
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("match")), Term::list(vec![fmt_cap(matches[0])])]))
                }
            }
        }
        ("replace", 4) => {
            let Ok(subj) = term_to_utf8_string(&args[0]) else { return Some(Err(vm.make_error("badarg"))); };
            let pat = match &args[1] {
                Term::Tuple(v) if v.len() == 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "re_pattern") =>
                    match term_to_utf8_string(&v[1]) { Ok(p) => p, Err(()) => return Some(Err(vm.make_error("badarg"))) },
                t => match term_to_utf8_string(t) { Ok(p) => p, Err(()) => return Some(Err(vm.make_error("badarg"))) },
            };
            let Ok(repl) = term_to_utf8_string(&args[2]) else { return Some(Err(vm.make_error("badarg"))); };
            let Some(opts) = args[3].to_vec() else { return Some(Err(vm.make_error("badarg"))); };
            let global = opts.iter().any(|o| matches!(o, Term::Atom(a) if vm.atoms.get(*a) == "global"));
            let is_bin = opts.iter().any(|o| matches!(o, Term::Tuple(v) if v.len() == 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "return") && matches!(v[1], Term::Atom(a) if vm.atoms.get(a) == "binary")));
            let ast = parse_regex(&pat);
            let tchars: Vec<char> = subj.chars().collect();
            let mut out = String::new();
            let mut i = 0usize;
            let mut replaced_once = false;
            while i < tchars.len() {
                if !replaced_once || global {
                    let mut steps = 0usize;
                    let ends = re_match_positions(&ast, &tchars, i, &mut steps);
                    if let Some(&best_end) = ends.iter().max() {
                        if best_end > i {
                            out.push_str(&repl);
                            i = best_end;
                            replaced_once = true;
                            continue;
                        }
                    }
                }
                out.push(tchars[i]);
                i += 1;
            }
            if is_bin { Ok(Term::Bin(BinVal::from_bytes(out.into_bytes()))) } else { Ok(Term::string(&out)) }
        }
        ("split", 2) | ("split", 3) => {
            let Ok(subj) = term_to_utf8_string(&args[0]) else { return Some(Err(vm.make_error("badarg"))); };
            let Ok(pat) = term_to_utf8_string(&args[1]) else { return Some(Err(vm.make_error("badarg"))); };
            let opts = if args.len() == 3 {
                match args[2].to_vec() { Some(v) => v, None => return Some(Err(vm.make_error("badarg"))) }
            } else { vec![] };
            let is_list = opts.iter().any(|o| matches!(o, Term::Tuple(v) if v.len() == 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "return") && matches!(v[1], Term::Atom(a) if vm.atoms.get(a) == "list")));
            let trim = opts.iter().any(|o| matches!(o, Term::Atom(a) if vm.atoms.get(*a) == "trim"));
            let mut raw_parts: Vec<&str> = subj.split(&pat).collect();
            if trim {
                while raw_parts.last().map_or(false, |s| s.is_empty()) {
                    raw_parts.pop();
                }
            }
            let parts: Vec<Term> = raw_parts.into_iter().map(|s| {
                if is_list { Term::string(s) } else { Term::Bin(BinVal::from_bytes(s.as_bytes().to_vec())) }
            }).collect();
            Ok(Term::list(parts))
        }
        ("inspect", 2) => match (&args[0], &args[1]) {
            (Term::Tuple(v), Term::Atom(a)) if v.len() >= 2 && matches!(v[0], Term::Atom(p) if vm.atoms.get(p) == "re_pattern") && vm.atoms.get(*a) == "namelist" =>
                Ok(Term::tuple(vec![Term::Atom(vm.intern("namelist")), Term::Nil])),
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_records(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("get_module", 1) => match &args[0] {
            Term::NativeRec(r) => Ok(Term::Atom(r.module)),
            _ => Err(vm.make_error("badarg")),
        },
        ("get_name", 1) => match &args[0] {
            Term::NativeRec(r) => Ok(Term::Atom(r.name)),
            _ => Err(vm.make_error("badarg")),
        },
        ("get_field_names", 1) => match &args[0] {
            Term::NativeRec(r) => Ok(Term::list(r.fields.keys().map(|&k| Term::Atom(k)).collect())),
            other => Err(Exc { class: vm.intern("error"), reason: Term::tuple(vec![Term::Atom(vm.intern("badrecord")), other.clone()]) }),
        },
        ("is_exported", 1) => match &args[0] {
            Term::NativeRec(r) => Ok(b_atom(vm, r.exported)),
            other => Err(Exc { class: vm.intern("error"), reason: Term::tuple(vec![Term::Atom(vm.intern("badrecord")), other.clone()]) }),
        },
        ("get", 2) => match (&args[0], &args[1]) {
            (Term::Atom(k), Term::NativeRec(r)) => match r.fields.get(k) {
                Some(v) => Ok(v.clone()),
                None => Err(Exc { class: vm.intern("error"), reason: Term::tuple(vec![Term::Atom(vm.intern("badkey")), Term::Atom(*k)]) }),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("get_definition", 2) => Err(vm.make_error("badarg")),
        ("create", 4) => {
            if !matches!(args[3], Term::Map(_)) {
                return Some(Err(Exc { class: vm.intern("error"), reason: Term::tuple(vec![Term::Atom(vm.intern("badmap")), args[3].clone()]) }));
            }
            if !matches!(args[2], Term::Map(_)) {
                return Some(Err(Exc { class: vm.intern("error"), reason: Term::tuple(vec![Term::Atom(vm.intern("badmap")), args[2].clone()]) }));
            }
            match (&args[0], &args[1], &args[2]) {
                (Term::Atom(m), Term::Atom(n), Term::Map(fs)) => {
                    let mut fields = BTreeMap::new();
                    for (k, v) in fs.iter() {
                        match k.0 {
                            Term::Atom(ka) => { fields.insert(ka, v.clone()); }
                            _ => return Some(Err(vm.make_error("badarg"))),
                        }
                    }
                    Ok(Term::NativeRec(Rc::new(NativeRecVal { module: *m, name: *n, exported: false, fields })))
                }
                _ => Err(vm.make_error("badarg")),
            }
        }
        ("update", 4) => match &args[0] {
            Term::NativeRec(r) => {
                if !matches!(args[3], Term::Map(_)) {
                    return Some(Err(Exc { class: vm.intern("error"), reason: Term::tuple(vec![Term::Atom(vm.intern("badmap")), args[3].clone()]) }));
                }
                let mut fields = r.fields.clone();
                if let Term::Map(fs) = &args[3] {
                    for (k, v) in fs.iter() {
                        match k.0 {
                            Term::Atom(ka) if fields.contains_key(&ka) => { fields.insert(ka, v.clone()); }
                            Term::Atom(ka) => return Some(Err(Exc { class: vm.intern("error"), reason: Term::tuple(vec![Term::Atom(vm.intern("badkey")), Term::Atom(ka)]) })),
                            _ => return Some(Err(vm.make_error("badarg"))),
                        }
                    }
                }
                Ok(Term::NativeRec(Rc::new(NativeRecVal { module: r.module, name: r.name, exported: r.exported, fields })))
            }
            other => Err(Exc { class: vm.intern("error"), reason: Term::tuple(vec![Term::Atom(vm.intern("badrecord")), other.clone()]) }),
        },
        _ => return None,
    })
}

fn bif_persistent_term(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("put", 2) => {
            vm.persistent_terms.insert(OrdTerm(args[0].clone()), args[1].clone());
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("get", 0) => {
            let items: Vec<Term> = vm.persistent_terms.iter()
                .map(|(k, v)| Term::tuple(vec![k.0.clone(), v.clone()]))
                .collect();
            Ok(Term::list(items))
        }
        ("get", 1) => match vm.persistent_terms.get(&OrdTerm(args[0].clone())).cloned() {
            Some(v) => Ok(v),
            None => Err(vm.make_error("badarg")),
        },
        ("get", 2) => {
            Ok(vm.persistent_terms.get(&OrdTerm(args[0].clone())).cloned().unwrap_or_else(|| args[1].clone()))
        }
        ("erase", 1) => {
            let removed = vm.persistent_terms.remove(&OrdTerm(args[0].clone())).is_some();
            Ok(b_atom(vm, removed))
        }
        ("info", 0) => {
            let cnt = vm.persistent_terms.len() as i128;
            let mut m = BTreeMap::new();
            m.insert(OrdTerm(Term::Atom(vm.intern("count"))), Term::Int(cnt));
            m.insert(OrdTerm(Term::Atom(vm.intern("memory"))), Term::Int(cnt * 64));
            Ok(Term::Map(Rc::new(m)))
        }
        _ => return None,
    })
}

fn bif_atomics(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("new", 2) => match args[0] {
            Term::Int(n) if n >= 1 => {
                let id = vm.next_ref;
                vm.next_ref += 1;
                vm.atomics.insert(id, vec![0i64; n as usize]);
                Ok(Term::Ref(id))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("add_get", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Ref(id), Term::Int(ix), Term::Int(inc)) if *ix >= 1 => {
                if let Some(arr) = vm.atomics.get_mut(id) {
                    if let Some(slot) = arr.get_mut((*ix - 1) as usize) {
                        *slot += *inc as i64;
                        return Some(Ok(Term::Int(*slot as i128)));
                    }
                }
                Err(vm.make_error("badarg"))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("sub", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Ref(id), Term::Int(ix), Term::Int(dec)) if *ix >= 1 => {
                if let Some(arr) = vm.atomics.get_mut(id) {
                    if let Some(slot) = arr.get_mut((*ix - 1) as usize) {
                        *slot -= *dec as i64;
                        return Some(Ok(Term::Atom(vm.intern("ok"))));
                    }
                }
                Err(vm.make_error("badarg"))
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_counters(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("new", 2) => match args[0] {
            Term::Int(n) if n >= 1 => {
                let id = vm.next_ref;
                vm.next_ref += 1;
                vm.counters.insert(id, vec![0i64; n as usize]);
                Ok(Term::Ref(id))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("add", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Ref(id), Term::Int(ix), Term::Int(inc)) if *ix >= 1 => {
                if let Some(arr) = vm.counters.get_mut(id) {
                    if let Some(slot) = arr.get_mut((*ix - 1) as usize) {
                        *slot += *inc as i64;
                        return Some(Ok(Term::Atom(vm.intern("ok"))));
                    }
                }
                Err(vm.make_error("badarg"))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("get", 2) => match (&args[0], &args[1]) {
            (Term::Ref(id), Term::Int(ix)) if *ix >= 1 => {
                if let Some(arr) = vm.counters.get(id) {
                    if let Some(&v) = arr.get((*ix - 1) as usize) {
                        return Some(Ok(Term::Int(v as i128)));
                    }
                }
                Err(vm.make_error("badarg"))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("info", 1) => match &args[0] {
            Term::Ref(id) => {
                let sz = vm.counters.get(id).map(|v| v.len()).unwrap_or(0) as i128;
                let mut m = BTreeMap::new();
                m.insert(OrdTerm(Term::Atom(vm.intern("size"))), Term::Int(sz));
                m.insert(OrdTerm(Term::Atom(vm.intern("memory"))), Term::Int(sz * 8 + 64));
                Ok(Term::Map(Rc::new(m)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_queue(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("new", 0) => Ok(Term::tuple(vec![Term::Nil, Term::Nil])),
        ("in", 2) => match &args[1] {
            Term::Tuple(v) if v.len() == 2 => Ok(Term::tuple(vec![Term::cons(args[0].clone(), v[0].clone()), v[1].clone()])),
            _ => Err(vm.make_error("badarg")),
        },
        ("out", 1) => match &args[0] {
            Term::Tuple(v) if v.len() == 2 => {
                if let Term::Cons(f) = &v[1] {
                    Ok(Term::tuple(vec![Term::tuple(vec![Term::Atom(vm.intern("value")), f.0.clone()]), Term::tuple(vec![v[0].clone(), f.1.clone()])]))
                } else {
                    let mut rev = v[0].to_vec().unwrap_or_default();
                    rev.reverse();
                    if rev.is_empty() {
                        Ok(Term::tuple(vec![Term::Atom(vm.intern("empty")), args[0].clone()]))
                    } else {
                        let first = rev.remove(0);
                        Ok(Term::tuple(vec![Term::tuple(vec![Term::Atom(vm.intern("value")), first]), Term::tuple(vec![Term::Nil, Term::list(rev)])]))
                    }
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("len", 1) => match &args[0] {
            Term::Tuple(v) if v.len() == 2 => {
                let n = v[0].to_vec().map(|x| x.len()).unwrap_or(0) + v[1].to_vec().map(|x| x.len()).unwrap_or(0);
                Ok(Term::Int(n as i128))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("peek_r", 1) => match &args[0] {
            Term::Tuple(v) if v.len() == 2 => {
                if let Term::Cons(r) = &v[0] {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("value")), r.0.clone()]))
                } else if let Some(fl) = v[1].to_vec() {
                    if let Some(last) = fl.last() {
                        Ok(Term::tuple(vec![Term::Atom(vm.intern("value")), last.clone()]))
                    } else { Ok(Term::Atom(vm.intern("empty"))) }
                } else { Ok(Term::Atom(vm.intern("empty"))) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("filter", 2) => match &args[1] {
            Term::Tuple(v) if v.len() == 2 => {
                let mut items = v[1].to_vec().unwrap_or_default();
                let mut r = v[0].to_vec().unwrap_or_default();
                r.reverse();
                items.extend(r);
                let mut out = Vec::new();
                for it in items {
                    match vm.call_fun_sync(proc_idx, &args[0], &[it.clone()]) {
                        Ok(res) if is_true(&vm.atoms, &res) == Some(true) => out.push(it),
                        Ok(Term::Cons(_)) | Ok(Term::Nil) => {}
                        Ok(_) => {}
                        Err(e) => return Some(Err(e)),
                    }
                }
                Ok(Term::tuple(vec![Term::Nil, Term::list(out)]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_gb_trees(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("empty", 0) => Ok(Term::Map(Rc::new(BTreeMap::new()))),
        ("insert", 3) | ("enter", 3) | ("update", 3) => match &args[2] {
            Term::Map(m) => {
                let mut nm = (**m).clone();
                nm.insert(OrdTerm(args[0].clone()), args[1].clone());
                Ok(Term::Map(Rc::new(nm)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("lookup", 2) => match &args[1] {
            Term::Map(m) => match m.get(&OrdTerm(args[0].clone())) {
                Some(v) => Ok(Term::tuple(vec![Term::Atom(vm.intern("value")), v.clone()])),
                None => Ok(Term::Atom(vm.intern("none"))),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("get", 2) => match &args[1] {
            Term::Map(m) => match m.get(&OrdTerm(args[0].clone())) {
                Some(v) => Ok(v.clone()),
                None => Err(vm.make_error("function_clause")),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("delete_any", 2) => match &args[1] {
            Term::Map(m) => {
                let mut nm = (**m).clone();
                nm.remove(&OrdTerm(args[0].clone()));
                Ok(Term::Map(Rc::new(nm)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("values", 1) => match &args[0] {
            Term::Map(m) => Ok(Term::list(m.values().cloned().collect())),
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_orddict(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("new", 0) => Ok(Term::Nil),
        ("find", 2) => {
            for item in args[1].to_vec().unwrap_or_default() {
                if let Term::Tuple(v) = item {
                    if v.len() == 2 && term_eq_arith(&v[0], &args[0]) {
                        return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), v[1].clone()])));
                    }
                }
            }
            Ok(Term::Atom(vm.intern("error")))
        }
        ("store", 3) => {
            let mut items = args[2].to_vec().unwrap_or_default();
            items.retain(|it| !matches!(it, Term::Tuple(v) if v.len() == 2 && term_eq_arith(&v[0], &args[0])));
            items.push(Term::tuple(vec![args[0].clone(), args[1].clone()]));
            items.sort_by(|a, b| term_cmp(a, b, false));
            Ok(Term::list(items))
        }
        ("append", 3) => {
            let mut items = args[2].to_vec().unwrap_or_default();
            let mut found = false;
            for it in &mut items {
                if let Term::Tuple(v) = it {
                    if v.len() == 2 && term_eq_arith(&v[0], &args[0]) {
                        let mut cur = v[1].to_vec().unwrap_or_default();
                        cur.push(args[1].clone());
                        *it = Term::tuple(vec![v[0].clone(), Term::list(cur)]);
                        found = true;
                        break;
                    }
                }
            }
            if !found {
                items.push(Term::tuple(vec![args[0].clone(), Term::list(vec![args[1].clone()])]));
                items.sort_by(|a, b| term_cmp(a, b, false));
            }
            Ok(Term::list(items))
        }
        _ => return None,
    })
}

fn bif_rand(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("uniform", 1) => match args[0] {
            Term::Int(n) if n >= 1 => {
                let t = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos() as u64;
                let r = ((t.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407) >> 16) % (n as u64)) + 1;
                Ok(Term::Int(r as i128))
            }
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_error_logger(vm: &mut Vm, f: &str, _args: &[Term]) -> Option<Result<Term, Exc>> {
    match f {
        "error_report" | "info_msg" | "info_report" | "warning_msg" | "error_msg" => {
            Some(Ok(Term::Atom(vm.intern("ok"))))
        }
        _ => None,
    }
}

fn bif_init(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    match (f, args.len()) {
        ("get_arguments", 0) => {
            let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".into());
            let mut out = vec![
                Term::tuple(vec![
                    Term::Atom(vm.intern("progname")),
                    Term::list(vec![Term::string("erl")]),
                ]),
                Term::tuple(vec![
                    Term::Atom(vm.intern("home")),
                    Term::list(vec![Term::string(&home)]),
                ]),
            ];
            for (k, vals) in vm.cli_args.clone() {
                let ka = vm.intern(&k);
                let vlist: Vec<Term> = vals.into_iter().map(|s| Term::string(&s)).collect();
                out.push(Term::tuple(vec![Term::Atom(ka), Term::list(vlist)]));
            }
            Some(Ok(Term::list(out)))
        }
        ("get_argument", 1) => match &args[0] {
            Term::Atom(k) => {
                let ks = vm.atoms.get(*k);
                if let Some(vals) = vm.cli_args.get(ks) {
                    let vlist: Vec<Term> = vals.iter().map(|s| Term::string(s)).collect();
                    Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::list(vec![Term::list(vlist)])])))
                } else {
                    match ks {
                        "root" => Some(Ok(Term::tuple(vec![
                            Term::Atom(vm.intern("ok")),
                            Term::list(vec![Term::list(vec![Term::string("/usr/local/lib/erlang")])]),
                        ]))),
                        "boot" => Some(Ok(Term::tuple(vec![
                            Term::Atom(vm.intern("ok")),
                            Term::list(vec![Term::list(vec![Term::string("/usr/local/lib/erlang/bin/start")])]),
                        ]))),
                        "progname" => Some(Ok(Term::tuple(vec![
                            Term::Atom(vm.intern("ok")),
                            Term::list(vec![Term::list(vec![Term::string("erl")])]),
                        ]))),
                        "home" => {
                            let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".into());
                            Some(Ok(Term::tuple(vec![
                                Term::Atom(vm.intern("ok")),
                                Term::list(vec![Term::list(vec![Term::string(&home)])]),
                            ])))
                        }
                        _ => Some(Ok(Term::Atom(vm.intern("error")))),
                    }
                }
            }
            _ => Some(Ok(Term::Atom(vm.intern("error")))),
        },
        ("script_id", 0) => Some(Ok(Term::tuple(vec![
            Term::string("OTP  APN 181 01"),
            Term::string("29.2.1"),
        ]))),
        ("get_plain_arguments", 0) => Some(Ok(Term::list(
            vm.plain_args.iter().map(|s| Term::string(s)).collect(),
        ))),
        ("objfile_extension", 0) => Some(Ok(Term::string(".beam"))),
        ("ensure_loaded", 1) => bif_code(vm, "ensure_loaded", args),
        ("stop", 0) => {
            vm.halted = Some(0);
            Some(Ok(Term::Atom(vm.intern("ok"))))
        }
        ("get_status", 0) => Some(Ok(Term::tuple(vec![
            Term::Atom(vm.intern("started")),
            Term::Atom(vm.intern("started")),
        ]))),
        _ => None,
    }
}

fn bif_net_adm(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match f {
        "localhost" => Ok(Term::string("localhost")),
        "ping" => {
            let pong = match (args, &mut vm.dist) {
                ([Term::Atom(node)], Some(dist)) => dist.ping(vm.atoms.get(*node)),
                _ => false,
            };
            Ok(Term::Atom(vm.intern(if pong { "pong" } else { "pang" })))
        },
        "host_file" => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enoent"))])),
        _ => return None,
    })
}

fn bif_httpd_util(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("day", 1) => {
            let s = match args[0] {
                Term::Int(1) => "Mon", Term::Int(2) => "Tue", Term::Int(3) => "Wed",
                Term::Int(4) => "Thu", Term::Int(5) => "Fri", Term::Int(6) => "Sat",
                _ => "Sun",
            };
            Ok(Term::string(s))
        }
        ("month", 1) => {
            let s = match args[0] {
                Term::Int(1) => "Jan", Term::Int(2) => "Feb", Term::Int(3) => "Mar",
                Term::Int(4) => "Apr", Term::Int(5) => "May", Term::Int(6) => "Jun",
                Term::Int(7) => "Jul", Term::Int(8) => "Aug", Term::Int(9) => "Sep",
                Term::Int(10) => "Oct", Term::Int(11) => "Nov", _ => "Dec",
            };
            Ok(Term::string(s))
        }
        ("reason_phrase", 1) => {
            let s = match args[0] {
                Term::Int(200) => "OK", Term::Int(201) => "Created", Term::Int(204) => "No Content",
                Term::Int(301) => "Moved Permanently", Term::Int(302) => "Found", Term::Int(304) => "Not Modified",
                Term::Int(400) => "Bad Request", Term::Int(401) => "Unauthorized", Term::Int(403) => "Forbidden",
                Term::Int(404) => "Object Not Found", Term::Int(405) => "Method Not Allowed",
                Term::Int(500) => "Internal Server Error", Term::Int(503) => "Service Unavailable",
                _ => "OK",
            };
            Ok(Term::string(s))
        }
        ("rfc1123_date", 0) | ("rfc1123_date", 1) => Ok(Term::string("Tue, 22 Dec 2026 17:00:00 GMT")),
        _ => return None,
    })
}

fn uri_percent_decode(s: &str, plus_as_space: bool) -> Vec<u8> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(h1), Some(h2)) = ((bytes[i + 1] as char).to_digit(16), (bytes[i + 2] as char).to_digit(16)) {
                out.push(((h1 << 4) | h2) as u8);
                i += 3;
                continue;
            }
        } else if plus_as_space && bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    out
}

fn bif_uri_string(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("normalize", 1) | ("normalize", 2) => Ok(args[0].clone()),
        ("percent_decode", 1) => {
            let is_bin = matches!(args[0], Term::Bin(_));
            let s = term_to_utf8_string(&args[0]).unwrap_or_default();
            let decoded = uri_percent_decode(&s, false);
            if is_bin {
                Ok(Term::Bin(BinVal::from_bytes(decoded)))
            } else {
                Ok(Term::string(&String::from_utf8_lossy(&decoded)))
            }
        }
        ("dissect_query", 1) => {
            let is_bin = matches!(args[0], Term::Bin(_));
            let s = term_to_utf8_string(&args[0]).unwrap_or_default();
            let mut pairs = Vec::new();
            for part in s.split('&') {
                if part.is_empty() { continue; }
                let (k, v) = match part.split_once('=') {
                    Some((a, b)) => (a, Some(b)),
                    None => (part, None),
                };
                let kb = uri_percent_decode(k, true);
                let kt = if is_bin { Term::Bin(BinVal::from_bytes(kb)) } else { Term::string(&String::from_utf8_lossy(&kb)) };
                let vt = match v {
                    Some(vs) => {
                        let vb = uri_percent_decode(vs, true);
                        if is_bin { Term::Bin(BinVal::from_bytes(vb)) } else { Term::string(&String::from_utf8_lossy(&vb)) }
                    }
                    None => b_atom(vm, true),
                };
                pairs.push(Term::tuple(vec![kt, vt]));
            }
            Ok(Term::list(pairs))
        }
        ("parse", 1) => {
            let s = term_to_utf8_string(&args[0]).unwrap_or_default();
            let mut m = BTreeMap::new();
            m.insert(OrdTerm(Term::Atom(vm.intern("path"))), Term::Bin(BinVal::from_bytes(s.into_bytes())));
            Ok(Term::Map(Rc::new(m)))
        }
        ("recompose", 1) => {
            if let Term::Map(m) = &args[0] {
                let pk = OrdTerm(Term::Atom(vm.intern("path")));
                if let Some(p) = m.get(&pk) { return Some(Ok(p.clone())); }
            }
            Ok(Term::Bin(BinVal::from_bytes(Vec::new())))
        }
        _ => return None,
    })
}

fn bif_json(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("decode", 1) => {
            let s = term_to_utf8_string(&args[0]).unwrap_or_default();
            let mut pos = 0;
            let bytes = s.as_bytes();
            match parse_json_val(vm, bytes, &mut pos) {
                Some(t) => Ok(t),
                None => Err(vm.make_error("badarg")),
            }
        }
        ("encode", 1) => {
            let mut out = String::new();
            encode_json_val(vm, &args[0], &mut out);
            Ok(Term::Bin(BinVal::from_bytes(out.into_bytes())))
        }
        _ => return None,
    })
}

fn skip_ws(b: &[u8], pos: &mut usize) {
    while *pos < b.len() && b[*pos].is_ascii_whitespace() { *pos += 1; }
}

fn parse_json_str(b: &[u8], pos: &mut usize) -> Option<String> {
    if *pos >= b.len() || b[*pos] != b'"' { return None; }
    *pos += 1;
    let mut s = String::new();
    while *pos < b.len() {
        let c = b[*pos];
        *pos += 1;
        if c == b'"' { return Some(s); }
        if c == b'\\' && *pos < b.len() {
            let esc = b[*pos];
            *pos += 1;
            match esc {
                b'n' => s.push('\n'),
                b'r' => s.push('\r'),
                b't' => s.push('\t'),
                b'"' => s.push('"'),
                b'\\' => s.push('\\'),
                b'/' => s.push('/'),
                _ => s.push(esc as char),
            }
        } else {
            s.push(c as char);
        }
    }
    None
}

fn parse_json_val(vm: &mut Vm, b: &[u8], pos: &mut usize) -> Option<Term> {
    skip_ws(b, pos);
    if *pos >= b.len() { return None; }
    match b[*pos] {
        b'"' => parse_json_str(b, pos).map(|s| Term::Bin(BinVal::from_bytes(s.into_bytes()))),
        b'{' => {
            *pos += 1;
            let mut map = BTreeMap::new();
            skip_ws(b, pos);
            if *pos < b.len() && b[*pos] == b'}' { *pos += 1; return Some(Term::Map(Rc::new(map))); }
            loop {
                skip_ws(b, pos);
                let k = parse_json_str(b, pos)?;
                skip_ws(b, pos);
                if *pos >= b.len() || b[*pos] != b':' { return None; }
                *pos += 1;
                let v = parse_json_val(vm, b, pos)?;
                map.insert(OrdTerm(Term::Bin(BinVal::from_bytes(k.into_bytes()))), v);
                skip_ws(b, pos);
                if *pos < b.len() && b[*pos] == b',' { *pos += 1; continue; }
                if *pos < b.len() && b[*pos] == b'}' { *pos += 1; break; }
                return None;
            }
            Some(Term::Map(Rc::new(map)))
        }
        b'[' => {
            *pos += 1;
            let mut arr = Vec::new();
            skip_ws(b, pos);
            if *pos < b.len() && b[*pos] == b']' { *pos += 1; return Some(Term::Nil); }
            loop {
                let v = parse_json_val(vm, b, pos)?;
                arr.push(v);
                skip_ws(b, pos);
                if *pos < b.len() && b[*pos] == b',' { *pos += 1; continue; }
                if *pos < b.len() && b[*pos] == b']' { *pos += 1; break; }
                return None;
            }
            Some(Term::list(arr))
        }
        b't' if b[*pos..].starts_with(b"true") => { *pos += 4; Some(b_atom(vm, true)) }
        b'f' if b[*pos..].starts_with(b"false") => { *pos += 5; Some(b_atom(vm, false)) }
        b'n' if b[*pos..].starts_with(b"null") => { *pos += 4; Some(Term::Atom(vm.intern("null"))) }
        _ => {
            let start = *pos;
            while *pos < b.len() && (b[*pos].is_ascii_digit() || matches!(b[*pos], b'-' | b'+' | b'.' | b'e' | b'E')) { *pos += 1; }
            let s = std::str::from_utf8(&b[start..*pos]).ok()?;
            if s.contains('.') || s.contains('e') || s.contains('E') {
                s.parse::<f64>().ok().map(Term::Float)
            } else {
                s.parse::<i128>().ok().map(Term::Int)
            }
        }
    }
}

fn encode_json_val(vm: &Vm, t: &Term, out: &mut String) {
    match t {
        Term::Int(n) => out.push_str(&n.to_string()),
        Term::BigInt(b) => out.push_str(&b.to_radix_string(10)),
        Term::Float(f) => out.push_str(&format!("{}", f)),
        Term::Atom(a) => match vm.atoms.get(*a) {
            "true" => out.push_str("true"),
            "false" => out.push_str("false"),
            "null" | "undefined" => out.push_str("null"),
            s => { out.push('"'); out.push_str(s); out.push('"'); }
        },
        Term::Bin(b) => {
            let bytes = b.to_bytes_aligned();
            let s = String::from_utf8_lossy(&bytes);
            out.push('"');
            for c in s.chars() {
                match c {
                    '"' => out.push_str("\\\""),
                    '\\' => out.push_str("\\\\"),
                    '\n' => out.push_str("\\n"),
                    '\r' => out.push_str("\\r"),
                    '\t' => out.push_str("\\t"),
                    _ => out.push(c),
                }
            }
            out.push('"');
        }
        Term::Nil => out.push_str("[]"),
        Term::Cons(_) => {
            out.push('[');
            let mut first = true;
            for item in t.to_vec().unwrap_or_default() {
                if !first { out.push(','); }
                first = false;
                encode_json_val(vm, &item, out);
            }
            out.push(']');
        }
        Term::Map(m) => {
            out.push('{');
            let mut first = true;
            for (k, v) in m.iter() {
                if !first { out.push(','); }
                first = false;
                let ks = term_to_utf8_string(&k.0).unwrap_or_else(|_| format_term(&k.0, &vm.atoms));
                out.push('"'); out.push_str(&ks); out.push_str("\":");
                encode_json_val(vm, v, out);
            }
            out.push('}');
        }
        _ => out.push_str("null"),
    }
}

fn bif_qlc(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("q", 1) => Ok(args[0].clone()),
        ("e", 1) | ("eval", 1) => {
            let mut cur = args[0].clone();
            for _ in 0..8 {
                match cur {
                    Term::Nil | Term::Cons(_) => return Some(Ok(cur)),
                    Term::Fun(_) => match vm.call_fun_sync(proc_idx, &cur, &[]) {
                        Ok(next) => cur = next,
                        Err(e) => return Some(Err(e)),
                    },
                    Term::Tuple(ref v) => {
                        let mut next_fun = None;
                        for item in v.iter() {
                            if matches!(item, Term::Fun(_)) { next_fun = Some(item.clone()); break; }
                        }
                        if let Some(fun) = next_fun {
                            match vm.call_fun_sync(proc_idx, &fun, &[]) {
                                Ok(next) => cur = next,
                                Err(e) => return Some(Err(e)),
                            }
                        } else {
                            return Some(Ok(Term::Nil));
                        }
                    }
                    _ => return Some(Ok(Term::Nil)),
                }
            }
            Ok(Term::Nil)
        }
        ("cursor", 1) => {
            let items = match bif_qlc(vm, proc_idx, "e", args) {
                Some(Ok(v)) => v,
                _ => Term::Nil,
            };
            let id = vm.next_ets;
            vm.next_ets += 1;
            let nm = vm.intern("qlc_cursor");
            let rows = items.to_vec().unwrap_or_default();
            let prot = vm.intern("public");
            vm.ets_tables.insert(id, EtsTable { id, name: nm, owner: 0, keypos: 1, is_bag: true, ordered: false, protection: prot, rows });
            Ok(Term::Ref(id))
        }
        ("next_answers", 2) => match (&args[0], &args[1]) {
            (Term::Ref(id), Term::Int(n)) if *n >= 0 => {
                if let Some(tab) = vm.ets_tables.get_mut(id) {
                    let take = (*n as usize).min(tab.rows.len());
                    let out: Vec<Term> = tab.rows.drain(..take).collect();
                    Ok(Term::list(out))
                } else { Ok(Term::Nil) }
            }
            _ => Ok(Term::Nil),
        },
        ("delete_cursor", 1) => {
            if let Term::Ref(id) = args[0] { vm.ets_tables.remove(&id); }
            Ok(Term::Atom(vm.intern("ok")))
        }
        _ => return None,
    })
}

fn ber_decode_one(bytes: &[u8], pos: &mut usize) -> Option<Term> {
    if *pos >= bytes.len() { return None; }
    let first = bytes[*pos];
    *pos += 1;
    let class = ((first >> 6) & 0x03) as i128;
    let constructed = (first & 0x20) != 0;
    let mut tag_num = (first & 0x1F) as i128;
    if tag_num == 31 {
        tag_num = 0;
        loop {
            if *pos >= bytes.len() { return None; }
            let b = bytes[*pos];
            *pos += 1;
            tag_num = (tag_num << 7) | ((b & 0x7F) as i128);
            if (b & 0x80) == 0 { break; }
        }
    }
    let tag = (class << 16) | tag_num;
    if *pos >= bytes.len() { return None; }
    let lb = bytes[*pos];
    *pos += 1;
    let len = if (lb & 0x80) == 0 {
        lb as usize
    } else {
        let n = (lb & 0x7F) as usize;
        if n == 0 || *pos + n > bytes.len() { return None; }
        let mut l = 0usize;
        for _ in 0..n { l = (l << 8) | (bytes[*pos] as usize); *pos += 1; }
        l
    };
    if *pos + len > bytes.len() { return None; }
    let end = *pos + len;
    let val = if constructed {
        let mut items = Vec::new();
        while *pos < end {
            items.push(ber_decode_one(bytes, pos)?);
        }
        Term::list(items)
    } else {
        let slice = bytes[*pos..end].to_vec();
        *pos = end;
        Term::Bin(BinVal::from_bytes(slice))
    };
    Some(Term::tuple(vec![Term::Int(tag), val]))
}

fn ber_encode_one(t: &Term, out: &mut Vec<u8>) -> Result<(), ()> {
    match t {
        Term::Tuple(v) if v.len() == 2 => {
            let tag = match v[0] { Term::Int(n) => n, _ => return Err(()) };
            let class = ((tag >> 16) & 0x03) as u8;
            let tag_num = (tag & 0xFFFF) as u32;
            let mut body = Vec::new();
            let constructed = match &v[1] {
                Term::Nil => true,
                Term::Cons(_) => {
                    for item in v[1].to_vec().ok_or(())? { ber_encode_one(&item, &mut body)?; }
                    true
                }
                _ => {
                    collect_iolist(&v[1], &mut body)?;
                    false
                }
            };
            let first = (class << 6) | (if constructed { 0x20 } else { 0 });
            if tag_num < 31 {
                out.push(first | (tag_num as u8));
            } else {
                out.push(first | 31);
                let mut tmp = Vec::new();
                let mut x = tag_num;
                while x > 0 { tmp.push((x & 0x7F) as u8); x >>= 7; }
                for (i, &b) in tmp.iter().rev().enumerate() {
                    out.push(if i + 1 < tmp.len() { b | 0x80 } else { b });
                }
            }
            let len = body.len();
            if len < 128 {
                out.push(len as u8);
            } else {
                let mut lb = Vec::new();
                let mut l = len;
                while l > 0 { lb.push((l & 0xFF) as u8); l >>= 8; }
                lb.reverse();
                out.push(0x80 | (lb.len() as u8));
                out.extend_from_slice(&lb);
            }
            out.extend_from_slice(&body);
            Ok(())
        }
        _ => Err(()),
    }
}

fn bif_asn1rt_nif(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("decode_ber_tlv", 1) => match &args[0] {
            Term::Bin(b) if b.bit_len % 8 == 0 => {
                let bytes = b.to_bytes_aligned();
                let mut pos = 0usize;
                match ber_decode_one(&bytes, &mut pos) {
                    Some(tlv) => {
                        let rest = Term::Bin(BinVal::from_bytes(bytes[pos..].to_vec()));
                        Ok(Term::tuple(vec![tlv, rest]))
                    }
                    None => Err(vm.make_error("badarg")),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("encode_ber_tlv", 1) => {
            let mut out = Vec::new();
            match ber_encode_one(&args[0], &mut out) {
                Ok(()) => Ok(Term::Bin(BinVal::from_bytes(out))),
                Err(()) => Err(vm.make_error("badarg")),
            }
        }
        _ => return None,
    })
}

fn bif_prim_tty(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("sizeof_wchar", 0) => Ok(Term::Int(4)),
        ("load", 0) => Ok(Term::Atom(vm.intern("ok"))),
        ("init", 1) => match &args[0] {
            Term::Map(_) => {
                let r = vm.next_ref;
                vm.next_ref += 1;
                Ok(Term::tuple(vec![Term::Atom(vm.intern("state")), Term::Ref(r)]))
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("unicode", 1) => match &args[0] {
            Term::Tuple(v) if v.len() >= 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "state") => Ok(b_atom(vm, true)),
            other => Err(vm.make_error_tuple("badrecord", other.clone())),
        },
        ("handles", 1) => match &args[0] {
            Term::Tuple(v) if v.len() >= 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "state") => {
                Ok(Term::Map(Rc::new(BTreeMap::new())))
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("write", 2) => match &args[0] {
            Term::Tuple(v) if v.len() >= 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "state") => Ok(Term::Nil),
            _ => Err(vm.make_error("function_clause")),
        },
        ("reinit", 2) => match (&args[0], &args[1]) {
            (Term::Tuple(v), Term::Map(_)) if v.len() >= 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "state") => {
                Ok(args[0].clone())
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("close", 1) => Ok(Term::Atom(vm.intern("ok"))),
        ("tinfo", 0) => {
            let mut m = BTreeMap::new();
            m.insert(OrdTerm(Term::Atom(vm.intern("bool"))), Term::Nil);
            m.insert(OrdTerm(Term::Atom(vm.intern("num"))), Term::Nil);
            m.insert(OrdTerm(Term::Atom(vm.intern("str"))), Term::Nil);
            Ok(Term::Map(Rc::new(m)))
        }
        ("isatty", 1) => match &args[0] {
            Term::Atom(a) if matches!(vm.atoms.get(*a), "stdin" | "stdout" | "stderr") => Ok(b_atom(vm, false)),
            _ => Err(vm.make_error("badarg")),
        },
        ("tigetstr", 1) => Err(vm.make_error("badarg")),
        ("tigetnum", 1) => match &args[0] {
            Term::Bin(_) | Term::Int(_) | Term::Nil | Term::Cons(_) => Ok(Term::Int(-1)),
            _ => Err(vm.make_error("badarg")),
        },
        ("tigetflag", 1) => match &args[0] {
            Term::Bin(_) | Term::Int(_) | Term::Nil | Term::Cons(_) => Ok(b_atom(vm, false)),
            _ => Err(vm.make_error("badarg")),
        },
        ("npwcwidth", 1) | ("npwcwidth", 2) => match args[0] {
            Term::Int(0) => Ok(Term::Int(0)),
            Term::Int(c) if (1..=0x10FFFF).contains(&c) => Ok(Term::Int(1)),
            _ => Err(vm.make_error("badarg")),
        },
        ("wcswidth", 1) => match args[0].to_vec() {
            Some(v) if v.iter().all(|t| matches!(t, Term::Int(c) if (0..=0x10FFFF).contains(c))) =>
                Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(0)])),
            _ => Err(vm.make_error("badarg")),
        },
        ("tputs", 2) => Err(vm.make_error("badarg")),
        ("tty_is_open", 2) => match &args[0] {
            Term::Ref(_) => Ok(b_atom(vm, true)),
            _ => Err(vm.make_error("badarg")),
        },
        ("tty_create", 1) => match &args[0] {
            Term::Atom(a) if matches!(vm.atoms.get(*a), "stdout" | "stderr") => {
                let r = vm.next_ref;
                vm.next_ref += 1;
                Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Ref(r)]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("tty_init", 2) => match &args[0] {
            Term::Ref(_) => Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("setlocale", 1) => match &args[0] {
            Term::Ref(_) => Ok(b_atom(vm, true)),
            _ => Err(vm.make_error("badarg")),
        },
        ("tty_encoding", 1) => match &args[0] {
            Term::Ref(_) => Ok(Term::Atom(vm.intern("utf8"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("tty_window_size", 1) => match &args[0] {
            Term::Ref(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enotsup"))])),
            _ => Err(vm.make_error("badarg")),
        },
        ("tty_select", 2) => match &args[0] {
            Term::Ref(_) => Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("write_nif", 2) => match &args[0] {
            Term::Ref(_) => Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("read_nif", 3) => match &args[0] {
            Term::Ref(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Bin(BinVal::from_bytes(Vec::new()))])),
            _ => Err(vm.make_error("badarg")),
        },
        ("isprint", 1) => match args[0] {
            Term::Int(c) if (0..=0x10FFFF).contains(&c) => Ok(b_atom(vm, (32..=126).contains(&c))),
            _ => Err(vm.make_error("badarg")),
        },
        ("wcwidth", 1) => match args[0] {
            Term::Int(0) => Ok(Term::Int(0)),
            Term::Int(c) if (1..=0x10FFFF).contains(&c) => Ok(Term::Int(1)),
            _ => Err(vm.make_error("badarg")),
        },
        ("setupterm_nif", 0) => Ok(Term::Atom(vm.intern("ok"))),
        ("tigetnum_nif", 1) => Ok(Term::Int(-1)),
        ("tigetflag_nif", 1) => Ok(b_atom(vm, false)),
        ("tinfo_nif", 0) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enotsup"))])),
        ("tigetstr_nif", 1) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enotsup"))])),
        ("tputs_nif", 2) => Ok(Term::Bin(BinVal::from_bytes(Vec::new()))),
        _ => return None,
    })
}

fn unwrap_file_desc(t: &Term, atoms: &AtomTable) -> Term {
    if let Term::Tuple(v) = t {
        if v.len() == 3 && matches!(v[0], Term::Atom(a) if atoms.get(a) == "file_descriptor") {
            return v[2].clone();
        }
    }
    t.clone()
}

fn bif_prim_buffer(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("new", 0) => {
            let id = vm.next_ref;
            vm.next_ref += 1;
            vm.prim_buffers.insert(id, Vec::new());
            Ok(Term::Ref(id))
        }
        ("size", 1) => match &args[0] {
            Term::Ref(id) => match vm.prim_buffers.get(id) {
                Some(b) => Ok(Term::Int(b.len() as i128)),
                None => Err(vm.make_error("badarg")),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("write", 2) => match &args[0] {
            Term::Ref(id) => {
                let mut data = Vec::new();
                if collect_iolist(&args[1], &mut data).is_err() {
                    return Some(Err(vm.make_error("badarg")));
                }
                match vm.prim_buffers.get_mut(id) {
                    Some(b) => { b.extend_from_slice(&data); Ok(Term::Atom(vm.intern("ok"))) }
                    None => Err(vm.make_error("badarg")),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("read", 2) | ("copying_read", 2) => match (&args[0], &args[1]) {
            (Term::Ref(id), Term::Int(n)) if *n >= 0 => match vm.prim_buffers.get_mut(id) {
                Some(b) if (*n as usize) <= b.len() => {
                    let take = b.drain(..(*n as usize)).collect::<Vec<u8>>();
                    Ok(Term::Bin(BinVal::from_bytes(take)))
                }
                _ => Err(vm.make_error("badarg")),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("skip", 2) => match (&args[0], &args[1]) {
            (Term::Ref(id), Term::Int(n)) if *n >= 0 => match vm.prim_buffers.get_mut(id) {
                Some(b) if (*n as usize) <= b.len() => {
                    b.drain(..(*n as usize));
                    Ok(Term::Atom(vm.intern("ok")))
                }
                _ => Err(vm.make_error("badarg")),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("wipe", 1) => match &args[0] {
            Term::Ref(id) => match vm.prim_buffers.get_mut(id) {
                Some(b) => { b.clear(); Ok(Term::Atom(vm.intern("ok"))) }
                None => Err(vm.make_error("badarg")),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("peek_head", 1) => match &args[0] {
            Term::Ref(id) => match vm.prim_buffers.get(id) {
                Some(b) => Ok(Term::Bin(BinVal::from_bytes(b.clone()))),
                None => Err(vm.make_error("badarg")),
            },
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_prim_file(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    match (f, args.len()) {
        ("open", 2) => match bif_file(vm, "open", args) {
            Some(Ok(Term::Tuple(ref v)))
                if v.len() == 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "ok") =>
            {
                let fd = Term::tuple(vec![
                    Term::Atom(vm.intern("file_descriptor")),
                    Term::Atom(vm.intern("prim_file")),
                    v[1].clone(),
                ]);
                Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), fd])))
            }
            other => other,
        },
        ("copy", 3) => {
            let src = unwrap_file_desc(&args[0], &vm.atoms);
            let dst = unwrap_file_desc(&args[1], &vm.atoms);
            let limit: Option<u64> = match &args[2] {
                Term::Atom(a) if vm.atoms.get(*a) == "infinity" => Some(u64::MAX),
                Term::Int(n) if *n >= 0 => Some(*n as u64),
                _ => None,
            };
            match (src, dst, limit) {
                (Term::Port(sid), Term::Port(did), Some(lim)) => {
                    let mut buf = Vec::new();
                    let read_res = if let Some(sfh) = vm.file_handles.get_mut(&sid) {
                        if lim == u64::MAX {
                            sfh.read_to_end(&mut buf)
                        } else {
                            sfh.take(lim).read_to_end(&mut buf)
                        }
                    } else {
                        return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("ebadf"))])));
                    };
                    match read_res {
                        Ok(_) => {
                            if let Some(dfh) = vm.file_handles.get_mut(&did) {
                                match dfh.write_all(&buf) {
                                    Ok(()) => Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(buf.len() as i128)]))),
                                    Err(_) => Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("eio"))]))),
                                }
                            } else {
                                Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("ebadf"))])))
                            }
                        }
                        Err(_) => Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("eio"))]))),
                    }
                }
                _ => Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))]))),
            }
        }
        ("close", 1) | ("read", 2) | ("read_line", 1) | ("write", 2)
        | ("pread", 2) | ("pread", 3) | ("pwrite", 2) | ("pwrite", 3)
        | ("position", 2) | ("sync", 1) | ("datasync", 1) | ("truncate", 1)
        | ("advise", 4) | ("allocate", 3) => {
            let mut unwrapped = args.to_vec();
            unwrapped[0] = unwrap_file_desc(&args[0], &vm.atoms);
            bif_file(vm, f, &unwrapped)
        }
        ("write_file_info", 2) | ("write_file_info", 3) => match term_to_utf8_string(&args[0]) {
            Ok(p) => {
                if Path::new(&p).exists() {
                    #[cfg(unix)]
                    if let Term::Tuple(t) = &args[1] {
                        if t.len() > 7 {
                            if let Term::Int(mode) = t[7] {
                                use std::os::unix::fs::PermissionsExt;
                                let _ = fs::set_permissions(&p, fs::Permissions::from_mode(mode as u32));
                            }
                        }
                    }
                    Some(Ok(Term::Atom(vm.intern("ok"))))
                } else {
                    Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enoent"))])))
                }
            }
            Err(()) => Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badarg"))]))),
        },
        _ => bif_file(vm, f, args),
    }
}

fn bif_erl_prim_loader(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    match (f, args.len()) {
        ("list_dir", 1) => bif_file(vm, "list_dir", args),
        ("read_file", 1) => bif_file(vm, "read_file", args),
        ("read_file_info", 1) => bif_file(vm, "read_file_info", args),
        ("get_cwd", 0) => bif_file(vm, "get_cwd", &[]),
        ("get_path", 0) => Some(Ok(Term::tuple(vec![
            Term::Atom(vm.intern("ok")),
            Term::list(vm.code_paths.iter().map(|p| Term::string(&p.to_string_lossy())).collect()),
        ]))),
        _ => None,
    }
}

fn bif_prim_inet(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("close", 1) => match &args[0] {
            Term::Port(_) => Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("function_clause")),
        },
        ("getservbyname", 3) => match &args[0] {
            Term::Port(_) => {
                let name = match &args[1] {
                    Term::Atom(a) => Some(vm.atoms.get(*a).to_string()),
                    other => term_to_utf8_string(other).ok(),
                };
                let proto = match &args[2] {
                    Term::Atom(a) => Some(vm.atoms.get(*a).to_string()),
                    other => term_to_utf8_string(other).ok(),
                };
                match (name.as_deref(), proto.as_deref()) {
                    (Some("http"), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(80)])),
                    (Some("https"), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(443)])),
                    (Some("ssh"), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(22)])),
                    (Some("ftp"), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(21)])),
                    (Some("smtp"), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(25)])),
                    (Some("domain"), Some("tcp" | "udp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(53)])),
                    _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))])),
                }
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("getservbyport", 3) => match &args[0] {
            Term::Port(_) => {
                let proto = match &args[2] {
                    Term::Atom(a) => Some(vm.atoms.get(*a).to_string()),
                    other => term_to_utf8_string(other).ok(),
                };
                match (&args[1], proto.as_deref()) {
                    (Term::Int(80), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string("http")])),
                    (Term::Int(443), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string("https")])),
                    (Term::Int(22), Some("tcp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string("ssh")])),
                    (Term::Int(53), Some("tcp" | "udp")) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string("domain")])),
                    _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))])),
                }
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("gethostname", 1) => match &args[0] {
            Term::Port(_) => {
                let h = fs::read_to_string("/etc/hostname").unwrap_or_else(|_| "localhost".into());
                Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::string(h.trim())]))
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("getiflist", 1) => match &args[0] {
            Term::Port(_) => Ok(Term::tuple(vec![
                Term::Atom(vm.intern("ok")),
                Term::list(vec![Term::string("lo")]),
            ])),
            _ => Err(vm.make_error("function_clause")),
        },
        ("getif", 1) => match &args[0] {
            Term::Port(_) => Ok(Term::tuple(vec![
                Term::Atom(vm.intern("ok")),
                Term::list(vec![Term::tuple(vec![
                    Term::tuple(vec![Term::Int(127), Term::Int(0), Term::Int(0), Term::Int(1)]),
                    Term::tuple(vec![Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0)]),
                    Term::tuple(vec![Term::Int(255), Term::Int(0), Term::Int(0), Term::Int(0)]),
                ])]),
            ])),
            _ => Err(vm.make_error("function_clause")),
        },
        ("getifaddrs", 1) => match &args[0] {
            Term::Port(_) => {
                let lo = Term::tuple(vec![
                    Term::string("lo"),
                    Term::list(vec![
                        Term::tuple(vec![
                            Term::Atom(vm.intern("flags")),
                            Term::list(vec![
                                Term::Atom(vm.intern("up")),
                                Term::Atom(vm.intern("loopback")),
                                Term::Atom(vm.intern("running")),
                            ]),
                        ]),
                        Term::tuple(vec![
                            Term::Atom(vm.intern("addr")),
                            Term::tuple(vec![Term::Int(127), Term::Int(0), Term::Int(0), Term::Int(1)]),
                        ]),
                        Term::tuple(vec![
                            Term::Atom(vm.intern("netmask")),
                            Term::tuple(vec![Term::Int(255), Term::Int(0), Term::Int(0), Term::Int(0)]),
                        ]),
                        Term::tuple(vec![
                            Term::Atom(vm.intern("addr")),
                            Term::tuple(vec![Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(1)]),
                        ]),
                        Term::tuple(vec![
                            Term::Atom(vm.intern("netmask")),
                            Term::tuple(vec![Term::Int(65535), Term::Int(65535), Term::Int(65535), Term::Int(65535), Term::Int(65535), Term::Int(65535), Term::Int(65535), Term::Int(65535)]),
                        ]),
                        Term::tuple(vec![
                            Term::Atom(vm.intern("hwaddr")),
                            Term::list(vec![Term::Int(0); 6]),
                        ]),
                    ]),
                ]);
                Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::list(vec![lo])]))
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("setopts", 2) | ("setopt", 3) | ("chgopt", 3) | ("chgopts", 2) | ("ifset", 3) => match &args[0] {
            Term::Port(_) => Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("function_clause")),
        },
        ("getopt", 2) => match &args[0] {
            Term::Port(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), b_atom(vm, false)])),
            _ => Err(vm.make_error("function_clause")),
        },
        ("getopts", 2) => match &args[0] {
            Term::Port(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Nil])),
            _ => Err(vm.make_error("function_clause")),
        },
        ("ifget", 3) => match &args[0] {
            Term::Port(_) => {
                let mut out = Vec::new();
                if let Some(opts) = args[2].to_vec() {
                    for o in opts {
                        if let Term::Atom(a) = o {
                            match vm.atoms.get(a) {
                                "addr" => out.push(Term::tuple(vec![Term::Atom(a), Term::tuple(vec![Term::Int(127), Term::Int(0), Term::Int(0), Term::Int(1)])])),
                                "broadaddr" => out.push(Term::tuple(vec![Term::Atom(a), Term::tuple(vec![Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0)])])),
                                "netmask" => out.push(Term::tuple(vec![Term::Atom(a), Term::tuple(vec![Term::Int(255), Term::Int(0), Term::Int(0), Term::Int(0)])])),
                                "flags" => out.push(Term::tuple(vec![Term::Atom(a), Term::list(vec![Term::Atom(vm.intern("up")), Term::Atom(vm.intern("loopback")), Term::Atom(vm.intern("running"))])])),
                                _ => {}
                            }
                        }
                    }
                }
                Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::list(out)]))
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("bind", 3) => match &args[0] {
            Term::Port(id) => {
                if matches!(&args[1], Term::Atom(a) if vm.atoms.get(*a) == "undefined") {
                    return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))])));
                }
                vm.unbound_local_ports.remove(id);
                let pnum = match args[2] { Term::Int(n) => n, _ => 0 };
                Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(pnum)]))
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("listen", 1 | 2) => match &args[0] {
            Term::Port(id) => {
                if vm.unbound_local_ports.contains(id) {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))]))
                } else {
                    Ok(Term::Atom(vm.intern("ok")))
                }
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("connect", 3 | 4) => match &args[0] {
            Term::Port(_) => {
                let is_lo = match &args[1] {
                    Term::Tuple(t) if t.len() == 4 =>
                        matches!((&t[0], &t[1], &t[2], &t[3]), (Term::Int(127), Term::Int(0), Term::Int(0), Term::Int(1))),
                    Term::Tuple(t) if t.len() == 8 =>
                        t[0..7].iter().all(|x| matches!(x, Term::Int(0))) && matches!(t[7], Term::Int(1)),
                    _ => true,
                };
                let err = if is_lo { "econnrefused" } else { "enetunreach" };
                Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(err))]))
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("sendto", 3 | 4) => match &args[0] {
            Term::Port(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("enetunreach"))])),
            _ => Err(vm.make_error("function_clause")),
        },
        ("unrecv", 2) => match &args[0] {
            Term::Port(_) => Ok(Term::Atom(vm.intern("ok"))),
            _ => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("einval"))])),
        },
        ("sockname", 1) => match &args[0] {
            Term::Port(_) => Ok(Term::tuple(vec![
                Term::Atom(vm.intern("ok")),
                Term::tuple(vec![
                    Term::tuple(vec![Term::Int(0), Term::Int(0), Term::Int(0), Term::Int(0)]),
                    Term::Int(0),
                ]),
            ])),
            _ => Err(vm.make_error("function_clause")),
        },
        ("peeloff", 2) => match (&args[0], &args[1]) {
            (Term::Port(_), Term::Int(_)) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("closed"))])),
            (_, Term::Int(_)) => Err(vm.make_error("function_clause")),
            _ => Err(vm.make_error("badarith")),
        },
        ("accept", 1 | 2 | 3) | ("async_accept", 2) | ("async_connect", 4) | ("async_recv", 3)
        | ("connectx", 2 | 3) | ("ctl_cmd", 3)
        | ("getfd", 1) | ("getindex", 1) | ("getstat", 2)
        | ("getstatus", 1) | ("gettype", 1)
        | ("ignorefd", 2) | ("peername", 1)
        | ("peernames", 1 | 2) | ("recv", 2 | 3) | ("recvfrom", 2 | 3)
        | ("send", 2 | 3) | ("sendmsg", 3)
        | ("shutdown", 2) | ("socknames", 1 | 2)
        | ("attach", 1) | ("detach", 1) => {
            if !matches!(args[0], Term::Port(_)) {
                Err(vm.make_error("function_clause"))
            } else {
                Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("closed"))]))
            }
        }
        ("open", 2 | 3 | 4) => match (&args[0], &args[1]) {
            (Term::Atom(proto), Term::Atom(fam))
                if matches!(vm.atoms.get(*proto), "udp" | "tcp" | "sctp")
                && matches!(vm.atoms.get(*fam), "inet" | "inet6" | "local") =>
            {
                let id = vm.next_port;
                vm.next_port += 1;
                if vm.atoms.get(*fam) == "local" {
                    vm.unbound_local_ports.insert(id);
                }
                Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Port(id)]))
            }
            _ => Err(vm.make_error("function_clause")),
        },
        ("is_sockopt_val", 2) => {
            let valid = match &args[0] {
                Term::Atom(k) => match vm.atoms.get(*k) {
                    "active" => match &args[1] {
                        Term::Atom(v) => matches!(vm.atoms.get(*v), "true" | "false" | "once"),
                        Term::Int(n) => (-32768..=32767).contains(n),
                        _ => false,
                    },
                    "mode" => matches!(&args[1], Term::Atom(v) if matches!(vm.atoms.get(*v), "list" | "binary")),
                    "packet" => match &args[1] {
                        Term::Int(n) => matches!(n, 0 | 1 | 2 | 4),
                        Term::Atom(v) => matches!(
                            vm.atoms.get(*v),
                            "raw" | "sunrm" | "asn1" | "cdr" | "fcgi" | "line" | "tpkt"
                            | "http" | "httph" | "http_bin" | "httph_bin"
                        ),
                        _ => false,
                    },
                    "nodelay" | "reuseaddr" | "reuseport" | "keepalive" | "broadcast"
                    | "dontroute" | "ipv6_v6only" | "exit_on_close" | "send_timeout_close"
                    | "delay_send" | "deliver" | "show_econnreset" | "exclusiveaddruse"
                    | "bind_to_device" | "recvtos" | "recvtclass" | "recvttl" | "read_ahead" => {
                        is_true(&vm.atoms, &args[1]).is_some()
                    }
                    "buffer" | "recbuf" | "sndbuf" | "header" | "packet_size" | "priority"
                    | "tos" | "tclass" | "ttl" | "high_watermark" | "low_watermark"
                    | "high_msgq_watermark" | "low_msgq_watermark" | "read_packets"
                    | "send_timeout" | "backlog" | "line_delimiter" => {
                        matches!(&args[1], Term::Int(n) if *n >= 0)
                    }
                    _ => false,
                },
                _ => false,
            };
            Ok(b_atom(vm, valid))
        }
        _ => return None,
    })
}

fn bif_seq_trace(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("reset_trace", 0) => Ok(b_atom(vm, true)),
        ("get_token", 0) => Ok(Term::Nil),
        ("get_token", 1) => Err(vm.make_error("badarg")),
        ("set_token", 1) => match &args[0] {
            Term::Nil => Ok(Term::Nil),
            _ => Err(vm.make_error("function_clause")),
        },
        ("set_token", 2) => Err(vm.make_error("badarg")),
        ("print", 1) => Ok(Term::Atom(vm.intern("ok"))),
        ("print", 2) => match &args[0] {
            Term::Int(_) => Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("get_system_tracer", 0) => Ok(b_atom(vm, false)),
        ("set_system_tracer", 1) => match &args[0] {
            Term::Atom(a) if vm.atoms.get(*a) == "false" => Ok(b_atom(vm, false)),
            _ => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

fn bif_zlib(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("open", 0) => {
            let id = vm.next_port;
            vm.next_port += 1;
            Ok(Term::Port(id))
        }
        ("close", 1) | ("inflateEnd", 1) | ("deflateEnd", 1) | ("inflateReset", 1) => match &args[0] {
            Term::Port(_) => Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("inflateInit", 1) | ("inflateInit", 2) => match &args[0] {
            Term::Port(_) => Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("inflateInit", 3) => match (&args[0], &args[2]) {
            (Term::Port(_), Term::Atom(a)) if matches!(vm.atoms.get(*a), "reset" | "cut" | "error") => {
                Ok(Term::Atom(vm.intern("ok")))
            }
            (Term::Port(_), _) => Err(vm.make_error("bad_eos_behavior")),
            _ => Err(vm.make_error("badarg")),
        },
        ("inflate", 2) => match &args[0] {
            Term::Port(_) => {
                let mut buf = Vec::new();
                if collect_iolist(&args[1], &mut buf).is_err() {
                    return Some(Err(vm.make_error("badarg")));
                }
                match zlib_decompress(&buf) {
                    Ok(out) => Ok(Term::list(vec![Term::Bin(BinVal::from_bytes(out))])),
                    Err(_) => Err(vm.make_error("data_error")),
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("uncompress", 1) => {
            let mut buf = Vec::new();
            if collect_iolist(&args[0], &mut buf).is_err() {
                return Some(Err(vm.make_error("badarg")));
            }
            match zlib_decompress(&buf) {
                Ok(out) => Ok(Term::Bin(BinVal::from_bytes(out))),
                Err(_) => Err(vm.make_error("data_error")),
            }
        }
        _ => return None,
    })
}

fn bif_zstd(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("compress", 1) | ("decompress", 1) | ("get_dict_id", 1) | ("get_frame_header", 1) =>
            Err(vm.make_error("badarg")),
        ("context", 2) => match &args[1] {
            Term::Map(_) => Err(vm.make_error("badarg")),
            other => Err(vm.make_error_tuple("bad_generator", other.clone())),
        },
        ("dict", 3) => Err(vm.make_error("badarg")),
        _ => return None,
    })
}

fn bif_erts_debug(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("size" | "flat_size", 1) => {
            let sz = encode_etf(&args[0], &vm.atoms).len() as i128;
            Ok(Term::Int((sz / 8).max(1)))
        }
        ("size_shared", 1) => Ok(Term::Int(0)),
        ("same", 2) => Ok(b_atom(vm, term_cmp(&args[0], &args[1], true) == std::cmp::Ordering::Equal)),
        ("map_info", 1) => match &args[0] {
            Term::Map(_) => Err(vm.make_error("badarg")),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("copy_shared", 1) => Ok(args[0].clone()),
        ("copy_shared", 2) => match is_true(&vm.atoms, &args[1]) {
            Some(_) => Ok(args[0].clone()),
            None => Err(vm.make_error("badarg")),
        },
        ("alloc_blocks_size", 1) => Ok(Term::Atom(vm.intern("undefined"))),
        ("df", 1 | 2 | 3) | ("dis_to_file", 2) => match &args[0] {
            Term::Atom(m) if vm.ensure_module(*m).is_some() => Ok(Term::Atom(vm.intern("ok"))),
            _ => return None,
        },
        ("disassemble", 1) => Ok(b_atom(vm, false)),
        ("lcnt_clear", 0) | ("lcnt_collect", 0) => Ok(Term::Atom(vm.intern("error"))),
        ("lc_graph", 0) => Ok(Term::Atom(vm.intern("notsup"))),
        ("interpreter_size", 0) => Ok(Term::Int(65536)),
        ("instructions", 0) => Ok(Term::list(vec![Term::Atom(vm.intern("move")), Term::Atom(vm.intern("return"))])),
        ("breakpoint", 2) | ("dirty", 3) | ("dirty_cpu", 2) | ("dirty_io", 2)
        | ("dist_ext_to_term", 2) | ("lcnt_control", 1 | 2) | ("unaligned_bitstring", 2) =>
            Err(vm.make_error("badarg")),
        _ => return None,
    })
}

fn bif_sys(vm: &mut Vm, f: &str, _args: &[Term]) -> Option<Result<Term, Exc>> {
    match f {
        "handle_system_msg" => Some(Ok(Term::Atom(vm.intern("ok")))),
        _ => None,
    }
}

fn bif_decode_packet(vm: &mut Vm, pkt_type: &Term, bin: &Term, _opts: &Term) -> Result<Term, Exc> {
    let bytes = match bin {
        Term::Bin(b) if b.bit_len % 8 == 0 => b.to_bytes_aligned(),
        _ => return Err(vm.make_error("badarg")),
    };
    let ptype = match pkt_type { Term::Atom(a) => vm.atoms.get(*a).to_string(), _ => "raw".into() };
    if ptype == "line" {
        if let Some(pos) = bytes.iter().position(|&b| b == b'\n') {
            let line = bytes[..=pos].to_vec();
            let rest = bytes[pos + 1..].to_vec();
            return Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Bin(BinVal::from_bytes(line)), Term::Bin(BinVal::from_bytes(rest))]));
        }
        return Ok(Term::tuple(vec![Term::Atom(vm.intern("more")), Term::Atom(vm.intern("undefined"))]));
    }
    Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), bin.clone(), Term::Bin(BinVal::from_bytes(Vec::new()))]))
}
