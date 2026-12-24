// ============================================================================
// Kylix VM - File 2 of 2: BIFs, ETF Codec, MD5, I/O, ETS & Runtime Modules
// Pure Rust std, zero external crates, Erlang/OTP 29 compatible.
// ============================================================================

use crate::*;
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::rc::Rc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

// ============================================================================
// 1. Main BIF Dispatch
// ============================================================================

/// What system_info/1 reports.
const SCHEDULERS: usize = 4;

/// The modules that ERTS loads before anything else.
pub const ERTS_MODULES: &[&str] = &[
    "atomics", "counters", "erl_init", "erl_prim_loader", "erl_tracer", "erlang", "erts_code_purger",
    "erts_dirty_process_signal_handler", "erts_internal", "erts_literal_area_collector", "erts_trace_cleaner", "init",
    "persistent_term", "prim_buffer", "prim_eval", "prim_file", "prim_inet", "prim_net", "prim_socket", "prim_zip",
    "socket_registry", "zlib",
];

/// Those of them, and other NIF modules, whose C functions are here. The rest is their Erlang code.
const PRELOADED: &[&str] = &[
    "erlang", "erts_internal", "erts_code_purger", "prim_socket", "socket_registry", "init", "atomics", "counters", "persistent_term",
];

/// Whether M:F/A is implemented here: an ERTS preload or C code of OTP.
pub fn is_native(vm: &mut Vm, m: AtomId, f: AtomId, arity: usize) -> bool {
    if m == atom::ERLANG { return true; }
    let atoms = &vm.atoms;
    *vm.native.entry((m, f, arity)).or_insert_with(|| {
        PRELOADED.contains(&atoms.get(m)) || otp_native::is_native(atoms.get(m), atoms.get(f), arity)
    })
}

fn guard_int(n: usize) -> Option<Term> { Some(Term::Int(n as i128)) }
fn guard_bool(b: bool) -> Option<Term> { Some(Term::Atom(if b { atom::TRUE } else { atom::FALSE })) }

/// Guard BIFs with one argument. None: another BIF, or an argument for which it fails.
pub fn guard_bif1(f: AtomId, a: &Term) -> Option<Term> {
    match (f, a) {
        (atom::IS_ATOM, _) => guard_bool(matches!(a, Term::Atom(_))),
        (atom::IS_BOOLEAN, _) => guard_bool(matches!(a, Term::Atom(atom::TRUE | atom::FALSE))),
        (atom::IS_INTEGER, _) => guard_bool(a.is_integer()),
        (atom::IS_FLOAT, _) => guard_bool(matches!(a, Term::Float(_))),
        (atom::IS_NUMBER, _) => guard_bool(a.is_number()),
        (atom::IS_LIST, _) => guard_bool(matches!(a, Term::Nil | Term::Cons(_))),
        (atom::IS_TUPLE, _) => guard_bool(matches!(a, Term::Tuple(_))),
        (atom::IS_MAP, _) => guard_bool(matches!(a, Term::Map(_))),
        (atom::IS_BINARY, _) => guard_bool(matches!(a, Term::Bin(b) if b.bit_len % 8 == 0)),
        (atom::IS_BITSTRING, _) => guard_bool(matches!(a, Term::Bin(_))),
        (atom::IS_PID, _) => guard_bool(matches!(a, Term::Pid(_))),
        (atom::IS_REFERENCE, _) => guard_bool(matches!(a, Term::Ref(_))),
        (atom::IS_PORT, _) => guard_bool(matches!(a, Term::Port(_))),
        (atom::IS_FUNCTION, _) => guard_bool(matches!(a, Term::Fun(_))),
        (atom::NOT, Term::Atom(b @ (atom::TRUE | atom::FALSE))) => guard_bool(*b == atom::FALSE),
        (atom::HD, Term::Cons(c)) => Some(c.0.clone()),
        (atom::TL, Term::Cons(c)) => Some(c.1.clone()),
        (atom::LENGTH, _) => {
            let (mut n, mut l) = (0, a);
            while let Term::Cons(c) = l { (n, l) = (n + 1, &c.1); }
            if matches!(l, Term::Nil) { guard_int(n) } else { None }
        }
        (atom::TUPLE_SIZE, Term::Tuple(t)) => guard_int(t.len()),
        (atom::MAP_SIZE, Term::Map(m)) => guard_int(m.len()),
        (atom::BYTE_SIZE, Term::Bin(b)) => guard_int(b.bit_len.div_ceil(8)),
        (atom::BIT_SIZE, Term::Bin(b)) => guard_int(b.bit_len),
        _ => None,
    }
}

/// Guard BIFs with two arguments, as above.
pub fn guard_bif2(f: AtomId, a: &Term, b: &Term) -> Option<Term> {
    match (f, a, b) {
        (atom::EQ_EXACT, ..) => guard_bool(term_eq_exact(a, b)),
        (atom::NE_EXACT, ..) => guard_bool(!term_eq_exact(a, b)),
        (atom::EQ, ..) => guard_bool(term_eq_arith(a, b)),
        (atom::NE, ..) => guard_bool(!term_eq_arith(a, b)),
        (atom::LT, ..) => guard_bool(term_cmp(a, b, false) == Ordering::Less),
        (atom::LE, ..) => guard_bool(term_cmp(a, b, false) != Ordering::Greater),
        (atom::GT, ..) => guard_bool(term_cmp(a, b, false) == Ordering::Greater),
        (atom::GE, ..) => guard_bool(term_cmp(a, b, false) != Ordering::Less),
        (_, Term::Int(x), Term::Int(y)) => match f {
            atom::ADD => x.checked_add(*y),
            atom::SUB => x.checked_sub(*y),
            atom::MUL => x.checked_mul(*y),
            atom::DIV => x.checked_div(*y),
            atom::REM => x.checked_rem(*y),
            atom::BAND => Some(x & y),
            atom::BOR => Some(x | y),
            atom::BXOR => Some(x ^ y),
            _ => None,
        }.map(Term::Int),
        (atom::ELEMENT, Term::Int(i), Term::Tuple(t)) => usize::try_from(*i).ok().and_then(|i| t.get(i.wrapping_sub(1))).cloned(),
        (atom::IS_MAP_KEY, _, Term::Map(m)) => guard_bool(m.contains_key(&OrdTerm(a.clone()))),
        (atom::MAP_GET, _, Term::Map(m)) => m.get(&OrdTerm(a.clone())).cloned(),
        (atom::AND, Term::Atom(x @ (atom::TRUE | atom::FALSE)), Term::Atom(y @ (atom::TRUE | atom::FALSE))) => guard_bool(x & y == atom::TRUE),
        (atom::OR, Term::Atom(x @ (atom::TRUE | atom::FALSE)), Term::Atom(y @ (atom::TRUE | atom::FALSE))) => guard_bool(x | y == atom::TRUE),
        _ => None,
    }
}

pub fn try_bif(
    vm: &mut Vm,
    proc_idx: usize,
    mod_atom: AtomId,
    fun_atom: AtomId,
    args: &[Term],
) -> Option<Result<Term, Exc>> {
    if mod_atom == atom::ERLANG {
        let value = match args {
            [a] => guard_bif1(fun_atom, a),
            [a, b] => guard_bif2(fun_atom, a, b),
            _ => None,
        };
        if let Some(value) = value { return Some(Ok(value)); }
    } else if !is_native(vm, mod_atom, fun_atom, args.len()) {
        return None;
    }
    let (m, f) = (vm.atoms.get(mod_atom), vm.atoms.get(fun_atom));
    vm.current = Some(proc_idx);
    match m {
        "prim_socket" => match (f, args.len()) {
            ("enc_sockaddr", 1) => {
                let sa = Term::tuple(vec![Term::Atom(vm.intern("sockaddr")), args[0].clone()]);
                Some(Err(vm.make_error_tuple("invalid", sa)))
            }
            _ => None,
        },
        "socket_registry" => match (f, args.len()) {
            ("which_sockets", 1) => Some(Ok(Term::Nil)),
            _ => None,
        },
        "erl_debugger" => match (f, args.len()) {
            ("supported", 0) => Some(Ok(b_atom(vm, false))),
            _ => None,
        },
        "net_kernel" if f == "dflag_unicode_io" && args.len() == 1 => match &args[0] {
            Term::Pid(_) => Some(Ok(b_atom(vm, true))),
            _ => Some(Err(vm.make_error("badarg"))),
        },
        "erlang" => bif_erlang(vm, proc_idx, f, args),
        "erts_internal" => match (f, args.len()) {
            ("cmp_term", 2) => Some(Ok(Term::Int(term_cmp(&args[0], &args[1], true) as i128))),
            ("map_next", 3) => Some(map_next(vm, &args[0], &args[1], &args[2])),
            ("list_to_integer", 2) => match args[1] {
                Term::Int(base) if (2..=36).contains(&base) =>
                    Some(Ok(number_prefix(vm, &args[0], Some(base as u32)))),
                _ => Some(Err(vm.make_error("badarg"))),
            },
            ("term_type", 1) => Some(Ok(Term::Atom(vm.intern(term_type(&args[0]))))),
            ("perf_counter_unit" | "time_unit", 0) => Some(Ok(Term::Int(1_000_000_000))),
            ("get_creation", 0) => Some(Ok(Term::Atom(vm.intern("undefined")))),
            ("term_to_string", 2) => { let s = format_term(&args[0], &vm.atoms); Some(Ok(Term::string(&s))) }
            ("map_to_tuple_keys", 1) => Some(match &args[0] {
                Term::Map(m) => Ok(Term::tuple(m.keys().map(|k| k.0.clone()).collect())),
                t => Err(vm.make_error_tuple("badmap", t.clone())),
            }),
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
                Term::Bin(b) if b.bit_len % 8 == 0 => {
                    let bytes = b.to_bytes_aligned();
                    let valid = beam_chunk(&bytes, b"Code").is_some();
                    Some(Ok(if valid { Term::Bin(BinVal::from_bytes(module_md5(|tag| beam_chunk(&bytes, tag)))) } else { Term::Atom(vm.intern("undefined")) }))
                }
                _ => Some(Err(vm.make_error("badarg"))),
            },
            ("beamfile_chunk", 2) => match (&args[0], args[1].to_vec()) {
                (Term::Bin(b), Some(name)) if b.bit_len % 8 == 0 => {
                    let name: Vec<u8> = name.iter().filter_map(|c| if let Term::Int(c) = c { u8::try_from(*c).ok() } else { None }).collect();
                    let bytes = b.to_bytes_aligned();
                    Some(Ok(match beam_chunk(&bytes, &name) {
                        Some(chunk) => Term::Bin(BinVal::from_bytes(chunk.to_vec())),
                        None => Term::Atom(vm.intern("undefined")),
                    }))
                }
                _ => Some(Err(vm.make_error("badarg"))),
            },
            ("purge_module", 2) => Some(Ok(b_atom(vm, true))),
            ("spawn_request", 4) => Some(Ok(spawn_request(vm, proc_idx, None, &args[..3], &args[3], true))),
            ("dist_spawn_request", 4) => {
                let Term::Tuple(mfa) = &args[1] else { return Some(Err(vm.make_error("badarg"))) };
                let request = matches!(args[3], Term::Atom(a) if vm.atoms.get(a) == "spawn_request");
                Some(Ok(spawn_request(vm, proc_idx, Some(&args[0]), mfa, &args[2], request)))
            }
            _ => None,
        },
        // Old code is only reachable through the processes and funs that use it.
        "erts_code_purger" => match (f, args.len()) {
            ("purge", 1) => { let no = b_atom(vm, false); Some(Ok(Term::tuple(vec![no.clone(), no]))) }
            ("soft_purge", 1) => Some(Ok(b_atom(vm, true))),
            ("finish_after_on_load", 2) => bif_erlang(vm, proc_idx, f, args),
            _ => None,
        },
        "lists" => bif_lists(vm, f, args),
        "maps" => bif_maps(vm, f, args),
        "binary" => bif_binary(vm, f, args),
        "unicode" => bif_unicode(vm, f, args),
        "string" => Some(Ok(number_prefix(vm, &args[0], None))), // list_to_float/1
        "io" => Some(Ok(Term::Atom(vm.intern("latin1")))), // printable_range/0
        "file" if f == "native_name_encoding" => Some(Ok(Term::Atom(vm.intern("utf8")))),
        "math" => bif_math(vm, f, args),
        "code" => bif_code(vm, f, args),
        "ets" => ets::call(vm, proc_idx, f, args),
        "os" => bif_os(vm, f, args),
        "re" => bif_re(vm, f, args),
        "persistent_term" => bif_persistent_term(vm, f, args),
        "atomics" | "counters" => bif_atomics(vm, m, f, args),
        "error_logger" => bif_error_logger(vm, f, args),
        "init" => bif_init(vm, f, args),
        "erts_debug" => bif_erts_debug(vm, f, args),
        "records" => bif_records(vm, f, args),
        "erl_ddll" => bif_erl_ddll(vm, f, args),
        _ => None,
    }
}

fn b_atom(_: &mut Vm, b: bool) -> Term {
    Term::Atom(if b { atom::TRUE } else { atom::FALSE })
}

fn is_true(_: &AtomTable, t: &Term) -> Option<bool> {
    match t {
        Term::Atom(atom::TRUE) => Some(true),
        Term::Atom(atom::FALSE) => Some(false),
        _ => None,
    }
}

// ============================================================================
// 2. erlang:* BIFs
// ============================================================================

#[derive(Default)]
struct SpawnOptions {
    link: bool,
    monitor: Option<(Option<AliasMode>, Option<Term>)>,
    /// spawn_request/4: tag of the reply, and whether to send it on success and on error.
    reply_tag: Option<Term>,
    no_reply: (bool, bool),
}

impl SpawnOptions {
    fn parse(vm: &Vm, opts: &Term, request: bool) -> Option<Self> {
        let mut o = SpawnOptions::default();
        for opt in opts.to_vec()? {
            match &opt {
                Term::Atom(a) => match vm.atoms.get(*a) {
                    "link" => o.link = true,
                    "monitor" => o.monitor = Some((None, None)),
                    _ => return None,
                },
                Term::Tuple(t) if t.len() == 2 => {
                    let Term::Atom(key) = t[0] else { return None };
                    let word = if let Term::Atom(a) = t[1] { vm.atoms.get(a) } else { "" };
                    let size = matches!(t[1], Term::Int(n) if n >= 0);
                    match vm.atoms.get(key) {
                        "monitor" => o.monitor = Some(monitor_options(vm, &t[1])?),
                        "priority" if matches!(word, "low" | "normal" | "high" | "max") => {}
                        "message_queue_data" if matches!(word, "on_heap" | "off_heap") => {}
                        "async_dist" if matches!(word, "true" | "false") => {}
                        "fullsweep_after" | "min_heap_size" | "min_bin_vheap_size" | "scheduler" if size => {}
                        "max_heap_size" if size || matches!(t[1], Term::Map(_)) => {}
                        "reply_tag" if request => o.reply_tag = Some(t[1].clone()),
                        "reply" if request => o.no_reply = match word {
                            "yes" => (false, false),
                            "no" => (true, true),
                            "error_only" => (true, false),
                            "success_only" => (false, true),
                            _ => return None,
                        },
                        _ => return None,
                    }
                }
                _ => return None,
            }
        }
        Some(o)
    }

    /// The reply to spawn_request/4 for the request `reference`.
    fn reply(&self, vm: &mut Vm, to: u64, reference: u64, result: Result<u64, &str>) {
        if if result.is_ok() { self.no_reply.0 } else { self.no_reply.1 } { return; }
        let tag = self.reply_tag.clone().unwrap_or_else(|| Term::Atom(vm.intern("spawn_reply")));
        let (status, value) = match result { Ok(pid) => ("ok", Term::Pid(pid)), Err(e) => ("error", Term::Atom(vm.intern(e))) };
        let message = Term::tuple(vec![tag, Term::Ref(reference), Term::Atom(vm.intern(status)), value]);
        let _ = vm.send_msg(&Term::Pid(to), message);
    }
}

/// Spawn `[Fun]` or `[M, F, Args]`; also returns the reference of the monitor.
fn spawn(vm: &mut Vm, proc_idx: usize, what: &[Term], opts: SpawnOptions) -> Result<(u64, Option<u64>), Exc> {
    let pid = match what {
        [fun] => vm.spawn_fun(fun)?,
        [Term::Atom(m), Term::Atom(f), args] => match args.to_vec() {
            Some(args) => vm.spawn_mfa(*m, *f, &args)?,
            None => return Err(vm.make_error("badarg")),
        },
        _ => return Err(vm.make_error("badarg")),
    };
    let me = vm.procs[proc_idx].pid;
    if opts.link { vm.link_procs(me, pid); }
    Ok((pid, opts.monitor.map(|(alias, tag)| vm.monitor_proc(me, Some(pid), Term::Pid(pid), tag, alias))))
}

fn spawned(pid: u64, reference: Option<u64>) -> Term {
    match reference {
        Some(r) => Term::tuple(vec![Term::Pid(pid), Term::Ref(r)]),
        None => Term::Pid(pid),
    }
}

/// erts_internal:spawn_request/4 and dist_spawn_request/4. There are no connections to other nodes.
fn spawn_request(vm: &mut Vm, proc_idx: usize, node: Option<&Term>, what: &[Term], opts: &Term, request: bool) -> Term {
    let me = vm.procs[proc_idx].pid;
    let valid = matches!(what, [Term::Atom(_), Term::Atom(_), args] if args.to_vec().is_some()) && opts.to_vec().is_some()
        && node.is_none_or(|n| matches!(n, Term::Atom(_)));
    if !valid { return Term::Atom(vm.intern("badarg")); }
    let new_ref = |vm: &mut Vm| { vm.next_ref += 1; vm.next_ref - 1 };
    let Some(mut opts) = SpawnOptions::parse(vm, opts, request) else {
        let r = new_ref(vm);
        SpawnOptions::default().reply(vm, me, r, Err("badopt"));
        return if request { Term::Ref(r) } else { Term::tuple(vec![Term::Ref(r), b_atom(vm, false)]) };
    };
    if node.is_some() {
        let r = new_ref(vm);
        opts.reply(vm, me, r, Err("noconnection"));
        return if request { Term::Ref(r) } else { Term::tuple(vec![Term::Ref(r), b_atom(vm, opts.monitor.is_some())]) };
    }
    let start = SpawnOptions { link: opts.link, monitor: opts.monitor.take(), ..Default::default() };
    match spawn(vm, proc_idx, what, start) {
        Ok((pid, monitor)) => {
            let r = monitor.unwrap_or_else(|| new_ref(vm));
            opts.reply(vm, me, r, Ok(pid));
            Term::Ref(r)
        }
        Err(_) => Term::Atom(vm.intern("badarg")),
    }
}

/// The items of erlang:fun_info/1.
fn fun_items(vm: &mut Vm, proc_idx: usize, fun: &FunVal) -> Vec<(&'static str, Term)> {
    let int = |n: usize| Term::Int(n as i128);
    let kind = Term::Atom(vm.intern(if matches!(fun, FunVal::Local { .. }) { "local" } else { "external" }));
    match fun {
        FunVal::Export { module, func, arity } =>
            vec![("module", Term::Atom(*module)), ("name", Term::Atom(*func)), ("arity", int(*arity)), ("env", Term::Nil), ("type", kind)],
        FunVal::Local { module, code, entry_label, arity, env } => {
            let code = &vm.modules[*code];
            let entry = code.lambdas.iter().find(|l| l.label == *entry_label);
            let (name, index, uniq) = entry.map_or((*module, 0, 0), |l| (l.func, l.index, l.uniq));
            vec![
                ("pid", Term::Pid(vm.procs[proc_idx].pid)), ("module", Term::Atom(*module)), ("new_index", int(index)),
                ("new_uniq", Term::Bin(BinVal::from_bytes(code.md5.clone()))), ("index", int(index)), ("uniq", Term::Int(uniq as i128)),
                ("name", Term::Atom(name)), ("arity", int(*arity)), ("env", Term::list(env.clone())), ("type", kind),
            ]
        }
    }
}

fn bif_erlang(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("pre_loaded", 0) => Ok(Term::list(ERTS_MODULES.iter().map(|m| Term::Atom(vm.intern(m))).collect())),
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
            Term::Fun(f) => {
                let text = match &**f {
                    FunVal::Export { .. } => format_term(&args[0], &vm.atoms),
                    FunVal::Local { module, code, entry_label, .. } => {
                        let entry = vm.modules[*code].lambdas.iter().find(|l| l.label == *entry_label);
                        let (index, uniq) = entry.map_or((0, 0), |l| (l.index, l.uniq));
                        format!("#Fun<{}.{index}.{uniq}>", vm.atoms.get(*module))
                    }
                };
                Ok(Term::string(&text))
            }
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
        ("float_to_list" | "float_to_binary", 1 | 2) => {
            let text = match (&args[0], args.get(1)) {
                (Term::Float(x), None) => Some(scientific(*x, 20)),
                (Term::Float(x), Some(options)) => float_text(vm, *x, options),
                _ => None,
            };
            match text {
                Some(s) if f == "float_to_list" => Ok(Term::string(&s)),
                Some(s) => Ok(Term::Bin(BinVal::from_bytes(s.into_bytes()))),
                None => Err(vm.make_error("badarg")),
            }
        }
        ("list_to_float", 1) => match args[0].to_string_lossy().and_then(|s| strict_float(&s)) {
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
        ("term_to_binary" | "external_size" | "term_to_iovec", 1 | 2) => {
            let options = match args.get(1) { Some(o) => etf_options(vm, o), None => Some(EtfOptions::default()) };
            let Some(mut options) = options else { return Some(Err(vm.make_error("badarg"))) };
            if f == "external_size" { options.level = 0; }
            let bytes = encode_etf_with(&args[0], vm, options);
            Ok(match f {
                "external_size" => Term::Int(bytes.len() as i128),
                "term_to_iovec" => Term::list(vec![Term::Bin(BinVal::from_bytes(bytes))]),
                _ => Term::Bin(BinVal::from_bytes(bytes)),
            })
        }
        ("binary_to_term", 1 | 2) => {
            let (mut safe, mut used, mut valid) = (false, false, true);
            for option in args.get(1).map_or(Some(vec![]), Term::to_vec).unwrap_or_else(|| vec![Term::Nil]) {
                match option {
                    Term::Atom(a) if vm.atoms.get(a) == "safe" => safe = true,
                    Term::Atom(a) if vm.atoms.get(a) == "used" => used = true,
                    _ => valid = false,
                }
            }
            let term = match &args[0] {
                Term::Bin(b) if valid && b.bit_len % 8 == 0 =>
                    EtfReader { data: &b.to_bytes_aligned(), at: 0, atoms: &mut vm.atoms, modules: &vm.modules, safe }.read_all(),
                _ => None,
            };
            match term {
                Some((t, n)) if used => Ok(Term::tuple(vec![t, Term::Int(n as i128)])),
                Some((t, _)) => Ok(t),
                None => Err(vm.make_error("badarg")),
            }
        }

        // Funs & Apply
        ("make_fun", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Atom(m), Term::Atom(fn_a), Term::Int(a)) if *a >= 0 => {
                Ok(Term::Fun(Rc::new(FunVal::Export { module: *m, func: *fn_a, arity: *a as usize })))
            }
            _ => Err(vm.make_error("badarg")),
        },
        // Calls with a proper argument list never get here.
        ("apply", 2 | 3) => Err(vm.make_error("badarg")),

        // Exceptions
        ("error", 1) | ("nif_error", 1 | 2) => Err(Exc::new(vm.intern("error"), args[0].clone())),
        ("error", 2 | 3) => {
            // Options of error/3: [{error_info, Map}]
            let info = args.get(2).and_then(|o| o.to_vec()).and_then(|o| {
                o.into_iter().find(|o| matches!(o, Term::Tuple(t) if t.len() == 2 && matches!(t[0], Term::Atom(a) if vm.atoms.get(a) == "error_info")))
            });
            let mut e = Exc::new(vm.intern("error"), args[0].clone());
            e.trace = match &args[1] {
                Term::Nil | Term::Cons(_) => Trace::Args(Some(args[1].clone()), info),
                _ => Trace::Args(None, info),
            };
            Err(e)
        }
        ("exit", 1) => Err(Exc::new(vm.intern("exit"), args[0].clone())),
        ("throw", 1) => Err(Exc::new(vm.intern("throw"), args[0].clone())),
        ("raise", 3) => {
            let trace = args[2].to_vec().and_then(|t| t.into_iter().map(|entry| match &entry {
                Term::Tuple(e) if e.len() == 3 && matches!(e[0], Term::Atom(_)) => {
                    Some(Term::tuple(vec![e[0].clone(), e[1].clone(), e[2].clone(), Term::Nil]))
                }
                Term::Tuple(e) if (2..=4).contains(&e.len()) => Some(entry.clone()),
                _ => None,
            }).take(8).collect::<Option<Vec<_>>>());
            match (&args[0], trace) {
                (Term::Atom(c), Some(t)) if matches!(vm.atoms.get(*c), "error" | "exit" | "throw") => {
                    Err(Exc { class: *c, reason: args[1].clone(), trace: Trace::Full(Term::list(t)) })
                }
                _ => Ok(Term::Atom(vm.intern("badarg"))),
            }
        }

        // Processes & Process Dictionary
        ("self", 0) => Ok(Term::Pid(vm.procs[proc_idx].pid)),
        ("make_ref", 0) => {
            let r = vm.next_ref;
            vm.next_ref += 1;
            Ok(Term::Ref(r))
        }
        ("spawn", 1) if !matches!(&args[0], Term::Fun(f) if matches!(**f, FunVal::Local { arity: 0, .. } | FunVal::Export { arity: 0, .. })) => return None,
        ("spawn" | "spawn_link" | "spawn_monitor", 1 | 3) => spawn(vm, proc_idx, args, SpawnOptions {
            link: f == "spawn_link",
            monitor: (f == "spawn_monitor").then_some((None, None)),
            ..Default::default()
        }).map(|(pid, reference)| spawned(pid, reference)),
        ("spawn_opt", 2 | 4) => {
            let (what, opts) = args.split_at(args.len() - 1);
            let Some(opts) = SpawnOptions::parse(vm, &opts[0], false) else { return Some(Err(vm.make_error("badarg"))) };
            spawn(vm, proc_idx, what, opts).map(|(pid, reference)| spawned(pid, reference))
        }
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
                if let Some(mid) = vm.mod_by_name.get(m).copied() {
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
                if let Some(mid) = vm.mod_by_name.get(m).copied() {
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
                let exported = if let Some(mid) = vm.mod_by_name.get(m).copied() {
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
            Term::Port(id) => {
                let me = vm.procs[proc_idx].pid;
                if !vm.link_port(*id, me) {
                    let noproc = Term::Atom(vm.intern("noproc"));
                    vm.deliver_exit_signal(args[0].clone(), me, noproc);
                }
                Ok(b_atom(vm, true))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("unlink", 1) => match &args[0] {
            Term::Pid(target) => {
                let me = vm.procs[proc_idx].pid;
                vm.unlink_procs(me, *target);
                Ok(b_atom(vm, true))
            }
            Term::Port(id) => { let me = vm.procs[proc_idx].pid; vm.unlink_port(*id, me); Ok(b_atom(vm, true)) }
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
            if let (Term::Port(id), Term::Atom(a)) = (&args[1], &args[0]) {
                if vm.atoms.get(*a) == "port" { return Some(Ok(vm.monitor_port(*id, watcher))); }
            }
            let (mut alias, mut tag) = (None, None);
            if args.len() == 3 {
                match monitor_options(vm, &args[2]) { Some(o) => (alias, tag) = o, None => return Some(Err(vm.make_error("badarg"))) }
            }
            let (target, object) = match &args[1] {
                Term::Pid(p) => (Some(*p), args[1].clone()),
                Term::Atom(name) => {
                    let node = vm.node_name.clone();
                    let object = Term::tuple(vec![args[1].clone(), Term::Atom(vm.intern(&node))]);
                    (vm.registered.get(name).copied(), object)
                }
                Term::Tuple(v) if v.len() == 2 && matches!((&v[0], &v[1]), (Term::Atom(_), Term::Atom(_))) => {
                    let Term::Atom(name) = v[0] else { unreachable!() };
                    (vm.registered.get(&name).copied(), args[1].clone())
                }
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            Ok(Term::Ref(vm.monitor_proc(watcher, target, object, tag, alias)))
        }
        ("alias", 0) | ("alias", 1) => {
            let mut mode = AliasMode::Explicit;
            if args.len() == 1 {
                let Some(opts) = args[0].to_vec() else { return Some(Err(vm.make_error("badarg"))) };
                for o in opts {
                    match &o {
                        Term::Atom(a) if vm.atoms.get(*a) == "reply" => mode = AliasMode::Reply,
                        Term::Atom(a) if vm.atoms.get(*a) == "explicit_unalias" => mode = AliasMode::Explicit,
                        Term::Atom(a) if vm.atoms.get(*a) == "priority" => {}
                        _ => return Some(Err(vm.make_error("badarg"))),
                    }
                }
            }
            let r = vm.next_ref;
            vm.next_ref += 1;
            let me = vm.procs[proc_idx].pid;
            vm.aliases.insert(r, (me, mode));
            Ok(Term::Ref(r))
        }
        ("unalias", 1) => match args[0] {
            Term::Ref(r) => {
                let me = vm.procs[proc_idx].pid;
                let mine = vm.aliases.get(&r).is_some_and(|(owner, _)| *owner == me);
                if mine { vm.aliases.remove(&r); }
                Ok(b_atom(vm, mine))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("demonitor", 1) | ("demonitor", 2) => match &args[0] {
            Term::Ref(r) => {
                let (mut flush, mut info) = (false, false);
                if let Some(opts) = args.get(1) {
                    let Some(opts) = opts.to_vec() else { return Some(Err(vm.make_error("badarg"))) };
                    for o in opts {
                        match &o {
                            Term::Atom(a) if vm.atoms.get(*a) == "flush" => flush = true,
                            Term::Atom(a) if vm.atoms.get(*a) == "info" => info = true,
                            _ => return Some(Err(vm.make_error("badarg"))),
                        }
                    }
                }
                let watcher = vm.procs[proc_idx].pid;
                let found = vm.demonitor_proc(watcher, *r);
                if flush && !found {
                    // Remove one {_, Ref, _, _, _} message, whatever its tag.
                    let down = |m: &Term| matches!(m, Term::Tuple(v) if v.len() == 5 && matches!(v[1], Term::Ref(rr) if rr == *r));
                    let mailbox = &mut vm.procs[proc_idx].mailbox;
                    if let Some(i) = mailbox.iter().position(down) { mailbox.remove(i); }
                }
                Ok(b_atom(vm, !info || found))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("hibernate", 0) => {
            if vm.procs[proc_idx].mailbox.is_empty() { vm.procs[proc_idx].state = ProcState::Waiting(None); }
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("exit", 2) => match &args[0] {
            Term::Pid(target) => {
                let me = vm.procs[proc_idx].pid;
                vm.deliver_exit_signal(Term::Pid(me), *target, args[1].clone());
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
            Term::Atom(flag) => match process_flag_default(vm.atoms.get(*flag)) {
                Some(default) => {
                    let default = match default { Ok(n) => Term::Int(n), Err(name) => Term::Atom(vm.intern(name)) };
                    Ok(vm.procs[proc_idx].flags.insert(*flag, args[1].clone()).unwrap_or(default))
                }
                None => Err(vm.make_error("badarg")),
            },
            _ => Err(vm.make_error("badarg")),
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
        ("port_info", 1) => match &args[0] {
            Term::Port(id) => {
                let items: Vec<_> = ["name", "links", "id", "connected", "input", "output", "os_pid"]
                    .iter().filter_map(|k| vm.driver_port_info(*id, k)).collect();
                Ok(if items.is_empty() { Term::Atom(vm.intern("undefined")) } else { Term::list(items) })
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("port_info", 2) => match (&args[0], &args[1]) {
            (Term::Port(id), Term::Atom(a)) => {
                let item = vm.atoms.get(*a).to_string();
                if !inet_drv::PORT_ITEMS.contains(&item.as_str()) { return Some(Err(vm.make_error("badarg"))); }
                Ok(vm.driver_port_info(*id, &item).unwrap_or_else(|| Term::Atom(vm.intern("undefined"))))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("process_display", 2) => match (&args[0], &args[1]) {
            (Term::Pid(p), Term::Atom(a)) if vm.pid_to_idx.contains_key(p) && vm.atoms.get(*a) == "backtrace" =>
                Ok(b_atom(vm, true)),
            _ => Err(vm.make_error("badarg")),
        },
        ("process_info", 1 | 2) => {
            let Term::Pid(pid) = args[0] else { return Some(Err(vm.make_error("badarg"))) };
            let index = vm.pid_to_idx.get(&pid).copied().filter(|&i| !matches!(vm.procs[i].state, ProcState::Exited(_)));
            let items = match args.get(1) {
                None => INFO_ITEMS.iter().map(|n| Term::Atom(vm.intern(n))).collect(),
                Some(list @ (Term::Nil | Term::Cons(_))) => match list.to_vec() { Some(l) => l, None => return Some(Err(vm.make_error("badarg"))) },
                Some(item) => vec![item.clone()],
            };
            let mut out = vec![];
            for item in &items {
                let Some(value) = process_item(vm, index.unwrap_or(proc_idx), item) else { return Some(Err(vm.make_error("badarg"))) };
                out.push(Term::tuple(vec![item.clone(), value]));
            }
            if index.is_none() { return Some(Ok(Term::Atom(vm.intern("undefined")))); }
            let unnamed = |t: &Term| matches!(t, Term::Tuple(t) if matches!((&t[0], &t[1]), (Term::Atom(a), Term::Nil) if vm.atoms.get(*a) == "registered_name"));
            if args.len() == 1 { out.retain(|t| !unnamed(t)); }
            match args.get(1) {
                None | Some(Term::Nil | Term::Cons(_)) => Ok(Term::list(out)),
                _ if unnamed(&out[0]) => Ok(Term::Nil),
                _ => Ok(out.remove(0)),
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
            Term::Port(id) if vm.sockets.contains_key(id) => {
                vm.port_data.insert(*id, args[1].clone());
                Ok(b_atom(vm, true))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("port_get_data", 1) => match &args[0] {
            Term::Port(id) if vm.sockets.contains_key(id) => Ok(vm.port_data.get(id).cloned().unwrap_or_else(|| Term::Atom(vm.intern("undefined")))),
            _ => Err(vm.make_error("badarg")),
        },
        ("yield", 0) => Ok(b_atom(vm, true)),
        ("prepare_loading", 2) => prepare_loading(vm, &args[0], &args[1]),
        ("has_prepared_code_on_load", 1) => match &args[0] {
            Term::Ref(r) if vm.prepared.contains_key(r) => { let b = has_on_load(vm, *r); Ok(b_atom(vm, b)) }
            _ => Err(vm.make_error("badarg")),
        },
        ("finish_loading", 1) => {
            let refs = args[0].to_vec().map(|l| l.iter().map(|r| match r { Term::Ref(r) if vm.prepared.contains_key(r) => Some(*r), _ => None }).collect::<Option<Vec<u64>>>());
            let Some(Some(refs)) = refs else { return Some(Err(vm.make_error("badarg"))) };
            let mut on_load = vec![];
            for r in refs {
                if has_on_load(vm, r) { on_load.push(Term::Atom(vm.prepared[&r].0)); }
                let (_, bytes) = vm.prepared.remove(&r).unwrap();
                if vm.load_module_bytes(&bytes).is_err() { return Some(Err(vm.make_error("badarg"))); }
            }
            if on_load.is_empty() { return Some(Ok(Term::Atom(vm.intern("ok")))); }
            Ok(Term::tuple(vec![Term::Atom(vm.intern("on_load")), Term::list(on_load)]))
        }
        ("load_module", 2) => match prepare_loading(vm, &args[0], &args[1]) {
            Ok(Term::Ref(r)) => {
                let (_, bytes) = vm.prepared.remove(&r).unwrap();
                match vm.load_module_bytes(&bytes) {
                    Ok(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("module")), args[0].clone()])),
                    Err(_) => Err(vm.make_error("badarg")),
                }
            }
            other => other,
        },
        // A module whose on_load function failed is not kept.
        ("finish_after_on_load", 2) => match (&args[0], is_true(&vm.atoms, &args[1])) {
            (Term::Atom(m), Some(keep)) => {
                if !keep { vm.mod_by_name.remove(m); }
                Ok(b_atom(vm, true))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("delete_module", 1) => match &args[0] {
            Term::Atom(m) => match vm.mod_by_name.remove(m) {
                Some(_) => Ok(b_atom(vm, true)),
                None => Ok(Term::Atom(vm.intern("undefined"))),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("check_process_code", 3) if args[2].to_vec().is_none_or(|o| !o.iter().all(|o| matches!(o, Term::Tuple(v) if v.len() == 2))) => Err(vm.make_error("badarg")),
        ("check_old_code", 1) | ("check_process_code", 2 | 3) => Ok(b_atom(vm, false)),
        ("purge_module", 1) => match &args[0] {
            Term::Atom(_) => Ok(b_atom(vm, true)),
            _ => Err(vm.make_error("badarg")),
        },
        ("loaded", 0) => {
            let mut all: Vec<AtomId> = vm.mod_by_name.keys().copied().collect();
            for m in ERTS_MODULES { let a = vm.intern(m); if !all.contains(&a) { all.push(a); } }
            Ok(Term::list(all.into_iter().map(Term::Atom).collect()))
        }
        ("module_loaded", 1) => match &args[0] {
            Term::Atom(m) => Ok(b_atom(vm, vm.mod_by_name.contains_key(m) || ERTS_MODULES.contains(&vm.atoms.get(*m)))),
            _ => Err(vm.make_error("badarg")),
        },
        ("disconnect_node", 1) => match &args[0] {
            Term::Atom(_) => Ok(Term::Atom(vm.intern("ignored"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("system_flag", 2) => match &args[0] {
            Term::Atom(a) if vm.atoms.get(*a) == "system_logger" => {
                let old = vm.system_logger.replace(args[1].clone());
                Ok(old.unwrap_or_else(|| Term::Atom(vm.intern("logger"))))
            }
            Term::Atom(a) if vm.atoms.get(*a) == "sequential_tracer" => Ok(b_atom(vm, false)),
            Term::Atom(a) if vm.atoms.get(*a) == "reset_seq_trace" && is_true(&vm.atoms, &args[1]) == Some(true) => Ok(b_atom(vm, true)),
            Term::Atom(_) => Ok(Term::Atom(vm.intern("undefined"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("group_leader", 0) => Ok(Term::Pid(vm.procs[proc_idx].group_leader)),
        ("group_leader", 2) => match (&args[0], &args[1]) {
            (Term::Pid(leader), Term::Pid(pid)) => match vm.pid_to_idx.get(pid) {
                Some(&i) => { vm.procs[i].group_leader = *leader; Ok(b_atom(vm, true)) }
                None => Err(vm.make_error("badarg")),
            },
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
        ("load_nif", 2) => {
            // The Rust versions were linked when the module was loaded.
            let Ok(path) = term_to_utf8_string(&args[0]) else { return Some(Err(vm.make_error("badarg"))) };
            if NIF_LIBS.iter().any(|l| Path::new(&path).file_name().is_some_and(|n| n == l.0)) {
                return Some(Ok(Term::Atom(vm.intern("ok"))));
            }
            let text = Term::string(&format!("Failed to load NIF library {path}: the Kylix VM has no C interface"));
            let reason = Term::tuple(vec![Term::Atom(vm.intern("load_failed")), text]);
            Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), reason]))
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
                "sequential_tracer" => { let no = b_atom(vm, false); Ok(Term::tuple(vec![args[0].clone(), no])) }
                "os_type" => Ok(Term::tuple(vec![Term::Atom(vm.intern(if cfg!(windows) { "win32" } else { "unix" })), Term::Atom(vm.intern(match std::env::consts::OS { "macos" => "darwin", "windows" => "nt", os => os }))])),
                "os_version" => {
                    let version = fs::read_to_string("/proc/sys/kernel/osrelease").unwrap_or_default();
                    let parts: Vec<_> = version.split(|c: char| !c.is_ascii_digit()).take(3).filter_map(|n| n.parse().ok().map(Term::Int)).collect();
                    Ok(if parts.len() == 3 { Term::tuple(parts) } else { Term::string(version.trim()) })
                }
                "version" => Ok(Term::string("17.1.4")),
                "machine" => Ok(Term::string("BEAM")),
                "alloc_util_allocators" => Ok(Term::Nil),
                "system_version" => Ok(Term::string("Erlang/OTP 29 [erts-17.1.4] [64-bit] [smp:4:4]\n")),
                "schedulers" | "schedulers_online" | "logical_processors" | "logical_processors_available" => Ok(Term::Int(SCHEDULERS as i128)),
                "process_count" => Ok(Term::Int(vm.procs.iter().filter(|p| !matches!(p.state, ProcState::Exited(_))).count() as i128)),
                "process_limit" => Ok(Term::Int(262144)),
                "port_count" => Ok(Term::Int(vm.sockets.len() as i128)),
                "port_limit" => Ok(Term::Int(65536)),
                "wordsize" => Ok(Term::Int(8)),
                "system_architecture" => Ok(Term::string("x86_64-pc-linux-gnu")),
                "smp_support" | "threads" => Ok(b_atom(vm, true)),
                _ => Ok(Term::Atom(vm.intern("undefined"))),
            },
            // Rust's allocator keeps no statistics.
            Term::Tuple(v) if matches!(&v[..], [Term::Atom(a), Term::Nil] if vm.atoms.get(*a) == "allocator_sizes") => Ok(Term::Nil),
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
        ("phash", 2) | ("phash2", 1 | 2) => {
            let range = match args.get(1) {
                None => 1 << 27,
                Some(Term::Int(n)) if (1..=1 << 32).contains(n) => *n,
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            Ok(Term::Int(if f == "phash" { 1 + phash(&vm.atoms, &args[0]) as i128 % range } else { phash2(&vm.atoms, &args[0]) as i128 % range }))
        }
        ("binary_to_existing_atom", 1) | ("binary_to_existing_atom", 2) => match &args[0] {
            Term::Bin(b) if b.bit_len % 8 == 0 => {
                let s = String::from_utf8_lossy(&b.to_bytes_aligned()).to_string();
                if let Some(&id) = vm.atoms.by_name.get(s.as_str()) {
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
            let mut ids: Vec<u64> = vm.sockets.keys().copied().collect();
            ids.sort_unstable();
            ids.dedup();
            Ok(Term::list(ids.into_iter().map(Term::Port).collect()))
        }
        ("fun_info", 1 | 2) => {
            let Term::Fun(fun) = &args[0] else { return Some(Err(vm.make_error("badarg"))) };
            let items = fun_items(vm, proc_idx, fun);
            let pair = |vm: &mut Vm, k: &str, v: Term| Term::tuple(vec![Term::Atom(vm.intern(k)), v]);
            match args.get(1) {
                None => Ok(Term::list(items.into_iter().map(|(k, v)| pair(vm, k, v)).collect())),
                Some(Term::Atom(k)) => {
                    let k = vm.atoms.get(*k);
                    let local = matches!(k, "pid" | "new_index" | "new_uniq" | "index" | "uniq" | "refc");
                    match items.into_iter().find(|i| i.0 == k) {
                        Some((_, v)) => Ok(pair(vm, k, v)),
                        None if local => { let v = Term::Atom(vm.intern("undefined")); Ok(pair(vm, k, v)) }
                        None => Err(vm.make_error("badarg")),
                    }
                }
                _ => Err(vm.make_error("badarg")),
            }
        }
        ("port_control", 3) | ("port_command", 2 | 3) => {
            let Term::Port(id) = args[0] else {return Some(Err(vm.make_error("badarg")))};
            let mut bytes = Vec::new();
            if collect_iolist(&args[if f=="port_control" {2} else {1}], &mut bytes).is_err() {
                return Some(Err(vm.make_error("badarg")));
            }
            let pid = vm.procs[proc_idx].pid;
            if f == "port_command" {
                let nosuspend = args.get(2).and_then(Term::to_vec).unwrap_or_default().iter()
                    .any(|o| matches!(o, Term::Atom(a) if vm.atoms.get(*a) == "nosuspend"));
                match vm.inet_send(pid, id, &bytes, nosuspend) {
                    Ok(sent) => Ok(b_atom(vm, sent.is_some())),
                    Err(e) => Err(e),
                }
            } else if let Term::Int(cmd) = args[1] {
                vm.inet_control(pid, id, cmd, &bytes)
            } else {
                Err(vm.make_error("badarg"))
            }
        }
        ("open_port", 2) => {
            let pid = vm.procs[proc_idx].pid;
            match args[1].to_vec() {
                Some(opts) => vm.open_port(pid, &args[0], &opts),
                None => Err(vm.make_error("badarg")),
            }
        }
        ("port_connect", 2) => match (&args[0], &args[1]) {
            (Term::Port(port), Term::Pid(pid)) => {
                let alive = vm.pid_to_idx.get(pid)
                    .map(|&i| !matches!(vm.procs[i].state, ProcState::Exited(_)))
                    .unwrap_or(false);
                if alive && vm.connect_port(*port, *pid) { Ok(b_atom(vm, true)) } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("port_close", 1) => match &args[0] {
            Term::Port(id) => {
                let normal = Term::Atom(vm.intern("normal"));
                if vm.close_port(*id, normal) { Ok(b_atom(vm, true)) } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("trace", 3) | ("trace_pattern", 3) => Ok(Term::Int(0)),
        ("trace_info", 2) => {
            // Nothing is traced.
            let value = if matches!(args[0], Term::Tuple(_)) { b_atom(vm, false) } else { Term::Nil };
            Ok(Term::tuple(vec![args[1].clone(), value]))
        }
        ("decode_packet", 3) => crate::packet_parser::decode_packet(vm, &args[0], &args[1], &args[2]),
        _ => return bif_erlang_rest(vm, proc_idx, f, args),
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

pub fn collect_iolist(t: &Term, out: &mut Vec<u8>) -> Result<(), ()> {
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

fn bif_lists(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("reverse", 2) => match args[0].to_vec() {
            Some(v) => {
                let mut acc = args[1].clone();
                for item in v { acc = Term::cons(item, acc); }
                Ok(acc)
            }
            None => Err(vm.make_error("badarg")),
        },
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
        _ => return None,
    })
}

// OTP maps:next/1 requests a chain of triples followed by 'none' or a
// continuation [Path | Map]. Bound the chain size for large maps.
fn map_next(vm: &mut Vm, path: &Term, map: &Term, mode: &Term) -> Result<Term, Exc> {
    let Term::Map(entries) = map else { return Err(vm.make_error("badarg")); };
    if matches!(mode, Term::Nil | Term::Cons(_)) {
        let Term::Int(i) = path else { return Err(vm.make_error("badarg")); };
        if *i < 0 || *i > entries.len() as i128 { return Err(vm.make_error("badarg")); }
        let pairs: Vec<Term> = entries.iter_from(*i as usize).map(|(k, v)| Term::tuple(vec![k.0.clone(), v.clone()])).collect();
        return Ok(pairs.into_iter().rev().fold(mode.clone(), |acc, pair| Term::cons(pair, acc)));
    }
    if !matches!(mode, Term::Atom(a) if vm.atoms.get(*a) == "iterator") {
        return Err(vm.make_error("badarg"));
    }
    let mut items = Vec::new();
    let mut tail = Term::Atom(vm.intern("none"));
    const BATCH: usize = 32;
    if let Term::Int(i) = path {
        if *i < 0 || *i > entries.len() as i128 { return Err(vm.make_error("badarg")); }
        for (k,v) in entries.iter_from(*i as usize).take(BATCH) {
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

fn bif_maps(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("get", 2) => match &args[1] {
            Term::Map(m) => match m.get(&OrdTerm(args[0].clone())) {
                Some(v) => Ok(v.clone()),
                None => Err(vm.make_error_tuple("badkey", args[0].clone())),
            },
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
        ("from_list", 1) => match args[0].to_vec() {
            Some(items) => {
                let mut m = TermMap::new();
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

pub fn term_to_utf8_string(t: &Term) -> Result<String, ()> {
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
    if matches!(t, Term::Int(_)) { return Err(()); }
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
        ("coverage_support", 0) => Ok(b_atom(vm, true)),
        ("set_coverage_mode", 1) => match &args[0] {
            Term::Atom(a) if matches!(vm.atoms.get(*a), "none" | "function" | "function_counters" | "line" | "line_counters") =>
                Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("get_coverage_mode", 0) => Ok(Term::Atom(vm.intern("none"))),
        ("get_coverage_mode", 1) => match &args[0] {
            Term::Atom(_) => Ok(Term::Atom(vm.intern("none"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("reset_coverage", 1) | ("get_coverage", 2) | ("get_chunk", 2) => Err(vm.make_error("badarg")),
        ("get_debug_info", 1) => Ok(Term::Atom(vm.intern("none"))),
        _ => return None,
    })
}

fn bif_os(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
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
        ("set_signal", 2) => match (&args[0], &args[1]) {
            (Term::Atom(s), Term::Atom(o)) if signals::set_signal(vm.atoms.get(*s), vm.atoms.get(*o)) => Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("badarg")),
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
        _ => return None,
    })
}

// ============================================================================
// 4. Erlang External Term Format (ETF) Encoder & Decoder (OTP 29 Deterministic)
// ============================================================================

/// Options of term_to_binary/2.
#[derive(Clone, Copy)]
pub struct EtfOptions { minor: u8, local: bool, level: i32 }
impl Default for EtfOptions { fn default() -> Self { Self { minor: 2, local: false, level: 0 } } }

fn etf_options(vm: &Vm, t: &Term) -> Option<EtfOptions> {
    let mut o = EtfOptions::default();
    for option in t.to_vec()? {
        match &option {
            Term::Atom(a) => match vm.atoms.get(*a) { "compressed" => o.level = 6, "local" => o.local = true, "deterministic" => {} _ => return None },
            Term::Tuple(v) => match &v[..] {
                [Term::Atom(k), Term::Int(n)] => match (vm.atoms.get(*k), n) {
                    ("minor_version", 0..=2) => o.minor = *n as u8,
                    ("compressed", 0..=9) => o.level = *n as i32,
                    _ => return None,
                },
                _ => return None,
            },
            _ => return None,
        }
    }
    Some(o)
}

pub fn encode_etf(term: &Term, vm: &Vm) -> Vec<u8> { encode_etf_with(term, vm, EtfOptions::default()) }

fn encode_etf_with(term: &Term, vm: &Vm, o: EtfOptions) -> Vec<u8> {
    let mut out = vec![131u8];
    if o.local { out.extend([121, 0, 0, 0, 0]); }
    encode_etf_inner(term, vm, o, &mut out);
    if o.level > 0 {
        let data = zlib_nif::compress(&out[1..], o.level);
        if data.len() + 5 <= out.len() - 1 {
            let size = (out.len() as u32 - 1).to_be_bytes();
            return [&[131, 80], &size[..], &data].concat();
        }
    }
    out
}

fn encode_etf_atom(a: AtomId, vm: &Vm, o: EtfOptions, out: &mut Vec<u8>) {
    let s = vm.atoms.get(a);
    if o.minor < 2 && s.chars().all(|c| (c as u32) < 256) {
        out.push(100); // ATOM_EXT, in Latin-1
        out.extend((s.chars().count() as u16).to_be_bytes());
        out.extend(s.chars().map(|c| c as u8));
    } else if s.len() <= 255 {
        out.extend([119, s.len() as u8]); // SMALL_ATOM_UTF8_EXT
        out.extend(s.as_bytes());
    } else {
        out.push(118); // ATOM_UTF8_EXT
        out.extend((s.len() as u16).to_be_bytes());
        out.extend(s.as_bytes());
    }
}

fn encode_etf_inner(term: &Term, vm: &Vm, o: EtfOptions, out: &mut Vec<u8>) {
    const NODE: &[u8] = b"\x77\x0dnonode@nohost";
    let size = |out: &mut Vec<u8>, tag: u8, n: usize| { out.push(tag); out.extend((n as u32).to_be_bytes()); };
    match term {
        Term::Int(n) => match (u8::try_from(*n), i32::try_from(*n)) {
            (Ok(n), _) => out.extend([97, n]), // SMALL_INTEGER_EXT
            (_, Ok(n)) => size(out, 98, n as usize), // INTEGER_EXT
            _ => encode_etf_bigint(&BigInt::from_i128(*n), out),
        },
        Term::BigInt(n) => encode_etf_bigint(n, out),
        Term::Float(f) if o.minor == 0 => {
            // FLOAT_EXT: "%.20e" in 31 bytes. All digits of a double are exact.
            let text = format!("{f:.20e}");
            let (digits, exponent) = text.split_once('e').unwrap_or((&text, "0"));
            let exponent: i32 = exponent.parse().unwrap_or(0);
            let mut text = format!("{digits}e{}{:02}", if exponent < 0 { '-' } else { '+' }, exponent.abs()).into_bytes();
            text.resize(31, 0);
            out.push(99);
            out.extend(text);
        }
        Term::Float(f) => { out.push(70); out.extend(f.to_be_bytes()); } // NEW_FLOAT_EXT
        Term::Atom(a) => encode_etf_atom(*a, vm, o, out),
        Term::Nil => out.push(106), // NIL_EXT
        Term::Cons(_) => {
            let (mut n, mut text, mut tail) = (0usize, true, term);
            while let Term::Cons(c) = tail {
                n += 1;
                text &= matches!(c.0, Term::Int(0..=255));
                tail = &c.1;
            }
            let text = text && n <= 65535 && matches!(tail, Term::Nil);
            if text { out.push(107); out.extend((n as u16).to_be_bytes()); } else { size(out, 108, n); } // STRING_EXT, LIST_EXT
            let mut at = term;
            while let Term::Cons(c) = at {
                match c.0 { Term::Int(b) if text => out.push(b as u8), _ => encode_etf_inner(&c.0, vm, o, out) }
                at = &c.1;
            }
            if !text { encode_etf_inner(tail, vm, o, out); }
        }
        Term::Tuple(v) => {
            if v.len() <= 255 { out.extend([104, v.len() as u8]); } else { size(out, 105, v.len()); } // SMALL_, LARGE_TUPLE_EXT
            for e in v.iter() { encode_etf_inner(e, vm, o, out); }
        }
        Term::Bin(b) => {
            let bytes = b.to_bytes_aligned();
            if b.bit_len % 8 == 0 { size(out, 109, bytes.len()); } else { size(out, 77, bytes.len()); out.push((b.bit_len % 8) as u8); } // (BIT_)BINARY_EXT
            out.extend(bytes);
        }
        Term::Map(m) => {
            size(out, 116, m.len()); // MAP_EXT
            for (k, v) in m.iter() { encode_etf_inner(&k.0, vm, o, out); encode_etf_inner(v, vm, o, out); }
        }
        Term::Pid(id) => {
            out.push(88); // NEW_PID_EXT
            out.extend(NODE);
            for word in [*id as u32, 0, 0] { out.extend(word.to_be_bytes()); }
        }
        Term::Ref(id) => {
            out.extend([90, 0, 3]); // NEWER_REFERENCE_EXT
            out.extend(NODE);
            for word in [0, *id as u32, (*id >> 32) as u32, 0] { out.extend(word.to_be_bytes()); }
        }
        Term::Port(id) => {
            out.push(120); // V4_PORT_EXT
            out.extend(NODE);
            out.extend(id.to_be_bytes());
            out.extend([0; 4]);
        }
        Term::Fun(f) => match &**f {
            FunVal::Export { module, func, arity } => {
                out.push(113); // EXPORT_EXT
                encode_etf_atom(*module, vm, o, out);
                encode_etf_atom(*func, vm, o, out);
                out.extend([97, *arity as u8]);
            }
            FunVal::Local { module, code, entry_label, arity, env } => {
                let code = &vm.modules[*code];
                let (index, uniq) = code.lambdas.iter().find(|l| l.label == *entry_label).map_or((0, 0), |l| (l.index, l.uniq));
                let start = out.len();
                size(out, 112, 0); // NEW_FUN_EXT, its size is filled in below
                out.push(*arity as u8);
                out.extend(code.md5.iter().copied().chain(std::iter::repeat(0)).take(16));
                out.extend((index as u32).to_be_bytes());
                out.extend((env.len() as u32).to_be_bytes());
                encode_etf_atom(*module, vm, o, out);
                for n in [index as i128, uniq.into()] { encode_etf_inner(&Term::Int(n), vm, o, out); }
                encode_etf_inner(&Term::Pid(vm.current.map_or(0, |i| vm.procs[i].pid)), vm, o, out);
                for t in env { encode_etf_inner(t, vm, o, out); }
                let len = (out.len() - start - 1) as u32;
                out[start + 1..start + 5].copy_from_slice(&len.to_be_bytes());
            }
        },
        _ => out.push(106),
    }
}

fn encode_etf_bigint(bi: &BigInt, out: &mut Vec<u8>) {
    let digits = bi.to_le_bytes();
    if digits.len() <= 255 { out.extend([110, digits.len() as u8]); } else { out.push(111); out.extend((digits.len() as u32).to_be_bytes()); }
    out.push(bi.neg as u8);
    out.extend(digits);
}

/// Decode a term. Also returns the number of bytes used.
pub fn decode_etf(data: &[u8], atoms: &mut AtomTable) -> Result<(Term, usize), String> {
    EtfReader { data, at: 0, atoms, modules: &[], safe: false }.read_all().ok_or_else(|| "invalid external term".into())
}

struct EtfReader<'a> { data: &'a [u8], at: usize, atoms: &'a mut AtomTable, modules: &'a [BeamModule], safe: bool }

impl EtfReader<'_> {
    fn read_all(mut self) -> Option<(Term, usize)> {
        if self.byte()? != 131 { return None; }
        if self.data.get(1) != Some(&80) { return Some((self.term()?, self.at)); }
        self.at = 2;
        let size = self.int()?;
        let (data, used) = zlib_nif::uncompress(self.data.get(self.at..)?).ok()?;
        let end = self.at + used;
        if data.len() != size { return None; }
        let term = EtfReader { data: &data, at: 0, atoms: self.atoms, modules: self.modules, safe: self.safe }.term()?;
        Some((term, end))
    }

    fn bytes(&mut self, n: usize) -> Option<&[u8]> {
        let b = self.data.get(self.at..self.at.checked_add(n)?)?;
        self.at += n;
        Some(b)
    }
    fn byte(&mut self) -> Option<u8> { self.bytes(1).map(|b| b[0]) }
    fn short(&mut self) -> Option<usize> { self.bytes(2).map(|b| u16::from_be_bytes([b[0], b[1]]) as usize) }
    fn int(&mut self) -> Option<usize> { self.bytes(4).map(|b| u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as usize) }
    fn terms(&mut self, n: usize) -> Option<Vec<Term>> {
        // Every term takes at least one byte.
        if n > self.data.len() - self.at { return None; }
        (0..n).map(|_| self.term()).collect()
    }
    fn atom(&mut self) -> Option<AtomId> { match self.term()? { Term::Atom(a) => Some(a), _ => None } }

    fn term(&mut self) -> Option<Term> {
        Some(match self.byte()? {
            97 => Term::Int(self.byte()?.into()),
            98 => Term::Int((self.int()? as u32 as i32).into()),
            70 => {
                let f = f64::from_be_bytes(self.bytes(8)?.try_into().ok()?);
                if !f.is_finite() { return None; }
                Term::Float(f)
            }
            99 => {
                let text = self.bytes(31)?.split(|b| *b == 0).next()?;
                Term::Float(std::str::from_utf8(text).ok()?.trim().parse().ok().filter(|f: &f64| f.is_finite())?)
            }
            tag @ (100 | 115 | 118 | 119) => {
                let n = if tag == 115 || tag == 119 { self.byte()? as usize } else { self.short()? };
                let bytes = self.bytes(n)?;
                let name = if tag >= 118 { std::str::from_utf8(bytes).ok()?.to_string() } else { bytes.iter().map(|b| *b as char).collect() };
                if name.chars().count() > 255 { return None; }
                Term::Atom(if self.safe { self.atoms.lookup(&name)? } else { self.atoms.intern(&name) })
            }
            106 => Term::Nil,
            107 => { let n = self.short()?; Term::list(self.bytes(n)?.iter().map(|b| Term::Int((*b).into())).collect()) }
            108 => {
                let n = self.int()?;
                let items = self.terms(n)?;
                let tail = self.term()?;
                items.into_iter().rev().fold(tail, |t, e| Term::cons(e, t))
            }
            104 => { let n = self.byte()? as usize; Term::tuple(self.terms(n)?) }
            105 => { let n = self.int()?; Term::tuple(self.terms(n)?) }
            109 => { let n = self.int()?; Term::Bin(BinVal::from_bytes(self.bytes(n)?.to_vec())) }
            77 => {
                let (n, bits) = (self.int()?, self.byte()? as usize);
                if n == 0 && bits > 0 || n > 0 && !(1..=8).contains(&bits) || n == 0 { return None; }
                Term::Bin(BinVal { bytes: Rc::new(self.bytes(n)?.to_vec()), bit_offset: 0, bit_len: (n - 1) * 8 + bits })
            }
            tag @ (110 | 111) => {
                let n = if tag == 110 { self.byte()? as usize } else { self.int()? };
                let negative = self.byte()? != 0;
                Term::from_bigint(BigInt::from_le_unsigned(negative, self.bytes(n)?))
            }
            tag @ (88 | 103) => {
                self.atom()?;
                let id = self.int()?;
                self.bytes(if tag == 88 { 8 } else { 5 })?; // serial, creation
                Term::Pid(id as u64)
            }
            tag @ (90 | 114) => {
                let n = self.short()?;
                self.atom()?;
                self.bytes(if tag == 90 { 4 } else { 1 })?;
                if n == 0 || n > 5 { return None; }
                let words = (0..n).map(|_| self.int()).collect::<Option<Vec<_>>>()?;
                Term::Ref(words[0] as u64 | (*words.get(1).unwrap_or(&0) as u64) << 32)
            }
            tag @ (120 | 89 | 102) => {
                self.atom()?;
                let high = if tag == 120 { self.int()? } else { 0 };
                let id = (high as u64) << 32 | self.int()? as u64;
                self.bytes(if tag == 102 { 1 } else { 4 })?;
                Term::Port(id)
            }
            116 => {
                let n = self.int()?;
                let mut m = TermMap::new();
                for _ in 0..n {
                    let k = self.term()?;
                    let v = self.term()?;
                    if m.insert(OrdTerm(k), v).is_some() { return None; }
                }
                Term::Map(Rc::new(m))
            }
            113 => {
                let (module, func) = (self.atom()?, self.atom()?);
                let Term::Int(arity @ 0..=255) = self.term()? else { return None };
                Term::Fun(Rc::new(FunVal::Export { module, func, arity: arity as usize }))
            }
            112 => {
                self.int()?;
                let arity = self.byte()? as usize;
                let md5 = self.bytes(16)?.to_vec();
                let (index, free) = (self.int()?, self.int()?);
                let module = self.atom()?;
                self.terms(3)?; // old index, old uniq, creator
                let env = self.terms(free)?;
                // The version of the module that made it must be here.
                let code = self.modules.iter().rposition(|m| m.name == module && m.md5 == md5)?;
                let entry_label = self.modules[code].lambdas.iter().find(|l| l.index == index)?.label;
                Term::Fun(Rc::new(FunVal::Local { module, code, entry_label, arity, env }))
            }
            121 => { self.int()?; self.term()? }
            _ => return None,
        })
    }
}

// ============================================================================
// 5. Pure Rust RFC 1321 MD5
// ============================================================================

/// Digest of the chunks that make up the code, as in beam_lib:md5/1.
pub fn module_md5<'a>(chunk: impl Fn(&[u8; 4]) -> Option<&'a [u8]>) -> Vec<u8> {
    let mut input = vec![];
    for tag in [b"Atom", b"AtU8", b"Code", b"StrT", b"ImpT", b"ExpT", b"FunT", b"LitT", b"Meta", b"Recs", b"DbgB"] {
        let Some(data) = chunk(tag) else { continue };
        let start = input.len();
        input.extend(data);
        // The last word of each fun is derived from the digest itself.
        if tag == b"FunT" { input[start + 4..].chunks_exact_mut(24).for_each(|fun| fun[20..].fill(0)); }
    }
    md5_bytes(&input).to_vec()
}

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

// ============================================================================
// 6. Erlang Term Formatter & io:format
// ============================================================================

pub fn format_term(t: &Term, atoms: &AtomTable) -> String {
    match t {
        Term::Int(n) => n.to_string(),
        Term::BigInt(b) => b.to_radix_string(10),
        Term::Float(f) => short_float(*f),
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
        Term::Fun(f) => match &**f {
            FunVal::Local { module, .. } => format!("#Fun<{}>", atoms.get(*module)),
            FunVal::Export { module, func, arity } =>
                format!("fun {}:{}/{arity}", format_term(&Term::Atom(*module), atoms), format_term(&Term::Atom(*func), atoms)),
        },
        _ => "#Internal".into(),
    }
}

// ============================================================================
// 7. ETS/Mnesia Match-Spec Evaluator & Date/Time Helpers
// ============================================================================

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

// ============================================================================
// 9. Networking: gen_tcp, inet, inet_parse
// ============================================================================

// ============================================================================
// 10. Mnesia (in-memory table engine)
// ============================================================================

// ============================================================================
// 11. Additional Stdlib & OTP Modules (calendar, base64, crypto, re, etc.)
// ============================================================================

pub fn sha1_digest(data: &[u8]) -> [u8; 20] {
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

pub fn sha256_digest(data: &[u8], mut h: [u32; 8]) -> [u8; 32] {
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

/// Drivers are part of the VM: none can be loaded or unloaded.
fn bif_erl_ddll(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    const LINKED_IN: [&str; 4] = ["tcp_inet", "udp_inet", "sctp_inet", "ram_file_drv"];
    let name = |vm: &Vm, t: &Term| match t {
        Term::Atom(a) => Some(vm.atoms.get(*a).to_string()),
        t => t.to_vec().and_then(|_| term_to_utf8_string(t).ok()),
    };
    let atom = |vm: &mut Vm, s: &str| Term::Atom(vm.intern(s));
    let option = |vm: &Vm, t: &Term, flag: &str| match t {
        Term::Atom(a) => vm.atoms.get(*a) == flag,
        Term::Tuple(v) => match &v[..] {
            [Term::Atom(k), Term::Atom(v)] => matches!((vm.atoms.get(*k), vm.atoms.get(*v)), ("monitor" | "reload", "pending" | "pending_driver")),
            [Term::Atom(k), Term::Nil | Term::Cons(_)] => vm.atoms.get(*k) == "driver_options",
            _ => false,
        },
        _ => false,
    };
    let result = match (f, args) {
        ("loaded_drivers", []) => Some(Term::tuple(vec![atom(vm, "ok"), Term::list(LINKED_IN.iter().map(|d| Term::string(d)).collect())])),
        ("try_load", [path, driver, opts]) => {
            let valid = opts.to_vec().is_some_and(|o| o.iter().all(|o| option(vm, o, "")));
            term_to_utf8_string(path).ok().and(name(vm, driver)).filter(|_| valid).map(|driver| {
                let reason = if LINKED_IN.contains(&driver.as_str()) { atom(vm, "linked_in_driver") }
                    else if opts.to_vec().is_some_and(|o| o.iter().any(|o| matches!(o, Term::Tuple(v) if matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "reload")))) { atom(vm, "not_loaded") }
                    else { Term::tuple(vec![atom(vm, "open_error"), Term::Int(-10)]) };
                Term::tuple(vec![atom(vm, "error"), reason])
            })
        }
        ("try_unload", [driver, opts]) => {
            let valid = opts.to_vec().is_some_and(|o| o.iter().all(|o| option(vm, o, "kill_ports")));
            name(vm, driver).filter(|_| valid).map(|driver| {
                let reason = if LINKED_IN.contains(&driver.as_str()) { "linked_in_driver" } else { "not_loaded" };
                Term::tuple(vec![atom(vm, "error"), atom(vm, reason)])
            })
        }
        ("format_error_int", [reason]) => match reason {
            Term::Tuple(v) => matches!((&v[0], v.get(1)), (Term::Atom(a), Some(Term::Int(-10))) if vm.atoms.get(*a) == "open_error")
                .then_some("cannot open shared object file: No such file or directory"),
            Term::Atom(a) => match vm.atoms.get(*a) {
                "inconsistent" => Some("Driver name and/or driver options are inconsistent with currently loaded driver"),
                "linked_in_driver" => Some("Driver is statically linked and cannot be loaded/unloaded"),
                "permanent" => Some("DDLL driver is permanent an cannot be unloaded/loaded"),
                "not_loaded" => Some("DDLL driver is not loaded"),
                "not_loaded_by_this_process" => Some("DDLL driver was not loaded by this process"),
                _ => None,
            },
            _ => None,
        }.map(Term::string),
        ("info", [driver, item]) => name(vm, driver).filter(|d| LINKED_IN.contains(&d.as_str())).and_then(|_| match item {
            Term::Atom(a) => match vm.atoms.get(*a) {
                "linked_in_driver" => Some(b_atom(vm, true)),
                "permanent" => Some(b_atom(vm, false)),
                "processes" | "driver_options" | "port_count" | "awaiting_load" | "awaiting_unload" => Some(atom(vm, "linked_in_driver")),
                _ => None,
            },
            _ => None,
        }),
        ("demonitor", [_]) | ("monitor", [_, _]) => None,
        _ => return None,
    };
    Some(result.ok_or_else(|| vm.make_error("badarg")))
}

/// Options of re:compile and re:run.
#[derive(Default)]
struct ReOptions {
    compile: regex::Options, run: regex::RunOptions, offset: usize, capture: Option<Term>, kind: ReCapture,
    global: bool, report_errors: bool, export: bool,
    /// Has options that only make sense when compiling, or when running.
    only_compile: bool, only_run: bool,
}
#[derive(Default, Clone, Copy, PartialEq)]
enum ReCapture { #[default] Index, List, Binary }

fn re_options(vm: &Vm, t: &Term) -> Option<ReOptions> {
    let mut o = ReOptions::default();
    let name = |t: &Term| if let Term::Atom(a) = t { Some(vm.atoms.get(*a).to_string()) } else { None };
    for option in t.to_vec()? {
        if let Term::Tuple(v) = &option {
            let number = |t: &Term| if let Term::Int(n) = t { u64::try_from(*n).ok() } else { None };
            match (name(&v[0])?.as_str(), &v[1..]) {
                ("newline", [nl]) => {
                    o.compile.newline = match name(nl)?.as_str() {
                        "cr" => regex::Newline::Cr, "lf" => regex::Newline::Lf, "crlf" => regex::Newline::CrLf, "nul" => regex::Newline::Nul,
                        "anycrlf" => regex::Newline::AnyCrLf, "any" => regex::Newline::Any, _ => return None,
                    };
                    o.run.newline = Some(o.compile.newline);
                    continue;
                }
                ("offset", [n]) => o.offset = number(n)? as usize,
                ("match_limit", [n]) => o.run.match_limit = Some(number(n)?),
                ("match_limit_recursion", [n]) => { number(n)?; }
                ("capture", [what]) => o.capture = Some(what.clone()),
                ("capture", [what, kind]) => {
                    o.capture = Some(what.clone());
                    o.kind = match name(kind)?.as_str() { "index" => ReCapture::Index, "list" => ReCapture::List, "binary" => ReCapture::Binary, _ => return None };
                }
                _ => return None,
            }
            o.only_run = true;
            continue;
        }
        let (c, r) = (&mut o.compile, &mut o.run);
        let run = match name(&option)?.as_str() {
            "anchored" => { c.anchored = true; r.anchored = true; continue; }
            "global" => &mut o.global, "report_errors" => &mut o.report_errors, "notbol" => &mut r.notbol, "noteol" => &mut r.noteol,
            "notempty" => &mut r.notempty, "notempty_atstart" => &mut r.notempty_atstart,
            option => {
                *match option {
                    "unicode" => &mut c.utf, "caseless" => &mut c.caseless, "dollar_endonly" => &mut c.dollar_endonly, "dotall" => &mut c.dotall,
                    "extended" => &mut c.extended, "firstline" => &mut c.firstline, "multiline" => &mut c.multiline, "ucp" => &mut c.ucp,
                    "no_auto_capture" => &mut c.no_auto_capture, "dupnames" => &mut c.dupnames, "ungreedy" => &mut c.ungreedy,
                    "never_utf" => &mut c.never_utf, "bsr_anycrlf" => &mut c.bsr_anycrlf, "export" => &mut o.export,
                    "bsr_unicode" => { c.bsr_anycrlf = false; o.only_compile = true; continue; }
                    "no_start_optimize" => { o.only_compile = true; continue; }
                    _ => return None,
                } = true;
                o.only_compile = true;
                continue;
            }
        };
        *run = true;
        o.only_run = true;
    }
    Some(o)
}

fn re_text(t: &Term, utf: bool) -> Option<Vec<u8>> {
    if utf && !matches!(t, Term::Bin(_)) { return term_to_utf8_string(t).ok().map(String::into_bytes); }
    let mut bytes = vec![];
    collect_iolist(t, &mut bytes).ok()?;
    (!utf || std::str::from_utf8(&bytes).is_ok()).then_some(bytes)
}

/// Compile through the cache. The reference is only given to compiled patterns.
fn re_compile(vm: &mut Vm, pattern: Vec<u8>, options: &regex::Options) -> Result<Rc<regex::Regex>, Term> {
    let key = (pattern, options.clone());
    if let Some(re) = vm.regex_cache.get(&key) { return Ok(re.clone()); }
    match regex::Regex::new(&key.0, options.clone()) {
        Ok(re) => {
            let re = Rc::new(re);
            if vm.regex_cache.len() >= 1000 { vm.regex_cache.clear(); }
            vm.regex_cache.insert(key, re.clone());
            Ok(re)
        }
        Err((text, at)) => Err(Term::tuple(vec![Term::string(&text), Term::Int(at as i128)])),
    }
}

fn re_pattern(vm: &mut Vm, re: &Rc<regex::Regex>) -> Term {
    let reference = match vm.regexes.iter().find(|(_, r)| Rc::ptr_eq(r, re)) {
        Some((id, _)) => *id,
        None => { let id = vm.next_ref; vm.next_ref += 1; vm.regexes.insert(id, re.clone()); id }
    };
    let crlf = matches!(re.options.newline, regex::Newline::CrLf | regex::Newline::Any | regex::Newline::AnyCrLf);
    Term::tuple(vec![Term::Atom(vm.intern("re_pattern")), Term::Int(re.groups as i128), Term::Int(re.unicode as i128), Term::Int(crlf as i128), Term::Ref(reference)])
}

fn re_compiled(vm: &Vm, t: &Term) -> Option<Rc<regex::Regex>> {
    let Term::Tuple(v) = t else { return None };
    match (&v[..], v.len()) {
        ([Term::Atom(a), _, _, _, Term::Ref(id)], 5) if vm.atoms.get(*a) == "re_pattern" => vm.regexes.get(id).cloned(),
        _ => None,
    }
}

/// re:run/3 with `global` continues in re:grun/3. Gives the arguments for it.
pub fn re_global(vm: &mut Vm, args: &[Term]) -> Option<Vec<Term>> {
    let o = re_options(vm, &args[2]).filter(|o| o.global && !o.export)?;
    let clean = b_atom(vm, o.only_compile);
    if let Term::Tuple(_) = &args[1] {
        re_compiled(vm, &args[1]).filter(|_| !o.only_compile)?;
        return Some(vec![args[0].clone(), args[1].clone(), Term::tuple(vec![args[2].clone(), clean])]);
    }
    let pattern = re_text(&args[1], o.compile.utf)?;
    let re = re_compile(vm, pattern, &o.compile).ok()?;
    let compiled = re_pattern(vm, &re);
    Some(vec![args[0].clone(), compiled, Term::tuple(vec![args[2].clone(), clean, args[1].clone()])])
}

fn bif_re(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("version", 0) => Ok(Term::Bin(BinVal::from_bytes(b"10.48 2026-08-31".to_vec()))),
        ("compile", 1 | 2) => {
            // Invalid UTF-8 in a binary is an error in the pattern.
            let Some(o) = re_options(vm, args.get(1).unwrap_or(&Term::Nil)).filter(|o| !o.only_run) else { return Some(Err(vm.error_cause("badarg", "badopt"))) };
            let utf = o.compile.utf && !matches!(args[0], Term::Bin(_));
            let Some(pattern) = re_text(&args[0], utf) else { return Some(Err(vm.make_error("badarg"))) };
            let (tag, value) = match re_compile(vm, pattern.clone(), &o.compile) {
                Err(e) => ("error", e),
                Ok(_) if o.export => {
                    // Self-contained: importing compiles the source again.
                    let tag = Term::Atom(vm.intern("re_exported_pattern"));
                    let bin = |b: &[u8]| Term::Bin(BinVal::from_bytes(b.to_vec()));
                    ("ok", Term::tuple(vec![tag, bin(b"re-kylix"), bin(&pattern), args[1].clone(), bin(b"")]))
                }
                Ok(re) => ("ok", re_pattern(vm, &re)),
            };
            Ok(Term::tuple(vec![Term::Atom(vm.intern(tag)), value]))
        }
        ("import", 1) => {
            // Patterns exported by another VM hold their source too.
            let parts = match &args[0] { Term::Tuple(v) if v.len() == 5 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "re_exported_pattern") => Some((v[2].clone(), v[3].clone())), _ => None };
            let re = parts.and_then(|(source, options)| {
                let o = re_options(vm, &options)?;
                re_compile(vm, re_text(&source, false)?, &o.compile).ok()
            });
            match re { Some(re) => Ok(re_pattern(vm, &re)), None => Err(vm.make_error("badarg")) }
        }
        ("inspect", 2) => match (re_compiled(vm, &args[0]), &args[1]) {
            (Some(re), Term::Atom(a)) if vm.atoms.get(*a) == "namelist" => {
                let mut names: Vec<&String> = re.names.iter().map(|n| &n.0).collect();
                names.dedup();
                let names = names.into_iter().map(|n| Term::Bin(BinVal::from_bytes(re_name_bytes(&re, n)))).collect();
                Ok(Term::tuple(vec![args[1].clone(), Term::list(names)]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("run", 2 | 3) | ("internal_run", 4) => re_run(vm, args),
        _ => return None,
    })
}

fn re_name_bytes(re: &regex::Regex, name: &str) -> Vec<u8> {
    if re.options.utf { name.as_bytes().to_vec() } else { name.chars().map(|c| c as u8).collect() }
}

fn re_run(vm: &mut Vm, args: &[Term]) -> Result<Term, Exc> {
    let Some(o) = re_options(vm, args.get(2).unwrap_or(&Term::Nil)).filter(|o| !o.export) else { return Err(vm.error_cause("badarg", "badopt")) };
    let error = |vm: &mut Vm, reason: Term| Term::tuple(vec![Term::Atom(vm.intern("error")), reason]);
    let re = if let Term::Tuple(_) = &args[1] {
        match re_compiled(vm, &args[1]) {
            Some(_) if o.only_compile => return Err(vm.error_cause("badarg", "badopt")),
            Some(re) => re,
            None => return Err(vm.make_error("badarg")),
        }
    } else {
        let Some(pattern) = re_text(&args[1], o.compile.utf) else { return Err(vm.make_error("badarg")) };
        match re_compile(vm, pattern, &o.compile) {
            Ok(re) => re,
            Err(e) if o.report_errors => { let e = Term::tuple(vec![Term::Atom(vm.intern("compile")), e]); return Ok(error(vm, e)); }
            Err(_) => return Err(vm.make_error("badarg")),
        }
    };
    let utf = re.options.utf;
    let Some(subject) = re_text(&args[0], utf) else { return Err(vm.make_error("badarg")) };
    if o.offset > subject.len() || utf && subject.get(o.offset).is_some_and(|b| b & 0xc0 == 0x80) { return Err(vm.make_error("badarg")); }
    let caps = match re.run(&subject, o.offset, o.run) {
        Ok(Some(caps)) => caps,
        Err(()) if o.report_errors => { let limit = Term::Atom(vm.intern("match_limit")); return Ok(error(vm, limit)); }
        _ => return Ok(Term::Atom(vm.intern("nomatch"))),
    };
    let matched = caps.iter().rposition(Option::is_some).unwrap_or(0) + 1;
    let by_name = |name: &str| {
        let mut groups = re.names.iter().filter(|(n, _)| n == name).map(|(_, i)| caps[*i]);
        groups.find(Option::is_some).flatten()
    };
    let what = o.capture.clone().unwrap_or(Term::Atom(vm.intern("all")));
    let picked: Vec<Option<(usize, usize)>> = if let Term::Atom(a) = what {
        match vm.atoms.get(a) {
            "all" => caps[..matched].to_vec(),
            "all_but_first" => caps[1..matched].to_vec(),
            "first" => vec![caps[0]],
            "none" => return Ok(Term::Atom(vm.intern("match"))),
            "all_names" if re.names.is_empty() => return Ok(Term::Atom(vm.intern("match"))),
            "all_names" => {
                let mut names: Vec<&String> = re.names.iter().map(|n| &n.0).collect();
                names.dedup();
                names.into_iter().map(|n| by_name(n)).collect()
            }
            _ => return Err(vm.error_cause("badarg", "badopt")),
        }
    } else {
        let mut picked = vec![];
        if matches!(what, Term::Nil) { return Ok(Term::Atom(vm.intern("match"))); }
        for item in what.to_vec().unwrap_or(vec![Term::Float(0.0)]) {
            picked.push(match &item {
                Term::Int(n) if *n >= 0 => caps.get(*n as usize).copied().flatten(),
                Term::Atom(a) => by_name(vm.atoms.get(*a)),
                t => match term_to_utf8_string(t) { Ok(name) => by_name(&name), Err(()) => return Err(vm.error_cause("badarg", "badopt")) },
            });
        }
        picked
    };
    let captured = picked.into_iter().map(|c| match (o.kind, c) {
        (ReCapture::Index, Some((from, to))) => Term::tuple(vec![Term::Int(from as i128), Term::Int(to as i128 - from as i128)]),
        (ReCapture::Index, None) => Term::tuple(vec![Term::Int(-1), Term::Int(0)]),
        (kind, c) => {
            let text = c.map_or(&[][..], |(from, to)| &subject[from.min(to)..to]);
            if kind == ReCapture::Binary { Term::Bin(BinVal::from_bytes(text.to_vec())) }
            else if utf { Term::string(&String::from_utf8_lossy(text)) }
            else { Term::list(text.iter().map(|b| Term::Int(*b as i128)).collect()) }
        }
    }).collect();
    Ok(Term::tuple(vec![Term::Atom(vm.intern("match")), Term::list(captured)]))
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
            other => Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badrecord")), other.clone()]))),
        },
        ("is_exported", 1) => match &args[0] {
            Term::NativeRec(r) => Ok(b_atom(vm, r.exported)),
            other => Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badrecord")), other.clone()]))),
        },
        ("get", 2) => match (&args[0], &args[1]) {
            (Term::Atom(k), Term::NativeRec(r)) => match r.fields.get(k) {
                Some(v) => Ok(v.clone()),
                None => Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badkey")), Term::Atom(*k)]))),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("get_definition", 2) => Err(vm.make_error("badarg")),
        ("create", 4) => {
            if !matches!(args[3], Term::Map(_)) {
                return Some(Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badmap")), args[3].clone()]))));
            }
            if !matches!(args[2], Term::Map(_)) {
                return Some(Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badmap")), args[2].clone()]))));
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
                    return Some(Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badmap")), args[3].clone()]))));
                }
                let mut fields = r.fields.clone();
                if let Term::Map(fs) = &args[3] {
                    for (k, v) in fs.iter() {
                        match k.0 {
                            Term::Atom(ka) if fields.contains_key(&ka) => { fields.insert(ka, v.clone()); }
                            Term::Atom(ka) => return Some(Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badkey")), Term::Atom(ka)])))),
                            _ => return Some(Err(vm.make_error("badarg"))),
                        }
                    }
                }
                Ok(Term::NativeRec(Rc::new(NativeRecVal { module: r.module, name: r.name, exported: r.exported, fields })))
            }
            other => Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badrecord")), other.clone()]))),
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
        ("put_new", 2) => match vm.persistent_terms.get(&OrdTerm(args[0].clone())) {
            Some(old) if !term_eq_exact(old, &args[1]) => Err(vm.make_error("badarg")),
            _ => return bif_persistent_term(vm, "put", args),
        },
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
            let mut m = TermMap::new();
            m.insert(OrdTerm(Term::Atom(vm.intern("count"))), Term::Int(cnt));
            m.insert(OrdTerm(Term::Atom(vm.intern("memory"))), Term::Int(cnt * 64));
            Ok(Term::Map(Rc::new(m)))
        }
        _ => return None,
    })
}

/// A float as Erlang writes it: digits on both sides of the point.
fn strict_float(s: &str) -> Option<f64> {
    let (mantissa, exponent) = s.split_once(['e', 'E']).unwrap_or((s, "0"));
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    let (whole, fraction) = mantissa.trim_start_matches(['+', '-']).split_once('.')?;
    let signs = mantissa.len() - mantissa.trim_start_matches(['+', '-']).len();
    let exponent = exponent.strip_prefix(['+', '-']).unwrap_or(exponent);
    if signs > 1 || !digits(whole) || !digits(fraction) || !digits(exponent) { return None; }
    s.parse().ok().filter(|f: &f64| f.is_finite())
}

/// The format of printf's %.*e.
fn scientific(x: f64, decimals: usize) -> String {
    let s = format!("{x:.decimals$e}");
    let (mantissa, exponent) = s.split_once('e').unwrap();
    let (sign, digits) = exponent.strip_prefix('-').map_or(('+', exponent), |d| ('-', d));
    format!("{mantissa}e{sign}{digits:0>2}")
}

/// The shortest text that reads back as the same float, in the shorter notation.
fn short_float(x: f64) -> String {
    let s = format!("{x:e}");
    let (mantissa, exponent) = s.split_once('e').unwrap();
    let scientific = format!("{mantissa}{}e{exponent}", if mantissa.contains('.') { "" } else { ".0" });
    let plain = format!("{x:?}");
    if x != 0.0 && (plain.contains('e') || plain.len() > scientific.len() || x.abs() >= 9007199254740992.0) { scientific } else { plain }
}

/// Options of float_to_list/2.
fn float_text(vm: &Vm, x: f64, options: &Term) -> Option<String> {
    let mut format = ("scientific", 20);
    let mut compact = false;
    for option in options.to_vec()? {
        match &option {
            Term::Atom(a) if vm.atoms.get(*a) == "compact" => compact = true,
            Term::Atom(a) if vm.atoms.get(*a) == "short" => format = ("short", 0),
            Term::Tuple(v) => match (&v[..], &v.first()) {
                ([Term::Atom(a), Term::Int(n)], _) => match (vm.atoms.get(*a), *n) {
                    ("decimals", 0..=253) => format = ("decimals", *n as usize),
                    ("scientific", 0..=249) => format = ("scientific", *n as usize),
                    _ => return None,
                },
                _ => return None,
            },
            _ => return None,
        }
    }
    Some(match format {
        ("short", _) => short_float(x),
        ("decimals", n) => {
            let mut s = format!("{x:.n$}");
            // Unlike printf, exact halves are rounded away from zero.
            let exact = format!("{x:.1100}");
            let cut = exact.find('.').unwrap() + 1 + n;
            if exact[cut..].trim_end_matches('0') == "5" { s = format!("{:.n$}", f64::from_bits(x.to_bits() + 1)); }
            if compact && n > 0 {
                let kept = s.trim_end_matches('0');
                if kept.ends_with('.') { format!("{kept}0") } else { kept.to_string() }
            } else { s }
        }
        (_, n) => scientific(x, n),
    })
}

fn mix(mut a: u32, mut b: u32, mut c: u32) -> (u32, u32, u32) {
    for (x, y, z) in [(13, 8, 13), (12, 16, 5), (3, 10, 15)] {
        a = a.wrapping_sub(b).wrapping_sub(c) ^ (c >> x);
        b = b.wrapping_sub(c).wrapping_sub(a) ^ (a << y);
        c = c.wrapping_sub(a).wrapping_sub(b) ^ (b >> z);
    }
    (a, b, c)
}

/// The n-th constant of erl_term_hashing.c, a multiple of the golden ratio.
const fn hconst(n: u32) -> u32 { 0x9e37_79b9u32.wrapping_mul(n) }

fn hash_words(hash: u32, x: u32, y: u32, constant: u32) -> u32 {
    mix(constant.wrapping_add(x), constant.wrapping_add(y), hash).2
}

fn hash_block(bytes: &[u8], seed: u32) -> u32 {
    let (mut a, mut b, mut c) = (hconst(1), hconst(1), seed);
    let word = |k: &[u8]| (0..4).fold(0u32, |w, i| w | (*k.get(i).unwrap_or(&0) as u32) << (8 * i));
    let chunks = bytes.chunks_exact(12);
    let rest = chunks.remainder();
    for k in chunks {
        (a, b, c) = mix(a.wrapping_add(word(k)), b.wrapping_add(word(&k[4..])), c.wrapping_add(word(&k[8..])));
    }
    // The first byte of c is reserved for the length.
    let part = |from: usize| word(rest.get(from..).unwrap_or(&[]));
    mix(a.wrapping_add(part(0)), b.wrapping_add(part(4)), c.wrapping_add(bytes.len() as u32).wrapping_add(part(8) << 8)).2
}

fn hash_atom(atoms: &AtomTable, a: AtomId) -> u32 {
    let mut h = 0u32;
    let mut add = |b: u8| {
        h = (h << 4).wrapping_add(b as u32);
        let high = h & 0xf000_0000;
        h ^= high | (high >> 24);
    };
    for c in atoms.get(a).chars() {
        if (c as u32) < 256 { add(c as u8); } else { c.encode_utf8(&mut [0; 4]).bytes().for_each(&mut add); }
    }
    h
}

/// Sign and magnitude of an integer, in 64-bit digits.
fn hash_digits(t: &Term) -> (bool, Vec<u64>) {
    let n = t.as_bigint().unwrap();
    let digits = n.limbs.chunks(2).map(|l| l[0] as u64 | (*l.get(1).unwrap_or(&0) as u64) << 32).collect::<Vec<_>>();
    (n.neg, if digits.is_empty() { vec![0] } else { digits })
}

/// The bytes of a bitstring and the value and size of the bits after them.
fn hash_bits(b: &BinVal) -> (Vec<u8>, u32, u32) {
    let (mut bytes, bits) = (b.to_bytes_aligned(), b.bit_len as u32 % 8);
    let last = if bits > 0 { bytes.pop().unwrap() as u32 >> (8 - bits) } else { 0 };
    (bytes, last, bits)
}

/// erlang:phash2/1 (make_hash2): files of dets and mnesia depend on it.
fn phash2(atoms: &AtomTable, t: &Term) -> u32 {
    enum Todo<'a> { Term(&'a Term), Pair, MapEnd(u32, u32) }
    let (mut hash, mut pairs, mut todo) = (0u32, 0u32, vec![Todo::Term(t)]);
    while let Some(next) = todo.pop() {
        let t = match next {
            Todo::Term(t) => t,
            Todo::Pair => { pairs ^= std::mem::take(&mut hash); continue; }
            Todo::MapEnd(outer, outer_pairs) => { (hash, pairs) = (hash_words(outer, pairs, 0, hconst(19)), outer_pairs); continue; }
        };
        match t {
            Term::Cons(_) => {
                // Bytes are taken four at a time.
                let (mut t, mut word, mut count) = (t, 0u32, 0);
                while let Term::Cons(c) = t {
                    let Term::Int(b @ 0..=255) = c.0 else { break };
                    (word, count) = (word << 8 | b as u32, count + 1);
                    if count == 4 { hash = hash_words(hash, word, 0, hconst(4)); (word, count) = (0, 0); }
                    t = &c.1;
                }
                if count > 0 { hash = hash_words(hash, word, 0, hconst(4)); }
                match t {
                    Term::Cons(c) => todo.extend([Todo::Term(&c.1), Todo::Term(&c.0)]),
                    _ => todo.push(Todo::Term(t)),
                }
            }
            Term::Tuple(v) => {
                hash = hash_words(hash, v.len() as u32, 0, hconst(9));
                todo.extend(v.iter().rev().map(Todo::Term));
            }
            Term::NativeRec(r) => {
                hash = hash_words(hash, r.fields.len() as u32, hash_atom(atoms, r.name), hconst(23));
                todo.extend(r.fields.values().rev().map(Todo::Term));
            }
            Term::Map(m) => {
                hash = hash_words(hash, m.len() as u32, 0, hconst(16));
                if m.is_empty() { continue; }
                todo.push(Todo::MapEnd(hash, pairs));
                (hash, pairs) = (0, 0);
                for (k, v) in m.iter() { todo.extend([Todo::Pair, Todo::Term(v), Todo::Term(&k.0)]); }
            }
            Term::Fun(f) => match &**f {
                FunVal::Local { module, entry_label, env, .. } => {
                    hash = hash_words(hash, env.len() as u32, hash_atom(atoms, *module), hconst(1));
                    hash = hash_words(hash, *entry_label as u32, 0, hconst(1));
                    todo.extend(env.iter().rev().map(Todo::Term));
                }
                FunVal::Export { module, func, arity } => {
                    hash = hash_words(hash, *arity as u32, hash_atom(atoms, *module), hconst(1));
                    hash = hash_words(hash, hash_atom(atoms, *func), 0, hconst(14));
                }
            },
            Term::Bin(b) => {
                let (bytes, last, bits) = hash_bits(b);
                hash = hash.wrapping_add(hconst(13));
                if b.bit_len > 0 { hash = hash_block(&bytes, hash); }
                if bits > 0 { hash = hash_words(hash, bits, last, hconst(15)); }
            }
            Term::Int(n) if (-(1 << 27)..1 << 27).contains(n) => {
                if *n < 0 { hash = hash_words(hash, -*n as u32, 0, hconst(1)); }
                hash = hash_words(hash, *n as u32, 0, hconst(1));
            }
            Term::Int(_) | Term::BigInt(_) => {
                let (negative, digits) = hash_digits(t);
                for d in digits { hash = hash_words(hash, d as u32, (d >> 32) as u32, hconst(if negative { 10 } else { 11 })); }
            }
            Term::Float(x) => {
                let bits = if *x == 0.0 { 0 } else { x.to_bits() };
                hash = hash_words(hash, (bits >> 32) as u32, bits as u32, hconst(12));
            }
            Term::Atom(a) => {
                let h = hash_atom(atoms, *a);
                hash = if hash == 0 { h } else { hash_words(hash, h, 0, hconst(3)) };
            }
            Term::Nil => hash = if hash == 0 { 3_468_870_702 } else { hash_words(hash, 2, 0, hconst(2)) },
            Term::Ref(n) => hash = hash_words(hash, *n as u32, 0, hconst(7)),
            Term::Pid(n) => hash = hash_words(hash, *n as u32, 0, hconst(5)),
            Term::Port(n) => hash = hash_words(hash, *n as u32, (*n >> 32) as u32, hconst(6)),
            Term::CatchTag { .. } | Term::MatchCtx(_) => {}
        }
    }
    hash
}

/// erlang:phash/2 without the range (make_hash).
fn phash(atoms: &AtomTable, t: &Term) -> u32 {
    const P: [u32; 15] = [268440163, 268439161, 268435459, 268436141, 268438633, 268437017, 268438039, 268437511,
        268439627, 268440479, 268440577, 268440581, 268440593, 268440611, 268440629];
    enum Todo<'a> { Term(&'a Term), Tail(&'a Term), End(u32, u32) }
    let (mut hash, mut todo) = (0u32, vec![Todo::Term(t)]);
    let step = |hash: u32, prime: usize, add: u32| hash.wrapping_mul(P[prime - 1]).wrapping_add(add);
    let bytes = |hash: u32, prime: usize, n: u32| n.to_le_bytes().iter().fold(hash, |h, b| step(h, prime, *b as u32));
    while let Some(next) = todo.pop() {
        let t = match next {
            Todo::Term(t) => t,
            Todo::Tail(t) if matches!(t, Term::Cons(_)) => t,
            Todo::Tail(t) => { todo.push(Todo::End(P[7], 0)); t }
            Todo::End(prime, add) => { hash = hash.wrapping_mul(prime).wrapping_add(add); continue; }
        };
        match t {
            Term::Nil => hash = step(hash, 3, 1),
            Term::Atom(a) => hash = step(hash, 1, hash_atom(atoms, *a)),
            Term::Int(_) | Term::BigInt(_) => {
                let (negative, digits) = hash_digits(t);
                for (i, d) in digits.iter().enumerate() {
                    hash = bytes(hash, 2, *d as u32);
                    if i + 1 < digits.len() || d >> 32 != 0 { hash = bytes(hash, 2, (d >> 32) as u32); }
                }
                hash = step(hash, if negative { 4 } else { 3 }, 0);
            }
            Term::Bin(b) => {
                let (whole, last, bits) = hash_bits(b);
                for b in &whole { hash = step(hash, 1, *b as u32); }
                if bits > 0 { hash = step(step(hash, 1, last), 12, bits); }
                hash = step(hash, 4, whole.len() as u32);
            }
            Term::Float(x) => {
                let b = if *x == 0.0 { 0 } else { x.to_bits() };
                hash = step(hash, 6, b as u32 ^ (b >> 32) as u32);
            }
            Term::Cons(_) => {
                let mut t = t;
                while let Term::Cons(c) = t {
                    let Term::Int(b @ 0..=255) = c.0 else { break };
                    hash = step(hash, 2, b as u32);
                    t = &c.1;
                }
                match t {
                    Term::Cons(c) => todo.extend([Todo::Tail(&c.1), Todo::Term(&c.0)]),
                    _ => todo.push(Todo::Tail(t)),
                }
            }
            Term::Tuple(v) => {
                todo.push(Todo::End(P[8], v.len() as u32));
                todo.extend(v.iter().rev().map(Todo::Term));
            }
            Term::NativeRec(r) => {
                todo.push(Todo::End(P[14], r.fields.len() as u32));
                todo.extend(r.fields.values().rev().map(Todo::Term));
            }
            Term::Map(_) => hash = step(hash, 13, P[13]).wrapping_add(phash2(atoms, t)),
            Term::Fun(f) => match &**f {
                FunVal::Local { module, entry_label, env, .. } => {
                    hash = step(step(hash, 10, env.len() as u32), 1, hash_atom(atoms, *module));
                    hash = step(step(hash, 2, *entry_label as u32), 2, 0);
                    todo.extend(env.iter().rev().map(Todo::Term));
                }
                FunVal::Export { module, func, arity } =>
                    hash = step(step(step(hash, 11, *arity as u32), 1, hash_atom(atoms, *module)), 1, hash_atom(atoms, *func)),
            },
            Term::Pid(n) => hash = step(bytes(hash, 5, *n as u32), 6, 0),
            Term::Port(n) | Term::Ref(n) => hash = step(bytes(hash, 9, *n as u32), 10, 0),
            Term::CatchTag { .. } | Term::MatchCtx(_) => {}
        }
    }
    hash
}

fn crc32(crc: u32, bytes: &[u8]) -> u32 {
    const TABLE: [u32; 256] = {
        let mut table = [0; 256];
        let mut n = 0;
        while n < 256 {
            let (mut c, mut k) = (n as u32, 0);
            while k < 8 { c = if c & 1 == 1 { c >> 1 ^ 0xedb88320 } else { c >> 1 }; k += 1; }
            table[n] = c;
            n += 1;
        }
        table
    };
    !bytes.iter().fold(!crc, |crc, b| crc >> 8 ^ TABLE[(crc as u8 ^ b) as usize])
}

/// Advance a CRC over `len` zero bytes: multiply by x^(8 len) modulo the polynomial.
fn crc32_shift(crc: u32, mut len: u64) -> u32 {
    let times = |a: u32, mut b: u32| {
        let mut p = 0;
        for i in (0..32).rev() {
            if a >> i & 1 == 1 { p ^= b; }
            b = if b & 1 == 1 { b >> 1 ^ 0xedb88320 } else { b >> 1 };
        }
        p
    };
    // 0x80000000 is 1 and 0x00800000 is x^8.
    let (mut result, mut power) = (crc, 0x0080_0000);
    while len > 0 {
        if len & 1 == 1 { result = times(power, result); }
        power = times(power, power);
        len >>= 1;
    }
    result
}

fn adler32(adler: u32, bytes: &[u8]) -> u32 {
    let (mut a, mut b) = (adler & 0xffff, adler >> 16);
    // The largest number of bytes before the sums can overflow.
    for part in bytes.chunks(5552) {
        for x in part { a += *x as u32; b += a; }
        (a, b) = (a % 65521, b % 65521);
    }
    b << 16 | a
}

/// Heap words of a term.
fn term_words(t: &Term) -> usize {
    let mut words = 0;
    let mut pending = vec![t.clone()];
    while let Some(t) = pending.pop() {
        words += match &t {
            Term::Int(n) if (-(1i128 << 59)..1 << 59).contains(n) => 0,
            Term::Int(n) => if n.unsigned_abs() >> 64 == 0 { 2 } else { 3 },
            Term::Float(_) => 2,
            Term::Cons(c) => { pending.push(c.0.clone()); pending.push(c.1.clone()); 2 }
            Term::Tuple(v) => { pending.extend(v.iter().cloned()); if v.is_empty() { 0 } else { v.len() + 1 } }
            Term::Map(m) => {
                for (k, v) in m.iter() { pending.push(k.0.clone()); pending.push(v.clone()); }
                // Small maps have a tuple of keys and an array of values.
                if m.len() <= 32 { 4 + 2 * m.len() - (m.is_empty() as usize) } else { 2 + 3 * m.len() }
            }
            Term::Bin(b) => if b.bit_len <= 512 { 2 + b.bit_len.div_ceil(64) } else { 8 },
            Term::Ref(_) => 3,
            Term::Fun(_) => 3,
            Term::BigInt(_) => 4,
            _ => 0,
        };
    }
    words
}

fn term_type(t: &Term) -> &'static str {
    match t {
        Term::Int(n) if (-(1i128 << 59)..1 << 59).contains(n) => "fixnum",
        Term::Int(_) | Term::BigInt(_) => "bignum",
        Term::Float(_) => "hfloat",
        Term::Atom(_) => "atom",
        Term::Nil => "nil",
        Term::Cons(_) => "list",
        Term::Tuple(_) => "tuple",
        Term::Bin(b) => if b.bit_len <= 512 { "heap_binary" } else { "sub_binary" },
        Term::Map(m) => if m.len() <= 32 { "flatmap" } else { "hashmap" },
        Term::Pid(_) => "pid",
        Term::Port(_) => "port",
        Term::Ref(_) => "reference",
        Term::Fun(f) => if matches!(**f, FunVal::Export { .. }) { "export" } else { "fun" },
        #[allow(unreachable_patterns)]
        _ => "tuple",
    }
}

/// BIFs of the erlang module that are seldom used.
fn bif_erlang_rest(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    let me = vm.procs[proc_idx].pid;
    let bytes = |t: &Term| { let mut out = vec![]; collect_iolist(t, &mut out).ok().map(|_| out) };
    let word = |t: &Term| if let Term::Int(n) = t { u32::try_from(*n).ok() } else { None };
    let number = |t: &Term| if let Term::Int(n) = t { u64::try_from(*n).ok() } else { None };
    let text = |t: &Term| term_to_utf8_string(t).ok();
    // Badarg unless every option is known.
    let options = |vm: &Vm, t: &Term, known: &[&str]| t.to_vec()?.iter().map(|o| match o {
        Term::Atom(a) => known.iter().find(|k| **k == vm.atoms.get(*a)).map(|k| k.to_string()),
        Term::Tuple(v) => match v.first() { Some(Term::Atom(a)) => known.iter().find(|k| **k == vm.atoms.get(*a)).map(|k| k.to_string()), _ => None },
        _ => None,
    }).collect::<Option<Vec<String>>>();
    let alive = |vm: &Vm, t: &Term| match t {
        Term::Pid(p) => vm.pid_to_idx.get(p).copied().filter(|i| !matches!(vm.procs[*i].state, ProcState::Exited(_))),
        _ => None,
    };
    let int = |n: u32| Term::Int(n as i128);
    let yes = b_atom(vm, true);
    let answer: Option<Term> = match (f, args) {
        ("adler32", [t]) => bytes(t).map(|b| int(adler32(1, &b))),
        ("adler32", [a, t]) => word(a).zip(bytes(t)).map(|(a, b)| int(adler32(a, &b))),
        ("adler32_combine", [a, b, n]) => word(a).zip(word(b)).zip(number(n)).map(|((a, b), n)| {
            let (m, n) = (65521u64, n % 65521);
            let (a1, a2, b1, b2) = ((a & 0xffff) as u64, (b & 0xffff) as u64, (a >> 16) as u64, (b >> 16) as u64);
            let low = (a1 + a2 + m - 1) % m;
            let high = (n * a1 + b1 + b2 + m - n) % m;
            int((high << 16 | low) as u32)
        }),
        ("crc32", [t]) => bytes(t).map(|b| int(crc32(0, &b))),
        ("crc32", [a, t]) => word(a).zip(bytes(t)).map(|(a, b)| int(crc32(a, &b))),
        ("crc32_combine", [a, b, n]) => word(a).zip(word(b)).zip(number(n)).map(|((a, b), n)| int(crc32_shift(a, n) ^ b)),
        ("append", [_, _]) => return bif_erlang(vm, proc_idx, "++", args),
        ("subtract", [_, _]) => return bif_erlang(vm, proc_idx, "--", args),
        ("binary_to_float", [Term::Bin(b)]) if b.bit_len % 8 == 0 =>
            std::str::from_utf8(&b.to_bytes_aligned()).ok().and_then(strict_float).map(Term::Float),
        ("bitstring_to_list", [Term::Bin(b)]) => {
            let whole = b.bit_len / 8;
            let data = b.to_bytes_aligned();
            let mut items: Vec<Term> = data[..whole].iter().map(|b| Term::Int(*b as i128)).collect();
            if b.bit_len % 8 > 0 {
                let mut rest = BinVal::from_bytes(vec![data[whole]]);
                rest.bit_len = b.bit_len % 8;
                items.push(Term::Bin(rest));
            }
            Some(Term::list(items))
        }
        ("bump_reductions", [Term::Int(n)]) if *n > 0 => Some(yes),
        ("insert_element", [Term::Int(i), Term::Tuple(v), t]) if (1..=v.len() as i128 + 1).contains(i) => {
            let mut v = v.to_vec();
            v.insert(*i as usize - 1, t.clone());
            Some(Term::tuple(v))
        }
        ("make_tuple", [Term::Int(n), default, init]) if (0..1 << 24).contains(n) => {
            let mut v = vec![default.clone(); *n as usize];
            let filled = init.to_vec().and_then(|items| items.into_iter().try_for_each(|item| {
                let Term::Tuple(pair) = &item else { return None };
                let [Term::Int(i), value] = &pair[..] else { return None };
                *v.get_mut(usize::try_from(*i).ok()?.checked_sub(1)?)? = value.clone();
                Some(())
            }));
            filled.map(|_| Term::tuple(v))
        }
        ("is_builtin", [Term::Atom(m), Term::Atom(f), Term::Int(a)]) => {
            let (m, f) = (vm.atoms.get(*m).to_string(), vm.atoms.get(*f).to_string());
            Some(b_atom(vm, m == "erlang" || otp_native::is_native(&m, &f, *a as usize)))
        }
        ("list_to_ref", [t]) => text(t).and_then(|s| s.strip_prefix("#Ref<0.0.0.")?.strip_suffix('>')?.parse().ok()).map(Term::Ref),
        ("list_to_port", [t]) => text(t).and_then(|s| s.strip_prefix("#Port<0.")?.strip_suffix('>')?.parse().ok()).map(Term::Port),
        // The context of an unfinished digest is the data so far.
        ("md5_init", []) => Some(Term::Bin(BinVal::from_bytes(b"md5:".to_vec()))),
        ("md5_update", [c, t]) => bytes(c).filter(|c| c.starts_with(b"md5:")).zip(bytes(t)).map(|(c, t)| Term::Bin(BinVal::from_bytes([c, t].concat()))),
        ("md5_final", [c]) => bytes(c).and_then(|c| Some(Term::Bin(BinVal::from_bytes(md5_bytes(c.strip_prefix(b"md5:")?).to_vec())))),
        ("match_spec_test", [t, spec, Term::Atom(kind)]) => {
            let table = vm.atoms.get(*kind) == "table";
            if spec.to_vec().is_none_or(|s| s.is_empty()) {
                let e = Term::Atom(vm.intern("error"));
                let why = Term::tuple(vec![e.clone(), Term::string("Match programs are not in a list.")]);
                return Some(Ok(Term::tuple(vec![e, Term::list(vec![why])])));
            }
            if !table && t.to_vec().is_none() || table && !matches!(t, Term::Tuple(_)) { return Some(Err(vm.make_error("badarg"))); }
            let Ok(result) = ets::test_spec(vm, proc_idx, t, spec) else {
                let e = Term::Atom(vm.intern("error"));
                let why = Term::tuple(vec![e.clone(), Term::string("Invalid match specification")]);
                return Some(Ok(Term::tuple(vec![e, Term::list(vec![why])])));
            };
            let result = result.unwrap_or_else(|| b_atom(vm, false));
            Some(Term::tuple(vec![Term::Atom(vm.intern("ok")), result, Term::Nil, Term::Nil]))
        }
        ("suspend_process", [t, rest @ ..]) if rest.len() < 2 => {
            let known = rest.first().map_or(Some(vec![]), |o| options(vm, o, &["unless_suspending", "asynchronous"]));
            match (alive(vm, t).filter(|i| *i != proc_idx), known) {
                (Some(i), Some(o)) => {
                    let p = &mut vm.procs[i];
                    let again = p.suspended > 0 && o.iter().any(|o| o == "unless_suspending");
                    if !again { p.suspended += 1; }
                    Some(b_atom(vm, !again))
                }
                _ => None,
            }
        }
        ("resume_process", [t]) => alive(vm, t).filter(|i| vm.procs[*i].suspended > 0).map(|i| {
            vm.procs[i].suspended -= 1;
            if vm.procs[i].suspended == 0 && matches!(vm.procs[i].state, ProcState::Runnable) { vm.run_queue.push_back(i); }
            yes
        }),
        // Tokens cannot be set, so there is never one.
        ("seq_trace", [_, value]) => match (value, is_true(&vm.atoms, value)) {
            (Term::Nil, _) | (_, Some(false)) => Some(Term::Nil),
            _ => return Some(Err(vm.make_error("notsup"))),
        },
        ("seq_trace_info", [_]) => Some(Term::Nil),
        ("seq_trace_print", [_] | [_, _]) => Some(b_atom(vm, false)),
        // The settings are kept, but no event is ever reported.
        ("system_monitor", []) => Some(vm.system_monitor.clone().unwrap_or(Term::Atom(vm.intern("undefined")))),
        ("system_monitor", [Term::Tuple(v)]) if v.len() == 2 => return bif_erlang_rest(vm, proc_idx, f, v),
        ("system_monitor", [Term::Atom(a)]) if vm.atoms.get(*a) == "undefined" => {
            let old = vm.system_monitor.take();
            Some(old.unwrap_or(args[0].clone()))
        }
        ("system_monitor", [pid, list]) => {
            let known = options(vm, list, &["long_gc", "long_message_queue", "long_schedule", "large_heap", "busy_port", "busy_dist_port"]);
            if alive(vm, pid).is_none() || known.is_none() { return Some(Err(vm.make_error("badarg"))); }
            let undefined = Term::Atom(vm.intern("undefined"));
            Some(vm.system_monitor.replace(Term::tuple(args.to_vec())).unwrap_or(undefined))
        }
        ("system_profile", [] | [_, _]) => Some(Term::Atom(vm.intern("undefined"))),
        ("spawn_request_abandon", [Term::Ref(_)]) => Some(b_atom(vm, false)),
        ("link" | "exit", [rest @ .., list]) if rest.len() == if f == "link" { 1 } else { 2 } => {
            if options(vm, list, &["priority"]).is_none() { return Some(Err(vm.make_error("badarg"))); }
            return bif_erlang(vm, proc_idx, f, rest);
        }
        ("exit_signal", [_, _]) => return bif_erlang(vm, proc_idx, "exit", args),
        ("exit_signal", [_, _, _]) => return bif_erlang_rest(vm, proc_idx, "exit", args),
        ("trace_delivered", [_]) => {
            let id = vm.next_ref;
            vm.next_ref += 1;
            let msg = Term::tuple(vec![Term::Atom(vm.intern("trace_delivered")), args[0].clone(), Term::Ref(id)]);
            let _ = vm.send_msg(&Term::Pid(me), msg);
            Some(Term::Ref(id))
        }
        ("processes_iterator", []) => Some(Term::tuple(vec![Term::Int(0), Term::Nil])),
        ("processes_next", [Term::Tuple(v)]) if v.len() == 2 => match (&v[0], &v[1]) {
            (Term::Int(0), Term::Nil) => {
                let all = bif_erlang(vm, proc_idx, "processes", &[])?;
                return Some(all.and_then(|all| bif_erlang_rest(vm, proc_idx, f, &[Term::tuple(vec![Term::Int(1), all])]).unwrap()));
            }
            (Term::Int(_), Term::Nil) => Some(Term::Atom(vm.intern("none"))),
            (Term::Int(n), Term::Cons(c)) => Some(Term::tuple(vec![c.0.clone(), Term::tuple(vec![Term::Int(*n), c.1.clone()])])),
            _ => None,
        },
        ("process_flag", [t, Term::Atom(a), Term::Int(n)]) if vm.atoms.get(*a) == "save_calls" && (0..=10000).contains(n) => alive(vm, t).map(|_| Term::Int(0)),
        ("garbage_collect", [Term::Pid(_)]) => { let is = alive(vm, &args[0]).is_some(); Some(b_atom(vm, is)) }
        ("now", []) => {
            let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_micros());
            vm.last_now = now.max(vm.last_now + 1);
            let us = vm.last_now as i128;
            Some(Term::tuple(vec![Term::Int(us / 1_000_000_000_000), Term::Int(us / 1_000_000 % 1_000_000), Term::Int(us % 1_000_000)]))
        }
        ("binary_to_float" | "bitstring_to_list" | "garbage_collect" | "now" | "system_monitor" | "spawn_request_abandon" | "processes_next", [_])
        | ("bump_reductions", [_]) | ("insert_element" | "make_tuple" | "is_builtin" | "match_spec_test" | "hibernate" | "process_flag", [_, _, _]) => None,
        _ => return None,
    };
    Some(answer.ok_or_else(|| vm.make_error("badarg")))
}

/// atomics and counters, two views of an array of 64-bit integers.
fn bif_atomics(vm: &mut Vm, module: &str, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    let ok = Term::Atom(vm.intern("ok"));
    // Unsigned values are stored with the same bits.
    let value = |t: &Term| if let Term::Int(n) = t { i64::try_from(*n).ok().or(u64::try_from(*n).ok().map(|n| n as i64)) } else { None };
    let counters = module == "counters";
    if (f, args.len()) == ("new", 2) {
        let Some(options) = args[1].to_vec() else { return Some(Err(vm.make_error("badarg"))) };
        let signed = !options.iter().any(|o| matches!(o, Term::Tuple(v) if v.len() == 2 && is_true(&vm.atoms, &v[1]) == Some(false)));
        return Some(match args[0] {
            Term::Int(n) if (1..1 << 32).contains(&n) => {
                let id = vm.next_ref;
                vm.next_ref += 1;
                vm.atomics.insert(id, (vec![0; n as usize], signed));
                Ok(Term::Ref(id))
            }
            _ => Err(vm.make_error("badarg")),
        });
    }
    let known = match args.len() {
        1 => f == "info",
        2 => f == "get",
        3 => matches!(f, "put" | "add" | "sub") || !counters && matches!(f, "add_get" | "sub_get" | "exchange"),
        4 => !counters && f == "compare_exchange",
        _ => false,
    };
    if !known { return None; }
    let array = if let Term::Ref(id) = &args[0] { vm.atomics.get_mut(id) } else { None };
    let Some((array, signed)) = array else { return Some(Err(vm.make_error("badarg"))) };
    let signed = *signed;
    let show = |n: i64| Term::Int(if signed { n as i128 } else { n as u64 as i128 });
    if f == "info" {
        let size = array.len() as i128;
        let (max, min) = if signed { (i64::MAX as i128, i64::MIN as i128) } else { (u64::MAX as i128, 0) };
        let mut pairs = vec![("size", size), ("memory", size * 8 + 40)];
        if !counters { pairs.extend([("max", max), ("min", min)]); }
        return Some(Ok(Term::Map(Rc::new(pairs.into_iter().map(|(k, v)| (OrdTerm(Term::Atom(vm.intern(k))), Term::Int(v))).collect()))));
    }
    let slot = if let Term::Int(i) = args[1] { usize::try_from(i).ok().and_then(|i| array.get_mut(i.checked_sub(1)?)) } else { None };
    let operands: Option<Vec<i64>> = args[2..].iter().map(value).collect();
    let (Some(slot), Some(operands)) = (slot, operands) else { return Some(Err(vm.make_error("badarg"))) };
    let old = *slot;
    Some(Ok(match f {
        "get" => show(old),
        "put" => { *slot = operands[0]; ok }
        "add" => { *slot = old.wrapping_add(operands[0]); ok }
        "sub" => { *slot = old.wrapping_sub(operands[0]); ok }
        "add_get" => { *slot = old.wrapping_add(operands[0]); show(*slot) }
        "sub_get" => { *slot = old.wrapping_sub(operands[0]); show(*slot) }
        "exchange" => { *slot = operands[0]; show(old) }
        _ if old == operands[0] => { *slot = operands[1]; ok }
        _ => show(old),
    }))
}

fn bif_error_logger(vm: &mut Vm, f: &str, _args: &[Term]) -> Option<Result<Term, Exc>> {
    match f {
        "error_report" | "info_msg" | "info_report" | "warning_msg" | "error_msg" => {
            Some(Ok(Term::Atom(vm.intern("ok"))))
        }
        _ => None,
    }
}

/// Default value of the process flags that the VM records but does not act on.
fn process_flag_default(flag: &str) -> Option<Result<i128, &'static str>> {
    Some(match flag {
        "priority" => Err("normal"),
        "message_queue_data" => Err("on_heap"),
        "error_handler" => Err("error_handler"),
        "min_heap_size" => Ok(233),
        "min_bin_vheap_size" => Ok(46422),
        "max_heap_size" | "save_calls" => Ok(0),
        "fullsweep_after" => Ok(65535),
        "sensitive" | "async_dist" => Err("false"),
        "label" => Err("undefined"),
        _ => return None,
    })
}

/// What process_info/1 returns, in its order.
const INFO_ITEMS: &[&str] = &[
    "registered_name", "current_function", "initial_call", "status", "message_queue_len", "links", "dictionary", "trap_exit",
    "error_handler", "priority", "group_leader", "total_heap_size", "heap_size", "stack_size", "reductions",
    "garbage_collection", "suspending",
];

/// One process_info/2 value, or None for an unknown item.
fn process_item(vm: &mut Vm, i: usize, item: &Term) -> Option<Term> {
    let pair = |vm: &mut Vm, k: &str, v: Term| Term::tuple(vec![Term::Atom(vm.intern(k)), v]);
    let name = match item {
        Term::Atom(a) => vm.atoms.get(*a).to_string(),
        Term::Tuple(t) if t.len() == 2 && matches!(t[0], Term::Atom(a) if vm.atoms.get(a) == "dictionary") => {
            return Some(vm.procs[i].dict.get(&OrdTerm(t[1].clone())).cloned().unwrap_or_else(|| Term::Atom(vm.intern("undefined"))));
        }
        _ => return None,
    };
    let mfa = |(m, f, a): (AtomId, AtomId, usize)| Term::tuple(vec![Term::Atom(m), Term::Atom(f), Term::Int(a as i128)]);
    let p = &vm.procs[i];
    Some(match name.as_str() {
        "registered_name" => p.name.map_or(Term::Nil, Term::Atom),
        "message_queue_len" => Term::Int(p.mailbox.len() as i128),
        "messages" => Term::list(p.mailbox.iter().cloned().collect()),
        "trap_exit" => { let t = p.trap_exit; b_atom(vm, t) }
        "links" => {
            let mut links: Vec<Term> = p.links.iter().map(|&x| Term::Pid(x)).collect();
            links.extend(vm.linked_ports(p.pid).into_iter().map(Term::Port));
            Term::list(links)
        }
        "monitors" => {
            let targets: Vec<u64> = p.monitors.iter().map(|m| m.1).collect();
            Term::list(targets.into_iter().map(|t| pair(vm, "process", Term::Pid(t))).collect())
        }
        "monitored_by" => Term::list(p.monitored_by.iter().map(|m| Term::Pid(m.watcher)).collect()),
        "dictionary" => Term::list(p.dict.iter().map(|(k, v)| Term::tuple(vec![k.0.clone(), v.clone()])).collect()),
        "initial_call" => mfa(p.initial_call),
        "current_function" => { let at = vm.code_addresses(i)[0]; vm.code_location(at.0, at.1).map(|l| mfa(l.0))? }
        "current_location" | "current_stacktrace" => {
            let mut trace = vec![];
            for (m, pc) in vm.code_addresses(i) {
                if let Some(((m, f, a), location)) = vm.code_location(m, pc) {
                    trace.push(Term::tuple(vec![Term::Atom(m), Term::Atom(f), Term::Int(a as i128), location]));
                }
            }
            if name == "current_location" { trace.swap_remove(0) } else { Term::list(trace) }
        }
        "sequential_trace_token" => Term::Nil,
        "status" if p.suspended > 0 => Term::Atom(vm.intern("suspended")),
        "status" => {
            let status = if vm.current == Some(i) { "running" } else if matches!(p.state, ProcState::Runnable) { "runnable" } else { "waiting" };
            Term::Atom(vm.intern(status))
        }
        "group_leader" => Term::Pid(p.group_leader),
        "parent" => match p.parent { Some(pid) => Term::Pid(pid), None => Term::Atom(vm.intern("undefined")) },
        "reductions" => Term::Int(100),
        "memory" => Term::Int(4096),
        "total_heap_size" | "heap_size" => Term::Int(233),
        "stack_size" => Term::Int(p.y_stack.len() as i128),
        "garbage_collection" => {
            let mut v = vec![];
            for flag in ["max_heap_size", "min_bin_vheap_size", "min_heap_size", "fullsweep_after"] {
                let a = Term::Atom(vm.intern(flag));
                let value = process_item(vm, i, &a)?;
                v.push(Term::tuple(vec![a, value]));
            }
            v.push(pair(vm, "minor_gcs", Term::Int(0)));
            Term::list(v)
        }
        "suspending" | "binary" | "backtrace" => Term::Nil,
        "catchlevel" => Term::Int(0),
        flag => {
            let default = process_flag_default(flag)?;
            let Term::Atom(key) = item else { return None };
            match (p.flags.get(key).cloned(), default) {
                (Some(v), _) => v,
                (None, Ok(n)) => Term::Int(n),
                (None, Err(a)) => Term::Atom(vm.intern(a)),
            }
        }
    })
}

/// Options of monitor/3 and spawn_opt's {monitor, Options}: alias mode and message tag.
fn monitor_options(vm: &Vm, opts: &Term) -> Option<(Option<AliasMode>, Option<Term>)> {
    let (mut alias, mut tag) = (None, None);
    for o in opts.to_vec()? {
        // Priority messages are delivered in order, like any other.
        if matches!(o, Term::Atom(a) if vm.atoms.get(a) == "priority") { continue; }
        let Term::Tuple(t) = &o else { return None };
        let [Term::Atom(key), value] = &t[..] else { return None };
        match (vm.atoms.get(*key), value) {
            ("tag", v) => tag = Some(v.clone()),
            ("alias", Term::Atom(a)) => alias = Some(match vm.atoms.get(*a) {
                "explicit_unalias" => AliasMode::Explicit,
                "demonitor" => AliasMode::Demonitor,
                "reply_demonitor" => AliasMode::ReplyDemonitor,
                _ => return None,
            }),
            _ => return None,
        }
    }
    Some((alias, tag))
}

/// The contents of a chunk of a BEAM file.
fn beam_chunk<'a>(bytes: &'a [u8], name: &[u8]) -> Option<&'a [u8]> {
    if bytes.get(..4)? != b"FOR1" || bytes.get(8..12)? != b"BEAM" { return None; }
    let mut p = 12;
    loop {
        let size = u32::from_be_bytes(bytes.get(p + 4..p + 8)?.try_into().ok()?) as usize;
        let data = bytes.get(p + 8..p + 8 + size)?;
        if &bytes[p..p + 4] == name { return Some(data); }
        p += 8 + size.div_ceil(4) * 4;
    }
}

fn has_on_load(vm: &mut Vm, prepared: u64) -> bool {
    let bytes = &vm.prepared[&prepared].1;
    load_beam_bytes(bytes, &mut vm.atoms).is_ok_and(|m| m.code.iter().any(|i| i.op == 149))
}

/// erlang:prepare_loading/2: check the code and keep it until finish_loading/1.
fn prepare_loading(vm: &mut Vm, module: &Term, code: &Term) -> Result<Term, Exc> {
    let (Term::Atom(name), Term::Bin(code)) = (module, code) else { return Err(vm.make_error("badarg")) };
    let mut bytes = code.to_bytes_aligned();
    if bytes.starts_with(&[0x1f, 0x8b]) { if let Ok((b, _)) = zlib_nif::uncompress(&bytes) { bytes = b; } }
    let valid = beam_chunk(&bytes, b"Code").is_some()
        && load_beam_bytes(&bytes, &mut vm.atoms).is_ok_and(|m| m.name == *name);
    if !valid { return Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badfile"))])); }
    let id = vm.next_ref;
    vm.next_ref += 1;
    vm.prepared.insert(id, (*name, bytes));
    Ok(Term::Ref(id))
}

fn bif_init(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    match (f, args.len()) {
        ("code_path_choice", 0) => Some(Ok(Term::Atom(vm.intern("relaxed")))),
        ("archive_extension", 0) => Some(Ok(Term::string(".ez"))),
        ("fetch_loaded", 0) => Some(Ok(Term::list(vm.modules.iter().filter_map(|m| {
            let file = format!("{}.beam",vm.atoms.get(m.name));
            vm.code_paths.iter().map(|p|p.join(&file)).find(|p|p.is_file())
                .map(|p|Term::tuple(vec![Term::Atom(m.name),Term::string(&p.to_string_lossy())]))
        }).collect()))),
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
                // Programs started with -main or -run have no interactive shell.
                Term::tuple(vec![Term::Atom(vm.intern("noshell")), Term::Nil]),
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
                        "root" | "boot" | "bindir" => {
                            let mut path = vm.otp_root.clone();
                            match ks {
                                "boot" => path.push("bin/start"),
                                "bindir" => path.push("bin"),
                                _ => {}
                            }
                            Some(Ok(Term::tuple(vec![
                                Term::Atom(vm.intern("ok")),
                                Term::list(vec![Term::list(vec![Term::string(&path.to_string_lossy())])]),
                            ])))
                        }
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
            Term::string("Erlang/OTP"),
            Term::string("29"),
        ]))),
        ("get_plain_arguments", 0) => Some(Ok(Term::list(
            vm.plain_args.iter().map(|s| Term::string(s)).collect(),
        ))),
        ("objfile_extension", 0) => Some(Ok(Term::string(".beam"))),
        ("ensure_loaded", 1) => Some(match args[0] {
            Term::Atom(m) if vm.ensure_module(m).is_some() => Ok(Term::tuple(vec![Term::Atom(vm.intern("module")), Term::Atom(m)])),
            Term::Atom(_) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("nofile"))])),
            _ => Err(vm.make_error("badarg")),
        }),
        ("run_on_load_handlers", 0) => Some(Ok(Term::Atom(vm.intern("ok")))),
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

/// NIFs of asn1rt_nif: the BER codec. A failed decode gives the reason and the
/// position reached, as in OTP. PER is not supported.
pub const ASN1_STUBS: &[(&str, usize)] = &[("decode_ber_tlv_raw", 1), ("encode_ber_tlv", 1), ("encode_per_complete_raw", 1)];

pub fn asn1_nif(vm: &mut Vm, _: u64, index: usize, args: &[Term]) -> Result<Term, Exc> {
    let error = Term::Atom(vm.intern("error"));
    match ASN1_STUBS[index].0 {
        "decode_ber_tlv_raw" => {
            let Term::Bin(b) = &args[0] else { return Err(vm.make_error("badarg")) };
            if b.bit_len % 8 != 0 { return Err(vm.make_error("badarg")); }
            let (bytes, mut at) = (b.to_bytes_aligned(), 0);
            Ok(match ber_decode(&bytes, &mut at) {
                Ok(tlv) => Term::tuple(vec![tlv, Term::Bin(BinVal::from_bytes(bytes[at..].to_vec()))]),
                Err(reason) => Term::tuple(vec![error, Term::tuple(vec![Term::Atom(vm.intern(reason)), Term::Int(at as i128)])]),
            })
        }
        "encode_ber_tlv" => {
            let mut out = vec![];
            Ok(match ber_encode(&args[0], &mut out) {
                Some(()) => Term::Bin(BinVal::from_bytes(out)),
                None => Term::tuple(vec![error, Term::Int(-1)]),
            })
        }
        _ => Err(vm.make_error("notsup")),
    }
}

fn ber_decode(b: &[u8], at: &mut usize) -> Result<Term, &'static str> {
    if *at + 2 > b.len() { return Err("invalid_value"); }
    let first = b[*at];
    let (mut tag, constructed) = (((first & 0xc0) as i128) << 10, first & 0x20 != 0);
    if first & 31 < 31 { tag |= (first & 31) as i128; } else {
        // At most two bytes of tag number, then the length.
        if *at + 3 > b.len() { return Err("invalid_value"); }
        *at += 1;
        if b[*at] >= 128 { tag |= ((b[*at] & 127) as i128) << 7; *at += 1; }
        if b[*at] >= 128 { return Err("invalid_tag"); }
        tag |= b[*at] as i128;
    }
    *at += 1;
    let mut items = vec![];
    let done = |v: Term| Ok(Term::tuple(vec![Term::Int(tag), v]));
    let Some(&short) = b.get(*at) else { return Err("invalid_length") };
    let mut len = short as usize;
    if short == 0x80 {
        *at += 1;
        if *at + 1 >= b.len() || !constructed { return Err("invalid_length"); }
        while b[*at..*at + 2] != [0, 0] {
            items.push(ber_decode(b, at)?);
            if *at + 1 >= b.len() { return Err("invalid_length"); }
        }
        *at += 2;
        return done(Term::list(items));
    }
    if short > 0x80 {
        let n = (short & 127) as usize;
        if n > b.len() - (*at + 1) { return Err("invalid_length"); }
        len = 0;
        for _ in 0..n {
            *at += 1;
            if len >= 1 << 24 { return Err("invalid_length"); }
            len = len << 8 | b[*at] as usize;
        }
    }
    if len > b.len() - (*at + 1) { return Err("invalid_value"); }
    *at += 1;
    let (from, end) = (*at, *at + len);
    if constructed {
        while *at < end { items.push(ber_decode(b, at)?); }
        return done(Term::list(items));
    }
    *at = end;
    done(Term::Bin(BinVal::from_bytes(b[from..end].to_vec())))
}

fn ber_encode(t: &Term, out: &mut Vec<u8>) -> Option<()> {
    let Term::Tuple(v) = t else { return None };
    let [Term::Int(tag), value] = &v[..] else { return None };
    let mut body = vec![];
    let constructed = match value {
        Term::Nil | Term::Cons(_) => { for item in value.to_vec()? { ber_encode(&item, &mut body)?; } 0x20 }
        Term::Bin(b) if b.bit_len % 8 == 0 => { body = b.to_bytes_aligned().to_vec(); 0 }
        _ => return None,
    };
    let (first, number) = (((tag >> 16) as u8 & 3) << 6 | constructed, (tag & 0xffff) as usize);
    // Base 128, the most significant digit first.
    let digits = |n: usize, bits: usize| (0..8).rev().map(move |i| n >> (i * bits) & ((1 << bits) - 1)).skip_while(|d| *d == 0).map(|d| d as u8).collect::<Vec<u8>>();
    if number < 31 { out.push(first | number as u8); } else {
        out.push(first | 31);
        let d = digits(number, 7);
        out.extend(d.iter().enumerate().map(|(i, b)| if i + 1 < d.len() { b | 0x80 } else { *b }));
    }
    if body.len() < 128 { out.push(body.len() as u8); } else {
        let d = digits(body.len(), 8);
        out.push(0x80 | d.len() as u8);
        out.extend(d);
    }
    out.extend(body);
    Some(())
}

fn bif_erts_debug(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("flat_size" | "size_shared", 1) => Ok(Term::Int(term_words(&args[0]) as i128)),
        ("same", 2) => Ok(b_atom(vm, term_cmp(&args[0], &args[1], true) == std::cmp::Ordering::Equal)),
        ("map_info", 1) => match &args[0] {
            Term::Map(_) => Err(vm.make_error("badarg")),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("copy_shared", 2) => match is_true(&vm.atoms, &args[1]) {
            Some(_) => Ok(args[0].clone()),
            None => Err(vm.make_error("badarg")),
        },
        // Only lc_graph/0 asks: there is no lock checker.
        ("set_internal_state", 2) => Ok(b_atom(vm, false)),
        ("get_internal_state", 1) => Ok(Term::Atom(vm.intern("notsup"))),
        ("disassemble", 1) => Ok(b_atom(vm, false)),
        ("lcnt_clear", 0) | ("lcnt_collect", 0) => Ok(Term::Atom(vm.intern("error"))),
        ("interpreter_size", 0) => Ok(Term::Int(65536)),
        ("instructions", 0) => Ok(Term::list(vec![Term::Atom(vm.intern("move")), Term::Atom(vm.intern("return"))])),
        ("breakpoint", 2) | ("dirty", 3) | ("dirty_cpu", 2) | ("dirty_io", 2)
        | ("dist_ext_to_term", 2) | ("lcnt_control", 1 | 2) | ("unaligned_bitstring", 2) =>
            Err(vm.make_error("badarg")),
        _ => return None,
    })
}

// OTP 29.2.1 exported BIFs and NIF entry points in the bundled applications.
// Ordinary Erlang functions always go through the BEAM loader.
/// The C functions of prim_file.erl and prim_buffer.erl (prim_file_nif.c, prim_buffer_nif.c).
pub mod file_nif {
    use crate::*;
    use std::collections::VecDeque;
    use std::ffi::{c_char, c_int, CString, OsStr};
    use std::fs::{self, OpenOptions, Permissions};
    use std::io::{Error, Read, Seek, SeekFrom, Write};
    use std::os::fd::{AsRawFd, BorrowedFd};
    use std::os::unix::ffi::{OsStrExt, OsStringExt};
    use std::os::unix::fs::{chown, symlink, FileExt, FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt};

    /// Functions whose bodies are erlang:nif_error/1.
    pub const STUBS: &[(&str, usize)] = &[
        ("open_nif", 2), ("close_nif", 1), ("read_nif", 2), ("write_nif", 2), ("pread_nif", 3), ("pwrite_nif", 3),
        ("seek_nif", 3), ("sync_nif", 2), ("truncate_nif", 1), ("allocate_nif", 3), ("advise_nif", 4),
        ("read_handle_info_nif", 1), ("make_hard_link_nif", 2), ("make_soft_link_nif", 2), ("rename_nif", 2),
        ("read_info_nif", 2), ("set_permissions_nif", 2), ("set_owner_nif", 3), ("set_time_nif", 4), ("read_link_nif", 1),
        ("list_dir_nif", 1), ("make_dir_nif", 1), ("del_file_nif", 1), ("del_dir_nif", 1), ("get_device_cwd_nif", 1),
        ("set_cwd_nif", 1), ("get_cwd_nif", 0), ("ipread_s32bu_p32bu_nif", 3), ("read_file_nif", 1), ("get_handle_nif", 1),
        ("delayed_close_nif", 1), ("altname_nif", 1), ("file_desc_to_ref_nif", 1), ("internal_name2native", 1),
        ("internal_native2name", 1), ("internal_normalize_utf8", 1), ("is_translatable", 1),
    ];
    pub const BUFFER_STUBS: &[(&str, usize)] = &[
        ("new", 0), ("size", 1), ("peek_head", 1), ("copying_read", 2), ("write", 2), ("skip", 2), ("find_byte_index", 2),
        ("try_lock", 1), ("unlock", 1),
    ];

    extern "C" {
        fn access(path: *const c_char, mode: c_int) -> c_int;
        fn utime(path: *const c_char, times: *const [i64; 2]) -> c_int;
        fn fallocate(fd: c_int, mode: c_int, offset: i64, len: i64) -> c_int;
        fn posix_fadvise(fd: c_int, offset: i64, len: i64, advice: c_int) -> c_int;
    }
    const ENOMEM: i32 = 12;
    const EINVAL: i32 = 22;
    const EISDIR: i32 = 21;
    const ENOTEMPTY: i32 = 39;
    const ENOTSUP: i32 = 95;
    const O_CREAT: i32 = 0o100;
    const O_EXCL: i32 = 0o200;
    const O_TRUNC: i32 = 0o1000;
    const O_APPEND: i32 = 0o2000;
    const O_SYNC: i32 = 0o4010000;
    const O_DIRECTORY: i32 = 0o200000;

    /// Open files and read buffers by reference, each with the process that dies with it.
    #[derive(Default)]
    pub struct Files {
        open: HashMap<u64, (File, u64)>,
        buffers: HashMap<u64, Buffer>,
    }
    /// A queue of bytes that keeps the binaries it is given.
    #[derive(Default)]
    pub struct Buffer { owner: u64, locked: bool, pub size: usize, pub parts: VecDeque<BinVal> }

    impl Files {
        pub fn owner_exited(&mut self, pid: u64) {
            self.open.retain(|_, f| f.1 != pid);
            self.buffers.retain(|_, b| b.owner != pid);
        }
    }

    /// Why a call fails: badarg, or {error, Posix}.
    enum Fail { Badarg, Posix(i32) }
    impl From<Error> for Fail {
        fn from(e: Error) -> Self { Fail::Posix(e.raw_os_error().unwrap_or(EINVAL)) }
    }
    type Res<T> = Result<T, Fail>;
    use Fail::{Badarg, Posix};

    fn binary(b: Vec<u8>) -> Term { Term::Bin(BinVal::from_bytes(b)) }
    fn new_ref(vm: &mut Vm) -> u64 { vm.next_ref += 1; vm.next_ref - 1 }

    /// A NUL-terminated name from internal_name2native/1.
    fn path(t: &Term) -> Res<Vec<u8>> {
        let Term::Bin(b) = t else { return Err(Posix(EINVAL)) };
        let mut b = b.to_bytes_aligned();
        if b.pop() != Some(0) || b.contains(&0) { return Err(Posix(EINVAL)); }
        Ok(b)
    }
    fn number(t: &Term) -> Res<i64> {
        match t {
            Term::Int(n) => i64::try_from(*n).map_err(|_| Posix(EINVAL)),
            _ if t.is_number() => Err(Posix(EINVAL)),
            _ => Err(Badarg),
        }
    }
    fn natural(t: &Term) -> Res<u64> { number(t)?.try_into().map_err(|_| Posix(EINVAL)) }
    fn exact<T: TryFrom<i128>>(t: &Term) -> Res<T> {
        match t { Term::Int(n) => T::try_from(*n).map_err(|_| Badarg), _ => Err(Badarg) }
    }
    fn iovec(t: &Term) -> Res<Vec<u8>> {
        let mut out = vec![];
        for part in t.to_vec().ok_or(Badarg)? {
            match part { Term::Bin(b) if b.bit_len % 8 == 0 => out.extend(b.to_bytes_aligned()), _ => return Err(Badarg) }
        }
        Ok(out)
    }

    /// Fill a buffer from `read` until it is full or the file ends.
    fn read_block(size: u64, mut read: impl FnMut(&mut [u8], u64) -> std::io::Result<usize>) -> Res<Vec<u8>> {
        let size = usize::try_from(size).map_err(|_| Posix(ENOMEM))?;
        let mut buf = vec![];
        while buf.len() < size {
            // Grow step by step: callers may ask for far more than the file has.
            let at = buf.len();
            let step = (size - at).min(at.max(1 << 16));
            buf.try_reserve(step).map_err(|_| Posix(ENOMEM))?;
            buf.resize(at + step, 0);
            let n = loop {
                match read(&mut buf[at..], at as u64) {
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
                    r => break r?,
                }
            };
            buf.truncate(at + n);
            if n == 0 { break; }
        }
        buf.shrink_to_fit();
        Ok(buf)
    }

    fn open(path: &[u8], modes: &[&str]) -> Res<File> {
        let has = |m| modes.contains(&m);
        let write = has("write") || has("append") || has("exclusive");
        let read = has("read") || !write;
        let mut flags = if write { O_CREAT } else { 0 };
        if write && !read && !has("append") { flags |= O_TRUNC; }
        for (mode, flag) in [("append", O_APPEND), ("exclusive", O_EXCL), ("sync", O_SYNC), ("directory", O_DIRECTORY)] {
            if has(mode) { flags |= flag; }
        }
        let permissions = if has("directory") { 0o777 } else { 0o666 };
        let file = OpenOptions::new().read(read).write(write).custom_flags(flags).mode(permissions).open(OsStr::from_bytes(path))?;
        if !has("skip_type_check") && !has("directory") && file.metadata().is_ok_and(|m| m.is_dir()) { return Err(Posix(EISDIR)); }
        Ok(file)
    }

    fn file_info(vm: &mut Vm, m: &fs::Metadata, access: &str) -> Term {
        let t = m.file_type();
        let kind = if t.is_char_device() || t.is_block_device() { "device" } else if t.is_dir() { "directory" }
            else if t.is_file() { "regular" } else if t.is_symlink() { "symlink" } else { "other" };
        // Dates that calendar functions can represent.
        let time = |t: i64| t.clamp(-62_167_219_200, 253_402_300_799).into();
        let mut v = vec![Term::Atom(vm.intern("file_info")), Term::Int(m.size().into()), Term::Atom(vm.intern(kind)), Term::Atom(vm.intern(access))];
        v.extend([time(m.atime()), time(m.mtime()), time(m.ctime()), m.mode().into(), m.nlink() as u32 as i128, m.dev() as u32 as i128,
            m.rdev() as u32 as i128, m.ino() as u32 as i128, m.uid().into(), m.gid().into()].map(Term::Int));
        Term::tuple(v)
    }
    fn access_name(read: bool, write: bool) -> &'static str {
        match (read, write) { (true, true) => "read_write", (true, _) => "read", (_, true) => "write", _ => "none" }
    }

    pub fn call(vm: &mut Vm, pid: u64, index: usize, args: &[Term]) -> Result<Term, Exc> {
        match run(vm, pid, STUBS[index].0, args) {
            Ok(t) => Ok(t),
            Err(Badarg) => Err(vm.make_error("badarg")),
            Err(Posix(e)) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(inet_drv::posix(e)))])),
        }
    }

    fn run(vm: &mut Vm, pid: u64, name: &str, args: &[Term]) -> Res<Term> {
        let atom = |vm: &mut Vm, a: &str| Term::Atom(vm.intern(a));
        let ok = |vm: &mut Vm, t: Term| Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), t]));
        let on_file = matches!(name, "read_nif" | "write_nif" | "pread_nif" | "pwrite_nif" | "seek_nif" | "sync_nif" | "truncate_nif"
            | "allocate_nif" | "advise_nif" | "read_handle_info_nif" | "ipread_s32bu_p32bu_nif" | "get_handle_nif");
        if on_file {
            let Term::Ref(id) = args[0] else { return Err(Badarg) };
            // A second handle of the file entry, so that the VM is free during the operation.
            let raw = vm.files.open.get(&id).ok_or(Posix(EINVAL))?.0.as_raw_fd();
            // SAFETY: only this thread closes files, and not before the operation ends.
            let fd = unsafe { BorrowedFd::borrow_raw(raw) };
            let file = std::mem::ManuallyDrop::new(unsafe { <File as std::os::fd::FromRawFd>::from_raw_fd(fd.as_raw_fd()) });
            let mut file: &File = &file;
            let block = |vm: &mut Vm, b: Vec<u8>| if b.is_empty() { Ok(atom(vm, "eof")) } else { ok(vm, binary(b)) };
            return match name {
                "read_nif" => {
                    let size = natural(&args[1])?;
                    let b = read_block(size, |b, _| file.read(b))?;
                    block(vm, b)
                }
                "pread_nif" => {
                    let (offset, size) = (number(&args[1]), number(&args[2]));
                    if matches!(offset, Err(Badarg)) || matches!(size, Err(Badarg)) { return Err(Badarg); }
                    let (offset, size) = (natural(&args[1])?, natural(&args[2])?);
                    let b = read_block(size, |b, at| file.read_at(b, offset + at))?;
                    block(vm, b)
                }
                "ipread_s32bu_p32bu_nif" => {
                    let (offset, max) = (natural(&args[1])?, number(&args[2])?);
                    if max >= 1 << 31 { return Err(Posix(EINVAL)); }
                    let head = read_block(8, |b, at| file.read_at(b, offset + at))?;
                    let Ok(head) = <[u8; 8]>::try_from(head) else { return Ok(atom(vm, "eof")) };
                    let head = u64::from_be_bytes(head);
                    let (size, offset) = (head >> 32, head & 0xffff_ffff);
                    if size as i64 > max { return Ok(atom(vm, "eof")); }
                    let data = read_block(size, |b, at| file.read_at(b, offset + at))?;
                    let data = if data.is_empty() { atom(vm, "eof") } else { binary(data) };
                    ok(vm, Term::tuple(vec![Term::Int(size.into()), Term::Int(offset.into()), data]))
                }
                "write_nif" => { file.write_all(&iovec(&args[1])?)?; Ok(atom(vm, "ok")) }
                "pwrite_nif" => {
                    let data = iovec(&args[2])?;
                    file.write_all_at(&data, natural(&args[1])?)?;
                    Ok(atom(vm, "ok"))
                }
                "seek_nif" => {
                    let offset = exact::<i64>(&args[2])?;
                    let Term::Atom(from) = args[1] else { return Err(Badarg) };
                    let to = match vm.atoms.get(from) {
                        "bof" => SeekFrom::Start(offset.try_into().map_err(|_| Posix(EINVAL))?),
                        "cur" => SeekFrom::Current(offset),
                        "eof" => SeekFrom::End(offset),
                        _ => return Err(Badarg),
                    };
                    let at = file.seek(to)?;
                    ok(vm, Term::Int(at.into()))
                }
                "sync_nif" => {
                    if exact::<i32>(&args[1])? != 0 { file.sync_data()?; } else { file.sync_all()?; }
                    Ok(atom(vm, "ok"))
                }
                "truncate_nif" => { let at = file.stream_position()?; file.set_len(at)?; Ok(atom(vm, "ok")) }
                "allocate_nif" | "advise_nif" => {
                    let (offset, len) = (number(&args[1]), number(&args[2]));
                    if matches!(offset, Err(Badarg)) || matches!(len, Err(Badarg)) { return Err(Badarg); }
                    let (offset, len) = (natural(&args[1])? as i64, natural(&args[2])? as i64);
                    if name == "allocate_nif" {
                        if unsafe { fallocate(raw, 0, offset, len) } < 0 { return Err(Error::last_os_error().into()); }
                    } else {
                        let kinds = ["normal", "random", "sequential", "will_need", "dont_need", "no_reuse"];
                        let kind = match args[3] { Term::Atom(a) => kinds.iter().position(|k| *k == vm.atoms.get(a)), _ => None };
                        unsafe { posix_fadvise(raw, offset, len, kind.ok_or(Posix(EINVAL))? as c_int); }
                    }
                    Ok(atom(vm, "ok"))
                }
                "read_handle_info_nif" => {
                    let m = file.metadata()?;
                    let own = fs::metadata("/proc/self")?;
                    let shift = if m.uid() == own.uid() { 6 } else if m.gid() == own.gid() { 3 } else { 0 };
                    let mode = m.mode() >> shift;
                    Ok(file_info(vm, &m, access_name(mode & 4 != 0, mode & 2 != 0)))
                }
                _ => Ok(binary(raw.to_ne_bytes().to_vec())),
            };
        }
        let done = |vm: &mut Vm, r: std::io::Result<()>| r.map(|()| Term::Atom(vm.intern("ok"))).map_err(Fail::from);
        match name {
            "open_nif" => {
                let modes = args[1].to_vec().ok_or(Badarg)?;
                let modes: Vec<&str> = modes.iter().filter_map(|m| match m { Term::Atom(a) => Some(vm.atoms.get(*a)), _ => None }).collect();
                let file = open(&path(&args[0])?, &modes)?;
                let id = new_ref(vm);
                vm.files.open.insert(id, (file, pid));
                ok(vm, Term::Ref(id))
            }
            "file_desc_to_ref_nif" => {
                let fd: i32 = exact(&args[0])?;
                if fd < 0 || fs::symlink_metadata(format!("/proc/self/fd/{fd}")).is_err() { return Err(Posix(9)); }
                let file = unsafe { <File as std::os::fd::FromRawFd>::from_raw_fd(fd) };
                let id = new_ref(vm);
                vm.files.open.insert(id, (file, pid));
                ok(vm, Term::Ref(id))
            }
            "close_nif" | "delayed_close_nif" => {
                let Term::Ref(id) = args[0] else { return Err(Badarg) };
                vm.files.open.remove(&id).ok_or(Posix(EINVAL))?;
                Ok(atom(vm, "ok"))
            }
            "read_file_nif" => {
                let mut file = open(&path(&args[0])?, &["read"])?;
                let mut data = vec![];
                file.read_to_end(&mut data)?;
                ok(vm, binary(data))
            }
            "read_info_nif" => {
                let follow = exact::<i32>(&args[1])? != 0;
                let p = path(&args[0])?;
                let m = if follow { fs::metadata(OsStr::from_bytes(&p)) } else { fs::symlink_metadata(OsStr::from_bytes(&p)) }?;
                let p = CString::new(p).map_err(|_| Posix(EINVAL))?;
                let can = |mode| unsafe { access(p.as_ptr(), mode) } == 0;
                Ok(file_info(vm, &m, access_name(can(4), can(2))))
            }
            "set_permissions_nif" => {
                let mode = exact::<u32>(&args[1])? & 0o6777;
                let p = path(&args[0])?;
                let set = |mode| fs::set_permissions(OsStr::from_bytes(&p), Permissions::from_mode(mode));
                let r = set(mode).or_else(|_| set(mode & 0o777));
                done(vm, r)
            }
            "set_owner_nif" => {
                let (uid, gid): (i32, i32) = (exact(&args[1])?, exact(&args[2])?);
                let r = chown(OsStr::from_bytes(&path(&args[0])?), Some(uid as u32), Some(gid as u32));
                done(vm, r)
            }
            "set_time_nif" => {
                let (accessed, modified, _): (i64, i64, i64) = (exact(&args[1])?, exact(&args[2])?, exact(&args[3])?);
                let p = CString::new(path(&args[0])?).map_err(|_| Posix(EINVAL))?;
                if unsafe { utime(p.as_ptr(), &[accessed, modified]) } < 0 { return Err(Error::last_os_error().into()); }
                Ok(atom(vm, "ok"))
            }
            "read_link_nif" => { let to = fs::read_link(OsStr::from_bytes(&path(&args[0])?))?; ok(vm, binary(to.into_os_string().into_vec())) }
            "list_dir_nif" => {
                let names = fs::read_dir(OsStr::from_bytes(&path(&args[0])?))?;
                let mut names: Vec<Term> = names.flatten().map(|e| binary(e.file_name().into_vec())).collect();
                names.reverse();
                ok(vm, Term::list(names))
            }
            "make_dir_nif" => { let r = fs::create_dir(OsStr::from_bytes(&path(&args[0])?)); done(vm, r) }
            "set_cwd_nif" => { let r = std::env::set_current_dir(OsStr::from_bytes(&path(&args[0])?)); done(vm, r) }
            "get_cwd_nif" => { let cwd = std::env::current_dir()?; ok(vm, binary(cwd.into_os_string().into_vec())) }
            "del_file_nif" => {
                match done(vm, fs::remove_file(OsStr::from_bytes(&path(&args[0])?))) { Err(Posix(EISDIR)) => Err(Posix(1)), r => r }
            }
            "del_dir_nif" => {
                let p = path(&args[0])?;
                match done(vm, fs::remove_dir(OsStr::from_bytes(&p))) {
                    Err(Posix(ENOTEMPTY | 17)) => {
                        let id = |p: &OsStr| fs::metadata(p).map(|m| (m.dev(), m.ino())).ok();
                        let dir = id(OsStr::from_bytes(&p));
                        Err(Posix(if dir.is_some() && dir == id(OsStr::new(".")) { EINVAL } else { 17 }))
                    }
                    r => r,
                }
            }
            "make_hard_link_nif" | "make_soft_link_nif" | "rename_nif" => {
                let (from, to) = (path(&args[0])?, path(&args[1])?);
                let (a, b) = (OsStr::from_bytes(&from), OsStr::from_bytes(&to));
                match name {
                    "make_hard_link_nif" => done(vm, fs::hard_link(a, b)),
                    "make_soft_link_nif" => done(vm, symlink(a, b)),
                    _ => match done(vm, fs::rename(a, b)) {
                        Err(Posix(ENOTEMPTY)) => Err(Posix(17)),
                        Err(_) if from == b"/" => Err(Posix(EINVAL)),
                        r => r,
                    },
                }
            }
            "get_device_cwd_nif" => { exact::<i32>(&args[0])?; Err(Posix(ENOTSUP)) }
            "altname_nif" => { path(&args[0])?; Err(Posix(ENOTSUP)) }
            "internal_name2native" => {
                let mut out = vec![];
                match &args[0] {
                    Term::Bin(b) if b.bit_len % 8 == 0 => out = b.to_bytes_aligned(),
                    t @ (Term::Nil | Term::Cons(_)) => name_bytes(t, &mut out)?,
                    _ => return Err(Badarg),
                }
                if out.contains(&0) { return Err(Badarg); }
                out.push(0);
                Ok(binary(out))
            }
            _ => { // internal_native2name, internal_normalize_utf8 and is_translatable
                let Term::Bin(b) = &args[0] else { return Err(Badarg) };
                if b.bit_len % 8 != 0 { return Err(Badarg); }
                match String::from_utf8(b.to_bytes_aligned()) {
                    r if name == "is_translatable" => Ok(Term::Atom(if r.is_ok() { atom::TRUE } else { atom::FALSE })),
                    Ok(s) => Ok(Term::string(&s)),
                    Err(_) if name == "internal_native2name" => Ok(Term::tuple(vec![atom(vm, "error"), atom(vm, "warning")])),
                    Err(_) => Err(Badarg),
                }
            }
        }
    }

    /// Encode a deep list of characters.
    fn name_bytes(t: &Term, out: &mut Vec<u8>) -> Res<()> {
        for part in t.to_vec().ok_or(Badarg)? {
            match part {
                Term::Int(c) => {
                    let c = u32::try_from(c).ok().and_then(char::from_u32).ok_or(Badarg)?;
                    out.extend(c.encode_utf8(&mut [0; 4]).as_bytes());
                }
                Term::Nil | Term::Cons(_) => name_bytes(&part, out)?,
                _ => return Err(Badarg),
            }
        }
        Ok(())
    }

    pub fn buffer(vm: &mut Vm, pid: u64, index: usize, args: &[Term]) -> Result<Term, Exc> {
        buffer_op(vm, pid, BUFFER_STUBS[index].0, args).ok_or_else(|| vm.make_error("badarg"))
    }

    fn buffer_op(vm: &mut Vm, pid: u64, name: &str, args: &[Term]) -> Option<Term> {
        if name == "new" {
            let id = new_ref(vm);
            vm.files.buffers.insert(id, Buffer { owner: pid, ..Default::default() });
            return Some(Term::Ref(id));
        }
        let Term::Ref(id) = args[0] else { return None };
        let b = vm.files.buffers.get_mut(&id)?;
        let count = |b: &Buffer| match args[1] { Term::Int(n) => usize::try_from(n).ok().filter(|n| *n <= b.size), _ => None };
        Some(match name {
            "size" => Term::Int(b.size as i128),
            "peek_head" => Term::Bin(b.parts.front()?.clone()),
            "copying_read" => { let n = count(b)?; binary(b.take(n)) }
            "skip" => { let n = count(b)?; b.skip(n, |_| {}); Term::Atom(vm.intern("ok")) }
            "write" => { b.write(&args[1])?; Term::Atom(vm.intern("ok")) }
            "find_byte_index" => {
                let Term::Int(needle @ 0..=255) = args[1] else { return None };
                let mut before = 0;
                let found = b.parts.iter().find_map(|p| {
                    let i = p.as_slice().iter().position(|c| *c == needle as u8);
                    if i.is_none() { before += p.bit_len / 8; }
                    i
                });
                match found {
                    Some(i) => Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int((before + i) as i128)]),
                    None => Term::Atom(vm.intern("not_found")),
                }
            }
            "try_lock" => { let busy = std::mem::replace(&mut b.locked, true); Term::Atom(vm.intern(if busy { "busy" } else { "acquired" })) }
            _ => { if !std::mem::take(&mut b.locked) { return None; } Term::Atom(vm.intern("ok")) }
        })
    }

    impl Buffer {
        /// Add a list of binaries.
        pub fn write(&mut self, iovec: &Term) -> Option<()> {
            let parts = iovec.to_vec()?;
            if !parts.iter().all(|p| matches!(p, Term::Bin(b) if b.bit_len % 8 == 0)) { return None; }
            for part in parts {
                let Term::Bin(part) = part else { continue };
                if part.bit_len == 0 { continue; }
                self.size += part.bit_len / 8;
                self.parts.push_back(if part.is_byte_aligned() { part } else { BinVal::from_bytes(part.to_bytes_aligned()) });
            }
            Some(())
        }
        /// Drop n bytes from the front, showing each piece first.
        pub fn skip(&mut self, mut n: usize, mut see: impl FnMut(&[u8])) {
            self.size -= n;
            while n > 0 {
                let head = &mut self.parts[0];
                let k = n.min(head.bit_len / 8);
                see(&head.as_slice()[..k]);
                head.bit_offset += k * 8;
                head.bit_len -= k * 8;
                if head.bit_len == 0 { self.parts.pop_front(); }
                n -= k;
            }
        }
        fn take(&mut self, n: usize) -> Vec<u8> {
            let mut out = Vec::with_capacity(n);
            self.skip(n, |b| out.extend(b));
            out
        }
    }
}

/// The C functions of zlib.erl (zlib_nif.c) and zlib itself. Compression makes the same
/// decisions as zlib 1.3, so its output is identical byte for byte.
pub mod zlib_nif {
    use super::file_nif::Buffer;
    use super::{adler32, crc32};
    use crate::*;
    use std::sync::OnceLock;

    /// Functions whose bodies are erlang:nif_error/1.
    pub const STUBS: &[(&str, usize)] = &[
        ("close_nif", 1), ("open_nif", 0), ("set_controller_nif", 2), ("deflateInit_nif", 6), ("deflateSetDictionary_nif", 2),
        ("deflateReset_nif", 1), ("deflateEnd_nif", 1), ("deflateParams_nif", 3), ("deflate_nif", 4), ("inflateInit_nif", 3),
        ("inflateSetDictionary_nif", 2), ("inflateGetDictionary_nif", 1), ("inflateReset_nif", 1), ("inflateEnd_nif", 1),
        ("inflate_nif", 4), ("getStash_nif", 1), ("clearStash_nif", 1), ("setStash_nif", 2), ("enqueue_nif", 2),
    ];

    #[derive(Clone, Copy, PartialEq)]
    enum Code { Ok, StreamEnd, NeedDict, StreamError, DataError, BufError }

    enum Codec { None, Deflate(Box<Deflate>), Inflate(Box<Inflate>) }
    impl Codec {
        fn run(&mut self, io: &mut Io, flush: i32) -> Code {
            match self { Codec::Deflate(d) => d.run(io, flush), Codec::Inflate(i) => i.run(io), Codec::None => Code::StreamError }
        }
    }
    pub struct Stream { owner: u64, codec: Codec, input: Buffer, stash: Option<Term>, eos_behavior: i32, eos_seen: bool }

    // ---- NIFs ---------------------------------------------------------------

    pub fn call(vm: &mut Vm, pid: u64, index: usize, args: &[Term]) -> Result<Term, Exc> {
        if index == 1 {
            let id = vm.next_ref;
            vm.next_ref += 1;
            vm.zlib.insert(id, Stream { owner: pid, codec: Codec::None, input: Buffer::default(), stash: None, eos_behavior: 2, eos_seen: false });
            return Ok(Term::Ref(id));
        }
        let Term::Ref(id) = args[0] else { return Err(vm.make_error("badarg")) };
        let Some(mut z) = vm.zlib.remove(&id) else {
            let init = matches!(STUBS[index].0, "deflateInit_nif" | "inflateInit_nif");
            return Err(vm.make_error(if init { "already_initialized" } else { "not_initialized" }));
        };
        let result = if z.owner != pid { Err("not_on_controlling_process") } else { run(vm, &mut z, STUBS[index].0, args) };
        if index != 0 || result.is_err() { vm.zlib.insert(id, z); }
        result.map_err(|e| vm.make_error(e))
    }

    fn reply(vm: &mut Vm, code: Code) -> Result<Term, &'static str> {
        Ok(Term::Atom(vm.intern(match code {
            Code::StreamError => return Err("stream_error"),
            Code::DataError => return Err("data_error"),
            Code::Ok => "ok", Code::StreamEnd => "stream_end", Code::BufError => "buf_error", Code::NeedDict => "unknown_error",
        })))
    }

    fn run(vm: &mut Vm, z: &mut Stream, name: &str, args: &[Term]) -> Result<Term, &'static str> {
        let mut int = [0i32; 6];
        if !matches!(name, "setStash_nif" | "set_controller_nif" | "enqueue_nif") && !name.ends_with("SetDictionary_nif") {
            for (n, a) in int.iter_mut().zip(args).skip(1) {
                let Term::Int(a) = a else { return Err("badarg") };
                *n = i32::try_from(*a).map_err(|_| "badarg")?;
            }
        }
        let ok = Term::Atom(vm.intern("ok"));
        match (name, &mut z.codec) {
            ("close_nif", _) => Ok(ok),
            ("set_controller_nif", _) => { let Term::Pid(p) = args[1] else { return Err("badarg") }; z.owner = p; Ok(ok) }
            ("getStash_nif", _) => Ok(match &z.stash { Some(t) => Term::tuple(vec![ok, t.clone()]), None => Term::Atom(vm.intern("empty")) }),
            ("clearStash_nif", _) => z.stash.take().map(|_| ok).ok_or("error"),
            ("setStash_nif", _) => { if z.stash.is_some() { return Err("error"); } z.stash = Some(args[1].clone()); Ok(ok) }
            ("deflateInit_nif" | "inflateInit_nif", Codec::Deflate(_) | Codec::Inflate(_)) => Err("already_initialized"),
            ("deflateInit_nif", _) => {
                z.codec = Codec::Deflate(Box::new(Deflate::new(int[1], int[2], int[3], int[4], int[5]).ok_or("stream_error")?));
                z.eos_seen = false;
                Ok(ok)
            }
            ("inflateInit_nif", _) => {
                z.codec = Codec::Inflate(Box::new(Inflate::new(int[1]).ok_or("stream_error")?));
                (z.eos_behavior, z.eos_seen) = (int[2], false);
                Ok(ok)
            }
            ("enqueue_nif", Codec::Deflate(_) | Codec::Inflate(_)) => z.input.write(&args[1]).map(|()| ok).ok_or("badarg"),
            ("deflateSetDictionary_nif", Codec::Deflate(d)) => {
                let mut dictionary = vec![];
                kylix_bif::collect_iolist(&args[1], &mut dictionary).map_err(|_| "badarg")?;
                if !d.set_dictionary(&dictionary) { return Err("stream_error"); }
                Ok(Term::Int(if d.wrap == 0 { adler32(0, &dictionary) } else { d.check }.into()))
            }
            ("deflateReset_nif", Codec::Deflate(d)) => { d.reset(); z.eos_seen = false; z.reset_input(); Ok(ok) }
            ("deflateEnd_nif", Codec::Deflate(d)) => {
                let failed = d.status == Status::Busy || z.input.size > 0;
                z.reset_input();
                z.codec = Codec::None;
                if failed { Err("data_error") } else { Ok(ok) }
            }
            ("deflateParams_nif", Codec::Deflate(d)) => {
                let mut io = Io { input: &[], pos: 0, out: vec![], room: 1 };
                let code = d.params(&mut io, int[1], int[2]);
                reply(vm, if io.room == 0 { Code::StreamError } else { code })
            }
            ("inflateSetDictionary_nif", Codec::Inflate(i)) => {
                let mut dictionary = vec![];
                kylix_bif::collect_iolist(&args[1], &mut dictionary).map_err(|_| "badarg")?;
                reply(vm, i.set_dictionary(&dictionary))
            }
            ("inflateGetDictionary_nif", Codec::Inflate(i)) => Ok(Term::Bin(BinVal::from_bytes(i.history().to_vec()))),
            ("inflateReset_nif", Codec::Inflate(i)) => { i.reset(); z.eos_seen = false; z.reset_input(); Ok(ok) }
            ("inflateEnd_nif", Codec::Inflate(_)) => {
                let failed = !z.eos_seen || z.input.size > 0;
                z.reset_input();
                z.codec = Codec::None;
                if failed { Err("data_error") } else { Ok(ok) }
            }
            ("inflate_nif", Codec::Inflate(i)) => {
                if z.eos_seen && z.input.size > 0 {
                    match z.eos_behavior {
                        0 => return Err("data_error"),
                        1 => { i.reset(); z.eos_seen = false; }
                        _ => z.reset_input(),
                    }
                }
                z.step(vm, int[1], int[2], int[3])
            }
            ("deflate_nif", Codec::Deflate(_)) => z.step(vm, int[1], int[2], int[3]),
            _ => Err("not_initialized"),
        }
    }

    impl Stream {
        pub fn owned_by(&self, pid: u64) -> bool { self.owner == pid }
        fn reset_input(&mut self) { self.input = Buffer::default(); self.stash = None; }

        /// Work on at most `limit` bytes of queued input, for at most `room` bytes of output.
        fn step(&mut self, vm: &mut Vm, limit: i32, room: i32, flush: i32) -> Result<Term, &'static str> {
            let (limit, room) = (usize::try_from(limit).map_err(|_| "badarg")?, usize::try_from(room).map_err(|_| "badarg")?);
            let mut io = Io { input: &[], pos: 0, out: vec![], room };
            let (mut code, mut consumed) = (Code::Ok, 0);
            for part in &self.input.parts {
                if code != Code::Ok || consumed >= limit { break; }
                let part = part.as_slice();
                let mut io2 = Io { input: &part[..part.len().min(limit)], pos: 0, out: std::mem::take(&mut io.out), room: io.room };
                code = self.codec.run(&mut io2, 0);
                let (used, given) = (io2.pos, io2.input.len());
                (io.out, io.room) = (io2.out, io2.room);
                consumed += used;
                if used < given { break; }
            }
            self.input.skip(consumed, |_| {});
            // The end of the input: flush the state of zlib.
            if code == Code::Ok && self.input.size == 0 && io.room > 0 { code = self.codec.run(&mut io, flush); }
            let (left, produced) = (self.input.size, io.out.len());
            match code {
                Code::StreamError => return Err("stream_error"),
                Code::DataError => return Err("data_error"),
                Code::StreamEnd => self.eos_seen = true,
                _ => {}
            }
            if consumed == 0 && produced == 0 && left != 0 { return Err("data_error"); }
            let out = if produced > 0 { Term::list(vec![Term::Bin(BinVal::from_bytes(io.out))]) } else { Term::Nil };
            Ok(Term::tuple(match (code, &self.codec) {
                _ if left == 0 && produced < room => vec![Term::Atom(vm.intern("finished")), out],
                (Code::NeedDict, Codec::Inflate(i)) => vec![Term::Atom(vm.intern("need_dictionary")), Term::Int(i.dictionary.into()), out],
                _ => vec![Term::Atom(vm.intern("continue")), out],
            }))
        }
    }

    /// Compress with a zlib header, as compress2() does.
    pub fn compress(data: &[u8], level: i32) -> Vec<u8> {
        let mut io = Io { input: data, pos: 0, out: vec![], room: usize::MAX };
        if let Some(mut d) = Deflate::new(level, 8, 15, 8, 0) { d.run(&mut io, FINISH); }
        io.out
    }

    /// Decompress data with a zlib or gzip header. Also returns the number of bytes used.
    pub fn uncompress(data: &[u8]) -> Result<(Vec<u8>, usize), String> {
        let mut io = Io { input: data, pos: 0, out: vec![], room: usize::MAX };
        match Inflate::new(47).unwrap().run(&mut io) {
            Code::StreamEnd => Ok((io.out, io.pos)),
            _ => Err("invalid compressed data".into()),
        }
    }

    // ---- Tables -------------------------------------------------------------

    const LENGTH_BASE: [u16; 29] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
    const LENGTH_EXTRA: [u8; 29] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
    const DIST_BASE: [u16; 30] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
        4097, 6145, 8193, 12289, 16385, 24577];
    const DIST_EXTRA: [u8; 30] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];
    const CODE_EXTRA: [u8; 19] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 3, 7];
    const CODE_ORDER: [usize; 19] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];
    fn fixed_lengths() -> [u8; 288] {
        std::array::from_fn(|n| match n { 0..=143 => 8, 144..=255 => 9, 256..=279 => 7, _ => 8 })
    }

    /// Input and output of one call.
    struct Io<'a> { input: &'a [u8], pos: usize, out: Vec<u8>, room: usize }

    // ---- Compression (deflate.c, trees.c) -------------------------------------

    const FINISH: i32 = 4;
    const MIN_MATCH: usize = 3;
    const MAX_MATCH: usize = 258;
    const MIN_LOOKAHEAD: usize = MAX_MATCH + MIN_MATCH + 1;
    const HEAP_SIZE: usize = 2 * 286 + 1;
    const LITERALS: usize = 256;
    /// Per level: good match, lazy match, nice match, chain length.
    const CONFIG: [[usize; 4]; 10] = [[0; 4], [4, 4, 8, 4], [4, 5, 16, 8], [4, 6, 32, 32], [4, 4, 16, 16], [8, 16, 32, 32],
        [8, 16, 128, 128], [8, 32, 128, 256], [32, 128, 258, 1024], [32, 258, 258, 4096]];

    #[derive(Clone, Copy, PartialEq)]
    enum Status { Init, Gzip, Busy, Finish }
    #[derive(PartialEq)]
    enum Block { More, Done, FinishStarted, FinishDone }

    /// A node of a Huffman tree: frequency then code, parent then length.
    #[derive(Clone, Copy, Default)]
    struct Node { code: u16, len: u16 }

    struct Static { literals: [Node; 288], distances: [Node; 30], length_code: [u8; 256], dist_code: [u8; 512] }
    fn tables() -> &'static Static {
        static TABLES: OnceLock<Static> = OnceLock::new();
        TABLES.get_or_init(|| {
            let mut literals = fixed_lengths().map(|len| Node { code: 0, len: len.into() });
            gen_codes(&mut literals, 287);
            let mut distances = [Node { code: 0, len: 5 }; 30];
            for (n, d) in distances.iter_mut().enumerate() { d.code = reverse(n as u16, 5); }
            let find = |base: &[u16], n: usize| (base.iter().rposition(|b| *b as usize <= n).unwrap()) as u8;
            Static {
                literals, distances,
                length_code: std::array::from_fn(|n| find(&LENGTH_BASE, n + MIN_MATCH)),
                // Distances up to 256, and after that in steps of 128.
                dist_code: std::array::from_fn(|n| find(&DIST_BASE, if n < 256 { n + 1 } else { ((n - 256) << 7) + 1 })),
            }
        })
    }
    fn dist_code(dist: usize) -> usize { tables().dist_code[if dist < 256 { dist } else { 256 + (dist >> 7) }] as usize }
    fn reverse(code: u16, len: u32) -> u16 { code.reverse_bits() >> (16 - len) }

    /// Assign the codes of a tree from its lengths.
    fn gen_codes(tree: &mut [Node], max_code: usize) {
        let mut count = [0u16; 16];
        for n in &tree[..=max_code] { count[n.len as usize] += 1; }
        count[0] = 0;
        let mut next = [0u16; 16];
        for bits in 1..16 { next[bits] = (next[bits - 1].wrapping_add(count[bits - 1])) << 1; }
        for n in &mut tree[..=max_code] {
            if n.len == 0 { continue; }
            n.code = reverse(next[n.len as usize], n.len.into());
            next[n.len as usize] = next[n.len as usize].wrapping_add(1);
        }
    }

    pub struct Deflate {
        status: Status, wrap: u8, trailer: bool, check: u32, total_in: u32, level: usize, strategy: i32, last_flush: i32,
        pending: Vec<u8>, pending_out: usize, bits: u64, bit_count: u32,
        window: Vec<u8>, w_size: usize, prev: Vec<u16>, head: Vec<u16>, hash_shift: usize, hash: usize,
        block_start: isize, start: usize, lookahead: usize, insert: usize,
        match_len: usize, match_start: usize, match_available: bool, prev_length: usize, matches: usize,
        symbols: Vec<(u16, u8)>, max_symbols: usize,
        literals: [Node; HEAP_SIZE], distances: [Node; 61], codes: [Node; 39],
    }

    impl Deflate {
        fn new(level: i32, method: i32, bits: i32, mem: i32, strategy: i32) -> Option<Self> {
            let level = if level == -1 { 6 } else { level };
            let (wrap, bits) = match bits { -15..=-1 => (0, -bits), 16.. => (2, bits - 16), _ => (1, bits) };
            if !(1..=9).contains(&mem) || method != 8 || !(8..=15).contains(&bits) || !(0..=9).contains(&level)
                || !(0..=4).contains(&strategy) || bits == 8 && wrap != 1 { return None; }
            let w_size = 1 << bits.max(9);
            let mut d = Self {
                status: Status::Init, wrap, trailer: true, check: 1, total_in: 0, level: level as usize, strategy, last_flush: -2,
                pending: vec![], pending_out: 0, bits: 0, bit_count: 0,
                window: vec![0; 2 * w_size], w_size, prev: vec![0; w_size], head: vec![0; 1 << (mem + 7)],
                hash_shift: (mem as usize + 9) / 3, hash: 0, block_start: 0, start: 0, lookahead: 0, insert: 0,
                match_len: 2, match_start: 0, match_available: false, prev_length: 2, matches: 0,
                symbols: vec![], max_symbols: (1 << (mem + 6)) - 1,
                literals: [Node::default(); HEAP_SIZE], distances: [Node::default(); 61], codes: [Node::default(); 39],
            };
            d.reset();
            Some(d)
        }

        fn reset(&mut self) {
            (self.status, self.check) = if self.wrap == 2 { (Status::Gzip, 0) } else { (Status::Init, 1) };
            (self.trailer, self.total_in, self.last_flush) = (true, 0, -2);
            self.pending.clear();
            (self.pending_out, self.bits, self.bit_count) = (0, 0, 0);
            self.init_block();
            self.head.fill(0);
            (self.start, self.block_start, self.lookahead, self.insert, self.hash) = (0, 0, 0, 0, 0);
            (self.match_len, self.prev_length, self.match_available) = (2, 2, false);
        }

        fn params(&mut self, io: &mut Io, level: i32, strategy: i32) -> Code {
            let level = if level == -1 { 6 } else { level };
            if !(0..=9).contains(&level) || !(0..=4).contains(&strategy) { return Code::StreamError; }
            let (level, kind) = (level as usize, |l: usize| (l > 0) as u8 + (l > 3) as u8);
            if (strategy != self.strategy || kind(level) != kind(self.level)) && self.last_flush != -2 {
                if self.run(io, 5) == Code::StreamError { return Code::StreamError; }
                if io.pos < io.input.len() || self.start as isize - self.block_start + self.lookahead as isize != 0 { return Code::BufError; }
            }
            if self.level != level {
                if self.level == 0 && self.matches != 0 {
                    if self.matches == 1 { self.slide_hash(); } else { self.head.fill(0); }
                    self.matches = 0;
                }
                self.level = level;
            }
            self.strategy = strategy;
            Code::Ok
        }

        fn set_dictionary(&mut self, mut dictionary: &[u8]) -> bool {
            let wrap = self.wrap;
            if wrap == 2 || wrap == 1 && self.status != Status::Init || self.lookahead != 0 { return false; }
            if wrap == 1 { self.check = adler32(self.check, dictionary); }
            self.wrap = 0;
            if dictionary.len() >= self.w_size {
                if wrap == 0 {
                    self.head.fill(0);
                    (self.start, self.block_start, self.insert) = (0, 0, 0);
                }
                dictionary = &dictionary[dictionary.len() - self.w_size..];
            }
            let mut io = Io { input: dictionary, pos: 0, out: vec![], room: 0 };
            self.fill_window(&mut io);
            while self.lookahead >= MIN_MATCH {
                for at in self.start..self.start + self.lookahead - 2 { self.insert_string(at); }
                self.start += self.lookahead - 2;
                self.lookahead = 2;
                self.fill_window(&mut io);
            }
            self.start += self.lookahead;
            self.block_start = self.start as isize;
            (self.insert, self.lookahead) = (self.lookahead, 0);
            (self.match_len, self.prev_length, self.match_available) = (2, 2, false);
            self.wrap = wrap;
            true
        }

        fn run(&mut self, io: &mut Io, flush: i32) -> Code {
            let finish = flush == FINISH;
            if !(0..=5).contains(&flush) || self.status == Status::Finish && !finish { return Code::StreamError; }
            if io.room == 0 { return Code::BufError; }
            let old = std::mem::replace(&mut self.last_flush, flush);
            let rank = |f: i32| f * 2 - if f > 4 { 9 } else { 0 };
            let starved = io.pos == io.input.len();
            if self.pending.len() > self.pending_out {
                self.flush_pending(io);
                if io.room == 0 { self.last_flush = -1; return Code::Ok; }
            } else if starved && rank(flush) <= rank(old) && !finish { return Code::BufError; }
            if self.status == Status::Finish && !starved { return Code::BufError; }
            if self.status == Status::Init || self.status == Status::Gzip {
                let quick = self.strategy >= 2 || self.level < 2;
                if self.status == Status::Gzip {
                    self.check = 0;
                    self.pending.extend([31, 139, 8, 0, 0, 0, 0, 0, if self.level == 9 { 2 } else if quick { 4 } else { 0 }, 3]);
                } else if self.wrap != 0 {
                    let level = if quick { 0 } else if self.level < 6 { 1 } else if self.level == 6 { 2 } else { 3 };
                    let mut header = (8 + ((self.w_size.trailing_zeros() as u16 - 8) << 4)) << 8 | level << 6;
                    if self.start != 0 { header |= 0x20; }
                    header += 31 - header % 31;
                    self.pending.extend(header.to_be_bytes());
                    if self.start != 0 { self.pending.extend(self.check.to_be_bytes()); }
                    self.check = 1;
                }
                let header = self.status == Status::Gzip || self.wrap != 0;
                self.status = Status::Busy;
                if header {
                    self.flush_pending(io);
                    if !self.pending.is_empty() { self.last_flush = -1; return Code::Ok; }
                }
            }
            if io.pos < io.input.len() || self.lookahead != 0 || flush != 0 && self.status != Status::Finish {
                let block = match (self.level, self.strategy) {
                    (0, _) => self.stored(io, flush),
                    (_, 2) => self.huffman_only(io, flush),
                    (_, 3) => self.run_lengths(io, flush),
                    (1..=3, _) => self.fast(io, flush),
                    _ => self.slow(io, flush),
                };
                if matches!(block, Block::FinishStarted | Block::FinishDone) { self.status = Status::Finish; }
                if matches!(block, Block::More | Block::FinishStarted) {
                    if io.room == 0 { self.last_flush = -1; }
                    return Code::Ok;
                }
                if block == Block::Done {
                    if flush == 1 {
                        self.send(2, 3);
                        self.send_node(tables().literals[LITERALS]);
                    } else if flush != 5 {
                        self.stored_block(0, 0, false);
                        if flush == 3 {
                            self.head.fill(0);
                            if self.lookahead == 0 { (self.start, self.block_start, self.insert) = (0, 0, 0); }
                        }
                    }
                    self.flush_pending(io);
                    if io.room == 0 { self.last_flush = -1; return Code::Ok; }
                }
            }
            if !finish { return Code::Ok; }
            if self.wrap == 0 || !self.trailer { return Code::StreamEnd; }
            if self.wrap == 2 {
                self.pending.extend(self.check.to_le_bytes());
                self.pending.extend(self.total_in.to_le_bytes());
            } else {
                self.pending.extend(self.check.to_be_bytes());
            }
            self.flush_pending(io);
            self.trailer = false;
            if self.pending.is_empty() { Code::StreamEnd } else { Code::Ok }
        }

        // ---- Input and window

        fn read(&mut self, io: &mut Io, len: usize) -> std::ops::Range<usize> {
            let from = io.pos;
            io.pos += len.min(io.input.len() - from);
            let data = &io.input[from..io.pos];
            if self.wrap == 1 { self.check = adler32(self.check, data); } else if self.wrap == 2 { self.check = crc32(self.check, data); }
            self.total_in = self.total_in.wrapping_add(data.len() as u32);
            from..io.pos
        }

        fn update_hash(&mut self, c: u8) { self.hash = (self.hash << self.hash_shift ^ c as usize) & (self.head.len() - 1); }

        /// Add the string at `at` to the dictionary and return the previous one with its hash.
        fn insert_string(&mut self, at: usize) -> usize {
            self.update_hash(self.window[at + 2]);
            let old = std::mem::replace(&mut self.head[self.hash], at as u16);
            self.prev[at & (self.w_size - 1)] = old;
            old as usize
        }

        fn slide_hash(&mut self) {
            let w = self.w_size as u16;
            for p in self.head.iter_mut().chain(&mut self.prev) { *p = p.saturating_sub(w); }
        }

        fn fill_window(&mut self, io: &mut Io) {
            let w = self.w_size;
            loop {
                let mut more = self.window.len() - self.lookahead - self.start;
                if self.start >= w + w - MIN_LOOKAHEAD {
                    self.window.copy_within(w..2 * w - more, 0);
                    self.match_start = self.match_start.wrapping_sub(w);
                    self.start -= w;
                    self.block_start -= w as isize;
                    self.insert = self.insert.min(self.start);
                    self.slide_hash();
                    more += w;
                }
                if io.pos == io.input.len() { break; }
                let data = self.read(io, more);
                let at = self.start + self.lookahead;
                self.lookahead += data.len();
                self.window[at..at + data.len()].copy_from_slice(&io.input[data]);
                if self.lookahead + self.insert >= MIN_MATCH {
                    let mut at = self.start - self.insert;
                    self.hash = self.window[at] as usize;
                    self.update_hash(self.window[at + 1]);
                    while self.insert > 0 {
                        self.insert_string(at);
                        at += 1;
                        self.insert -= 1;
                        if self.lookahead + self.insert < MIN_MATCH { break; }
                    }
                }
                if self.lookahead >= MIN_LOOKAHEAD || io.pos == io.input.len() { break; }
            }
        }

        fn longest_match(&mut self, mut candidate: usize) -> usize {
            let [good, _, nice, mut chain] = CONFIG[self.level];
            let (w, scan) = (&self.window[..], self.start);
            let mut best = self.prev_length;
            let limit = scan.saturating_sub(self.w_size - MIN_LOOKAHEAD);
            if self.prev_length >= good { chain >>= 2; }
            let nice = nice.min(self.lookahead);
            loop {
                if w[candidate + best] == w[scan + best] && w[candidate + best - 1] == w[scan + best - 1]
                    && w[candidate] == w[scan] && w[candidate + 1] == w[scan + 1] {
                    let len = w[candidate..].iter().zip(&w[scan..scan + MAX_MATCH]).take_while(|(a, b)| a == b).count();
                    if len > best {
                        self.match_start = candidate;
                        best = len;
                        if len >= nice { break; }
                    }
                }
                candidate = self.prev[candidate & (self.w_size - 1)] as usize;
                chain -= 1;
                if candidate <= limit || chain == 0 { break; }
            }
            best.min(self.lookahead)
        }

        // ---- Strategies

        /// Make sure there is enough lookahead. Some: leave the block loop with this, or None at the end of the input.
        fn refill(&mut self, io: &mut Io, flush: i32, wanted: usize) -> Option<Option<Block>> {
            if self.lookahead < wanted {
                self.fill_window(io);
                if self.lookahead < wanted && flush == 0 { return Some(Some(Block::More)); }
                if self.lookahead == 0 { return Some(None); }
            }
            None
        }

        /// Record a literal (distance 0) or a match. True when the block is full.
        fn tally(&mut self, dist: usize, c: usize) -> bool {
            self.symbols.push((dist as u16, c as u8));
            if dist == 0 { self.literals[c].code += 1; } else {
                self.matches += 1;
                self.literals[tables().length_code[c] as usize + LITERALS + 1].code += 1;
                self.distances[dist_code(dist - 1)].code += 1;
            }
            self.symbols.len() == self.max_symbols
        }

        fn flush_block(&mut self, io: &mut Io, last: bool) {
            self.end_block(last);
            self.block_start = self.start as isize;
            self.flush_pending(io);
        }

        /// The last block of this call.
        fn close(&mut self, io: &mut Io, flush: i32, insert: usize) -> Block {
            self.insert = insert;
            if flush == FINISH {
                self.flush_block(io, true);
                return if io.room == 0 { Block::FinishStarted } else { Block::FinishDone };
            }
            if !self.symbols.is_empty() {
                self.flush_block(io, false);
                if io.room == 0 { return Block::More; }
            }
            Block::Done
        }

        fn fast(&mut self, io: &mut Io, flush: i32) -> Block {
            let max_insert = CONFIG[self.level][1];
            loop {
                match self.refill(io, flush, MIN_LOOKAHEAD) { Some(Some(b)) => return b, Some(None) => break, None => {} }
                let head = if self.lookahead >= MIN_MATCH { self.insert_string(self.start) } else { 0 };
                if head != 0 && self.start - head <= self.w_size - MIN_LOOKAHEAD { self.match_len = self.longest_match(head); }
                let full;
                if self.match_len >= MIN_MATCH {
                    full = self.tally(self.start - self.match_start, self.match_len - MIN_MATCH);
                    self.lookahead -= self.match_len;
                    if self.match_len <= max_insert && self.lookahead >= MIN_MATCH {
                        for _ in 1..self.match_len { self.start += 1; self.insert_string(self.start); }
                        self.start += 1;
                        self.match_len = 0;
                    } else {
                        self.start += std::mem::take(&mut self.match_len);
                        self.hash = self.window[self.start] as usize;
                        self.update_hash(self.window[self.start + 1]);
                    }
                } else {
                    full = self.literal();
                }
                if full {
                    self.flush_block(io, false);
                    if io.room == 0 { return Block::More; }
                }
            }
            self.close(io, flush, self.start.min(2))
        }

        fn slow(&mut self, io: &mut Io, flush: i32) -> Block {
            let max_lazy = CONFIG[self.level][1];
            loop {
                match self.refill(io, flush, MIN_LOOKAHEAD) { Some(Some(b)) => return b, Some(None) => break, None => {} }
                let head = if self.lookahead >= MIN_MATCH { self.insert_string(self.start) } else { 0 };
                self.prev_length = self.match_len;
                let prev_match = self.match_start;
                self.match_len = 2;
                if head != 0 && self.prev_length < max_lazy && self.start - head <= self.w_size - MIN_LOOKAHEAD {
                    self.match_len = self.longest_match(head);
                    if self.match_len <= 5 && (self.strategy == 1 || self.match_len == MIN_MATCH && self.start - self.match_start > 4096) {
                        self.match_len = 2;
                    }
                }
                if self.prev_length >= MIN_MATCH && self.match_len <= self.prev_length {
                    let max_insert = self.start + self.lookahead - MIN_MATCH;
                    let full = self.tally(self.start - 1 - prev_match, self.prev_length - MIN_MATCH);
                    self.lookahead -= self.prev_length - 1;
                    for _ in 0..self.prev_length - 2 {
                        self.start += 1;
                        if self.start <= max_insert { self.insert_string(self.start); }
                    }
                    self.prev_length = 0;
                    (self.match_available, self.match_len) = (false, 2);
                    self.start += 1;
                    if full {
                        self.flush_block(io, false);
                        if io.room == 0 { return Block::More; }
                    }
                } else {
                    let available = std::mem::replace(&mut self.match_available, true);
                    if available && self.tally(0, self.window[self.start - 1] as usize) { self.flush_block(io, false); }
                    self.start += 1;
                    self.lookahead -= 1;
                    if available && io.room == 0 { return Block::More; }
                }
            }
            if std::mem::take(&mut self.match_available) { self.tally(0, self.window[self.start - 1] as usize); }
            self.close(io, flush, self.start.min(2))
        }

        fn run_lengths(&mut self, io: &mut Io, flush: i32) -> Block {
            loop {
                match self.refill(io, flush, MAX_MATCH + 1) { Some(Some(b)) => return b, Some(None) => break, None => {} }
                self.match_len = 0;
                if self.lookahead >= MIN_MATCH && self.start > 0 {
                    let previous = self.window[self.start - 1];
                    let run = self.window[self.start..].iter().take(MAX_MATCH).take_while(|c| **c == previous).count();
                    if run >= MIN_MATCH { self.match_len = run.min(self.lookahead); }
                }
                let full = if self.match_len >= MIN_MATCH {
                    let full = self.tally(1, self.match_len - MIN_MATCH);
                    self.lookahead -= self.match_len;
                    self.start += std::mem::take(&mut self.match_len);
                    full
                } else { self.literal() };
                if full {
                    self.flush_block(io, false);
                    if io.room == 0 { return Block::More; }
                }
            }
            self.close(io, flush, 0)
        }

        fn huffman_only(&mut self, io: &mut Io, flush: i32) -> Block {
            loop {
                match self.refill(io, flush, 1) { Some(Some(b)) => return b, Some(None) => break, None => {} }
                self.match_len = 0;
                if self.literal() {
                    self.flush_block(io, false);
                    if io.room == 0 { return Block::More; }
                }
            }
            self.close(io, flush, 0)
        }

        fn literal(&mut self) -> bool {
            let full = self.tally(0, self.window[self.start] as usize);
            self.lookahead -= 1;
            self.start += 1;
            full
        }

        fn stored(&mut self, io: &mut Io, flush: i32) -> Block {
            const MAX_STORED: usize = 65535;
            let (w, pending_size) = (self.w_size, (self.max_symbols + 1) * 4);
            let mut min_block = w.min(pending_size - 5);
            let (first, mut last) = (io.pos, false);
            // Copy straight from the input to the output while there is room for whole blocks.
            while !last {
                let header = (self.bit_count as usize + 42) >> 3;
                if io.room < header { break; }
                let left = (self.start as isize - self.block_start) as usize;
                let all = left + io.input.len() - io.pos;
                let mut len = MAX_STORED.min(all).min(io.room - header);
                if len < min_block && (len == 0 && flush != FINISH || flush == 0 || len != all) { break; }
                last = flush == FINISH && len == all;
                self.stored_block(0, 0, last);
                let at = self.pending.len() - 4;
                self.pending[at..at + 2].copy_from_slice(&(len as u16).to_le_bytes());
                self.pending[at + 2..].copy_from_slice(&(!len as u16).to_le_bytes());
                self.flush_pending(io);
                let from_window = left.min(len);
                if from_window > 0 {
                    let at = self.block_start as usize;
                    io.out.extend(&self.window[at..at + from_window]);
                    self.block_start += from_window as isize;
                    len -= from_window;
                }
                let data = self.read(io, len);
                io.out.extend(&io.input[data]);
                io.room -= from_window + len;
            }
            // Keep the window as the other levels need it.
            let used = io.pos - first;
            if used >= w {
                self.matches = 2;
                self.window[..w].copy_from_slice(&io.input[io.pos - w..io.pos]);
                (self.start, self.insert) = (w, w);
            } else if used > 0 {
                if self.window.len() - self.start <= used { self.slide_stored(); }
                self.window[self.start..self.start + used].copy_from_slice(&io.input[first..io.pos]);
                self.start += used;
                self.insert += used.min(w - self.insert);
            }
            if used > 0 { self.block_start = self.start as isize; }
            if last { return Block::FinishDone; }
            let mut left_in = io.input.len() - io.pos;
            if flush != 0 && flush != FINISH && left_in == 0 && self.start as isize == self.block_start { return Block::Done; }
            if left_in > self.window.len() - self.start && self.block_start >= w as isize {
                self.block_start -= w as isize;
                self.slide_stored();
            }
            let have = left_in.min(self.window.len() - self.start);
            if have > 0 {
                let data = self.read(io, have);
                self.window[self.start..self.start + have].copy_from_slice(&io.input[data]);
                self.start += have;
                self.insert += have.min(w - self.insert);
                left_in -= have;
            }
            let have = MAX_STORED.min(pending_size - ((self.bit_count as usize + 42) >> 3));
            min_block = have.min(w);
            let left = (self.start as isize - self.block_start) as usize;
            if left >= min_block || (left > 0 || flush == FINISH) && flush != 0 && left_in == 0 && left <= have {
                let len = left.min(have);
                last = flush == FINISH && left_in == 0 && len == left;
                self.stored_block(self.block_start as usize, len, last);
                self.block_start += len as isize;
                self.flush_pending(io);
            }
            if last { Block::FinishStarted } else { Block::More }
        }

        fn slide_stored(&mut self) {
            self.start -= self.w_size;
            self.window.copy_within(self.w_size..self.w_size + self.start, 0);
            if self.matches < 2 { self.matches += 1; }
            self.insert = self.insert.min(self.start);
        }

        // ---- Bits and blocks

        fn send(&mut self, value: u32, len: u32) {
            self.bits |= (value as u64) << self.bit_count;
            self.bit_count += len;
            while self.bit_count >= 16 { self.pending.extend((self.bits as u16).to_le_bytes()); self.bits >>= 16; self.bit_count -= 16; }
        }
        fn send_node(&mut self, n: Node) { self.send(n.code.into(), n.len.into()); }
        fn align(&mut self) { self.send(0, (8 - self.bit_count % 8) % 8); self.flush_bits(); }
        fn flush_bits(&mut self) {
            if self.bit_count >= 8 { self.pending.push(self.bits as u8); self.bits >>= 8; self.bit_count -= 8; }
        }
        fn flush_pending(&mut self, io: &mut Io) {
            self.flush_bits();
            let n = io.room.min(self.pending.len() - self.pending_out);
            io.out.extend(&self.pending[self.pending_out..self.pending_out + n]);
            io.room -= n;
            self.pending_out += n;
            if self.pending_out == self.pending.len() { self.pending.clear(); self.pending_out = 0; }
        }

        fn stored_block(&mut self, at: usize, len: usize, last: bool) {
            self.send(last as u32, 3);
            self.align();
            self.pending.extend((len as u16).to_le_bytes());
            self.pending.extend((!len as u16).to_le_bytes());
            self.pending.extend(&self.window[at..at + len]);
        }

        fn init_block(&mut self) {
            for tree in [&mut self.literals[..286], &mut self.distances[..30], &mut self.codes[..19]] { for n in tree { n.code = 0; } }
            self.literals[LITERALS].code = 1;
            self.matches = 0;
            self.symbols.clear();
        }

        fn end_block(&mut self, last: bool) {
            let fixed = tables();
            let len = (self.start as isize - self.block_start) as usize;
            let (mut max_l, mut max_d, mut max_code) = (0, 0, 0);
            let (mut best, fixed_len);
            if self.level > 0 {
                let mut sizes = [0i64; 2];
                max_l = build_tree(&mut self.literals, 286, Some(&fixed.literals), &LENGTH_EXTRA, LITERALS + 1, 15, &mut sizes);
                max_d = build_tree(&mut self.distances, 30, Some(&fixed.distances), &DIST_EXTRA, 0, 15, &mut sizes);
                for (tree, max) in [(&mut self.literals[..], max_l), (&mut self.distances[..], max_d)] {
                    runs(tree, max, |code, count, _| self.codes[code].code += count);
                }
                build_tree(&mut self.codes, 19, None, &CODE_EXTRA, 0, 7, &mut sizes);
                max_code = (3..19).rev().find(|c| self.codes[CODE_ORDER[*c]].len != 0).unwrap_or(2);
                sizes[0] += 3 * (max_code as i64 + 1) + 14;
                fixed_len = (sizes[1] + 10) >> 3;
                best = (sizes[0] + 10) >> 3;
                if fixed_len <= best || self.strategy == 4 { best = fixed_len; }
            } else {
                fixed_len = len as i64 + 5;
                best = fixed_len;
            }
            if len as i64 + 4 <= best && self.block_start >= 0 {
                self.stored_block(self.block_start as usize, len, last);
            } else if fixed_len == best {
                self.send(2 + last as u32, 3);
                self.symbols(&fixed.literals, &fixed.distances);
            } else {
                self.send(4 + last as u32, 3);
                self.send(max_l as u32 - 256, 5);
                self.send(max_d as u32, 5);
                self.send(max_code as u32 - 3, 4);
                for c in &CODE_ORDER[..=max_code] { self.send(self.codes[*c].len.into(), 3); }
                let (mut literals, mut distances) = (self.literals, self.distances);
                for (tree, max) in [(&mut literals[..], max_l), (&mut distances[..], max_d)] {
                    runs(tree, max, |code, count, extra| for _ in 0..count {
                        self.send_node(self.codes[code]);
                        if let Some((value, len)) = extra { self.send(value, len); }
                    });
                }
                self.symbols(&literals, &distances);
            }
            self.init_block();
            if last { self.align(); }
        }

        fn symbols(&mut self, literals: &[Node], distances: &[Node]) {
            for (dist, c) in std::mem::take(&mut self.symbols) {
                if dist == 0 { self.send_node(literals[c as usize]); continue; }
                let code = tables().length_code[c as usize] as usize;
                self.send_node(literals[code + LITERALS + 1]);
                self.send(c as u32 + 3 - LENGTH_BASE[code] as u32, LENGTH_EXTRA[code].into());
                let code = dist_code(dist as usize - 1);
                self.send_node(distances[code]);
                self.send((dist - DIST_BASE[code]).into(), DIST_EXTRA[code].into());
            }
            self.send_node(literals[LITERALS]);
        }
    }

    /// Describe the code lengths of a tree: (code, times, extra bits).
    fn runs(tree: &mut [Node], max_code: usize, mut emit: impl FnMut(usize, u16, Option<(u32, u32)>)) {
        let (mut previous, mut next, mut count) = (u16::MAX, tree[0].len, 0u32);
        let limits = |len: u16, same: bool| if len == 0 { (138, 3) } else if same { (6, 3) } else { (7, 4) };
        let (mut max, mut min) = limits(next, false);
        tree[max_code + 1].len = u16::MAX;
        for n in 0..=max_code {
            let len = std::mem::replace(&mut next, tree[n + 1].len);
            count += 1;
            if count < max && len == next { continue; }
            if count < min { emit(len.into(), count as u16, None); } else if len != 0 {
                if len != previous { emit(len.into(), 1, None); count -= 1; }
                emit(16, 1, Some((count - 3, 2)));
            } else if count <= 10 { emit(17, 1, Some((count - 3, 3))); } else { emit(18, 1, Some((count - 11, 7))); }
            (count, previous) = (0, len);
            (max, min) = limits(next, len == next);
        }
    }

    /// Give the nodes of a tree their optimal lengths and codes. Adds its size in bits to
    /// `sizes`, with these codes and with the fixed ones. Returns the largest code used.
    fn build_tree(tree: &mut [Node], elems: usize, fixed: Option<&[Node]>, extra: &[u8], base: usize, max_len: usize, sizes: &mut [i64; 2]) -> usize {
        let mut heap = [0usize; HEAP_SIZE];
        let mut depth = [0u8; HEAP_SIZE];
        let (mut size, mut top, mut max_code) = (0, HEAP_SIZE, -1isize);
        for n in 0..elems {
            if tree[n].code != 0 { size += 1; heap[size] = n; max_code = n as isize; } else { tree[n].len = 0; }
        }
        while size < 2 {
            let node = if max_code < 2 { max_code += 1; max_code as usize } else { 0 };
            size += 1;
            heap[size] = node;
            tree[node].code = 1;
            sizes[0] -= 1;
            if let Some(f) = fixed { sizes[1] -= f[node].len as i64; }
        }
        let max_code = max_code as usize;
        fn sift(tree: &[Node], heap: &mut [usize], depth: &[u8], size: usize, mut k: usize) {
            let smaller = |a: usize, b: usize| (tree[a].code, depth[a]) <= (tree[b].code, depth[b]);
            let v = heap[k];
            let mut j = k * 2;
            while j <= size {
                if j < size && smaller(heap[j + 1], heap[j]) { j += 1; }
                if smaller(v, heap[j]) { break; }
                heap[k] = heap[j];
                k = j;
                j *= 2;
            }
            heap[k] = v;
        }
        for n in (1..=size / 2).rev() { sift(tree, &mut heap, &depth, size, n); }
        let mut node = elems;
        loop {
            let n = heap[1];
            heap[1] = heap[size];
            size -= 1;
            sift(tree, &mut heap, &depth, size, 1);
            let m = heap[1];
            top -= 2;
            (heap[top + 1], heap[top]) = (n, m);
            tree[node].code = tree[n].code.wrapping_add(tree[m].code);
            depth[node] = depth[n].max(depth[m]) + 1;
            (tree[n].len, tree[m].len) = (node as u16, node as u16);
            heap[1] = node;
            node += 1;
            sift(tree, &mut heap, &depth, size, 1);
            if size < 2 { break; }
        }
        top -= 1;
        heap[top] = heap[1];
        // Lengths: one more than the parent, within the limit.
        let mut count = [0i32; 16];
        let mut overflow = 0;
        tree[heap[top]].len = 0;
        for h in top + 1..HEAP_SIZE {
            let n = heap[h];
            let mut len = tree[tree[n].len as usize].len as usize + 1;
            if len > max_len { len = max_len; overflow += 1; }
            tree[n].len = len as u16;
            if n > max_code { continue; }
            count[len] += 1;
            let more = if n >= base { extra[n - base] as i64 } else { 0 };
            sizes[0] += tree[n].code as i64 * (len as i64 + more);
            if let Some(f) = fixed { sizes[1] += tree[n].code as i64 * (f[n].len as i64 + more); }
        }
        if overflow > 0 {
            while overflow > 0 {
                let len = (1..max_len).rev().find(|l| count[*l] != 0).unwrap();
                count[len] -= 1;
                count[len + 1] += 2;
                count[max_len] -= 1;
                overflow -= 2;
            }
            let mut h = HEAP_SIZE;
            for len in (1..=max_len).rev() {
                let mut n = count[len];
                while n != 0 {
                    h -= 1;
                    let m = heap[h];
                    if m > max_code { continue; }
                    sizes[0] += (len as i64 - tree[m].len as i64) * tree[m].code as i64;
                    tree[m].len = len as u16;
                    n -= 1;
                }
            }
        }
        gen_codes(tree, max_code);
        max_code
    }

    // ---- Decompression (inflate.c) ----------------------------------------------

    enum Mode { Header, Dictionary, Type, Stored(usize), Codes(Rc<[Huffman; 2]>), Trailer, Done, Bad }
    enum Stop { Input, Bad }

    pub struct Inflate {
        mode: Mode, wbits: i32, max_bits: u32, w_size: usize, last: bool, gzip: bool, dictionary: u32, has_dictionary: bool,
        /// Input that did not complete a step, and bits not used yet.
        tail: Vec<u8>, hold: u64, bits: u32,
        window: Vec<u8>, check: u32, total: u32,
        /// What is left of a match: length and distance.
        copy: (usize, usize),
    }

    #[derive(Clone, Copy)]
    struct Bits<'a> { data: &'a [u8], pos: usize, hold: u64, count: u32 }
    impl Bits<'_> {
        fn need(&mut self, n: u32) -> Result<(), Stop> {
            while self.count < n {
                self.hold |= (*self.data.get(self.pos).ok_or(Stop::Input)? as u64) << self.count;
                self.pos += 1;
                self.count += 8;
            }
            Ok(())
        }
        fn drop(&mut self, n: u32) { self.hold >>= n; self.count -= n; }
        fn take(&mut self, n: u32) -> Result<u32, Stop> {
            self.need(n)?;
            let v = self.hold & ((1 << n) - 1);
            self.drop(n);
            Ok(v as u32)
        }
        fn align(&mut self) { self.drop(self.count % 8); }
        /// Give back whole bytes that were not used.
        fn finish(&mut self) {
            self.pos -= (self.count / 8) as usize;
            self.count %= 8;
            self.hold &= (1 << self.count) - 1;
        }
    }

    const FAST: u32 = 10;
    /// Codes of up to FAST bits are in a table as symbol << 4 | length.
    struct Huffman { fast: Vec<u16>, count: [u16; 16], symbols: Vec<u16>, max: u32 }
    impl Huffman {
        /// `strict` codes must be complete.
        fn new(lengths: &[u8], strict: bool) -> Result<Self, Stop> {
            let mut count = [0u16; 16];
            for l in lengths { count[*l as usize] += 1; }
            count[0] = 0;
            let max = (1..16).rev().find(|l| count[*l] != 0).unwrap_or(0) as u32;
            let mut left = 1i32;
            for n in &count[1..] { left = left * 2 - *n as i32; if left < 0 { return Err(Stop::Bad); } }
            if left > 0 && max != 0 && (strict || max != 1) || max == 0 && strict { return Err(Stop::Bad); }
            let (mut at, mut code) = ([0usize; 16], [0u16; 16]);
            for l in 1..15 {
                at[l + 1] = at[l] + count[l] as usize;
                code[l + 1] = (code[l] + count[l]) << 1;
            }
            let mut symbols = vec![0; count.iter().map(|n| *n as usize).sum()];
            let mut fast = vec![0u16; 1 << FAST];
            for (symbol, l) in lengths.iter().enumerate().filter(|(_, l)| **l > 0) {
                let l = *l as usize;
                symbols[at[l]] = symbol as u16;
                at[l] += 1;
                if l as u32 <= FAST {
                    let first = reverse(code[l], l as u32) as usize;
                    for i in (first..1 << FAST).step_by(1 << l) { fast[i] = (symbol as u16) << 4 | l as u16; }
                }
                code[l] += 1;
            }
            Ok(Self { fast, count, symbols, max })
        }

        fn decode(&self, b: &mut Bits) -> Result<usize, Stop> {
            while b.count < 15 && b.pos < b.data.len() { let n = b.count + 1; b.need(n)?; }
            let entry = self.fast[b.hold as usize & ((1 << FAST) - 1)];
            let len = (entry & 15) as u32;
            if len != 0 && len <= b.count { b.drop(len); return Ok((entry >> 4) as usize); }
            let (mut code, mut first, mut index) = (0usize, 0usize, 0usize);
            for len in 1..=self.max {
                if b.count < len { return Err(Stop::Input); }
                code |= (b.hold >> (len - 1)) as usize & 1;
                let n = self.count[len as usize] as usize;
                if code < first + n { b.drop(len); return Ok(self.symbols[index + code - first] as usize); }
                index += n;
                first = (first + n) << 1;
                code <<= 1;
            }
            Err(Stop::Bad)
        }
    }

    fn fixed_codes() -> Rc<[Huffman; 2]> {
        let codes = [Huffman::new(&fixed_lengths(), true), Huffman::new(&[5; 32], true)];
        Rc::new(codes.map(|c| c.unwrap_or_else(|_| unreachable!())))
    }

    fn dynamic_codes(b: &mut Bits) -> Result<Rc<[Huffman; 2]>, Stop> {
        let (literals, distances, codes) = (b.take(5)? as usize + 257, b.take(5)? as usize + 1, b.take(4)? as usize + 4);
        if literals > 286 || distances > 30 { return Err(Stop::Bad); }
        let mut lengths = [0u8; 19];
        for c in &CODE_ORDER[..codes] { lengths[*c] = b.take(3)? as u8; }
        let codes = Huffman::new(&lengths, true)?;
        let mut lengths = vec![];
        while lengths.len() < literals + distances {
            let (len, times) = match codes.decode(b)? {
                16 => (*lengths.last().ok_or(Stop::Bad)?, 3 + b.take(2)?),
                17 => (0, 3 + b.take(3)?),
                18 => (0, 11 + b.take(7)?),
                len => (len as u8, 1),
            };
            lengths.extend(std::iter::repeat(len).take(times as usize));
        }
        if lengths.len() > literals + distances || lengths[LITERALS] == 0 { return Err(Stop::Bad); }
        Ok(Rc::new([Huffman::new(&lengths[..literals], false)?, Huffman::new(&lengths[literals..], false)?]))
    }

    impl Inflate {
        fn new(bits: i32) -> Option<Self> {
            let size = if bits < 0 { -bits } else if bits < 48 { bits & 15 } else { bits };
            if size != 0 && !(8..=15).contains(&size) { return None; }
            let mut i = Self {
                mode: Mode::Header, wbits: bits, max_bits: size as u32, w_size: 0, last: false, gzip: false, dictionary: 0, has_dictionary: false,
                tail: vec![], hold: 0, bits: 0, window: vec![], check: 1, total: 0, copy: (0, 0),
            };
            i.reset();
            Some(i)
        }

        fn reset(&mut self) {
            self.mode = if self.wbits < 0 { Mode::Type } else { Mode::Header };
            self.w_size = 1 << if self.max_bits == 0 { 15 } else { self.max_bits };
            (self.last, self.gzip, self.has_dictionary, self.hold, self.bits, self.check, self.total) = (false, false, false, 0, 0, 1, 0);
            self.copy = (0, 0);
            self.tail.clear();
            self.window.clear();
        }

        fn history(&self) -> &[u8] { &self.window[self.window.len().saturating_sub(self.w_size)..] }

        fn set_dictionary(&mut self, dictionary: &[u8]) -> Code {
            if self.wbits >= 0 {
                if !matches!(self.mode, Mode::Dictionary) { return Code::StreamError; }
                if adler32(1, dictionary) != self.dictionary { return Code::DataError; }
            }
            self.window.extend(dictionary);
            self.has_dictionary = true;
            Code::Ok
        }

        fn run(&mut self, io: &mut Io) -> Code {
            let kept = self.tail.len();
            let joined = if kept > 0 { [&std::mem::take(&mut self.tail)[..], &io.input[io.pos..]].concat() } else { vec![] };
            let data = if kept > 0 { &joined[..] } else { &io.input[io.pos..] };
            if self.window.len() > self.w_size + (1 << 16) { self.window.drain(..self.window.len() - self.w_size); }
            let start = self.window.len();
            let mut b = Bits { data, pos: 0, hold: self.hold, count: self.bits };
            let code = loop {
                let before = b;
                match self.step(&mut b, start, io.room) {
                    Ok(None) => {}
                    Ok(Some(code)) => break code,
                    Err(Stop::Input) => {
                        // Start this step again with more input.
                        if !matches!(self.mode, Mode::Codes(_) | Mode::Stored(_)) { b = before; }
                        b.finish();
                        self.tail = data[b.pos..].to_vec();
                        b.pos = data.len();
                        break if data.len() > kept || self.window.len() > start { Code::Ok } else { Code::BufError };
                    }
                    Err(Stop::Bad) => { self.mode = Mode::Bad; break Code::DataError; }
                }
            };
            b.finish();
            (self.hold, self.bits) = (b.hold, b.count);
            if b.pos < kept { self.tail = joined[b.pos..kept].to_vec(); }
            io.pos += b.pos.saturating_sub(kept);
            let produced = &self.window[start..];
            io.room -= produced.len();
            io.out.extend(produced);
            if !matches!(self.mode, Mode::Trailer | Mode::Done) { self.update_check(start); }
            code
        }

        fn update_check(&mut self, start: usize) {
            let data = &self.window[start..];
            if self.wbits < 0 { return; }
            self.check = if self.gzip { crc32(self.check, data) } else { adler32(self.check, data) };
            self.total = self.total.wrapping_add(data.len() as u32);
        }

        /// One step of the stream. Some: stop with this code.
        fn step(&mut self, b: &mut Bits, start: usize, room: usize) -> Result<Option<Code>, Stop> {
            match &mut self.mode {
                Mode::Header => {
                    let word = { b.need(16)?; b.hold as u32 & 0xffff };
                    if self.wbits >= 16 && word == 0x8b1f { self.gzip_header(b)?; self.mode = Mode::Type; return Ok(None); }
                    let (method, flags) = (word & 0xff, word >> 8);
                    let bits = (method >> 4) + 8;
                    if (16..32).contains(&self.wbits) || (method << 8 | flags) % 31 != 0 || method & 15 != 8 || bits > 15
                        || self.max_bits != 0 && bits > self.max_bits { return Err(Stop::Bad); }
                    b.drop(16);
                    if flags & 0x20 != 0 { self.dictionary = b.take(32)?.swap_bytes(); self.mode = Mode::Dictionary; } else { self.mode = Mode::Type; }
                    if self.max_bits == 0 { self.w_size = 1 << bits; }
                }
                Mode::Dictionary if self.has_dictionary => self.mode = Mode::Type,
                Mode::Dictionary => return Ok(Some(Code::NeedDict)),
                Mode::Type if self.last => { b.align(); self.update_check(start); self.mode = Mode::Trailer; }
                Mode::Type => {
                    let last = b.take(1)? == 1;
                    self.mode = match b.take(2)? {
                        0 => {
                            b.align();
                            let word = b.take(32)?;
                            if word & 0xffff != !word >> 16 { return Err(Stop::Bad); }
                            Mode::Stored(word as usize & 0xffff)
                        }
                        1 => Mode::Codes(fixed_codes()),
                        2 => Mode::Codes(dynamic_codes(b)?),
                        _ => return Err(Stop::Bad),
                    };
                    self.last = last;
                }
                Mode::Stored(0) => self.mode = Mode::Type,
                Mode::Stored(left) => {
                    b.finish();
                    let n = (*left).min(room - (self.window.len() - start)).min(b.data.len() - b.pos);
                    if n == 0 { return if b.pos == b.data.len() { Err(Stop::Input) } else { Ok(Some(Code::Ok)) }; }
                    self.window.extend(&b.data[b.pos..b.pos + n]);
                    b.pos += n;
                    *left -= n;
                }
                Mode::Codes(codes) => {
                    let codes = codes.clone();
                    let limit = start.saturating_add(room);
                    let history = start.min(self.w_size);
                    loop {
                        let at = self.window.len();
                        if self.copy.0 > 0 {
                            let (n, dist) = (self.copy.0.min(limit - at), self.copy.1);
                            if n == 0 { return Ok(Some(Code::Ok)); }
                            if dist >= n { self.window.extend_from_within(at - dist..at - dist + n); }
                            else { for i in 0..n { self.window.push(self.window[at - dist + i]); } }
                            self.copy.0 -= n;
                            continue;
                        }
                        let before = *b;
                        let step = |b: &mut Bits| -> Result<(usize, usize), Stop> {
                            let symbol = codes[0].decode(b)?;
                            if symbol <= LITERALS { return Ok((symbol, 0)); }
                            let i = symbol - LITERALS - 1;
                            let len = *LENGTH_BASE.get(i).ok_or(Stop::Bad)? as usize + b.take(LENGTH_EXTRA[i].into())? as usize;
                            let i = codes[1].decode(b)?;
                            Ok((len, *DIST_BASE.get(i).ok_or(Stop::Bad)? as usize + b.take(DIST_EXTRA[i].into())? as usize))
                        };
                        let (n, dist) = step(b).inspect_err(|_| *b = before)?;
                        if dist == 0 && n == LITERALS { self.mode = Mode::Type; return Ok(None); }
                        if dist == 0 {
                            if at >= limit { *b = before; return Ok(Some(Code::Ok)); }
                            self.window.push(n as u8);
                        } else if dist > history + at - start { return Err(Stop::Bad); } else { self.copy = (n, dist); }
                    }
                }
                Mode::Trailer => {
                    if self.wbits >= 0 {
                        let check = b.take(32)?;
                        if self.check != if self.gzip { check } else { check.swap_bytes() } { return Err(Stop::Bad); }
                        if self.gzip && b.take(32)? != self.total { return Err(Stop::Bad); }
                    }
                    self.mode = Mode::Done;
                }
                Mode::Done => return Ok(Some(Code::StreamEnd)),
                Mode::Bad => return Err(Stop::Bad),
            }
            Ok(None)
        }

        fn gzip_header(&mut self, b: &mut Bits) -> Result<(), Stop> {
            let from = b.pos - (b.count / 8) as usize;
            b.drop(16);
            let (method, flags) = (b.take(8)?, b.take(8)?);
            if method != 8 || flags & 0xe0 != 0 { return Err(Stop::Bad); }
            b.take(32)?;
            b.take(16)?;
            if flags & 4 != 0 { for _ in 0..b.take(16)? { b.take(8)?; } }
            for flag in [8, 16] { if flags & flag != 0 { while b.take(8)? != 0 {} } }
            if flags & 2 != 0 {
                let crc = crc32(0, &b.data[from..b.pos - (b.count / 8) as usize]);
                if b.take(16)? != crc & 0xffff { return Err(Stop::Bad); }
            }
            (self.gzip, self.check) = (true, 0);
            Ok(())
        }
    }
}

/// ETS tables and match specifications (erl_db*.c).
pub mod ets {
    use super::*;
    use std::ops::Bound;

    /// Key of a table: ordered_set compares 1 and 1.0 as equal, the others do not.
    #[derive(Clone)]
    pub struct Key(Term, bool);
    impl PartialEq for Key { fn eq(&self, other: &Self) -> bool { self.cmp(other) == Ordering::Equal } }
    impl Eq for Key {}
    impl PartialOrd for Key { fn partial_cmp(&self, other: &Self) -> Option<Ordering> { Some(self.cmp(other)) } }
    impl Ord for Key { fn cmp(&self, other: &Self) -> Ordering { term_cmp(&self.0, &other.0, self.1) } }

    #[derive(Clone, Copy, PartialEq)]
    pub enum Kind { Set, OrderedSet, Bag, DuplicateBag }

    pub struct Table {
        name: AtomId,
        named: bool,
        owner: u64,
        heir: Option<(u64, Term)>,
        keypos: usize,
        kind: Kind,
        /// public, protected or private
        protection: &'static str,
        compressed: bool,
        read: bool,
        write: Term,
        rows: BTreeMap<Key, Vec<Term>>,
        size: usize,
        /// When it was first fixed, and by which processes.
        fixed: (Term, Vec<u64>),
    }

    impl Table {
        fn key(&self, k: &Term) -> Key { Key(k.clone(), self.kind != Kind::OrderedSet) }
        fn key_of(&self, row: &Term) -> Option<Key> {
            if let Term::Tuple(t) = row { t.get(self.keypos - 1).map(|k| self.key(k)) } else { None }
        }
        fn get(&self, k: &Term) -> &[Term] { self.rows.get(&self.key(k)).map_or(&[], |r| r) }
        fn set(&self) -> bool { matches!(self.kind, Kind::Set | Kind::OrderedSet) }
        fn insert(&mut self, key: Key, row: Term) {
            if self.set() {
                // An equal key of an ordered_set may be another term.
                if self.kind == Kind::OrderedSet && self.rows.remove(&key).is_some() { self.size -= 1; }
                if self.rows.insert(key, vec![row]).is_none() { self.size += 1; }
                return;
            }
            let rows = self.rows.entry(key).or_default();
            if self.kind == Kind::Bag && rows.iter().any(|r| term_eq_exact(r, &row)) { return; }
            rows.push(row);
            self.size += 1;
        }
        fn remove(&mut self, k: &Term) -> Vec<Term> {
            let rows = self.rows.remove(&self.key(k)).unwrap_or_default();
            self.size -= rows.len();
            rows
        }
        /// The first key after (or before) `from`; from the start (or the end) without it.
        fn step(&self, from: Option<&Term>, back: bool) -> Option<&Vec<Term>> {
            let at = from.map(|k| self.key(k));
            let found = match (at, back) {
                (None, false) => self.rows.iter().next(),
                (None, true) => self.rows.iter().next_back(),
                (Some(k), false) => self.rows.range((Bound::Excluded(k), Bound::Unbounded)).next(),
                (Some(k), true) => self.rows.range(..k).next_back(),
            };
            found.map(|(_, rows)| rows)
        }
    }

    enum Pattern { Any, Var(usize), Const(Term), Tuple(Vec<Pattern>), Cons(Box<(Pattern, Pattern)>), Map(Vec<(Term, Pattern)>) }
    enum Expr { Row, Vars, Var(usize), Const(Term), Tuple(Vec<Expr>), Cons(Box<(Expr, Expr)>), Map(Vec<(Expr, Expr)>), Call(AtomId, Vec<Expr>) }
    struct Clause { vars: Vec<usize>, pattern: Pattern, guards: Vec<Expr>, body: Vec<Expr> }
    type Spec = Vec<Clause>;

    const GUARDS: &[(&str, usize)] = &[
        ("is_atom", 1), ("is_float", 1), ("is_integer", 1), ("is_list", 1), ("is_number", 1), ("is_pid", 1), ("is_port", 1),
        ("is_reference", 1), ("is_tuple", 1), ("is_map", 1), ("is_binary", 1), ("is_bitstring", 1), ("is_boolean", 1),
        ("is_function", 1), ("is_function", 2), ("is_record", 2), ("is_record", 3), ("is_map_key", 2), ("map_get", 2), ("map_size", 1),
        ("abs", 1), ("element", 2), ("hd", 1), ("tl", 1), ("length", 1), ("node", 1), ("node", 0), ("self", 0), ("round", 1), ("trunc", 1),
        ("ceil", 1), ("floor", 1), ("float", 1), ("size", 1), ("byte_size", 1), ("bit_size", 1), ("tuple_size", 1),
        ("binary_part", 2), ("binary_part", 3), ("min", 2), ("max", 2),
        ("+", 1), ("-", 1), ("+", 2), ("-", 2), ("*", 2), ("/", 2), ("div", 2), ("rem", 2), ("band", 2), ("bor", 2), ("bxor", 2),
        ("bnot", 1), ("bsl", 2), ("bsr", 2), ("not", 1), ("xor", 2),
        (">", 2), (">=", 2), ("<", 2), ("=<", 2), ("=:=", 2), ("==", 2), ("=/=", 2), ("/=", 2),
    ];

    fn variable(atoms: &AtomTable, a: AtomId) -> Option<usize> {
        atoms.get(a).strip_prefix('$').filter(|d| d.bytes().all(|b| b.is_ascii_digit()))?.parse().ok()
    }

    fn pattern(atoms: &AtomTable, t: &Term, vars: &mut Vec<usize>) -> Pattern {
        let compound = match t {
            Term::Atom(a) if atoms.get(*a) == "_" => return Pattern::Any,
            Term::Atom(a) => match variable(atoms, *a) {
                Some(n) => {
                    let slot = vars.iter().position(|v| *v == n).unwrap_or_else(|| { vars.push(n); vars.len() - 1 });
                    return Pattern::Var(slot);
                }
                None => return Pattern::Const(t.clone()),
            },
            Term::Tuple(v) => Pattern::Tuple(v.iter().map(|t| pattern(atoms, t, vars)).collect()),
            Term::Cons(c) => Pattern::Cons(Box::new((pattern(atoms, &c.0, vars), pattern(atoms, &c.1, vars)))),
            Term::Map(m) => Pattern::Map(m.iter().map(|(k, v)| (k.0.clone(), pattern(atoms, v, vars))).collect()),
            _ => return Pattern::Const(t.clone()),
        };
        let constant = |p: &Pattern| matches!(p, Pattern::Const(_));
        let ground = match &compound {
            Pattern::Tuple(v) => v.iter().all(constant),
            Pattern::Cons(c) => constant(&c.0) && constant(&c.1),
            _ => false,
        };
        if ground { Pattern::Const(t.clone()) } else { compound }
    }

    fn expr(atoms: &AtomTable, t: &Term, vars: &[usize]) -> Option<Expr> {
        let all = |v: &[Term]| v.iter().map(|t| expr(atoms, t, vars)).collect::<Option<Vec<_>>>();
        Some(match t {
            Term::Atom(a) => match atoms.get(*a) {
                "$_" => Expr::Row,
                "$$" => Expr::Vars,
                _ => match variable(atoms, *a) {
                    Some(n) => Expr::Var(vars.iter().position(|v| *v == n)?),
                    None => Expr::Const(t.clone()),
                },
            },
            Term::Cons(c) => Expr::Cons(Box::new((expr(atoms, &c.0, vars)?, expr(atoms, &c.1, vars)?))),
            Term::Map(m) => Expr::Map(m.iter().map(|(k, v)| Some((expr(atoms, &k.0, vars)?, expr(atoms, v, vars)?))).collect::<Option<_>>()?),
            Term::Tuple(v) => match &v[..] {
                [Term::Tuple(v)] => Expr::Tuple(all(v)?),
                [Term::Atom(f), args @ ..] => match (atoms.get(*f), args) {
                    ("const", [value]) => Expr::Const(value.clone()),
                    ("and" | "or" | "andalso" | "orelse", [_, ..]) => Expr::Call(*f, all(args)?),
                    (name, _) if GUARDS.contains(&(name, args.len())) => Expr::Call(*f, all(args)?),
                    _ => return None,
                },
                _ => return None,
            },
            _ => Expr::Const(t.clone()),
        })
    }

    fn compile(atoms: &AtomTable, spec: &Term) -> Option<Spec> {
        let clauses = spec.to_vec()?;
        clauses.iter().map(|c| {
            let Term::Tuple(c) = c else { return None };
            let [head, guards, body] = &c[..] else { return None };
            let mut vars = vec![];
            let pattern = pattern(atoms, head, &mut vars);
            if !matches!((head, &pattern), (Term::Tuple(_), _) | (_, Pattern::Any | Pattern::Var(_))) { return None; }
            let list = |t: &Term| t.to_vec()?.iter().map(|t| expr(atoms, t, &vars)).collect::<Option<Vec<_>>>();
            let (guards, body) = (list(guards)?, list(body).filter(|b| !b.is_empty())?);
            Some(Clause { guards, body, vars, pattern })
        }).collect()
    }

    /// Compile a pattern of match/2 or match_object/2.
    fn compile_pattern(atoms: &AtomTable, head: &Term, whole: bool) -> Spec {
        let mut vars = vec![];
        let pattern = pattern(atoms, head, &mut vars);
        vec![Clause { vars, pattern, guards: vec![], body: vec![if whole { Expr::Row } else { Expr::Vars }] }]
    }

    fn matches(p: &Pattern, t: &Term, binds: &mut [Option<Term>]) -> bool {
        match (p, t) {
            (Pattern::Any, _) => true,
            (Pattern::Var(slot), _) => match &binds[*slot] {
                Some(bound) => term_eq_exact(bound, t),
                None => { binds[*slot] = Some(t.clone()); true }
            },
            (Pattern::Const(c), _) => term_eq_exact(c, t),
            (Pattern::Tuple(p), Term::Tuple(t)) => p.len() == t.len() && p.iter().zip(t.iter()).all(|(p, t)| matches(p, t, binds)),
            (Pattern::Cons(p), Term::Cons(t)) => matches(&p.0, &t.0, binds) && matches(&p.1, &t.1, binds),
            (Pattern::Map(p), Term::Map(m)) => p.iter().all(|(k, p)| m.get(&OrdTerm(k.clone())).is_some_and(|t| matches(p, t, binds))),
            _ => false,
        }
    }

    struct Env<'a> { row: &'a Term, vars: &'a [usize], binds: Vec<Option<Term>>, proc_idx: usize }

    /// None when a function fails.
    fn eval(vm: &mut Vm, e: &Expr, env: &Env) -> Option<Term> {
        let bound = |slot: usize| env.binds[slot].clone().unwrap_or(Term::Nil);
        Some(match e {
            Expr::Row => env.row.clone(),
            Expr::Vars => {
                let mut slots: Vec<usize> = (0..env.vars.len()).collect();
                slots.sort_by_key(|s| env.vars[*s]);
                Term::list(slots.into_iter().map(bound).collect())
            }
            Expr::Var(slot) => bound(*slot),
            Expr::Const(t) => t.clone(),
            Expr::Tuple(v) => Term::tuple(v.iter().map(|e| eval(vm, e, env)).collect::<Option<_>>()?),
            Expr::Cons(c) => Term::cons(eval(vm, &c.0, env)?, eval(vm, &c.1, env)?),
            Expr::Map(m) => Term::Map(Rc::new(m.iter().map(|(k, v)| Some((OrdTerm(eval(vm, k, env)?), eval(vm, v, env)?))).collect::<Option<_>>()?)),
            Expr::Call(f, args) => match (vm.atoms.get(*f), args.len()) {
                (op @ ("andalso" | "orelse" | "and" | "or"), _) => {
                    let (stop, lazy) = (op.starts_with('o'), op.len() > 3);
                    let mut result = !stop;
                    for a in args {
                        let Term::Atom(b @ (atom::TRUE | atom::FALSE)) = eval(vm, a, env)? else { return None };
                        if (b == atom::TRUE) == stop {
                            result = stop;
                            if lazy { break; }
                        }
                    }
                    guard_bool(result)?
                }
                _ => {
                    let args = args.iter().map(|a| eval(vm, a, env)).collect::<Option<Vec<_>>>()?;
                    try_bif(vm, env.proc_idx, atom::ERLANG, *f, &args)?.ok()?
                }
            },
        })
    }

    /// The result of the first clause that matches.
    fn run(vm: &mut Vm, proc_idx: usize, spec: &Spec, row: &Term) -> Option<Term> {
        for c in spec {
            let mut env = Env { row, vars: &c.vars, binds: vec![None; c.vars.len()], proc_idx };
            if !matches(&c.pattern, row, &mut env.binds) { continue; }
            if !c.guards.iter().all(|g| matches!(eval(vm, g, &env), Some(Term::Atom(atom::TRUE)))) { continue; }
            let mut result = None;
            for e in &c.body { result = eval(vm, e, &env); }
            return Some(result.unwrap_or_else(|| Term::Atom(vm.intern("EXIT"))));
        }
        None
    }

    /// erlang:match_spec_test/3 with a table or a trace specification.
    pub fn test_spec(vm: &mut Vm, proc_idx: usize, t: &Term, spec: &Term) -> Result<Option<Term>, ()> {
        let spec = compile(&vm.atoms, spec).ok_or(())?;
        Ok(run(vm, proc_idx, &spec, t))
    }

    fn end(vm: &mut Vm) -> Term { Term::Atom(vm.intern("$end_of_table")) }

    /// Traverse a table, from the row `from.1` of the key `from.0`, until `limit` results. `visit` gets each row with
    /// its result. Returns where to continue.
    fn traverse(vm: &mut Vm, proc_idx: usize, tab: &Table, spec: &Spec, from: Option<(Term, usize)>, back: bool, limit: usize,
        visit: &mut dyn FnMut(&Term, Term)) -> Option<(Term, usize)>
    {
        let mut found = 0;
        // Only the rows of one key can match when every clause names it.
        if let ([Clause { pattern: Pattern::Tuple(p), .. }], None) = (&spec[..], &from) {
            if let Some(Pattern::Const(key)) = p.get(tab.keypos - 1) {
                for row in tab.get(key) {
                    if let Some(r) = run(vm, proc_idx, spec, row) { visit(row, r); }
                }
                return None;
            }
        }
        let mut skip = from.as_ref().map_or(0, |f| f.1);
        let start = match from { Some((k, _)) => Bound::Included(tab.key(&k)), None => Bound::Unbounded };
        let range = if back { tab.rows.range((Bound::Unbounded, start)) } else { tab.rows.range((start, Bound::Unbounded)) };
        let groups: Box<dyn Iterator<Item = _>> = if back { Box::new(range.rev()) } else { Box::new(range) };
        for (key, rows) in groups {
            for (i, row) in rows.iter().enumerate().skip(std::mem::take(&mut skip)) {
                let Some(result) = run(vm, proc_idx, spec, row) else { continue };
                visit(row, result);
                found += 1;
                if found == limit { return Some((key.0.clone(), i + 1)); }
            }
        }
        None
    }

    /// The table `t` when the process may do `access` (r, w or info) with it.
    fn find(vm: &mut Vm, proc_idx: usize, t: &Term, access: char) -> Result<u64, Exc> {
        let Some(id) = resolve_ets_id(vm, t) else {
            return Err(vm.error_cause("badarg", if matches!(t, Term::Atom(_) | Term::Ref(_)) { "id" } else { "type" }));
        };
        let tab = &vm.ets_tables[&id];
        let allowed = access == 'i' || tab.owner == vm.procs[proc_idx].pid || tab.protection == "public"
            || access == 'r' && tab.protection == "protected";
        if allowed { Ok(id) } else { Err(vm.error_cause("badarg", "access")) }
    }

    pub fn resolve_ets_id(vm: &Vm, t: &Term) -> Option<u64> {
        match t {
            Term::Ref(id) => Some(*id).filter(|id| vm.ets_tables.contains_key(id)),
            Term::Atom(name) => vm.ets_by_name.get(name).copied(),
            _ => None,
        }
    }

    fn delete(vm: &mut Vm, id: u64) {
        if let Some(tab) = vm.ets_tables.remove(&id) {
            if tab.named { vm.ets_by_name.remove(&tab.name); }
        }
    }

    fn transfer(vm: &mut Vm, id: u64, from: u64, to: u64, gift: Term) {
        let tab = vm.ets_tables.get_mut(&id).unwrap();
        tab.owner = to;
        let t = if tab.named { Term::Atom(tab.name) } else { Term::Ref(id) };
        let message = Term::tuple(vec![Term::Atom(vm.intern("ETS-TRANSFER")), t, Term::Pid(from), gift]);
        let _ = vm.send_msg(&Term::Pid(to), message);
    }

    fn alive(vm: &Vm, pid: u64) -> bool {
        vm.pid_to_idx.get(&pid).is_some_and(|i| !matches!(vm.procs[*i].state, ProcState::Exited(_)))
    }

    /// The tables of a process that exits go to their heirs or disappear.
    pub fn owner_exited(vm: &mut Vm, pid: u64) {
        for tab in vm.ets_tables.values_mut() { tab.fixed.1.retain(|p| *p != pid); }
        let mut owned: Vec<u64> = vm.ets_tables.iter().filter(|(_, t)| t.owner == pid).map(|(id, _)| *id).collect();
        owned.sort_unstable();
        for id in owned {
            match vm.ets_tables[&id].heir.clone() {
                Some((heir, gift)) if heir != pid && alive(vm, heir) => transfer(vm, id, pid, heir, gift),
                _ => delete(vm, id),
            }
        }
    }

    /// {heir, none} or {heir, Pid, Data}, as an option.
    fn heir(vm: &Vm, t: &[Term]) -> Option<Option<(u64, Term)>> {
        match t {
            [Term::Atom(k), Term::Atom(none)] if vm.atoms.get(*k) == "heir" && vm.atoms.get(*none) == "none" => Some(None),
            [Term::Atom(k), Term::Pid(p), data] if vm.atoms.get(*k) == "heir" => Some(Some((*p, data.clone()))),
            _ => None,
        }
    }

    fn create(vm: &mut Vm, proc_idx: usize, name: AtomId, opts: &Term) -> Option<Table> {
        let mut tab = Table {
            name, named: false, owner: vm.procs[proc_idx].pid, heir: None, keypos: 1, kind: Kind::Set, protection: "protected",
            compressed: false, read: false, write: Term::Atom(atom::FALSE), rows: BTreeMap::new(), size: 0, fixed: (Term::Nil, vec![]),
        };
        for o in opts.to_vec()? {
            match &o {
                Term::Atom(a) => match vm.atoms.get(*a) {
                    "named_table" => tab.named = true,
                    "set" => tab.kind = Kind::Set,
                    "ordered_set" => tab.kind = Kind::OrderedSet,
                    "bag" => tab.kind = Kind::Bag,
                    "duplicate_bag" => tab.kind = Kind::DuplicateBag,
                    p @ ("public" | "protected" | "private") => tab.protection = p,
                    "compressed" => tab.compressed = true,
                    _ => return None,
                },
                Term::Tuple(t) => {
                    if let Some(h) = heir(vm, t) { tab.heir = h; continue; }
                    let [Term::Atom(k), value] = &t[..] else { return None };
                    let word = if let Term::Atom(a) = value { vm.atoms.get(*a) } else { "" };
                    match (vm.atoms.get(*k), value) {
                        ("keypos", Term::Int(n)) if *n > 0 => tab.keypos = usize::try_from(*n).ok()?,
                        ("read_concurrency", _) if matches!(word, "true" | "false") => tab.read = word == "true",
                        ("write_concurrency", _) if matches!(word, "true" | "false" | "auto") => tab.write = value.clone(),
                        ("decentralized_counters", _) if matches!(word, "true" | "false") => {}
                        _ => return None,
                    }
                }
                _ => return None,
            }
        }
        Some(tab)
    }

    fn info(vm: &mut Vm, id: u64, item: &str) -> Option<Term> {
        let tab = &vm.ets_tables[&id];
        let word = match item {
            "id" => return Some(Term::Ref(id)),
            "size" => return guard_int(tab.size),
            "memory" => return guard_int(300 + tab.rows.values().flatten().map(|r| 8 + if let Term::Tuple(t) = r { t.len() } else { 0 }).sum::<usize>()),
            "owner" => return Some(Term::Pid(tab.owner)),
            "heir" => match &tab.heir { Some((p, _)) => return Some(Term::Pid(*p)), None => "none" },
            "name" => return Some(Term::Atom(tab.name)),
            "node" => &vm.node_name.clone(),
            "keypos" => return guard_int(tab.keypos),
            "named_table" => return guard_bool(tab.named),
            "compressed" => return guard_bool(tab.compressed),
            "read_concurrency" => return guard_bool(tab.read),
            "write_concurrency" => return Some(tab.write.clone()),
            "decentralized_counters" => return guard_bool(false),
            "binary" => return Some(Term::Nil),
            "fixed" => return guard_bool(!tab.fixed.1.is_empty()),
            "safe_fixed" | "safe_fixed_monotonic_time" => {
                let mut pids = tab.fixed.1.clone();
                pids.sort_unstable();
                if pids.is_empty() { return guard_bool(false); }
                let counts = pids.chunk_by(|a, b| a == b).map(|g| Term::tuple(vec![Term::Pid(g[0]), Term::Int(g.len() as i128)])).collect();
                return Some(Term::tuple(vec![tab.fixed.0.clone(), Term::list(counts)]));
            }
            "protection" => tab.protection,
            "type" => match tab.kind { Kind::Set => "set", Kind::OrderedSet => "ordered_set", Kind::Bag => "bag", Kind::DuplicateBag => "duplicate_bag" },
            _ => return None,
        };
        Some(Term::Atom(vm.intern(word)))
    }

    /// The operations of update_counter and update_element, as lists of terms.
    fn operations(t: &Term) -> Option<Vec<Vec<Term>>> {
        let one = |t: &Term| if let Term::Tuple(t) = t { Some(t.to_vec()) } else { None };
        match t { Term::Tuple(_) => Some(vec![one(t)?]), _ => t.to_vec()?.iter().map(one).collect() }
    }

    fn update(vm: &mut Vm, id: u64, counter: bool, key: &Term, ops: &Term, default: Option<&Term>) -> Result<Term, Exc> {
        let tab = &vm.ets_tables[&id];
        let keypos = tab.keypos;
        if !tab.set() { return Err(if counter { vm.error_cause("badarg", "table_type") } else { vm.make_error("badarg") }); }
        let row = match (tab.get(key).first(), default) {
            (Some(row), _) => row.clone(),
            (None, Some(Term::Tuple(d))) if d.len() >= keypos => {
                let mut d = d.to_vec();
                d[keypos - 1] = key.clone();
                Term::tuple(d)
            }
            (None, Some(_)) => return Err(vm.make_error("badarg")),
            (None, None) if counter => return Err(vm.error_cause("badarg", "badkey")),
            (None, None) => {
                let valid = operations(ops).is_some_and(|o| o.iter().all(|o| matches!(o[..], [Term::Int(p), _] if p > 0 && p != keypos as i128)));
                return if valid { Ok(b_atom(vm, false)) } else { Err(vm.make_error("badarg")) };
            }
        };
        let Term::Tuple(row) = row else { unreachable!() };
        let mut row = row.to_vec();
        let single = counter && !matches!(ops, Term::Nil | Term::Cons(_));
        let ops = if ops.is_integer() && counter { Some(vec![vec![Term::Int(keypos as i128 + 1), ops.clone()]]) } else { operations(ops) };
        let Some(ops) = ops else { return Err(vm.make_error("badarg")) };
        let mut results = vec![];
        for op in ops {
            let Some(Term::Int(pos)) = op.first() else { return Err(vm.make_error("badarg")) };
            if *pos == keypos as i128 { return Err(vm.error_cause("badarg", "keypos")); }
            let Some(at) = usize::try_from(*pos).ok().and_then(|p| p.checked_sub(1)).filter(|p| *p < row.len()) else {
                return Err(vm.error_cause("badarg", "position"));
            };
            let value = match &op[1..] {
                [value] if !counter => value.clone(),
                [incr, limit @ ..] if counter && matches!(limit.len(), 0 | 2) && op[1..].iter().all(Term::is_integer) => {
                    if !row[at].is_integer() { return Err(vm.make_error("badarg")); }
                    let sum = arith_bin(vm, &row[at], incr, '+')?;
                    match limit {
                        [threshold, reset] => {
                            let up = cmp_numbers(incr, &Term::Int(0)) != Ordering::Less;
                            let over = cmp_numbers(&sum, threshold) == if up { Ordering::Greater } else { Ordering::Less };
                            if over { reset.clone() } else { sum }
                        }
                        _ => sum,
                    }
                }
                _ => return Err(vm.make_error("badarg")),
            };
            row[at] = value.clone();
            results.push(value);
        }
        let tab = vm.ets_tables.get_mut(&id).unwrap();
        let row = Term::tuple(row);
        tab.insert(tab.key_of(&row).unwrap(), row);
        Ok(if !counter { b_atom(vm, true) } else if single { results.remove(0) } else { Term::list(results) })
    }

    /// {Results, Continuation} of a traversal with a limit. The continuation is
    /// {Table, Function, Pattern or specification, Limit, {Key, Rows}}.
    fn select_limit(vm: &mut Vm, proc_idx: usize, f: &str, table: &Term, what: &Term, limit: &Term, from: Option<(Term, usize)>) -> Result<Term, Exc> {
        let id = find(vm, proc_idx, table, 'r')?;
        let (spec, Term::Int(max)) = (specification(vm, f, what)?, limit) else { return Err(vm.make_error("badarg")) };
        if *max < 1 { return Err(vm.make_error("badarg")); }
        let mut results = vec![];
        let tab = vm.ets_tables.remove(&id).unwrap();
        let back = f == "select_reverse" && tab.kind == Kind::OrderedSet;
        let next = traverse(vm, proc_idx, &tab, &spec, from, back, *max as usize, &mut |_, r| results.push(r));
        vm.ets_tables.insert(id, tab);
        let next = match next {
            None if results.is_empty() => return Ok(end(vm)),
            None => end(vm),
            Some((key, n)) => {
                let place = Term::tuple(vec![key, Term::Int(n as i128)]);
                Term::tuple(vec![table.clone(), Term::Atom(vm.intern(f)), what.clone(), limit.clone(), place])
            }
        };
        Ok(Term::tuple(vec![Term::list(results), next]))
    }

    fn specification(vm: &mut Vm, f: &str, what: &Term) -> Result<Spec, Exc> {
        if f.starts_with("match") { return Ok(compile_pattern(&vm.atoms, what, f == "match_object")); }
        compile(&vm.atoms, what).ok_or_else(|| vm.make_error("badarg"))
    }

    pub fn call(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
        dispatch(vm, proc_idx, f, args).transpose()
    }

    fn dispatch(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Result<Option<Term>, Exc> {
        let me = vm.procs[proc_idx].pid;
        let badarg = |vm: &mut Vm| Err(vm.make_error("badarg"));
        let yes = Term::Atom(atom::TRUE);
        // Functions whose first argument is not a table.
        match (f, args) {
            ("new", [Term::Atom(name), opts]) => {
                let Some(tab) = create(vm, proc_idx, *name, opts) else { return badarg(vm) };
                if tab.named && vm.ets_by_name.contains_key(name) { return Err(vm.error_cause("badarg", "already_exists")); }
                // Identifiers are references.
                let id = vm.next_ref;
                vm.next_ref += 1;
                let t = if tab.named { vm.ets_by_name.insert(*name, id); Term::Atom(*name) } else { Term::Ref(id) };
                vm.ets_tables.insert(id, tab);
                return Ok(Some(t));
            }
            ("new", _) => return badarg(vm),
            ("internal_request_all", []) => {
                let mut ids: Vec<u64> = vm.ets_tables.keys().copied().collect();
                ids.sort_unstable();
                let tables = Term::list(ids.iter().map(|id| { let t = &vm.ets_tables[id]; if t.named { Term::Atom(t.name) } else { Term::Ref(*id) } }).collect());
                let r = Term::Ref(vm.next_ref);
                vm.next_ref += 1;
                // ets:all/0 waits for one answer from each scheduler.
                for part in std::iter::once(tables).chain(std::iter::repeat_n(Term::Nil, SCHEDULERS - 1)) {
                    vm.send_msg(&Term::Pid(me), Term::tuple(vec![r.clone(), part]))?;
                }
                return Ok(Some(r));
            }
            ("whereis", [t]) => {
                if !matches!(t, Term::Atom(_) | Term::Ref(_)) { return badarg(vm); }
                let id = resolve_ets_id(vm, t);
                return Ok(Some(id.map_or_else(|| Term::Atom(vm.intern("undefined")), Term::Ref)));
            }
            ("is_compiled_ms", [t]) => return Ok(Some(b_atom(vm, compiled(vm, t).is_some()))),
            ("match_spec_compile", [spec]) => {
                if compile(&vm.atoms, spec).is_none() { return badarg(vm); }
                return Ok(Some(Term::tuple(vec![Term::Atom(vm.intern("$compiled_ms")), spec.clone()])));
            }
            ("match_spec_run_r", [list, spec, acc]) => {
                let spec = compiled(vm, spec).and_then(|s| compile(&vm.atoms, &s));
                let (Some(list), Some(spec)) = (list.to_vec(), spec) else { return badarg(vm) };
                let results: Vec<Term> = list.iter().filter_map(|t| run(vm, proc_idx, &spec, t)).collect();
                return Ok(Some(results.into_iter().fold(acc.clone(), |acc, r| Term::cons(r, acc))));
            }
            ("select" | "select_reverse" | "match" | "match_object", [cont]) => {
                if matches!(cont, Term::Atom(a) if vm.atoms.get(*a) == "$end_of_table") { return Ok(Some(cont.clone())); }
                let Term::Tuple(c) = cont else { return badarg(vm) };
                let [t, Term::Atom(kind), what, limit, Term::Tuple(place)] = &c[..] else { return badarg(vm) };
                let [key, Term::Int(n)] = &place[..] else { return badarg(vm) };
                let kind = vm.atoms.get(*kind);
                return select_limit(vm, proc_idx, kind, t, what, limit, Some((key.clone(), *n as usize))).map(Some);
            }
            _ => {}
        }
        let Some(t) = args.first() else { return Ok(None) };
        if args.len() == 1 && (f.starts_with("select") || f.starts_with("match")) { return badarg(vm); }
        let access = match f {
            "info" => {
                let Some(id) = resolve_ets_id(vm, t) else {
                    return if matches!(t, Term::Atom(_) | Term::Ref(_)) { Ok(Some(Term::Atom(vm.intern("undefined")))) } else { badarg(vm) };
                };
                if let [_, item] = args {
                    let item = if let Term::Atom(a) = item { vm.atoms.get(*a) } else { "" };
                    return match info(vm, id, item) { Some(v) => Ok(Some(v)), None => badarg(vm) };
                }
                let items = ["id", "decentralized_counters", "read_concurrency", "write_concurrency", "compressed", "memory", "owner", "heir",
                    "name", "size", "node", "named_table", "type", "keypos", "protection"];
                return Ok(Some(Term::list(items.iter().map(|i| {
                    let value = info(vm, id, i).unwrap();
                    Term::tuple(vec![Term::Atom(vm.intern(i)), value])
                }).collect())));
            }
            "give_away" | "setopts" | "insert" | "insert_new" | "delete" | "delete_object" | "internal_delete_all" | "internal_select_delete" | "rename" | "select_replace"
                | "take" | "update_counter" | "update_element" => 'w',
            _ => 'r',
        };
        let id = find(vm, proc_idx, t, access)?;
        macro_rules! table { () => { vm.ets_tables.get_mut(&id).unwrap() }; }
        Ok(Some(match (f, &args[1..]) {
            ("insert" | "insert_new", [rows]) => {
                let tab = table!();
                let rows = if matches!(rows, Term::Tuple(_)) { Some(vec![rows.clone()]) } else { rows.to_vec() };
                let rows = rows.and_then(|r| r.into_iter().map(|r| Some((tab.key_of(&r)?, r))).collect::<Option<Vec<_>>>());
                let Some(rows) = rows else { return badarg(vm) };
                if f == "insert_new" && rows.iter().any(|(k, _)| tab.rows.contains_key(k)) { return Ok(guard_bool(false)); }
                for (key, row) in rows { tab.insert(key, row); }
                yes
            }
            ("lookup", [k]) => Term::list(table!().get(k).to_vec()),
            ("member", [k]) => return Ok(guard_bool(!table!().get(k).is_empty())),
            ("lookup_element", [k, pos, default @ ..]) => {
                let tab = table!();
                let rows = tab.get(k);
                let Some(at) = (if let Term::Int(p) = pos { usize::try_from(*p).ok().and_then(|p| p.checked_sub(1)) } else { None }) else { return badarg(vm) };
                if rows.is_empty() {
                    return match default.first() { Some(d) => Ok(Some(d.clone())), None => Err(vm.error_cause("badarg", "badkey")) };
                }
                let values: Option<Vec<Term>> = rows.iter().map(|r| if let Term::Tuple(r) = r { r.get(at).cloned() } else { None }).collect();
                match values {
                    Some(mut v) if tab.set() => v.remove(0),
                    Some(v) => Term::list(v),
                    None => return badarg(vm),
                }
            }
            ("take", [k]) => Term::list(table!().remove(k)),
            ("delete", []) => { delete(vm, id); yes }
            ("delete", [k]) => { table!().remove(k); yes }
            ("delete_object", [row]) => {
                let tab = table!();
                let Term::Tuple(_) = row else { return badarg(vm) };
                if let Some(key) = tab.key_of(row) {
                    if let Some(rows) = tab.rows.get_mut(&key) {
                        let before = rows.len();
                        rows.retain(|r| !term_eq_exact(r, row));
                        tab.size -= before - rows.len();
                        if rows.is_empty() { tab.rows.remove(&key); }
                    }
                }
                yes
            }
            ("internal_delete_all", [_]) => {
                let tab = table!();
                tab.rows.clear();
                Term::Int(std::mem::take(&mut tab.size) as i128)
            }
            ("update_counter", [k, ops, default @ ..]) => update(vm, id, true, k, ops, default.first())?,
            ("update_element", [k, ops, default @ ..]) => update(vm, id, false, k, ops, default.first())?,
            ("first" | "last" | "next" | "prev" | "first_lookup" | "last_lookup" | "next_lookup" | "prev_lookup", from) => {
                let tab = table!();
                let ordered = tab.kind == Kind::OrderedSet;
                if let ([k], false) = (from, ordered || !tab.fixed.1.is_empty()) {
                    if tab.get(k).is_empty() { return badarg(vm); }
                }
                let back = ordered && (f.starts_with("last") || f.starts_with("prev"));
                match tab.step(from.first(), back) {
                    Some(rows) => {
                        let Term::Tuple(row) = &rows[0] else { unreachable!() };
                        let key = row[tab.keypos - 1].clone();
                        if f.ends_with("_lookup") { Term::tuple(vec![key, Term::list(rows.clone())]) } else { key }
                    }
                    None => end(vm),
                }
            }
            ("slot", [Term::Int(n)]) => {
                let tab = table!();
                match usize::try_from(*n) {
                    Ok(n) if n < tab.rows.len() => Term::list(tab.rows.values().nth(n).unwrap().clone()),
                    Ok(n) if n == tab.rows.len() => end(vm),
                    _ => return badarg(vm),
                }
            }
            ("select" | "select_reverse" | "match" | "match_object", [what, limit]) => select_limit(vm, proc_idx, f, t, what, limit, None)?,
            ("select" | "select_reverse" | "match" | "match_object" | "select_count" | "internal_select_delete" | "select_replace", [what]) => {
                let spec = specification(vm, f, what)?;
                if f == "select_replace" && table!().kind == Kind::Bag { return Err(vm.error_cause("badarg", "table_type")); }
                let mut tab = vm.ets_tables.remove(&id).unwrap();
                let back = f == "select_reverse" && tab.kind == Kind::OrderedSet;
                let mut found = vec![];
                let keep_row = f.starts_with("internal") || f == "select_replace";
                traverse(vm, proc_idx, &tab, &spec, None, back, usize::MAX, &mut |row, r| {
                    found.push((if keep_row { row.clone() } else { Term::Nil }, r));
                });
                let is_true = |t: &Term| matches!(t, Term::Atom(atom::TRUE));
                let result = match f {
                    "select_count" => guard_int(found.iter().filter(|(_, r)| is_true(r)).count()),
                    "internal_select_delete" => {
                        found.retain(|(_, r)| is_true(r));
                        for (row, _) in &found {
                            let key = tab.key_of(row).unwrap();
                            let rows = tab.rows.get_mut(&key).unwrap();
                            rows.remove(rows.iter().position(|r| term_eq_exact(r, row)).unwrap());
                            if rows.is_empty() { tab.rows.remove(&key); }
                        }
                        tab.size -= found.len();
                        guard_int(found.len())
                    }
                    "select_replace" => {
                        let same = |(old, new): &(Term, Term)| tab.key_of(new).is_some_and(|k| Some(k) == tab.key_of(old));
                        if found.iter().all(same) {
                            for (old, new) in &found {
                                let rows = tab.rows.get_mut(&tab.key_of(old).unwrap()).unwrap();
                                let at = rows.iter().position(|r| term_eq_exact(r, old)).unwrap();
                                rows[at] = new.clone();
                            }
                            guard_int(found.len())
                        } else { None }
                    }
                    _ => Some(Term::list(found.into_iter().map(|(_, r)| r).collect())),
                };
                vm.ets_tables.insert(id, tab);
                match result { Some(r) => r, None => return badarg(vm) }
            }
            ("safe_fixtable", [Term::Atom(on @ (atom::TRUE | atom::FALSE))]) => {
                let now = Term::Int(vm.start_time.elapsed().as_nanos() as i128);
                let tab = table!();
                if *on == atom::TRUE {
                    if tab.fixed.1.is_empty() { tab.fixed.0 = now; }
                    tab.fixed.1.push(me);
                } else if let Some(i) = tab.fixed.1.iter().position(|p| *p == me) { tab.fixed.1.remove(i); }
                yes
            }
            ("rename", [Term::Atom(name)]) => {
                let (old, named) = (table!().name, table!().named);
                if named {
                    if *name != old && vm.ets_by_name.contains_key(name) { return Err(vm.error_cause("badarg", "already_exists")); }
                    vm.ets_by_name.remove(&old);
                    vm.ets_by_name.insert(*name, id);
                }
                table!().name = *name;
                if named { Term::Atom(*name) } else { Term::Ref(id) }
            }
            ("give_away", [Term::Pid(to), gift]) => {
                if table!().owner != me { return Err(vm.error_cause("badarg", "not_owner")); }
                if *to == me { return Err(vm.error_cause("badarg", "owner")); }
                if !alive(vm, *to) { return badarg(vm); }
                transfer(vm, id, me, *to, gift.clone());
                yes
            }
            ("setopts", [opts]) => {
                let opts = if matches!(opts, Term::Tuple(_)) { Some(vec![opts.clone()]) } else { opts.to_vec() };
                let mut change = (None, None);
                for o in opts.unwrap_or_else(|| vec![Term::Nil]) {
                    let Term::Tuple(o) = &o else { return badarg(vm) };
                    match (heir(vm, o), &o[..]) {
                        (Some(h), _) => change.0 = Some(h),
                        (_, [Term::Atom(k), Term::Atom(p)]) if vm.atoms.get(*k) == "protection" && matches!(vm.atoms.get(*p), "public" | "protected" | "private") =>
                            change.1 = Some(vm.atoms.get(*p)),
                        _ => return badarg(vm),
                    }
                }
                if table!().owner != me { return Err(vm.error_cause("badarg", "not_owner")); }
                let tab = table!();
                if let Some(h) = change.0 { tab.heir = h; }
                if let Some(p) = change.1 { tab.protection = p; }
                yes
            }
            _ => return badarg(vm),
        }))
    }

    fn compiled(vm: &Vm, t: &Term) -> Option<Term> {
        match t {
            Term::Tuple(t) => match &t[..] { [Term::Atom(a), spec] if vm.atoms.get(*a) == "$compiled_ms" => Some(spec.clone()), _ => None },
            _ => None,
        }
    }
}

pub mod otp_native {
    pub fn is_native(module: &str, function: &str, arity: usize) -> bool {
        match module {
            "binary" => matches!((function, arity),
                ("at", 2)
                | ("compile_pattern", 1)
                | ("copy", 1)
                | ("copy", 2)
                | ("decode_unsigned", 1)
                | ("decode_unsigned", 2)
                | ("encode_unsigned", 1)
                | ("encode_unsigned", 2)
                | ("first", 1)
                | ("last", 1)
                | ("list_to_bin", 1)
                | ("longest_common_prefix", 1)
                | ("longest_common_suffix", 1)
                | ("match", 2)
                | ("match", 3)
                | ("matches", 2)
                | ("matches", 3)
                | ("part", 2)
                | ("part", 3)
                | ("referenced_byte_size", 1)
                | ("split", 2)
                | ("split", 3)),
            "code" => matches!((function, arity),
                ("coverage_support", 0)
                | ("get_coverage", 2)
                | ("get_coverage_mode", 0)
                | ("get_coverage_mode", 1)
                | ("get_debug_info", 1)
                | ("reset_coverage", 1)
                | ("set_coverage_mode", 1)),
            "erl_ddll" => matches!((function, arity),
                ("demonitor", 1)
                | ("format_error_int", 1)
                | ("info", 2)
                | ("loaded_drivers", 0)
                | ("monitor", 2)
                | ("try_load", 3)
                | ("try_unload", 2)),
            "erl_debugger" => matches!((function, arity),
                ("breakpoint", 3)
                | ("breakpoints", 1)
                | ("breakpoints", 3)
                | ("instrumentations", 0)
                | ("peek_stack_frame_slot", 4)
                | ("peek_xreg", 3)
                | ("register", 1)
                | ("stack_frames", 2)
                | ("supported", 0)
                | ("toggle_instrumentations", 1)
                | ("unregister", 2)
                | ("whereis", 0)
                | ("xregs_count", 1)),
            "error_logger" => matches!((function, arity),
                ("warning_map", 0)),
            "erts_debug" => matches!((function, arity),
                ("breakpoint", 2)
                | ("copy_shared", 2)
                | ("dirty", 3)
                | ("dirty_cpu", 2)
                | ("dirty_io", 2)
                | ("disassemble", 1)
                | ("dist_ext_to_term", 2)
                | ("flat_size", 1)
                | ("get_internal_state", 1)
                | ("instructions", 0)
                | ("interpreter_size", 0)
                | ("lcnt_clear", 0)
                | ("lcnt_collect", 0)
                | ("lcnt_control", 1)
                | ("lcnt_control", 2)
                | ("map_info", 1)
                | ("same", 2)
                | ("set_internal_state", 2)
                | ("size_shared", 1)
                | ("unaligned_bitstring", 2)),
            "ets" => matches!((function, arity),
                ("delete", 1)
                | ("delete", 2)
                | ("delete_object", 2)
                | ("first", 1)
                | ("first_lookup", 1)
                | ("give_away", 3)
                | ("info", 1)
                | ("info", 2)
                | ("insert", 2)
                | ("insert_new", 2)
                | ("internal_delete_all", 2)
                | ("internal_request_all", 0)
                | ("internal_select_delete", 2)
                | ("is_compiled_ms", 1)
                | ("last", 1)
                | ("last_lookup", 1)
                | ("lookup", 2)
                | ("lookup_element", 3)
                | ("lookup_element", 4)
                | ("match", 1)
                | ("match", 2)
                | ("match", 3)
                | ("match_object", 1)
                | ("match_object", 2)
                | ("match_object", 3)
                | ("match_spec_compile", 1)
                | ("match_spec_run_r", 3)
                | ("member", 2)
                | ("new", 2)
                | ("next", 2)
                | ("next_lookup", 2)
                | ("prev", 2)
                | ("prev_lookup", 2)
                | ("rename", 2)
                | ("safe_fixtable", 2)
                | ("select", 1)
                | ("select", 2)
                | ("select", 3)
                | ("select_count", 2)
                | ("select_replace", 2)
                | ("select_reverse", 1)
                | ("select_reverse", 2)
                | ("select_reverse", 3)
                | ("setopts", 2)
                | ("slot", 2)
                | ("take", 2)
                | ("update_counter", 3)
                | ("update_counter", 4)
                | ("update_element", 3)
                | ("update_element", 4)
                | ("whereis", 1)),
            "file" => matches!((function, arity),
                ("native_name_encoding", 0)),
            "io" => matches!((function, arity),
                ("printable_range", 0)),
            "lists" => matches!((function, arity),
                ("keyfind", 3)
                | ("keymember", 3)
                | ("keysearch", 3)
                | ("member", 2)
                | ("reverse", 2)),
            "maps" => matches!((function, arity),
                ("find", 2)
                | ("from_keys", 2)
                | ("from_list", 1)
                | ("get", 2)
                | ("is_key", 2)
                | ("keys", 1)
                | ("merge", 2)
                | ("put", 3)
                | ("remove", 2)
                | ("take", 2)
                | ("update", 3)
                | ("values", 1)),
            "math" => matches!((function, arity),
                ("acos", 1)
                | ("acosh", 1)
                | ("asin", 1)
                | ("asinh", 1)
                | ("atan", 1)
                | ("atan2", 2)
                | ("atanh", 1)
                | ("ceil", 1)
                | ("cos", 1)
                | ("cosh", 1)
                | ("erf", 1)
                | ("erfc", 1)
                | ("exp", 1)
                | ("floor", 1)
                | ("fmod", 2)
                | ("log", 1)
                | ("log10", 1)
                | ("log2", 1)
                | ("pow", 2)
                | ("sin", 1)
                | ("sinh", 1)
                | ("sqrt", 1)
                | ("tan", 1)
                | ("tanh", 1)),
            "net_kernel" => matches!((function, arity),
                ("dflag_unicode_io", 1)),
            "os" => matches!((function, arity),
                ("env", 0)
                | ("getenv", 1)
                | ("getpid", 0)
                | ("perf_counter", 0)
                | ("putenv", 2)
                | ("set_signal", 2)
                | ("system_time", 0)
                | ("system_time", 1)
                | ("timestamp", 0)
                | ("unsetenv", 1)),
            "re" => matches!((function, arity),
                ("compile", 1)
                | ("compile", 2)
                | ("import", 1)
                | ("inspect", 2)
                | ("internal_run", 4)
                | ("run", 2)
                | ("run", 3)
                | ("version", 0)),
            "records" => matches!((function, arity),
                ("create", 4)
                | ("get", 2)
                | ("get_definition", 2)
                | ("get_field_names", 1)
                | ("get_module", 1)
                | ("get_name", 1)
                | ("is_exported", 1)
                | ("update", 4)),
            "string" => matches!((function, arity),
                ("list_to_float", 1)),
            "unicode" => matches!((function, arity),
                ("bin_is_7bit", 1)
                | ("characters_to_binary", 2)
                | ("characters_to_list", 2)),
            _ => false,
        }
    }
}

// The tcp_inet and udp_inet port drivers behind OTP's prim_inet, following the
// protocol in kernel/src/inet_int.hrl. Everything above it is OTP's own code.
// Socket constants and address layouts are those of Linux.
pub mod inet_drv {
    use crate::packet_parser::{self as packet, Length, Packet};
    use crate::port_program::{self, Program, Resolver};
    use crate::*;
    use std::collections::HashSet;
    use std::ffi::{c_char, c_int, c_void, CStr, CString};
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

    #[repr(C)]
    struct PollFd { fd: c_int, events: i16, revents: i16 }
    #[repr(C)]
    struct IfAddrs { next: *mut IfAddrs, name: *const c_char, flags: u32, addr: *const u8, mask: *const u8, other: *const u8, data: *const c_void }
    #[repr(C)]
    struct Servent { name: *const c_char, aliases: *const c_void, port: c_int, proto: *const c_char }

    extern "C" {
        fn socket(domain: c_int, kind: c_int, proto: c_int) -> c_int;
        fn bind(fd: c_int, addr: *const u8, len: u32) -> c_int;
        fn listen(fd: c_int, backlog: c_int) -> c_int;
        fn accept4(fd: c_int, addr: *mut u8, len: *mut u32, flags: c_int) -> c_int;
        fn connect(fd: c_int, addr: *const u8, len: u32) -> c_int;
        fn getsockname(fd: c_int, addr: *mut u8, len: *mut u32) -> c_int;
        fn getpeername(fd: c_int, addr: *mut u8, len: *mut u32) -> c_int;
        fn setsockopt(fd: c_int, level: c_int, name: c_int, val: *const u8, len: u32) -> c_int;
        fn getsockopt(fd: c_int, level: c_int, name: c_int, val: *mut u8, len: *mut u32) -> c_int;
        fn recvfrom(fd: c_int, buf: *mut u8, len: usize, flags: c_int, addr: *mut u8, alen: *mut u32) -> isize;
        fn sendto(fd: c_int, buf: *const u8, len: usize, flags: c_int, addr: *const u8, alen: u32) -> isize;
        fn write(fd: c_int, buf: *const c_void, len: usize) -> isize;
        fn shutdown(fd: c_int, how: c_int) -> c_int;
        fn poll(fds: *mut PollFd, n: usize, timeout: c_int) -> c_int;
        fn gethostname(buf: *mut u8, len: usize) -> c_int;
        fn getservbyname(name: *const c_char, proto: *const c_char) -> *const Servent;
        fn getservbyport(port: c_int, proto: *const c_char) -> *const Servent;
        fn getifaddrs(out: *mut *mut IfAddrs) -> c_int;
        fn freeifaddrs(p: *mut IfAddrs);
    }

    const SOCK_FLAGS: c_int = 0o4000 | 0o2000000; // SOCK_NONBLOCK | SOCK_CLOEXEC
    const MSG_NOSIGNAL: c_int = 0x4000;
    const POLLIN: i16 = 1;
    const POLLOUT: i16 = 4;
    const EINTR: i32 = 4;
    const EAGAIN: i32 = 11;
    const EINPROGRESS: i32 = 115;
    const MAGIC: i128 = 0x03f1_a300;
    const READ_CHUNK: usize = 65536;
    const MAX_PACKET: usize = 0x400_0000;

    type Reply = Result<Vec<u8>, &'static str>;

    fn errno() -> i32 { std::io::Error::last_os_error().raw_os_error().unwrap_or(0) }
    /// Error names as in erl_posix_str.c.
    pub fn posix(e: i32) -> &'static str {
        match e {
            1 => "eperm", 2 => "enoent", 3 => "esrch", 4 => "eintr", 5 => "eio", 6 => "enxio", 7 => "e2big", 8 => "enoexec",
            9 => "ebadf", 10 => "echild", 11 => "eagain", 12 => "enomem", 13 => "eacces", 14 => "efault", 15 => "enotblk",
            16 => "ebusy", 17 => "eexist", 18 => "exdev", 19 => "enodev", 20 => "enotdir", 21 => "eisdir", 22 => "einval",
            23 => "enfile", 24 => "emfile", 25 => "enotty", 26 => "etxtbsy", 27 => "efbig", 28 => "enospc", 29 => "espipe",
            30 => "erofs", 31 => "emlink", 32 => "epipe", 33 => "edom", 34 => "erange", 35 => "edeadlk", 36 => "enametoolong",
            37 => "enolck", 38 => "enosys", 39 => "enotempty", 40 => "eloop", 71 => "eproto", 75 => "eoverflow",
            84 => "eilseq", 88 => "enotsock", 89 => "edestaddrreq", 90 => "emsgsize", 91 => "eprototype",
            92 => "enoprotoopt", 93 => "eprotonosupport", 94 => "esocktnosupport", 95 => "enotsup", 96 => "epfnosupport",
            97 => "eafnosupport", 98 => "eaddrinuse", 99 => "eaddrnotavail", 100 => "enetdown", 101 => "enetunreach",
            102 => "enetreset", 103 => "econnaborted", 104 => "econnreset", 105 => "enobufs", 106 => "eisconn",
            107 => "enotconn", 108 => "eshutdown", 109 => "etoomanyrefs", 110 => "etimedout", 111 => "econnrefused",
            112 => "ehostdown", 113 => "ehostunreach", 114 => "ealready", 115 => "einprogress", 116 => "estale",
            122 => "edquot", _ => "unknown",
        }
    }
    fn last() -> &'static str { posix(errno()) }
    fn be32(b: &[u8]) -> Option<u32> { Some(u32::from_be_bytes(b.get(..4)?.try_into().ok()?)) }
    fn deadline(ms: u32) -> Option<Instant> { (ms != u32::MAX).then(|| Instant::now() + Duration::from_millis(ms.into())) }

    #[derive(Clone, Copy, PartialEq)]
    enum Active { Passive, Always, Once, Multi(i32) }

    #[derive(Clone)]
    struct Opts {
        active: Active, binary: bool, packet: Packet, header: usize, deliver: u32, exit_on_close: bool,
        high: usize, low: usize, msgq: (u32, u32), send_timeout: u32, send_timeout_close: bool, delay_send: bool,
        packet_size: usize, buffer: usize, read_packets: u32, show_reset: bool, delimiter: u32,
        read_ahead: bool, non_block_send: bool, debug: bool,
    }

    #[derive(PartialEq)]
    enum Kind { Tcp, Udp, Program, Other }
    enum Wait { Accept, Recv(usize) }
    struct Request { pid: u64, seq: u16, wait: Wait, deadline: Option<Instant> }
    struct Connect { pid: u64, seq: u16, deadline: Option<Instant> }
    struct SendFile { pid: u64, file: File, offset: u64, left: u64, sent: u64 }
    struct Sender { pid: u64, reference: Term, deadline: Option<Instant> }

    #[derive(Default)]
    struct Stats { count: u64, max: usize, avg: f64, dev: f64, bytes: u64 }
    impl Stats {
        fn add(&mut self, n: usize) {
            self.count += 1;
            self.max = self.max.max(n);
            self.bytes += n as u64;
            let k = self.count as f64;
            self.avg += (n as f64 - self.avg) / k;
            self.dev += ((n as f64 - self.avg).abs() - self.dev) / k;
        }
    }

    /// The files of ram_file.erl (ram_file_drv.c).
    #[derive(Default)]
    struct RamFile { flags: u32, data: Vec<u8>, at: usize }
    impl RamFile {
        /// Header bytes and data, or an error name. None: no answer.
        fn command(&mut self, b: &[u8]) -> Option<Result<(Vec<u8>, Option<Vec<u8>>), &'static str>> {
            let (op, b) = b.split_first()?;
            let int = |i: usize| be32(b.get(i * 4..).unwrap_or(&[])).unwrap_or(0) as i32;
            let number = |n: usize| Ok((vec![3, (n >> 24) as u8, (n >> 16) as u8, (n >> 8) as u8, n as u8], None));
            let block = |d: &[u8]| Ok(([&[2][..], &(d.len() as u32).to_be_bytes()].concat(), Some(d.to_vec())));
            let position = |n: i32| usize::try_from(n).map_err(|_| "einval");
            let (read, write) = (self.flags & 1 != 0, self.flags & 2 != 0);
            Some(match op {
                1 => { (self.flags, self.data, self.at) = (int(0) as u32, b.get(4..).unwrap_or(&[]).to_vec(), 0); number(0) }
                2 | 17 => (|| {
                    let (at, len) = if *op == 2 { (self.at, int(0)) } else { (position(int(0))?, int(1)) };
                    if !read { return Err("ebadf"); }
                    let from = at.min(self.data.len());
                    let to = from.saturating_add(position(len)?).min(self.data.len());
                    if *op == 2 { self.at += to - from; }
                    block(&self.data[from..to])
                })(),
                3 => (|| {
                    if self.flags == 0 { return Err("ebadf"); }
                    let base = match int(1) { 0 => 0, 1 => self.at, 2 => self.data.len(), _ => return Err("einval") };
                    self.at = usize::try_from(base as i64 + int(0) as i64).map_err(|_| "einval")?;
                    number(self.at)
                })(),
                4 | 18 => (|| {
                    let (at, new) = if *op == 4 { (self.at, b) } else { (position(int(0))?, b.get(4..).unwrap_or(&[])) };
                    if !write { return Err("ebadf"); }
                    let end = at + new.len();
                    if end > self.data.len() { self.data.resize(end, 0); }
                    self.data[at..end].copy_from_slice(new);
                    if *op == 4 { self.at = end; }
                    number(new.len())
                })(),
                14 if !write => Err("eacces"),
                14 => { self.data.resize(self.at, 0); Ok((vec![0], None)) }
                9 | 19 | 38 | 39 => if self.flags == 0 { Err("ebadf") } else { Ok((vec![0], None)) },
                30 => block(&self.data),
                37 => number(self.data.len()),
                _ => return None,
            })
        }
    }

    pub struct Sock {
        kind: Kind, program: Option<Program>, name: String, owner: u64, links: Vec<u64>, monitors: Vec<(u64, u64)>,
        fd: Option<OwnedFd>, family: u8, opts: Opts,
        bound: bool, listening: bool, connected: bool, read_closed: bool, write_failed: bool, shut: Option<c_int>,
        connect: Option<Connect>, requests: VecDeque<Request>, senders: VecDeque<Sender>, sendfile: Option<SendFile>, empty_subs: Vec<u64>,
        ram_file: Option<RamFile>, input: Vec<u8>, headers: bool, output: VecDeque<u8>, received: Stats, sent: Stats, seq: u16,
    }

    impl Sock {
        fn new(kind: Kind, name: &str, owner: u64) -> Self {
                    Self {
                kind, program: None, name: name.into(), owner, links: vec![owner], monitors: vec![], fd: None, family: 1,
                opts: Opts {
                    active: Active::Always, binary: false, packet: Packet::Raw, header: 0, deliver: 1, exit_on_close: true,
                    high: 8192, low: 4096, msgq: (8192, 4096), send_timeout: u32::MAX, send_timeout_close: false,
                    delay_send: false, packet_size: 0, buffer: 9216, read_packets: 5, show_reset: false, delimiter: 10,
                    read_ahead: true, non_block_send: false, debug: false,
                },
                bound: false, listening: false, connected: false, read_closed: false, write_failed: false, shut: None,
                connect: None, requests: VecDeque::new(), senders: VecDeque::new(), sendfile: None, empty_subs: vec![],
                ram_file: None, input: vec![], headers: false, output: VecDeque::new(), received: Stats::default(), sent: Stats::default(), seq: 0,
            }
        }
        fn raw(&self) -> Result<c_int, &'static str> { self.fd.as_ref().map(|f| f.as_raw_fd()).ok_or("einval") }
        fn next_seq(&mut self) -> u16 { self.seq = self.seq.wrapping_add(1); self.seq }
        fn wants_input(&self) -> bool {
            self.fd.is_some() && !self.read_closed && match self.kind {
                Kind::Tcp if self.listening => !self.requests.is_empty(),
                Kind::Tcp => self.connected && (self.opts.active != Active::Passive || !self.requests.is_empty()),
                Kind::Udp => self.bound && (self.opts.active != Active::Passive || !self.requests.is_empty()),
                Kind::Program | Kind::Other => false,
            }
        }
        /// Account for one active-mode message. True when {tcp|udp}_passive is due.
        fn used_active(&mut self) -> bool {
            match self.opts.active {
                Active::Once => self.opts.active = Active::Passive,
                Active::Multi(n) if n <= 1 => { self.opts.active = Active::Passive; return true; }
                Active::Multi(n) => self.opts.active = Active::Multi(n - 1),
                _ => {}
            }
            false
        }
        fn data(&self, b: &[u8]) -> Term { with_header(b, self.opts.header, self.opts.binary) }

        /// Write queued output. Err means the peer can no longer receive.
        fn flush(&mut self) -> Result<(), i32> {
            let Some(fd) = self.fd.as_ref().map(|f| f.as_raw_fd()) else { return Ok(()) };
            flush(fd, &mut self.output)?;
            if self.output.is_empty() {
                if let Some(how) = self.shut.take() { unsafe { shutdown(fd, how); } }
            }
            Ok(())
        }
    }

    fn with_header(b: &[u8], header: usize, binary: bool) -> Term {
        if !binary || header == 0 { return packet::data(b, binary); }
        let n = header.min(b.len());
        b[..n].iter().rev().fold(packet::data(&b[n..], true), |t, c| Term::cons(Term::Int(*c as i128), t))
    }

    fn flush(fd: c_int, out: &mut VecDeque<u8>) -> Result<(), i32> {
        while !out.is_empty() {
            let part = out.as_slices().0;
            let n = unsafe { write(fd, part.as_ptr().cast(), part.len()) }; // SIGPIPE is ignored by std
            if n >= 0 { out.drain(..n as usize); continue; }
            match errno() { EINTR => {} EAGAIN => break, e => return Err(e) }
        }
        Ok(())
    }

    // ---- Addresses ----------------------------------------------------------

    /// Decode a driver address into a sockaddr and return the bytes that follow.
    fn address(family: u8, b: &[u8]) -> Result<(Vec<u8>, &[u8]), &'static str> {
        let Some(&tag) = b.first() else { return Err("einval") };
        if tag == 5 {
            let n = *b.get(1).ok_or("einval")? as usize;
            let path = b.get(2..2 + n).ok_or("einval")?;
            if n > 107 { return Err("einval"); }
            let mut out = 1u16.to_ne_bytes().to_vec();
            out.extend(path);
            if n > 0 && path[0] != 0 { out.push(0); }
            return Ok((out, &b[2 + n..]));
        }
        let port = b.get(1..3).ok_or("einval")?;
        let v4 = |ip: &[u8]| { let mut v = 2u16.to_ne_bytes().to_vec(); v.extend(port); v.extend(ip); v.extend([0; 8]); v };
        let v6 = |ip: &[u8], flow: &[u8], scope: u32| {
            let mut v = 10u16.to_ne_bytes().to_vec();
            v.extend(port); v.extend(flow); v.extend(ip); v.extend(scope.to_ne_bytes());
            v
        };
        let mut one = [0u8; 16];
        one[15] = 1;
        match (tag, family) {
            (1, 1) => Ok((v4(b.get(3..7).ok_or("einval")?), &b[7..])),
            (2, 2) => {
                let ip = b.get(3..19).ok_or("einval")?;
                Ok((v6(ip, b.get(19..23).ok_or("einval")?, be32(b.get(23..).unwrap_or(&[])).ok_or("einval")?), &b[27..]))
            }
            (3, 1) => Ok((v4(&[0; 4]), &b[3..])),
            (4, 1) => Ok((v4(&[127, 0, 0, 1]), &b[3..])),
            (3, 2) => Ok((v6(&[0; 16], &[0; 4], 0), &b[3..])),
            (4, 2) => Ok((v6(&one, &[0; 4], 0), &b[3..])),
            (1 | 2, _) => Err("eafnosupport"),
            _ => Err("einval"),
        }
    }

    fn encode_address(sa: &[u8]) -> Vec<u8> {
        match (sa.len() >= 2).then(|| u16::from_ne_bytes([sa[0], sa[1]])) {
            Some(2) if sa.len() >= 8 => [&[1], &sa[2..8]].concat(),
            Some(10) if sa.len() >= 24 => [&[2], &sa[2..4], &sa[8..24]].concat(),
            Some(1) => {
                let mut path = &sa[2..];
                if path.first() != Some(&0) { path = &path[..path.iter().position(|c| *c == 0).unwrap_or(path.len())]; }
                [&[5, path.len() as u8], path].concat()
            }
            _ => vec![0],
        }
    }

    fn read_address(fd: c_int, f: unsafe extern "C" fn(c_int, *mut u8, *mut u32) -> c_int) -> Reply {
        let (mut buf, mut len) = ([0u8; 128], 128u32);
        if unsafe { f(fd, buf.as_mut_ptr(), &mut len) } < 0 { return Err(last()); }
        Ok(encode_address(&buf[..(len as usize).min(128)]))
    }

    /// {IP, Port} terms for a {udp, S, IP, Port, Data} message.
    fn address_terms(vm: &mut Vm, enc: &[u8]) -> (Term, Term) {
        let int = |n: u16| Term::Int(n.into());
        let pair = |b: &[u8]| u16::from_be_bytes([b[0], b[1]]);
        match enc[0] {
            1 => (Term::tuple(enc[3..7].iter().map(|b| int(*b as u16)).collect()), int(pair(&enc[1..]))),
            2 => (Term::tuple(enc[3..19].chunks(2).map(|c| int(pair(c))).collect()), int(pair(&enc[1..]))),
            5 => (Term::tuple(vec![Term::Atom(vm.intern("local")), packet::data(&enc[2..], true)]), int(0)),
            _ => (Term::tuple(vec![Term::Atom(vm.intern("unspec")), packet::data(&[], true)]), int(0)),
        }
    }

    // ---- Options ------------------------------------------------------------

    /// Kernel options holding one int: (level, name, errors are reported).
    fn int_option(opt: u8, family: u8) -> Option<(c_int, c_int, bool)> {
        let v6 = family == 2;
        Some(match opt {
            0 => (1, 2, false), 1 => (1, 9, false), 2 => (1, 5, false), 4 => (1, 6, false), 6 => (1, 7, false),
            7 => (1, 8, false), 8 => (1, 12, true), 9 => (0, 1, true), 10 => (6, 1, false),
            12 => if v6 { (41, 18, false) } else { (0, 33, false) },
            13 => if v6 { (41, 19, false) } else { (0, 34, false) },
            16 => (41, 26, false), 17 | 18 => (1, 15, false), 41 => (41, 67, true), 46 => (0, 2, true),
            48 => (6, 3, false), 51 => (6, 6, true), 52 => (6, 4, true), 53 => (6, 5, true), 54 => (6, 18, true),
            _ => return None,
        })
    }

    fn set_raw(fd: c_int, level: c_int, name: c_int, val: &[u8]) -> Result<(), &'static str> {
        if unsafe { setsockopt(fd, level, name, val.as_ptr(), val.len() as u32) } < 0 { Err(last()) } else { Ok(()) }
    }
    fn get_raw(fd: c_int, level: c_int, name: c_int, size: usize) -> Result<Vec<u8>, &'static str> {
        let (mut buf, mut len) = (vec![0u8; size.max(1)], size as u32);
        if unsafe { getsockopt(fd, level, name, buf.as_mut_ptr(), &mut len) } < 0 { return Err(last()); }
        buf.truncate(len as usize);
        Ok(buf)
    }
    fn get_int(fd: c_int, level: c_int, name: c_int) -> Result<i32, &'static str> {
        Ok(i32::from_ne_bytes(get_raw(fd, level, name, 4)?.try_into().map_err(|_| "einval")?))
    }

    impl Sock {
        /// Apply encoded options. True when an {active, N} count reached zero.
        fn set_options(&mut self, mut b: &[u8]) -> Result<bool, &'static str> {
            let mut passive = false;
            while let Some((&opt, rest)) = b.split_first() {
                let val = be32(rest).ok_or("einval")?;
                let mut used = 4;
                let flag = val != 0;
                let o = &mut self.opts;
                match opt {
                    20 => o.buffer = (val as usize).max(1),
                    21 => o.header = val as usize,
                    22 => match val {
                        0 => o.active = Active::Passive,
                        1 => o.active = Active::Always,
                        2 => o.active = Active::Once,
                        _ => {
                            let n = i16::from_be_bytes(rest.get(4..6).ok_or("einval")?.try_into().unwrap()) as i32;
                            used = 6;
                            let n = if let Active::Multi(m) = o.active { m + n } else { n };
                            if !(-32768..=32767).contains(&n) { return Err("einval"); }
                            o.active = if n > 0 { Active::Multi(n) } else { passive = true; Active::Passive };
                        }
                    },
                    23 => { o.packet = Packet::from_code(val).ok_or("einval")?; self.headers = false; }
                    24 => o.binary = val == 1,
                    25 => o.deliver = val,
                    26 => o.exit_on_close = flag,
                    27 => o.high = val as usize,
                    28 => o.low = val as usize,
                    30 => o.send_timeout = val,
                    31 => o.delay_send = flag,
                    32 => o.packet_size = val as usize,
                    33 => o.read_packets = val.max(1),
                    35 => o.send_timeout_close = flag,
                    36 => o.msgq.0 = val,
                    37 => o.msgq.1 = val,
                    39 => o.show_reset = flag,
                    40 => o.delimiter = val,
                    49 => o.read_ahead = flag,
                    50 => o.non_block_send = flag,
                    99 => o.debug = flag,
                    19 => {}
                    3 => {
                        let secs = be32(&rest[4..]).ok_or("einval")?;
                        used = 8;
                        let _ = set_raw(self.raw()?, 1, 13, &[(val as i32).to_ne_bytes(), (secs as i32).to_ne_bytes()].concat());
                    }
                    11 => {
                        let fd = self.raw()?;
                        if self.family == 2 { let _ = set_raw(fd, 41, 17, &val.to_ne_bytes()); } else { let _ = set_raw(fd, 0, 32, &rest[..4]); }
                    }
                    14 | 15 => {
                        let fd = self.raw()?;
                        let index = be32(&rest[4..]).ok_or("einval")?.to_ne_bytes();
                        if val == 1 {
                            let ips = rest.get(8..16).ok_or("einval")?;
                            used = 16;
                            set_raw(fd, 0, if opt == 14 { 35 } else { 36 }, &[ips, &index].concat())?;
                        } else {
                            let ip = rest.get(8..24).ok_or("einval")?;
                            used = 24;
                            set_raw(fd, 41, if opt == 14 { 20 } else { 21 }, &[ip, &index].concat())?;
                        }
                    }
                    34 => {
                        let (name, len) = (be32(&rest[4..]).ok_or("einval")?, be32(rest.get(8..).unwrap_or(&[])).ok_or("einval")? as usize);
                        let data = rest.get(12..12 + len).ok_or("einval")?;
                        used = 12 + len;
                        set_raw(self.raw()?, val as i32, name as i32, data)?;
                    }
                    42 => {
                        let name = rest.get(4..4 + val as usize).ok_or("einval")?;
                        used = 4 + val as usize;
                        set_raw(self.raw()?, 1, 25, name)?;
                    }
                    _ => {
                        let (level, name, report) = int_option(opt, self.family).ok_or("einval")?;
                        if opt == 7 { self.opts.buffer = self.opts.buffer.max(val as usize); }
                        let r = set_raw(self.raw()?, level, name, &(val as i32).to_ne_bytes());
                        if report { r?; }
                    }
                }
                b = rest.get(used..).ok_or("einval")?;
            }
            Ok(passive)
        }

        fn get_options(&self, mut b: &[u8]) -> Reply {
            let mut out = vec![];
            while let Some((&opt, rest)) = b.split_first() {
                b = rest;
                let o = &self.opts;
                let val = match opt {
                    20 => o.buffer as u32,
                    21 => o.header as u32,
                    22 => match o.active {
                        Active::Passive => 0,
                        Active::Always => 1,
                        Active::Once => 2,
                        Active::Multi(n) => { out.extend([22, 0, 0, 0, 3]); out.extend((n as i16).to_be_bytes()); continue; }
                    },
                    23 => o.packet as u32,
                    24 => o.binary as u32,
                    25 => o.deliver,
                    26 => o.exit_on_close as u32,
                    27 => o.high as u32,
                    28 => o.low as u32,
                    30 => o.send_timeout,
                    31 => o.delay_send as u32,
                    32 => o.packet_size as u32,
                    33 => o.read_packets,
                    35 => o.send_timeout_close as u32,
                    36 => o.msgq.0,
                    37 => o.msgq.1,
                    39 => o.show_reset as u32,
                    40 => o.delimiter,
                    49 => o.read_ahead as u32,
                    50 => o.non_block_send as u32,
                    99 => o.debug as u32,
                    3 => {
                        let Ok(v) = get_raw(self.raw()?, 1, 13, 8) else { continue };
                        out.push(3);
                        for c in v.chunks(4) { out.extend(i32::from_ne_bytes(c.try_into().unwrap()).to_be_bytes()); }
                        continue;
                    }
                    34 => {
                        let head = rest.get(..9).ok_or("einval")?;
                        let (level, name, n) = (be32(head).unwrap() as i32, be32(&head[4..]).unwrap() as i32, be32(&rest[9..]).ok_or("einval")? as usize);
                        let (init, used) = if head[8] == 1 { (rest.get(13..13 + n).ok_or("einval")?, 13 + n) } else { (&[][..], 13) };
                        b = &rest[used..];
                        if n > 0xffff { return Err("einval"); }
                        let mut buf = vec![0u8; n.max(1)];
                        buf[..init.len()].copy_from_slice(init);
                        let mut len = n as u32;
                        if unsafe { getsockopt(self.raw()?, level, name, buf.as_mut_ptr(), &mut len) } < 0 { continue; }
                        out.push(34);
                        out.extend(&head[..8]);
                        out.extend(len.to_be_bytes());
                        out.extend(&buf[..len as usize]);
                        continue;
                    }
                    42 => {
                        let Ok(v) = get_raw(self.raw()?, 1, 25, 16) else { continue };
                        let v = v.strip_suffix(&[0]).unwrap_or(&v);
                        out.push(42);
                        out.extend((v.len() as u32).to_be_bytes());
                        out.extend(v);
                        continue;
                    }
                    _ => {
                        let Some((level, name, _)) = int_option(opt, self.family) else { continue };
                        match get_int(self.raw()?, level, name) { Ok(v) => v as u32, Err(_) => continue }
                    }
                };
                out.push(opt);
                out.extend(val.to_be_bytes());
            }
            Ok(out)
        }

        fn statistics(&self, b: &[u8]) -> Reply {
            let mut out = vec![];
            for &k in b {
                let v = match k {
                    1 => self.received.count, 2 => self.received.max as u64, 3 => self.received.avg as u64, 4 => self.received.dev as u64,
                    5 => self.sent.count, 6 => self.sent.max as u64, 7 => self.sent.avg as u64, 8 => self.output.len() as u64,
                    9 => { out.push(9); out.extend(self.received.bytes.to_be_bytes()); continue; }
                    10 => { out.push(10); out.extend(self.sent.bytes.to_be_bytes()); continue; }
                    _ => return Err("einval"),
                };
                out.push(k);
                out.extend((v as u32).to_be_bytes());
            }
            Ok(out)
        }

        fn status(&self) -> u32 {
            let accepting = self.listening && !self.requests.is_empty();
            [(self.fd.is_some(), 0x01), (self.bound, 0x02), (self.connected, 0x04), (self.listening, 0x08),
             (self.connect.is_some(), 0x10), (accepting, 0x20), (self.output.len() >= self.opts.high, 0x80)]
                .iter().filter(|(on, _)| *on).map(|(_, bit)| bit).sum()
        }
    }

    // ---- Interfaces and services --------------------------------------------

    struct Interface { name: Vec<u8>, opts: Vec<(u8, Vec<u8>)> }

    fn interfaces() -> Result<Vec<Interface>, &'static str> {
        // sockaddr option value: family tag followed by the IP bytes.
        let ip = |p: *const u8| -> Option<Vec<u8>> {
            if p.is_null() { return None; }
            unsafe {
                match u16::from_ne_bytes([*p, *p.add(1)]) {
                    2 => Some([&[1], std::slice::from_raw_parts(p.add(4), 4)].concat()),
                    10 => Some([&[2], std::slice::from_raw_parts(p.add(8), 16)].concat()),
                    _ => None,
                }
            }
        };
        let mut head = std::ptr::null_mut();
        if unsafe { getifaddrs(&mut head) } < 0 { return Err(last()); }
        let (mut out, mut p) = (vec![], head);
        while !p.is_null() {
            let i = unsafe { &*p };
            p = i.next;
            let bits = [(0x1, 0x1), (0x2, 0x2), (0x8, 0x4), (0x10, 0x8), (0x40, 0x10), (0x1000, 0x20)];
            let flags: u32 = bits.iter().filter(|(os, _)| i.flags & os != 0).map(|(_, otp)| otp).sum();
            let mut opts = vec![(6, flags.to_be_bytes().to_vec())];
            if let Some(a) = ip(i.addr) {
                opts.push((1, a));
                if let Some(m) = ip(i.mask) { opts.push((5, m)); }
                if let Some(o) = ip(i.other) {
                    if i.flags & 0x10 != 0 { opts.push((3, o)); } else if i.flags & 0x2 != 0 { opts.push((2, o)); }
                }
            } else if !i.addr.is_null() && unsafe { *(i.addr as *const u16) } == 17 {
                let mac = unsafe { std::slice::from_raw_parts(i.addr.add(12), (*i.addr.add(11)).min(8) as usize) };
                if !mac.is_empty() { opts.push((7, [&(mac.len() as u16).to_be_bytes()[..], mac].concat())); }
            }
            out.push(Interface { name: unsafe { CStr::from_ptr(i.name) }.to_bytes().to_vec(), opts });
        }
        unsafe { freeifaddrs(head) };
        Ok(out)
    }

    fn interface_get(b: &[u8]) -> Reply {
        let n = *b.first().ok_or("einval")? as usize;
        let (name, wanted) = b.get(1..).filter(|r| r.len() >= n).ok_or("einval")?.split_at(n);
        let all: Vec<_> = interfaces()?.into_iter().filter(|i| i.name == name).collect();
        let mut out = vec![];
        for &opt in wanted {
            if opt == 4 {
                let path = format!("/sys/class/net/{}/mtu", String::from_utf8_lossy(name));
                let Some(mtu) = fs::read_to_string(path).ok().and_then(|s| s.trim().parse::<u32>().ok()) else { continue };
                out.push(4);
                out.extend(mtu.to_be_bytes());
            } else if let Some((_, v)) = all.iter().flat_map(|i| &i.opts).find(|(k, v)| *k == opt && !(matches!(opt, 1 | 2 | 3 | 5) && v[0] != 1)) {
                out.push(opt);
                out.extend(v);
            } else if opt == 2 && all.iter().any(|i| i.opts.iter().any(|(k, v)| *k == 1 && v[0] == 1)) {
                out.extend([2, 1, 0, 0, 0, 0]);
            }
        }
        Ok(out)
    }

    fn host_name() -> Reply {
        let mut buf = vec![0u8; 256];
        if unsafe { gethostname(buf.as_mut_ptr(), 256) } < 0 { return Err(last()); }
        buf.truncate(buf.iter().position(|c| *c == 0).unwrap_or(256));
        Ok(buf)
    }
    fn counted(b: &[u8]) -> Result<(CString, &[u8]), &'static str> {
        let n = *b.first().ok_or("einval")? as usize;
        let s = b.get(1..1 + n).ok_or("einval")?;
        Ok((CString::new(s).map_err(|_| "einval")?, &b[1 + n..]))
    }
    fn service_port(b: &[u8]) -> Reply {
        let (name, rest) = counted(b)?;
        let (proto, _) = counted(rest)?;
        let s = unsafe { getservbyname(name.as_ptr(), proto.as_ptr()).as_ref() }.ok_or("einval")?;
        Ok((s.port as u16).to_ne_bytes().to_vec())
    }
    fn service_name(b: &[u8]) -> Reply {
        let port = u16::from_ne_bytes(b.get(..2).ok_or("einval")?.try_into().unwrap());
        let (proto, _) = counted(&b[2..])?;
        let s = unsafe { getservbyport(port.into(), proto.as_ptr()).as_ref() }.ok_or("einval")?;
        Ok(unsafe { CStr::from_ptr(s.name) }.to_bytes().to_vec())
    }

    // ---- Port interface -----------------------------------------------------

    pub const PORT_ITEMS: &[&str] = &[
        "name", "connected", "links", "id", "input", "output", "queue_size", "monitors", "monitored_by",
        "locking", "parallelism", "memory", "os_pid", "registered_name",
    ];

    #[derive(Default)]
    pub struct Driver {
        /// Closed ports whose queued output is still being written.
        flushing: Vec<(OwnedFd, VecDeque<u8>)>,
        /// Programs of closed ports, kept until they can be reaped.
        children: Vec<std::process::Child>,
        resolver: Resolver,
    }

    impl Vm {
        fn atom(&mut self, s: &str) -> Term { Term::Atom(self.intern(s)) }
        fn error(&mut self, reason: &str) -> Term { Term::tuple(vec![self.atom("error"), self.atom(reason)]) }
        fn port_msg(&mut self, pid: u64, tag: &str, id: u64, rest: Vec<Term>) {
            let mut v = vec![self.atom(tag), Term::Port(id)];
            v.extend(rest);
            let _ = self.send_msg(&Term::Pid(pid), Term::tuple(v));
        }
        fn inet_async(&mut self, id: u64, pid: u64, seq: u16, result: Term) {
            self.port_msg(pid, "inet_async", id, vec![Term::Int(seq.into()), result]);
        }
        fn alive(&self, pid: u64) -> bool {
            self.pid_to_idx.get(&pid).is_some_and(|&i| !matches!(self.procs[i].state, ProcState::Exited(_)))
        }

        /// erlang:open_port/2.
        pub fn open_port(&mut self, pid: u64, spec: &Term, opts: &[Term]) -> Result<Term, Exc> {
            let badarg = "badarg";
            let Term::Tuple(v) = spec else { return Err(self.make_error(badarg)) };
            let [Term::Atom(how), what] = &v[..] else { return Err(self.make_error(badarg)) };
            let how = self.atoms.get(*how).to_string();
            let driver = match kylix_bif::term_to_utf8_string(what).as_deref() {
                Ok("tcp_inet") => Some(Kind::Tcp),
                Ok("udp_inet") => Some(Kind::Udp),
                Ok("ram_file_drv") => Some(Kind::Other),
                _ => None,
            };
            let sock = match (how.as_str(), driver) {
                ("spawn" | "spawn_driver", Some(kind)) => {
                    let name = match kind { Kind::Tcp => "tcp_inet", Kind::Udp => "udp_inet", _ => "ram_file_drv" };
                    let mut s = Sock::new(kind, name, pid);
                    if s.kind == Kind::Other {
                        s.opts.binary = opts.iter().any(|o| matches!(o, Term::Atom(a) if self.atoms.get(*a) == "binary"));
                        s.ram_file = Some(RamFile::default());
                    }
                    Ok(s)
                }
                ("spawn" | "spawn_executable", _) => port_program::prepare(self, how == "spawn_executable", what, opts).and_then(|p| p.start()).map(|p| {
                    let mut s = Sock::new(Kind::Program, &kylix_bif::term_to_utf8_string(what).unwrap_or_default(), pid);
                    s.program = Some(p);
                    s
                }),
                _ => Err(badarg),
            };
            match sock {
                Ok(s) => {
                    let id = self.next_port;
                    self.next_port += 1;
                    self.sockets.insert(id, s);
                    Ok(Term::Port(id))
                }
                Err(e) => Err(self.make_error(e)),
            }
        }

        /// Port ! {Owner, {command, Data} | close | {connect, Pid}}
        pub fn port_message(&mut self, id: u64, msg: &Term) {
            let Term::Tuple(v) = msg else { return };
            let [Term::Pid(from), request] = &v[..] else { return };
            if !self.sockets.get(&id).is_some_and(|s| s.owner == *from) { return; }
            match request {
                Term::Atom(a) if self.atoms.get(*a) == "close" => {
                    self.unlink_port(id, *from);
                    let normal = self.atom("normal");
                    self.close_port(id, normal);
                    let closed = self.atom("closed");
                    let _ = self.send_msg(&Term::Pid(*from), Term::tuple(vec![Term::Port(id), closed]));
                }
                Term::Tuple(r) if r.len() == 2 => match (&r[0], &r[1]) {
                    (Term::Atom(a), data) if self.atoms.get(*a) == "command" => {
                        let mut bytes = vec![];
                        if kylix_bif::collect_iolist(data, &mut bytes).is_ok() { let _ = self.inet_send(*from, id, &bytes, false); }
                    }
                    (Term::Atom(a), Term::Pid(new)) if self.atoms.get(*a) == "connect" => {
                        self.connect_port(id, *new);
                        let connected = self.atom("connected");
                        let _ = self.send_msg(&Term::Pid(*from), Term::tuple(vec![Term::Port(id), connected]));
                    }
                    _ => {}
                },
                _ => {}
            }
        }

        fn program_send(&mut self, id: u64, b: &[u8]) -> Result<Option<()>, Exc> {
            let s = self.sockets.get_mut(&id).unwrap();
            let p = s.program.as_ref().unwrap();
            if p.resolver { self.inet.resolver.request(id, b); return Ok(Some(())); }
            let Some(data) = p.frame(b) else { return Err(self.make_error("einval")) };
            if p.stdin.is_none() { return Ok(Some(())); }
            s.sent.add(b.len());
            s.output.extend(data);
            self.program_ready(id, false, true);
            Ok(Some(()))
        }

        fn program_ready(&mut self, id: u64, readable: bool, writable: bool) {
            let Some(s) = self.sockets.get_mut(&id) else { return };
            let p = s.program.as_mut().unwrap();
            if writable {
                if let Some(mut f) = p.stdin.as_ref().and_then(|f| f.try_clone().ok()).map(File::from) {
                    while !s.output.is_empty() {
                        match std::io::Write::write(&mut f, s.output.as_slices().0) {
                            Ok(n) => { s.output.drain(..n); }
                            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
                            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                            Err(_) => { s.output.clear(); p.stdin = None; break; }
                        }
                    }
                }
            }
            if !readable { return; }
            let Some(mut f) = p.stdout.as_ref().and_then(|f| f.try_clone().ok()).map(File::from) else { return };
            let mut buf = [0u8; READ_CHUNK];
            let ended = match std::io::Read::read(&mut f, &mut buf) {
                Ok(0) => true,
                Ok(n) => { s.received.add(n); s.input.extend(&buf[..n]); false }
                Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::Interrupted) => false,
                Err(_) => true,
            };
            if ended { p.stdout = None; }
            let (owner, mut input, program) = (s.owner, std::mem::take(&mut s.input), s.program.take().unwrap());
            while let Some(d) = program.unframe(self, &mut input, ended) {
                let msg = Term::tuple(vec![Term::Port(id), Term::tuple(vec![self.atom("data"), d])]);
                let _ = self.send_msg(&Term::Pid(owner), msg);
            }
            let s = self.sockets.get_mut(&id).unwrap();
            s.input = input;
            s.program = Some(program);
            if ended { self.program_ended(id); }
        }

        /// The output ended or the program exited: report the status, then eof or exit.
        fn program_ended(&mut self, id: u64) {
            let s = self.sockets.get_mut(&id).unwrap();
            let p = s.program.as_mut().unwrap();
            let (owner, eof) = (s.owner, p.eof);
            if p.exit_status {
                let Some(status) = p.child.as_mut().and_then(|c| c.try_wait().ok().flatten()) else { return };
                use std::os::unix::process::ExitStatusExt;
                let code = status.code().unwrap_or_else(|| 128 + status.signal().unwrap_or(0));
                (p.exit_status, p.child, p.stdout) = (false, None, None);
                let msg = Term::tuple(vec![Term::Port(id), Term::tuple(vec![self.atom("exit_status"), Term::Int(code.into())])]);
                let _ = self.send_msg(&Term::Pid(owner), msg);
            }
            if eof {
                let msg = Term::tuple(vec![Term::Port(id), self.atom("eof")]);
                let _ = self.send_msg(&Term::Pid(owner), msg);
            } else {
                let normal = self.atom("normal");
                self.close_port(id, normal);
            }
        }

        /// True while something without a descriptor may finish.
        pub fn awaiting_child(&self) -> bool {
            self.inet.resolver.waiting > 0 || self.sockets.values().any(|s| s.program.as_ref().is_some_and(|p| p.exit_status))
        }

        fn poll_programs(&mut self) {
            while let Some((id, answer)) = self.inet.resolver.next() {
                let Some(owner) = self.sockets.get(&id).map(|s| s.owner) else { continue };
                let msg = Term::tuple(vec![Term::Port(id), Term::tuple(vec![self.atom("data"), packet::data(&answer, true)])]);
                let _ = self.send_msg(&Term::Pid(owner), msg);
            }
            // With no output left to read, only the exit status is outstanding.
            let ended: Vec<u64> = self.sockets.iter()
                .filter(|(_, s)| s.program.as_ref().is_some_and(|p| p.exit_status && p.stdout.is_none())).map(|(id, _)| *id).collect();
            for id in ended { self.program_ended(id); }
            self.inet.children.retain_mut(|c| matches!(c.try_wait(), Ok(None)));
        }

        /// Close a port, answer whoever waits on it and signal links and monitors.
        pub fn close_port(&mut self, id: u64, reason: Term) -> bool {
            let Some(mut s) = self.sockets.remove(&id) else { return false };
            self.port_data.remove(&id);
            let closed = self.error("closed");
            let waiting = s.requests.iter().map(|r| (r.pid, r.seq)).chain(s.connect.iter().map(|c| (c.pid, c.seq)));
            for (pid, seq) in waiting.collect::<Vec<_>>() { self.inet_async(id, pid, seq, closed.clone()); }
            for w in s.senders.drain(..) { self.port_msg(w.pid, "inet_reply", id, vec![closed.clone(), w.reference]); }
            if let Some(f) = s.sendfile.take() { self.port_msg(f.pid, "sendfile", id, vec![closed]); }
            if !s.output.is_empty() && s.fd.is_some() {
                if let Some(fd) = s.fd.take() { self.inet.flushing.push((fd, std::mem::take(&mut s.output))); }
            }
            drop(s.fd);
            if let Some(p) = s.program {
                if let (Some(fd), false) = (p.stdin, s.output.is_empty()) { self.inet.flushing.push((fd, s.output)); }
                self.inet.children.extend(p.child);
            }
            let (down, port) = (self.atom("DOWN"), self.atom("port"));
            for (r, pid) in s.monitors {
                let msg = Term::tuple(vec![down.clone(), Term::Ref(r), port.clone(), Term::Port(id), reason.clone()]);
                let _ = self.send_msg(&Term::Pid(pid), msg);
            }
            for pid in s.links { self.deliver_exit_signal(Term::Port(id), pid, reason.clone()); }
            true
        }

        /// Ports receive exit signals from linked processes and die with their owner.
        pub fn release_ports(&mut self, pid: u64, reason: &Term) {
            let normal = self.intern("normal");
            let is_normal = matches!(reason, Term::Atom(a) if *a == normal);
            let mut dying = vec![];
            for (id, s) in &mut self.sockets {
                s.monitors.retain(|(_, p)| *p != pid);
                let linked = s.links.contains(&pid);
                s.links.retain(|p| *p != pid);
                if linked && (s.owner == pid || !is_normal) { dying.push(*id); }
            }
            for id in dying { self.close_port(id, reason.clone()); }
        }

        pub fn link_port(&mut self, id: u64, pid: u64) -> bool {
            let Some(s) = self.sockets.get_mut(&id) else { return false };
            if !s.links.contains(&pid) { s.links.push(pid); }
            true
        }
        pub fn unlink_port(&mut self, id: u64, pid: u64) {
            if let Some(s) = self.sockets.get_mut(&id) { s.links.retain(|p| *p != pid); }
        }
        pub fn connect_port(&mut self, id: u64, pid: u64) -> bool {
            let Some(s) = self.sockets.get_mut(&id) else { return false };
            s.owner = pid;
            self.link_port(id, pid)
        }
        pub fn monitor_port(&mut self, id: u64, pid: u64) -> Term {
            let r = self.next_ref;
            self.next_ref += 1;
            match self.sockets.get_mut(&id) {
                Some(s) => s.monitors.push((r, pid)),
                None => {
                    let msg = Term::tuple(vec![self.atom("DOWN"), Term::Ref(r), self.atom("port"), Term::Port(id), self.atom("noproc")]);
                    let _ = self.send_msg(&Term::Pid(pid), msg);
                }
            }
            Term::Ref(r)
        }
        pub fn linked_ports(&self, pid: u64) -> Vec<u64> {
            self.sockets.iter().filter(|(_, s)| s.links.contains(&pid)).map(|(id, _)| *id).collect()
        }

        pub fn demonitor_port(&mut self, r: u64) -> bool {
            let mut found = false;
            for s in self.sockets.values_mut() { s.monitors.retain(|(m, _)| { found |= *m == r; *m != r }); }
            found
        }

        pub fn driver_port_info(&mut self, id: u64, item: &str) -> Option<Term> {
            let s = self.sockets.get(&id)?;
            let value = match item {
                "name" => Term::string(&s.name),
                "connected" => Term::Pid(s.owner),
                "links" => Term::list(s.links.iter().map(|p| Term::Pid(*p)).collect()),
                "id" => Term::Int(id as i128 * 8),
                "input" => Term::Int(s.received.bytes as i128),
                "output" => Term::Int(s.sent.bytes as i128),
                "queue_size" => Term::Int(s.output.len() as i128),
                "monitors" | "monitored_by" => {
                    let pids = if item == "monitors" { vec![] } else { s.monitors.iter().map(|(_, p)| Term::Pid(*p)).collect() };
                    Term::list(pids)
                }
                "locking" => self.atom("false"),
                "parallelism" => self.atom("false"),
                "memory" => Term::Int((std::mem::size_of::<Sock>() + s.input.capacity() + s.output.capacity()) as i128),
                "os_pid" => match s.program.as_ref().and_then(|p| p.child.as_ref()) { Some(c) => Term::Int(c.id().into()), None => self.atom("undefined") },
                "registered_name" => return Some(Term::Nil),
                _ => return None,
            };
            Some(Term::tuple(vec![self.atom(item), value]))
        }

        pub fn inet_control(&mut self, pid: u64, id: u64, cmd: i128, b: &[u8]) -> Result<Term, Exc> {
            if !self.sockets.get(&id).is_some_and(|s| matches!(s.kind, Kind::Tcp | Kind::Udp)) || cmd < MAGIC { return Err(self.make_error("badarg")); }
            let (tag, bytes) = match self.inet_request(pid, id, cmd - MAGIC, b) {
                Ok(data) => (1, data),
                Err(reason) => (0, reason.as_bytes().to_vec()),
            };
            Ok(Term::cons(Term::Int(tag), packet::data(&bytes, false)))
        }

        fn inet_request(&mut self, pid: u64, id: u64, cmd: i128, b: &[u8]) -> Reply {
            let s = self.sockets.get_mut(&id).unwrap();
            let tcp = s.kind == Kind::Tcp;
            match cmd {
                1 | 13 => {
                    let (&family, rest) = b.split_first().ok_or("einval")?;
                    let (&kind, rest) = rest.split_first().ok_or("einval")?;
                    if s.fd.is_some() { return Err("einval"); }
                    let domain = match family { 1 => 2, 2 => 10, 5 => 1, _ => return Err("eafnosupport") };
                    if kind != if tcp { 1 } else { 2 } { return Err("einval"); }
                    let fd = if cmd == 13 {
                        s.bound = be32(rest.get(4..).unwrap_or(&[])).ok_or("einval")? != 0;
                        be32(rest).ok_or("einval")? as c_int
                    } else {
                        unsafe { socket(domain, kind as c_int | SOCK_FLAGS, 0) }
                    };
                    if fd < 0 { return Err(last()); }
                    if cmd == 13 {
                        let real = get_int(fd, 1, 3)?;
                        if real != kind as i32 { return Err("einval"); }
                    }
                    s.fd = Some(unsafe { OwnedFd::from_raw_fd(fd) });
                    s.family = family;
                    if cmd == 13 {
                        let nb = std::net::TcpStream::from(s.fd.as_ref().unwrap().try_clone().map_err(|_| "ebadf")?);
                        nb.set_nonblocking(true).map_err(|_| "einval")?;
                        s.listening = tcp && get_int(fd, 1, 30).unwrap_or(0) == 1;
                        s.connected = !s.listening && read_address(fd, getpeername).is_ok();
                        s.bound |= s.connected || s.listening;
                    }
                    Ok(vec![])
                }
                3 => {
                    let time = be32(b).ok_or("einval")?;
                    let fd = s.raw()?;
                    if tcp && s.listening { return Err("einval"); }
                    if tcp && s.connected { return Err("eisconn"); }
                    if s.connect.is_some() { return Err("einval"); }
                    let (addr, _) = address(s.family, &b[4..])?;
                    let r = unsafe { connect(fd, addr.as_ptr(), addr.len() as u32) };
                    let pending = r < 0 && errno() == EINPROGRESS;
                    if r < 0 && !pending { return Err(last()); }
                    let seq = s.next_seq();
                    s.bound = true;
                    if pending {
                        s.connect = Some(Connect { pid, seq, deadline: deadline(time) });
                    } else {
                        s.connected = true;
                        let ok = self.atom("ok");
                        self.inet_async(id, pid, seq, ok);
                    }
                    Ok(seq.to_be_bytes().to_vec())
                }
                4 => if s.connected { read_address(s.raw()?, getpeername) } else { Err("enotconn") },
                5 => if s.bound { read_address(s.raw()?, getsockname) } else { Err("einval") },
                6 => {
                    let fd = s.raw()?;
                    let (addr, _) = address(s.family, b)?;
                    if unsafe { bind(fd, addr.as_ptr(), addr.len() as u32) } < 0 { return Err(last()); }
                    s.bound = true;
                    let name = read_address(fd, getsockname)?;
                    Ok(if name[0] == 5 { vec![0, 0] } else { name[1..3].to_vec() })
                }
                7 => {
                    let passive = s.set_options(b)?;
                    let owner = s.owner;
                    let tag = if tcp { "tcp_passive" } else { "udp_passive" };
                    if passive { self.port_msg(owner, tag, id, vec![]); }
                    self.inet_deliver(id);
                    Ok(vec![])
                }
                8 => s.get_options(b),
                11 => s.statistics(b),
                12 => host_name(),
                14 => Ok((s.raw()? as u32).to_be_bytes().to_vec()),
                15 => Ok([(s.family as u32).to_be_bytes(), if tcp { 1u32 } else { 2 }.to_be_bytes()].concat()),
                16 => Ok(s.status().to_be_bytes().to_vec()),
                17 => service_port(b),
                18 => service_name(b),
                21 => {
                    let mut out = vec![];
                    let mut seen = HashSet::new();
                    for i in interfaces()? {
                        if i.opts.iter().any(|(k, v)| *k == 1 && v[0] == 1) && seen.insert(i.name.clone()) { out.extend(i.name); out.push(0); }
                    }
                    Ok(out)
                }
                22 => interface_get(b),
                // Changing an interface is not supported.
                23 if b.len() == 1 + b[0] as usize => Ok(vec![]),
                24 => {
                    let mut out = vec![];
                    for &k in b {
                        if k != 1 { return Err("einval"); }
                        out.push(1);
                        out.extend((s.output.len() as u32).to_be_bytes());
                        if !s.output.is_empty() { s.empty_subs.push(pid); }
                    }
                    Ok(out)
                }
                25 => {
                    let mut out = vec![];
                    for i in interfaces()? {
                        out.extend(i.name);
                        out.push(0);
                        for (k, v) in i.opts { out.push(k); out.extend(v); }
                        out.push(0);
                    }
                    Ok(out)
                }
                26 if tcp => {
                    if !s.listening { return Err("einval"); }
                    let time = be32(b).ok_or("einval")?;
                    let seq = s.next_seq();
                    s.requests.push_back(Request { pid, seq, wait: Wait::Accept, deadline: deadline(time) });
                    self.inet_ready(id, true, false);
                    Ok(seq.to_be_bytes().to_vec())
                }
                27 if tcp => {
                    let backlog = u16::from_be_bytes(b.get(..2).ok_or("einval")?.try_into().unwrap());
                    if unsafe { listen(s.raw()?, backlog.into()) } < 0 { return Err(last()); }
                    s.bound = true;
                    s.listening = true;
                    Ok(vec![])
                }
                42 if tcp => {
                    let (time, n) = (be32(b).ok_or("einval")?, be32(b.get(4..).unwrap_or(&[])).ok_or("einval")? as usize);
                    if s.read_closed && s.fd.is_some() { return Err("closed"); }
                    if !s.connected || s.fd.is_none() { return Err("enotconn"); }
                    if s.opts.active != Active::Passive || s.opts.packet != Packet::Raw && n != 0 { return Err("einval"); }
                    if n > MAX_PACKET { return Err("enomem"); }
                    self.inet_receive(pid, id, time, n)
                }
                60 if !tcp => {
                    let (time, n) = (be32(b).ok_or("einval")?, be32(b.get(4..).unwrap_or(&[])).ok_or("einval")? as usize);
                    if s.opts.active != Active::Passive || !s.bound { return Err("einval"); }
                    self.inet_receive(pid, id, time, n)
                }
                43 if tcp => {
                    if !s.connected { return Err("enotconn"); }
                    s.input.splice(0..0, b.iter().copied());
                    self.inet_deliver(id);
                    Ok(vec![])
                }
                44 if tcp => {
                    if !s.connected || s.fd.is_none() { return Err("enotconn"); }
                    let how = *b.first().ok_or("einval")? as c_int;
                    if how != 0 && !s.output.is_empty() { s.shut = Some(how); return Ok(vec![]); }
                    if unsafe { shutdown(s.raw()?, how) } < 0 { return Err(last()); }
                    Ok(vec![])
                }
                // sendfile/4: the answer is a message, sent when the socket has taken everything.
                45 if tcp => {
                    if !s.connected { return Err("enotconn"); }
                    if b.len() != 20 || s.sendfile.is_some() { return Err("einval"); }
                    let word = |i: usize| u64::from_be_bytes(b[i..i + 8].try_into().unwrap());
                    let fd = i32::from_ne_bytes(b[..4].try_into().unwrap());
                    // SAFETY: the descriptor comes from prim_file, which keeps it open during this call.
                    let file = unsafe { std::os::fd::BorrowedFd::borrow_raw(fd) }.try_clone_to_owned().map_err(|e| posix(e.raw_os_error().unwrap_or(9)))?;
                    s.sendfile = Some(SendFile { pid, file: file.into(), offset: word(4), left: word(12), sent: 0 });
                    Ok(vec![])
                }
                _ => Err("einval"),
            }
        }

        fn inet_receive(&mut self, pid: u64, id: u64, time: u32, n: usize) -> Reply {
            let s = self.sockets.get_mut(&id).unwrap();
            let seq = s.next_seq();
            s.requests.push_back(Request { pid, seq, wait: Wait::Recv(n), deadline: deadline(time) });
            self.inet_deliver(id);
            if self.sockets.get(&id).is_some_and(Sock::wants_input) { self.inet_ready(id, true, false); }
            Ok(seq.to_be_bytes().to_vec())
        }

        /// erlang:port_command/2,3. None is a busy port with nosuspend.
        pub fn inet_send(&mut self, pid: u64, id: u64, b: &[u8], nosuspend: bool) -> Result<Option<()>, Exc> {
            match self.sockets.get(&id).map(|s| &s.kind) {
                Some(Kind::Program) => return self.program_send(id, b),
                Some(Kind::Other) => {
                    let s = self.sockets.get_mut(&id).unwrap();
                    let (owner, answer) = (s.owner, s.ram_file.as_mut().and_then(|f| f.command(b)));
                    let data = match answer {
                        Some(Ok((header, data))) => {
                            let tail = data.map_or(Term::Nil, |d| packet::data(&d, s.opts.binary));
                            header.iter().rev().fold(tail, |t, c| Term::cons(Term::Int((*c).into()), t))
                        }
                        Some(Err(e)) => Term::cons(Term::Int(1), Term::string(e)),
                        None => return Ok(Some(())),
                    };
                    let data = Term::tuple(vec![self.atom("data"), data]);
                    let _ = self.send_msg(&Term::Pid(owner), Term::tuple(vec![Term::Port(id), data]));
                    return Ok(Some(()));
                }
                None => return Err(self.make_error("badarg")),
                _ => {}
            }
            let Some((n, rest)) = b.split_first_chunk::<2>().map(|(n, r)| (u16::from_be_bytes(*n) as usize, r)) else { return Err(self.make_error("badarg")) };
            if rest.len() < n { return Err(self.make_error("badarg")); }
            let (reference, body) = rest.split_at(n);
            let reference = kylix_bif::decode_etf(reference, &mut self.atoms).map_err(|_| self.make_error("badarg"))?.0;
            let s = self.sockets.get_mut(&id).unwrap();
            let result = if s.kind == Kind::Udp { s.send_datagram(body) } else {
                if nosuspend && s.output.len() >= s.opts.high { return Ok(None); }
                match s.send_stream(body) {
                    Ok(true) => Ok(()),
                    Ok(false) => {
                        let deadline = deadline(s.opts.send_timeout);
                        s.senders.push_back(Sender { pid, reference, deadline });
                        return Ok(Some(()));
                    }
                    Err(e) => Err(e),
                }
            };
            let status = match result { Ok(()) => self.atom("ok"), Err(e) => self.error(e) };
            self.port_msg(pid, "inet_reply", id, vec![status, reference]);
            Ok(Some(()))
        }

        /// Send the next piece of the file of sendfile/4 once the output queue is empty.
        fn send_file(&mut self, id: u64) {
            let Some(s) = self.sockets.get_mut(&id) else { return };
            if !s.output.is_empty() { return; }
            let Some(f) = &mut s.sendfile else { return };
            let mut buf = vec![0; f.left.min(READ_CHUNK as u64) as usize];
            let result = if s.write_failed { Err("closed") } else {
                match std::os::unix::fs::FileExt::read_at(&f.file, &mut buf, f.offset) {
                    Ok(0) => Ok(f.sent),
                    Ok(n) => {
                        f.offset += n as u64;
                        f.left -= n as u64;
                        f.sent += n as u64;
                        s.sent.add(n);
                        s.output.extend(&buf[..n]);
                        match s.flush() { Ok(()) => return, Err(_) => { s.write_failed = true; s.output.clear(); Err("closed") } }
                    }
                    Err(e) => Err(posix(e.raw_os_error().unwrap_or(5))),
                }
            };
            let pid = s.sendfile.take().unwrap().pid;
            let result = match result {
                Ok(n) => Term::tuple(vec![self.atom("ok"), Term::Int((n & 0xffff_ffff).into()), Term::Int((n >> 32).into())]),
                Err(e) => self.error(e),
            };
            self.port_msg(pid, "sendfile", id, vec![result]);
        }

        /// Act on poll results for one socket.
        fn inet_ready(&mut self, id: u64, readable: bool, writable: bool) {
            let Some(s) = self.sockets.get_mut(&id) else { return };
            let Some(fd) = s.fd.as_ref().map(|f| f.as_raw_fd()) else { return };
            if writable && s.connect.is_some() {
                let err = get_int(fd, 1, 4).unwrap_or(0);
                let c = s.connect.take().unwrap();
                s.connected = err == 0;
                let result = if err == 0 { self.atom("ok") } else { self.error(posix(err)) };
                self.inet_async(id, c.pid, c.seq, result);
                return;
            }
            if writable && !s.output.is_empty() {
                if s.flush().is_err() { s.write_failed = true; s.output.clear(); }
                let failed = s.write_failed;
                if failed || s.output.len() <= s.opts.low {
                    let (senders, subs) = (std::mem::take(&mut s.senders), if s.output.is_empty() { std::mem::take(&mut s.empty_subs) } else { vec![] });
                    let status = if failed { self.error("closed") } else { self.atom("ok") };
                    for w in senders { self.port_msg(w.pid, "inet_reply", id, vec![status.clone(), w.reference]); }
                    for p in subs { self.port_msg(p, "empty_out_q", id, vec![]); }
                }
            }
            if writable { self.send_file(id); }
            let Some(s) = self.sockets.get_mut(&id) else { return };
            if !readable || !s.wants_input() { return; }
            if s.kind == Kind::Udp { return self.receive_datagrams(id, fd); }
            if s.listening { return self.accept_waiting(id, fd); }
            let mut buf = [0u8; READ_CHUNK];
            let n = unsafe { recvfrom(fd, buf.as_mut_ptr(), buf.len(), 0, std::ptr::null_mut(), std::ptr::null_mut()) };
            if n > 0 {
                s.input.extend_from_slice(&buf[..n as usize]);
                return self.inet_deliver(id);
            }
            let err = if n < 0 { errno() } else { 0 };
            if !matches!(err, EAGAIN | EINTR) { self.stream_ended(id, err); }
        }

        fn stream_ended(&mut self, id: u64, err: i32) {
            let s = self.sockets.get_mut(&id).unwrap();
            let (owner, exit) = (s.owner, s.opts.exit_on_close);
            let reason = if err == 0 || err == 104 && !s.opts.show_reset { None } else { Some(posix(err)) };
            s.read_closed = true;
            s.input.clear();
            if s.opts.active == Active::Passive {
                if exit { s.fd = None; s.output.clear(); s.write_failed = true; }
                let requests = std::mem::take(&mut s.requests);
                let error = self.error(reason.unwrap_or("closed"));
                for r in requests { self.inet_async(id, r.pid, r.seq, error.clone()); }
                return;
            }
            if let Some(e) = reason { let e = self.atom(e); self.port_msg(owner, "tcp_error", id, vec![e]); }
            self.port_msg(owner, "tcp_closed", id, vec![]);
            if exit { self.driver_exit(id); }
        }

        /// The driver closing its own port notifies monitors but not links.
        fn driver_exit(&mut self, id: u64) {
            if let Some(s) = self.sockets.get_mut(&id) { s.links.clear(); }
            let normal = self.atom("normal");
            self.close_port(id, normal);
        }

        fn accept_waiting(&mut self, id: u64, fd: c_int) {
            while let Some(s) = self.sockets.get_mut(&id) {
                let Some(pid) = s.requests.front().map(|r| r.pid) else { return };
                if !self.alive(pid) { self.sockets.get_mut(&id).unwrap().requests.pop_front(); continue; }
                let s = self.sockets.get_mut(&id).unwrap();
                let new = unsafe { accept4(fd, std::ptr::null_mut(), std::ptr::null_mut(), SOCK_FLAGS) };
                let err = if new < 0 { errno() } else { 0 };
                if err == EAGAIN { return; }
                if matches!(err, EINTR | 103) { continue; }
                let r = s.requests.pop_front().unwrap();
                let result = if new < 0 { self.error(posix(err)) } else {
                    let mut c = Sock::new(Kind::Tcp, &s.name, r.pid);
                    c.opts = s.opts.clone();
                    c.opts.active = Active::Passive;
                    c.family = s.family;
                    c.fd = Some(unsafe { OwnedFd::from_raw_fd(new) });
                    (c.bound, c.connected) = (true, true);
                    let port = self.next_port;
                    self.next_port += 1;
                    self.sockets.insert(port, c);
                    Term::tuple(vec![self.atom("ok"), Term::Port(port)])
                };
                self.inet_async(id, r.pid, r.seq, result);
            }
        }

        fn receive_datagrams(&mut self, id: u64, fd: c_int) {
            let mut buf = vec![0u8; READ_CHUNK];
            let rounds = self.sockets[&id].opts.read_packets;
            for _ in 0..rounds {
                let Some(s) = self.sockets.get_mut(&id) else { return };
                if !s.wants_input() { return; }
                let (mut sa, mut len) = ([0u8; 128], 128u32);
                let n = unsafe { recvfrom(fd, buf.as_mut_ptr(), buf.len(), 0, sa.as_mut_ptr(), &mut len) };
                let err = if n < 0 { errno() } else { 0 };
                if err == EAGAIN { return; }
                if err == EINTR { continue; }
                let active = s.opts.active != Active::Passive;
                let owner = s.owner;
                if err != 0 {
                    if active {
                        let e = self.atom(posix(err));
                        self.port_msg(owner, "udp_error", id, vec![e]);
                    } else if let Some(r) = s.requests.pop_front() {
                        let e = self.error(posix(err));
                        self.inet_async(id, r.pid, r.seq, e);
                    }
                    continue;
                }
                let body = &buf[..n as usize];
                s.received.add(body.len());
                let from = encode_address(&sa[..(len as usize).min(128)]);
                let data = s.data(body);
                if active {
                    let passive = s.used_active();
                    let (ip, port) = address_terms(self, &from);
                    self.port_msg(owner, "udp", id, vec![ip, port, data]);
                    if passive { self.port_msg(owner, "udp_passive", id, vec![]); }
                } else {
                    let r = s.requests.pop_front().unwrap();
                    let list = from.iter().rev().fold(data, |t, c| Term::cons(Term::Int(*c as i128), t));
                    let ok = Term::tuple(vec![self.atom("ok"), list]);
                    self.inet_async(id, r.pid, r.seq, ok);
                }
            }
        }

        /// Hand buffered stream data to the owner or to waiting receivers.
        fn inet_deliver(&mut self, id: u64) {
            while let Some(s) = self.sockets.get_mut(&id) {
                if s.kind != Kind::Tcp || s.listening { return; }
                let active = s.opts.active != Active::Passive;
                if active && s.read_closed && s.connected {
                    // The peer closed while the socket was passive.
                    s.connected = false;
                    let (owner, exit) = (s.owner, s.opts.exit_on_close);
                    self.port_msg(owner, "tcp_closed", id, vec![]);
                    if exit { self.driver_exit(id); }
                    return;
                }
                let wanted = match s.requests.front() {
                    _ if active => 0,
                    Some(Request { wait: Wait::Recv(n), .. }) => *n,
                    _ => return,
                };
                if s.input.is_empty() { return; }
                let kind = s.opts.packet;
                let found = if wanted > 0 {
                    if s.input.len() < wanted { return; }
                    Length::Whole(wanted)
                } else {
                    packet::length(kind, &s.input, s.opts.packet_size, s.opts.buffer, s.opts.delimiter as u8, s.headers)
                };
                let n = match found {
                    Length::Whole(n) => n,
                    Length::More(_) => return,
                    Length::Invalid => {
                        let owner = s.owner;
                        s.input.clear();
                        if active {
                            let e = self.atom("emsgsize");
                            self.port_msg(owner, "tcp_error", id, vec![e]);
                            self.stream_ended(id, 0);
                        } else {
                            s.read_closed = true;
                            if s.opts.exit_on_close { s.fd = None; s.write_failed = true; }
                            let requests = std::mem::take(&mut s.requests);
                            let e = self.error("emsgsize");
                            for r in requests { self.inet_async(id, r.pid, r.seq, e.clone()); }
                        }
                        return;
                    }
                };
                let bytes: Vec<u8> = s.input.drain(..n).collect();
                s.received.add(n);
                let plain = s.data(if wanted > 0 { &bytes } else { kind.body(&bytes) });
                let mut headers = s.headers;
                let parsed = packet::parse(self, kind, &bytes, &mut headers);
                let s = self.sockets.get_mut(&id).unwrap();
                s.headers = headers;
                if active {
                    let owner = s.owner;
                    let passive = s.used_active();
                    match parsed {
                        Some(Term::Tuple(v)) if kind == Packet::SslTls => self.port_msg(owner, "ssl_tls", id, v[2..].to_vec()),
                        Some(t) => self.port_msg(owner, "http", id, vec![t]),
                        None => self.port_msg(owner, "tcp", id, vec![plain]),
                    }
                    if passive { self.port_msg(owner, "tcp_passive", id, vec![]); }
                } else {
                    let r = s.requests.pop_front().unwrap();
                    let ok = Term::tuple(vec![self.atom("ok"), parsed.unwrap_or(plain)]);
                    self.inet_async(id, r.pid, r.seq, ok);
                }
            }
        }

        pub fn inet_deadline(&self) -> Option<Instant> {
            self.sockets.values().flat_map(|s| {
                s.requests.iter().filter_map(|r| r.deadline)
                    .chain(s.connect.iter().filter_map(|c| c.deadline))
                    .chain(s.senders.iter().filter_map(|w| w.deadline))
            }).min()
        }

        /// Wait up to `wait` for socket events and process them and any timeouts.
        pub fn poll_sockets(&mut self, wait: Duration) {
            let (mut fds, mut ids) = (vec![], vec![]);
            for (id, s) in &self.sockets {
                if let Some(p) = &s.program {
                    let ends = [(p.stdin.as_ref().filter(|_| !s.output.is_empty()), POLLOUT), (p.stdout.as_ref(), POLLIN)];
                    for (fd, events) in ends { if let Some(fd) = fd { fds.push(PollFd { fd: fd.as_raw_fd(), events, revents: 0 }); ids.push(*id); } }
                }
                let Some(fd) = &s.fd else { continue };
                let events = if s.wants_input() { POLLIN } else { 0 } | if s.connect.is_some() || !s.output.is_empty() || s.sendfile.is_some() { POLLOUT } else { 0 };
                if events != 0 { fds.push(PollFd { fd: fd.as_raw_fd(), events, revents: 0 }); ids.push(*id); }
            }
            for (fd, _) in &self.inet.flushing { fds.push(PollFd { fd: fd.as_raw_fd(), events: POLLOUT, revents: 0 }); }
            let stdin = (!self.ttys.selects.is_empty()).then(|| {
                fds.push(PollFd { fd: 0, events: POLLIN, revents: 0 });
                fds.len() - 1
            });
            let ready = if fds.is_empty() { std::thread::sleep(wait); 0 } else {
                // Round up so that a sub-millisecond wait does not become a busy loop.
                let ms = wait.as_micros().div_ceil(1000).min(1000) as c_int;
                unsafe { poll(fds.as_mut_ptr(), fds.len(), ms) }
            };
            if ready > 0 {
                if stdin.is_some_and(|i| fds[i].revents != 0) {
                    for (pid, tty, reference) in std::mem::take(&mut self.ttys.selects) {
                        let msg = Term::tuple(vec![self.atom("select"), tty, reference, self.atom("ready_input")]);
                        let _ = self.send_msg(&Term::Pid(pid), msg);
                    }
                }
                for (p, id) in fds.iter().zip(&ids) {
                    if p.revents == 0 { continue; }
                    // Errors and hangups surface through the next read or write.
                    let failed = p.revents & !(POLLIN | POLLOUT) != 0;
                    if self.sockets.get(id).is_some_and(|s| s.kind == Kind::Program) {
                        self.program_ready(*id, p.events == POLLIN, p.events == POLLOUT);
                        continue;
                    }
                    self.inet_ready(*id, failed || p.revents & POLLIN != 0, failed || p.revents & POLLOUT != 0);
                }
            }
            self.inet.flushing.retain_mut(|(fd, out)| flush(fd.as_raw_fd(), out).is_ok() && !out.is_empty());
            self.poll_programs();
            let now = Instant::now();
            if self.inet_deadline().is_some_and(|d| d <= now) { self.inet_timeouts(now); }
        }

        fn inet_timeouts(&mut self, now: Instant) {
            let due = |d: Option<Instant>| d.is_some_and(|d| d <= now);
            let (mut replies, mut senders, mut closing) = (vec![], vec![], vec![]);
            for (id, s) in &mut self.sockets {
                s.requests.retain(|r| { if due(r.deadline) { replies.push((*id, r.pid, r.seq)); } !due(r.deadline) });
                if s.connect.as_ref().is_some_and(|c| due(c.deadline)) {
                    let c = s.connect.take().unwrap();
                    replies.push((*id, c.pid, c.seq));
                    s.fd = None;
                }
                if s.senders.iter().any(|w| due(w.deadline)) {
                    senders.extend(s.senders.drain(..).map(|w| (*id, w)));
                    if s.opts.send_timeout_close { s.output.clear(); closing.push(*id); }
                }
            }
            let timeout = self.error("timeout");
            for (id, pid, seq) in replies { self.inet_async(id, pid, seq, timeout.clone()); }
            for (id, w) in senders { self.port_msg(w.pid, "inet_reply", id, vec![timeout.clone(), w.reference]); }
            for id in closing { self.driver_exit(id); }
        }
    }

    impl Sock {
        /// Ok(false) means queued above the high watermark: the caller must wait.
        fn send_stream(&mut self, body: &[u8]) -> Result<bool, &'static str> {
            if self.write_failed { return Err("closed"); }
            if !self.connected { return Err("enotconn"); }
            let n = body.len();
            match self.opts.packet {
                Packet::One => self.output.push_back(n as u8),
                Packet::Two => self.output.extend((n as u16).to_be_bytes()),
                Packet::Four => self.output.extend((n as u32).to_be_bytes()),
                _ => {}
            }
            self.output.extend(body);
            self.sent.add(n);
            if self.flush().is_err() {
                self.output.clear();
                self.write_failed = true;
                return Err("closed");
            }
            Ok(self.output.len() < self.opts.high)
        }

        fn send_datagram(&mut self, b: &[u8]) -> Result<(), &'static str> {
            let fd = self.raw()?;
            let (addr, rest) = address(self.family, b)?;
            let anc = be32(rest).ok_or("einval")? as usize;
            if anc != 0 { return Err("einval"); } // tos, tclass and ttl per datagram
            let body = &rest[4..];
            let (p, n) = if self.connected { (std::ptr::null(), 0) } else { (addr.as_ptr(), addr.len() as u32) };
            if unsafe { sendto(fd, body.as_ptr(), body.len(), MSG_NOSIGNAL, p, n) } < 0 { return Err(last()); }
            self.bound = true;
            self.sent.add(body.len());
            Ok(())
        }
    }
}

// Port of erts/emulator/beam/packet_parser.c. It serves erlang:decode_packet/3
// and the {packet, _} modes of the inet driver, which share it in ERTS too.
pub mod packet_parser {
    use crate::*;

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub enum Packet { Raw, One, Two, Four, Asn1, SunRm, Cdr, Fcgi, Line, Tpkt, Http, Httph, SslTls, HttpBin, HttphBin }

    impl Packet {
        /// TCP_PB_* numbers from inet_int.hrl.
        pub fn from_code(n: u32) -> Option<Self> {
            use Packet::*;
            [Raw, One, Two, Four, Asn1, SunRm, Cdr, Fcgi, Line, Tpkt, Http, Httph, SslTls, HttpBin, HttphBin].get(n as usize).copied()
        }
        pub fn from_name(s: &str) -> Option<Self> {
            use Packet::*;
            Some(match s {
                "raw" => Raw, "asn1" => Asn1, "sunrm" => SunRm, "cdr" => Cdr, "fcgi" => Fcgi, "line" => Line,
                "tpkt" => Tpkt, "http" => Http, "httph" => Httph, "ssl_tls" => SslTls,
                "http_bin" => HttpBin, "httph_bin" => HttphBin, _ => return None,
            })
        }
        pub fn is_http(self) -> bool { matches!(self, Packet::Http | Packet::Httph | Packet::HttpBin | Packet::HttphBin) }
        /// The part of a packet that is delivered: length headers and FastCGI
        /// padding are not.
        pub fn body(self, b: &[u8]) -> &[u8] {
            match self {
                Packet::One => &b[1..],
                Packet::Two => &b[2..],
                Packet::Four => &b[4..],
                Packet::Fcgi => &b[..b.len() - b[6] as usize],
                _ => b,
            }
        }
    }

    pub enum Length { Whole(usize), More(Option<usize>), Invalid }

    /// Length of the first packet in `b`. `headers` is true after an HTTP start line.
    pub fn length(kind: Packet, b: &[u8], max: usize, trunc: usize, delim: u8, headers: bool) -> Length {
        use Packet::*;
        let be = |r: std::ops::Range<usize>| b[r].iter().fold(0usize, |n, x| n << 8 | *x as usize);
        let need = match kind { Raw => 1, One => 1, Two => 2, Four | SunRm | Tpkt => 4, Asn1 => 2, Cdr => 12, Fcgi => 8, SslTls => 5, _ => 0 };
        if b.len() < need { return Length::More(None); }
        let (head, body) = match kind {
            Raw => return Length::Whole(b.len()),
            One => (1, be(0..1)),
            Two => (2, be(0..2)),
            Four => (4, be(0..4)),
            SunRm => (4, be(0..4) & 0x7fff_ffff),
            Tpkt => match (b[0], be(2..4).checked_sub(4)) { (3, Some(n)) => (4, n), _ => return Length::Invalid },
            Fcgi => if b[0] == 1 { (8, be(4..6) + b[6] as usize) } else { return Length::Invalid },
            SslTls if b[0] & 0x80 != 0 && b[2] == 1 => match (be(0..2) & 0x7fff).checked_sub(3) {
                Some(n) => (5, n), None => return Length::Invalid, // SSLv2 client hello
            },
            SslTls => (5, be(3..5)),
            Cdr => {
                if &b[..4] != b"GIOP" { return Length::Invalid; }
                let raw: [u8; 4] = b[8..12].try_into().unwrap();
                let little = if b[4] == 1 && b[5] == 0 { b[6] != 0 } else { b[6] & 1 == 1 };
                (12, if little { u32::from_le_bytes(raw) } else { u32::from_be_bytes(raw) } as usize)
            }
            Asn1 => {
                let mut i = 1;
                if b[0] & 0x1f == 0x1f {
                    loop {
                        match b.get(i) { None => return Length::More(None), Some(x) => { i += 1; if x & 0x80 == 0 { break; } } }
                    }
                }
                let Some(&first) = b.get(i) else { return Length::More(None) };
                i += 1;
                if first & 0x80 == 0 { (i, first as usize) } else {
                    let n = (first & 0x7f) as usize;
                    if n > 4 { return Length::Invalid; }
                    if b.len() < i + n { return Length::More(None); }
                    (i + n, be(i..i + n))
                }
            }
            Line => {
                return match b.iter().position(|x| *x == delim) {
                    Some(p) if max != 0 && p + 1 > max => Length::Invalid,
                    Some(p) => Length::Whole(if trunc != 0 { trunc.min(p + 1) } else { p + 1 }),
                    None if max != 0 && b.len() >= max => Length::Invalid,
                    None if trunc != 0 && b.len() >= trunc => Length::Whole(trunc),
                    None => Length::More(None),
                };
            }
            Http | Httph | HttpBin | HttphBin => {
                let headers = headers || matches!(kind, Httph | HttphBin);
                let max = if max == 0 { trunc } else { max };
                if b == b"\n" || b == b"\r\n" { return Length::Whole(b.len()); }
                let mut from = 0;
                loop {
                    let Some(p) = b[from..].iter().position(|x| *x == b'\n') else {
                        return if max != 0 && b.len() >= max { Length::Invalid } else { Length::More(None) };
                    };
                    let end = from + p + 1;
                    let folds = headers && end > 2;
                    if folds && end == b.len() {
                        // The next byte decides whether the field continues.
                        return if max != 0 && end > max { Length::Invalid } else { Length::More(None) };
                    }
                    if folds && matches!(b[end], b' ' | b'\t') { from = end; continue; }
                    return if max != 0 && end > max { Length::Invalid } else { Length::Whole(end) };
                }
            }
        };
        if max != 0 && body > max { return Length::Invalid; }
        if b.len() < head + body { Length::More(Some(head + body)) } else { Length::Whole(head + body) }
    }

    const METHODS: &[&str] = &["OPTIONS", "GET", "HEAD", "POST", "PUT", "DELETE", "TRACE"];
    const HEADERS: &[&str] = &[
        "Cache-Control", "Connection", "Date", "Pragma", "Transfer-Encoding", "Upgrade", "Via", "Accept",
        "Accept-Charset", "Accept-Encoding", "Accept-Language", "Authorization", "From", "Host",
        "If-Modified-Since", "If-Match", "If-None-Match", "If-Range", "If-Unmodified-Since", "Max-Forwards",
        "Proxy-Authorization", "Range", "Referer", "User-Agent", "Age", "Location", "Proxy-Authenticate",
        "Public", "Retry-After", "Server", "Vary", "Warning", "Www-Authenticate", "Allow", "Content-Base",
        "Content-Encoding", "Content-Language", "Content-Length", "Content-Location", "Content-Md5",
        "Content-Range", "Content-Type", "Etag", "Expires", "Last-Modified", "Accept-Ranges", "Set-Cookie",
        "Set-Cookie2", "X-Forwarded-For", "Cookie", "Keep-Alive", "Proxy-Connection",
    ];

    fn is_tspecial(c: u8) -> bool { c <= 32 || c >= 127 || b"()<>@,;:\\\"/[]?={}".contains(&c) }
    fn is_space(c: &u8) -> bool { matches!(c, b' ' | b'\t') }
    fn trim_start(b: &[u8]) -> &[u8] { &b[b.iter().take_while(|c| is_space(c)).count()..] }
    fn number(b: &[u8]) -> Option<(i128, &[u8])> {
        let n = b.iter().take_while(|c| c.is_ascii_digit()).count();
        if n == 0 || n > 9 { return None; }
        Some((std::str::from_utf8(&b[..n]).ok()?.parse().ok()?, &b[n..]))
    }

    fn atom(vm: &mut Vm, s: &str) -> Term { Term::Atom(vm.intern(s)) }
    pub fn data(b: &[u8], binary: bool) -> Term {
        if binary { Term::Bin(BinVal::from_bytes(b.to_vec())) } else { Term::list(b.iter().map(|c| Term::Int(*c as i128)).collect()) }
    }

    fn uri(vm: &mut Vm, b: &[u8], bin: bool) -> Term {
        if b == b"*" { return atom(vm, "*"); }
        if b.first() == Some(&b'/') { return Term::tuple(vec![atom(vm, "abs_path"), data(b, bin)]); }
        for (scheme, prefix) in [("http", &b"http://"[..]), ("https", b"https://")] {
            if b.len() < prefix.len() || !b[..prefix.len()].eq_ignore_ascii_case(prefix) { continue; }
            let rest = &b[prefix.len()..];
            let slash = rest.iter().position(|c| *c == b'/').unwrap_or(rest.len());
            let (authority, path) = rest.split_at(slash);
            let path = if path.is_empty() { &b"/"[..] } else { path };
            let from = if authority.first() == Some(&b'[') { authority.iter().position(|c| *c == b']').unwrap_or(0) } else { 0 };
            let colon = authority[from..].iter().position(|c| *c == b':').map(|p| p + from);
            let port = colon.and_then(|p| number(&authority[p + 1..])).filter(|(_, r)| r.is_empty()).map(|(n, _)| Term::Int(n));
            let host = &authority[..colon.unwrap_or(authority.len())];
            let port = port.unwrap_or_else(|| atom(vm, "undefined"));
            return Term::tuple(vec![atom(vm, "absoluteURI"), atom(vm, scheme), data(host, bin), port, data(path, bin)]);
        }
        match b.iter().position(|c| *c == b':') {
            Some(p) => Term::tuple(vec![atom(vm, "scheme"), data(&b[..p], bin), data(&b[p + 1..], bin)]),
            None => data(b, bin),
        }
    }

    fn start_line(vm: &mut Vm, b: &[u8], bin: bool) -> Option<Term> {
        if let Some(rest) = b.strip_prefix(b"HTTP/") {
            let (major, rest) = number(rest)?;
            let (minor, rest) = number(rest.strip_prefix(b".")?)?;
            if !rest.first().is_some_and(is_space) { return None; }
            let (status, rest) = number(trim_start(rest))?;
            if !rest.is_empty() && !is_space(&rest[0]) { return None; }
            let version = Term::tuple(vec![Term::Int(major), Term::Int(minor)]);
            return Some(Term::tuple(vec![atom(vm, "http_response"), version, Term::Int(status), data(trim_start(rest), bin)]));
        }
        let n = b.iter().take_while(|c| !is_tspecial(**c)).count();
        let (method, rest) = b.split_at(n);
        if method.is_empty() || !rest.first().is_some_and(is_space) { return None; }
        let rest = trim_start(rest);
        let (target, rest) = rest.split_at(rest.iter().take_while(|c| !is_space(c)).count());
        if target.is_empty() { return None; }
        let rest = trim_start(rest);
        let version = if rest.is_empty() { (0, 9) } else {
            let (major, rest) = number(rest.strip_prefix(b"HTTP/")?)?;
            let (minor, _) = number(rest.strip_prefix(b".")?)?;
            (major, minor)
        };
        let method = match METHODS.iter().find(|m| m.as_bytes() == method) { Some(m) => atom(vm, m), None => data(method, bin) };
        let target = uri(vm, target, bin);
        Some(Term::tuple(vec![atom(vm, "http_request"), method, target, Term::tuple(vec![Term::Int(version.0), Term::Int(version.1)])]))
    }

    fn header(vm: &mut Vm, b: &[u8], bin: bool) -> Option<Term> {
        let n = b.iter().take_while(|c| !is_tspecial(**c)).count();
        let (name, value) = b.split_at(n);
        let value = trim_start(value.strip_prefix(b":")?);
        let (bit, field) = match HEADERS.iter().position(|h| h.as_bytes().eq_ignore_ascii_case(name)) {
            Some(i) => (i as i128 + 1, atom(vm, HEADERS[i])),
            None if name.len() > 50 => (0, data(name, bin)),
            None => {
                let mut upper = true;
                let camel: Vec<u8> = name.iter().map(|c| {
                    let out = if upper { c.to_ascii_uppercase() } else { c.to_ascii_lowercase() };
                    upper = *c == b'-';
                    out
                }).collect();
                (0, data(&camel, bin))
            }
        };
        Some(Term::tuple(vec![atom(vm, "http_header"), Term::Int(bit), field, data(name, bin), data(value, bin)]))
    }

    /// Terms for the packet types that ERTS parses. None means a plain data packet.
    pub fn parse(vm: &mut Vm, kind: Packet, b: &[u8], headers: &mut bool) -> Option<Term> {
        if kind == Packet::SslTls {
            let (tag, major, minor, body) = if b[0] & 0x80 != 0 && b[2] == 1 { (22, b[3], b[4], None) } else { (b[0], b[1], b[2], Some(&b[5..])) };
            let body = body.map(<[u8]>::to_vec).unwrap_or_else(|| {
                // Present an SSLv2 hello as a handshake record of type client_hello_v2.
                let n = b.len() - 3;
                let mut v = vec![1, (n >> 16) as u8, (n >> 8) as u8, n as u8];
                v.extend(&b[3..]);
                v
            });
            let version = Term::tuple(vec![Term::Int(major.into()), Term::Int(minor.into())]);
            return Some(Term::tuple(vec![atom(vm, "ssl_tls"), Term::Nil, Term::Int(tag.into()), version, data(&body, true)]));
        }
        if !kind.is_http() { return None; }
        let bin = matches!(kind, Packet::HttpBin | Packet::HttphBin);
        if matches!(kind, Packet::Httph | Packet::HttphBin) { *headers = true; }
        let line = b.strip_suffix(b"\r\n").or_else(|| b.strip_suffix(b"\n")).unwrap_or(b);
        let term = if !*headers {
            let t = start_line(vm, line, bin);
            if t.is_some() { *headers = true; }
            t
        } else if line.is_empty() {
            *headers = false;
            Some(atom(vm, "http_eoh"))
        } else {
            header(vm, line, bin)
        };
        Some(term.unwrap_or_else(|| Term::tuple(vec![atom(vm, "http_error"), data(b, bin)])))
    }

    pub fn decode_packet(vm: &mut Vm, kind: &Term, bin: &Term, opts: &Term) -> Result<Term, Exc> {
        let kind = match kind {
            Term::Atom(a) => Packet::from_name(vm.atoms.get(*a)),
            Term::Int(0) => Some(Packet::Raw),
            Term::Int(1) => Some(Packet::One),
            Term::Int(2) => Some(Packet::Two),
            Term::Int(4) => Some(Packet::Four),
            _ => None,
        };
        let (Some(kind), Term::Bin(b), Some(opts)) = (kind, bin, opts.to_vec()) else { return Err(vm.make_error("badarg")) };
        if b.bit_len % 8 != 0 { return Err(vm.make_error("badarg")); }
        let (mut max, mut trunc, mut delim) = (0, 0, b'\n');
        for o in opts {
            let Term::Tuple(v) = &o else { return Err(vm.make_error("badarg")) };
            match &v[..] {
                [Term::Atom(k), Term::Int(n)] if *n >= 0 && *n <= u32::MAX as i128 => match vm.atoms.get(*k) {
                    "packet_size" => max = *n as usize,
                    "line_length" => trunc = *n as usize,
                    "line_delimiter" if *n < 256 => delim = *n as u8,
                    _ => return Err(vm.make_error("badarg")),
                },
                _ => return Err(vm.make_error("badarg")),
            }
        }
        let bytes = b.to_bytes_aligned();
        match length(kind, &bytes, max, trunc, delim, false) {
            Length::Whole(n) => {
                let mut headers = false;
                let term = parse(vm, kind, &bytes[..n], &mut headers).unwrap_or_else(|| data(kind.body(&bytes[..n]), true));
                Ok(Term::tuple(vec![atom(vm, "ok"), term, data(&bytes[n..], true)]))
            }
            Length::More(n) => {
                let n = n.map(|n| Term::Int(n as i128)).unwrap_or_else(|| atom(vm, "undefined"));
                Ok(Term::tuple(vec![atom(vm, "more"), n]))
            }
            Length::Invalid => Ok(Term::tuple(vec![atom(vm, "error"), atom(vm, "invalid")])),
        }
    }
}

// External programs as ports ({spawn, _} and {spawn_executable, _}), the job
// of erl_child_setup and the forker driver in ERTS, and the inet_gethost
// resolver that inet_gethost_native talks to.
pub mod port_program {
    use crate::*;
    use std::ffi::{c_char, c_int, OsString};
    use std::os::fd::OwnedFd;
    use std::os::unix::ffi::OsStringExt;
    use std::os::unix::process::CommandExt;
    use std::process::{Child, Command, Stdio};
    use std::sync::mpsc;

    /// Programs of os_mon written in C. This executable takes their place.
    const HELPERS: [&str; 2] = ["/memsup", "/cpu_sup"];

    /// Serve the requests that os_mon sends to a helper program.
    pub fn run_helper(name: &str) {
        use std::io::{Read, Write};
        let (mut input, mut out) = (std::io::stdin().lock(), std::io::stdout().lock());
        let read = |f: &str| fs::read_to_string(f).unwrap_or_default();
        let mut request = [0];
        while input.read_exact(&mut request).is_ok() {
            let mut reply: Vec<u8> = vec![];
            if name == "--memsup" {
                // Requests have a length byte. Sizes go in hexadecimal.
                if request != [1] || input.read_exact(&mut request).is_err() || request == [3] { return; }
                let info = read("/proc/meminfo");
                let item = |k: &str| info.lines().find_map(|l| l.strip_prefix(k)?.strip_prefix(':')?.split_whitespace().next()?.parse::<u64>().ok());
                let mut send = |bytes: &[u8]| { reply.push(bytes.len() as u8); reply.extend(bytes); };
                let size = |kb: u64| format!("{:x}", kb * 1024).into_bytes();
                let total = item("MemTotal").unwrap_or(0);
                match request[0] {
                    1 => { send(&size(total - item("MemAvailable").or(item("MemFree")).unwrap_or(0))); send(&size(total)); }
                    2 => {
                        let items = [(2, "MemTotal"), (3, "MemFree"), (6, "Buffers"), (7, "Cached"), (11, "SReclaimable"), (12, "MemAvailable"), (9, "SwapTotal"), (10, "SwapFree"), (1, "MemTotal")];
                        for (tag, key) in items { if let Some(kb) = item(key) { send(&[tag]); send(&size(kb)); } }
                        send(&[0]);
                    }
                    _ => {}
                }
            } else {
                let load = read("/proc/loadavg");
                let field = |i: usize| load.split_whitespace().nth(i).unwrap_or("0");
                let average = |i: usize| (field(i).parse::<f64>().unwrap_or(0.0) * 256.0) as u32;
                let numbers = match request[0] {
                    b'p' => vec![4711],
                    b'1' => vec![average(0)], b'5' => vec![average(1)], b'f' => vec![average(2)],
                    b'n' => vec![field(3).split('/').nth(1).and_then(|n| n.parse().ok()).unwrap_or(0)],
                    b'u' => {
                        let stat = read("/proc/stat");
                        let cpus: Vec<Vec<u32>> = stat.lines().skip(1).map_while(|l| l.strip_prefix("cpu"))
                            .map(|l| l.split_whitespace().map(|n| n.parse::<u64>().unwrap_or(0) as u32).collect()).collect();
                        // The number of CPUs and of values, then pairs of a tag and a value.
                        let mut v = vec![cpus.len() as u32, 9];
                        for cpu in cpus { for (tag, i) in [0, 1, 2, 3, 5, 4, 6, 7, 8].into_iter().enumerate() { v.extend([tag as u32, cpu.get(i).copied().unwrap_or(0)]); } }
                        v
                    }
                    _ => return,
                };
                reply.extend(numbers.into_iter().flat_map(u32::to_be_bytes));
            }
            if out.write_all(&reply).and_then(|_| out.flush()).is_err() { return; }
        }
    }

    pub enum Framing { Stream, Packet(usize), Line(usize) }

    pub struct Program {
        pub stdin: Option<OwnedFd>,
        pub stdout: Option<OwnedFd>,
        pub child: Option<Child>,
        pub framing: Framing,
        pub binary: bool,
        pub exit_status: bool,
        pub eof: bool,
        pub resolver: bool,
    }

    pub struct Spawn { command: Option<Command>, program: Program }

    fn text(t: &Term) -> Option<OsString> {
        let bytes = match t {
            Term::Bin(b) if b.bit_len % 8 == 0 => b.to_bytes_aligned(),
            _ => kylix_bif::term_to_utf8_string(t).ok()?.into_bytes(),
        };
        (!bytes.contains(&0)).then(|| OsString::from_vec(bytes))
    }

    /// Parse open_port/2 arguments. Err carries the error reason.
    pub fn prepare(vm: &Vm, executable: bool, name: &Term, opts: &[Term]) -> Result<Spawn, &'static str> {
        let name = text(name).ok_or("badarg")?;
        let resolver = executable && PathBuf::from(&name).file_name().is_some_and(|f| f == "inet_gethost");
        let helper = HELPERS.into_iter().find(|h| !executable && name.to_string_lossy().trim_matches('"').ends_with(h) && name.to_string_lossy().contains("/os_mon"));
        let mut cmd = if executable { Command::new(&name) } else if let Some(helper) = helper {
            let mut c = Command::new(std::env::current_exe().map_err(|_| "enoent")?);
            c.arg(format!("--{}", &helper[1..]));
            c
        } else {
            let mut line = OsString::from("exec ");
            line.push(&name);
            let mut c = Command::new("/bin/sh");
            c.arg0("sh").arg("-c").arg(line);
            c
        };
        let mut p = Program { stdin: None, stdout: None, child: None, framing: Framing::Stream, binary: false, exit_status: false, eof: false, resolver };
        let (mut read, mut write, mut merge) = (true, true, false);
        for o in opts {
            match o {
                Term::Atom(a) => match vm.atoms.get(*a) {
                    "binary" => p.binary = true,
                    "stream" => p.framing = Framing::Stream,
                    "exit_status" => p.exit_status = true,
                    "eof" => p.eof = true,
                    "in" => write = false,
                    "out" => read = false,
                    "stderr_to_stdout" => merge = true,
                    "use_stdio" | "hide" | "overlapped_io" => {}
                    _ => return Err("badarg"),
                },
                Term::Tuple(v) if v.len() == 2 => {
                    let Term::Atom(k) = v[0] else { return Err("badarg") };
                    match (vm.atoms.get(k), &v[1]) {
                        ("packet", Term::Int(n @ (1 | 2 | 4))) => p.framing = Framing::Packet(*n as usize),
                        ("line", Term::Int(n)) if *n > 0 => p.framing = Framing::Line(*n as usize),
                        ("cd", d) => { cmd.current_dir(text(d).ok_or("badarg")?); }
                        ("args", l) if executable => for a in l.to_vec().ok_or("badarg")? { cmd.arg(text(&a).ok_or("badarg")?); },
                        ("arg0", a) if executable => { cmd.arg0(text(a).ok_or("badarg")?); }
                        ("env", l) => for e in l.to_vec().ok_or("badarg")? {
                            let Term::Tuple(e) = &e else { return Err("badarg") };
                            if e.len() != 2 { return Err("badarg"); }
                            let key = text(&e[0]).ok_or("badarg")?;
                            if matches!(e[1], Term::Atom(a) if vm.atoms.get(a) == "false") { cmd.env_remove(key); } else { cmd.env(key, text(&e[1]).ok_or("badarg")?); }
                        },
                        ("parallelism" | "busy_limits_port" | "busy_limits_msgq", _) => {}
                        _ => return Err("badarg"),
                    }
                }
                _ => return Err("badarg"),
            }
        }
        // in and out together mean both directions.
        if !read && !write { read = true; write = true; }
        if resolver { return Ok(Spawn { command: None, program: p }); }
        if executable {
            use std::os::unix::fs::PermissionsExt;
            let meta = fs::metadata(&name).map_err(|e| if e.kind() == std::io::ErrorKind::PermissionDenied { "eacces" } else { "enoent" })?;
            if !meta.is_file() || meta.permissions().mode() & 0o111 == 0 { return Err("eacces"); }
        }
        cmd.stdin(if write { Stdio::piped() } else { Stdio::inherit() });
        cmd.stdout(if read { Stdio::piped() } else { Stdio::inherit() });
        if merge {
            extern "C" { fn dup2(from: c_int, to: c_int) -> c_int; }
            // Safety: dup2 is async-signal-safe and runs after stdout is in place.
            unsafe { cmd.pre_exec(|| if dup2(1, 2) < 0 { Err(std::io::Error::last_os_error()) } else { Ok(()) }); }
        }
        Ok(Spawn { command: Some(cmd), program: p })
    }

    impl Spawn {
        pub fn start(mut self) -> Result<Program, &'static str> {
            if let Some(mut cmd) = self.command {
                let mut child = cmd.spawn().map_err(|e| match e.raw_os_error() { Some(13) => "eacces", Some(11) => "eagain", Some(24) => "emfile", _ => "enoent" })?;
                extern "C" { fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int; }
                let nonblocking = |fd: OwnedFd| {
                    use std::os::fd::AsRawFd;
                    unsafe { let flags = fcntl(fd.as_raw_fd(), 3, 0); fcntl(fd.as_raw_fd(), 4, flags | 0o4000); }
                    fd
                };
                self.program.stdin = child.stdin.take().map(|f| nonblocking(f.into()));
                self.program.stdout = child.stdout.take().map(|f| nonblocking(f.into()));
                self.program.child = Some(child);
            }
            Ok(self.program)
        }
    }

    impl Program {
        pub fn frame(&self, body: &[u8]) -> Option<Vec<u8>> {
            let Framing::Packet(n) = self.framing else { return Some(body.to_vec()) };
            if n < 4 && body.len() >= 1 << (8 * n) { return None; }
            Some([&(body.len() as u32).to_be_bytes()[4 - n..], body].concat())
        }
        /// Take the next complete message out of `input`.
        pub fn unframe(&self, vm: &mut Vm, input: &mut Vec<u8>, ended: bool) -> Option<Term> {
            if input.is_empty() { return None; }
            let data = |b: &[u8]| packet_parser::data(b, self.binary);
            match self.framing {
                Framing::Stream => Some(data(&std::mem::take(input))),
                Framing::Packet(n) => {
                    let size = input.get(..n)?.iter().fold(0usize, |a, b| a << 8 | *b as usize);
                    if input.len() < n + size { return None; }
                    let body: Vec<u8> = input.drain(..n + size).skip(n).collect();
                    Some(data(&body))
                }
                Framing::Line(max) => {
                    let newline = input.iter().take(max + 1).position(|b| *b == b'\n');
                    let (tag, n, skip) = match newline {
                        Some(p) => ("eol", p, 1),
                        None if input.len() > max || ended => ("noeol", max.min(input.len()), 0),
                        None => return None,
                    };
                    let line: Vec<u8> = input.drain(..n + skip).take(n).collect();
                    Some(Term::tuple(vec![Term::Atom(vm.intern(tag)), data(&line)]))
                }
            }
        }
    }

    // ---- inet_gethost -------------------------------------------------------

    #[repr(C)]
    struct Hostent { name: *const c_char, aliases: *const *const c_char, family: c_int, length: c_int, addrs: *const *const u8 }

    extern "C" {
        fn gethostbyname2_r(name: *const c_char, family: c_int, ret: *mut Hostent, buf: *mut u8, len: usize, out: *mut *mut Hostent, err: *mut c_int) -> c_int;
        fn gethostbyaddr_r(addr: *const u8, len: u32, family: c_int, ret: *mut Hostent, buf: *mut u8, blen: usize, out: *mut *mut Hostent, err: *mut c_int) -> c_int;
    }

    /// Answer one request: 1 = by name, 2 = by address; protocol 1 = IPv4, 2 = IPv6.
    fn resolve(op: u8, proto: u8, data: &[u8]) -> Vec<u8> {
        let family = if proto == 2 { 10 } else { 2 };
        let mut buf = vec![0u8; 8192];
        loop {
            let mut host = std::mem::MaybeUninit::<Hostent>::uninit();
            let (mut out, mut err) = (std::ptr::null_mut(), 0);
            let r = unsafe {
                if op == 1 {
                    let name = data.split(|b| *b == 0).next().unwrap_or(&[]);
                    let name = std::ffi::CString::new(name).unwrap();
                    gethostbyname2_r(name.as_ptr(), family, host.as_mut_ptr(), buf.as_mut_ptr(), buf.len(), &mut out, &mut err)
                } else {
                    gethostbyaddr_r(data.as_ptr(), data.len() as u32, family, host.as_mut_ptr(), buf.as_mut_ptr(), buf.len(), &mut out, &mut err)
                }
            };
            if r == 34 && buf.len() < 1 << 20 { buf.resize(buf.len() * 4, 0); continue; } // ERANGE
            if out.is_null() {
                let reason: &[u8] = match err { 1 => b"notfound", 2 => b"try_again", 3 => b"no_recovery", 4 => b"no_data", _ => b"netdb_internal" };
                return [&[0], reason, &[0]].concat();
            }
            // Safety: a non-null result points into `host` and `buf`, both alive here.
            return unsafe {
                let h = &*out;
                let mut addrs = vec![];
                let mut p = h.addrs;
                while !(*p).is_null() { addrs.push(std::slice::from_raw_parts(*p, h.length as usize)); p = p.add(1); }
                let mut names = vec![std::ffi::CStr::from_ptr(h.name)];
                let mut p = h.aliases;
                while !(*p).is_null() { names.push(std::ffi::CStr::from_ptr(*p)); p = p.add(1); }
                let mut v = vec![h.length as u8];
                v.extend((addrs.len() as u32).to_be_bytes());
                v.extend(addrs.concat());
                v.extend((names.len() as u32).to_be_bytes());
                for n in names { v.extend(n.to_bytes_with_nul()); }
                v
            };
        }
    }

    pub struct Resolver { tx: mpsc::Sender<(u64, Vec<u8>)>, rx: mpsc::Receiver<(u64, Vec<u8>)>, pub waiting: usize }
    impl Default for Resolver {
        fn default() -> Self { let (tx, rx) = mpsc::channel(); Self { tx, rx, waiting: 0 } }
    }
    impl Resolver {
        /// Lookups may block for seconds, so each runs in its own thread.
        pub fn request(&mut self, port: u64, b: &[u8]) {
            let (Some(id), Some(&op)) = (b.get(..4), b.get(4)) else { return };
            let (Some(&proto), true) = (b.get(5), matches!(op, 1 | 2)) else { return }; // cancel and control
            if op == 2 && b.len() - 6 != if proto == 2 { 16 } else { 4 } { return; }
            let (tx, id, data) = (self.tx.clone(), id.to_vec(), b[6..].to_vec());
            self.waiting += 1;
            std::thread::spawn(move || { let _ = tx.send((port, [id, resolve(op, proto, &data)].concat())); });
        }
        pub fn next(&mut self) -> Option<(u64, Vec<u8>)> {
            let r = self.rx.try_recv().ok()?;
            self.waiting -= 1;
            Some(r)
        }
    }
}

// The NIFs of OTP's crypto module that have a Rust implementation: digests,
// HMAC, PBKDF2 and random numbers. crypto.erl itself is the original code.
// Every other NIF answers notsup, as the C library does when OpenSSL lacks it.
pub mod crypto_nif {
    use crate::kylix_bif::{collect_iolist, md5_bytes, sha1_digest, sha256_digest};
    use crate::*;

    /// Functions whose bodies are ?nif_stub in crypto.erl.
    pub const STUBS: &[(&str, usize)] = &[
        ("info_lib", 0), ("info_nif", 0), ("info_fips", 0), ("enable_fips_mode_nif", 1), ("pbkdf2_hmac_nif", 5),
        ("mac_nif", 4), ("mac_init_nif", 3), ("mac_update_nif", 2), ("mac_final_nif", 1),
        ("ng_crypto_init_nif", 4), ("ng_crypto_update_nif", 2), ("ng_crypto_final_nif", 1), ("ng_crypto_get_data_nif", 1),
        ("ng_crypto_one_time_nif", 5), ("aead_cipher_nif", 7), ("aead_cipher_init_nif", 4), ("aead_cipher_nif", 4),
        ("cipher_info_nif", 1), ("strong_rand_bytes_nif", 1), ("rand_uniform_nif", 2), ("rand_seed_nif", 1),
        ("strong_rand_range_nif", 1), ("pkey_sign_nif", 5), ("pkey_sign_heavy_nif", 5), ("pkey_verify_nif", 6),
        ("pkey_crypt_nif", 6), ("evp_generate_key_nif", 2), ("encapsulate_key_nif", 2), ("decapsulate_key_nif", 3),
        ("evp_compute_key_nif", 3), ("hash_info_nif", 1), ("hash_nif", 2), ("hash_init_nif", 1), ("hash_update_nif", 2),
        ("hash_final_nif", 1), ("hash_final_xof_nif", 2), ("srp_host_secret_nif", 5), ("srp_user_secret_nif", 7),
        ("srp_value_B_nif", 5), ("rsa_generate_key_nif", 2), ("dh_generate_key_nif", 4), ("dh_compute_key_nif", 3),
        ("ec_generate_key_nif", 2), ("ecdh_compute_key_nif", 3), ("privkey_to_pubkey_nif", 2), ("do_exor", 2),
        ("hash_equals_nif", 2), ("hash_algorithms", 0), ("pubkey_algorithms", 0), ("cipher_algorithms", 0),
        ("kem_algorithms_nif", 0), ("mac_algorithms", 0), ("curve_algorithms", 0), ("rsa_opts_algorithms", 0),
        ("mod_exp_nif", 4), ("engine_by_id_nif", 1), ("engine_init_nif", 1), ("engine_free_nif", 1),
        ("engine_load_dynamic_nif", 0), ("engine_ctrl_cmd_strings_nif", 3), ("engine_add_nif", 1), ("engine_remove_nif", 1),
        ("engine_register_nif", 2), ("engine_unregister_nif", 2), ("engine_get_first_nif", 0), ("engine_get_next_nif", 1),
        ("engine_get_id_nif", 1), ("engine_get_name_nif", 1), ("engine_get_all_methods_nif", 0), ("ensure_engine_loaded_nif", 2),
    ];

    const VERSION: &str = "OpenSSL 3.5.10 1 Dec 2026";

    #[derive(Clone, Copy)]
    struct Digest { name: &'static str, size: usize, block: usize, nid: i128, run: fn(&[u8]) -> Vec<u8> }
    const DIGESTS: &[Digest] = &[
        Digest { name: "sha512", size: 64, block: 128, nid: 674, run: |d| sha512(d, IV512) },
        Digest { name: "sha384", size: 48, block: 128, nid: 673, run: |d| sha512(d, IV384)[..48].to_vec() },
        Digest { name: "sha256", size: 32, block: 64, nid: 672, run: |d| sha256_digest(d, IV256).to_vec() },
        Digest { name: "sha224", size: 28, block: 64, nid: 675, run: |d| sha256_digest(d, IV224)[..28].to_vec() },
        Digest { name: "sha", size: 20, block: 64, nid: 64, run: |d| sha1_digest(d).to_vec() },
        Digest { name: "md5", size: 16, block: 64, nid: 4, run: |d| md5_bytes(d).to_vec() },
    ];
    const IV256: [u32; 8] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
    const IV224: [u32; 8] = [0xc1059ed8, 0x367cd507, 0x3070dd17, 0xf70e5939, 0xffc00b31, 0x68581511, 0x64f98fa7, 0xbefa4fa4];
    const IV512: [u64; 8] = [
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
        0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
    ];
    const IV384: [u64; 8] = [
        0xcbbb9d5dc1059ed8, 0x629a292a367cd507, 0x9159015a3070dd17, 0x152fecd8f70e5939,
        0x67332667ffc00b31, 0x8eb44a8768581511, 0xdb0c2e0d64f98fa7, 0x47b5481dbefa4fa4,
    ];
    const K512: [u64; 80] = [
        0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc, 0x3956c25bf348b538,
        0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118, 0xd807aa98a3030242, 0x12835b0145706fbe,
        0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2, 0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235,
        0xc19bf174cf692694, 0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
        0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5, 0x983e5152ee66dfab,
        0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4, 0xc6e00bf33da88fc2, 0xd5a79147930aa725,
        0x06ca6351e003826f, 0x142929670a0e6e70, 0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed,
        0x53380d139d95b3df, 0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
        0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30, 0xd192e819d6ef5218,
        0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8, 0x19a4c116b8d2d0c8, 0x1e376c085141ab53,
        0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8, 0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373,
        0x682e6ff3d6b2b8a3, 0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
        0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b, 0xca273eceea26619c,
        0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178, 0x06f067aa72176fba, 0x0a637dc5a2c898a6,
        0x113f9804bef90dae, 0x1b710b35131c471b, 0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc,
        0x431d67c49c100d4c, 0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817,
    ];

    fn sha512(data: &[u8], mut h: [u64; 8]) -> Vec<u8> {
        let mut msg = data.to_vec();
        msg.push(0x80);
        while msg.len() % 128 != 112 { msg.push(0); }
        msg.extend((data.len() as u128 * 8).to_be_bytes());
        for chunk in msg.chunks_exact(128) {
            let mut w = [0u64; 80];
            for (i, b) in chunk.chunks_exact(8).enumerate() { w[i] = u64::from_be_bytes(b.try_into().unwrap()); }
            for i in 16..80 {
                let s0 = w[i - 15].rotate_right(1) ^ w[i - 15].rotate_right(8) ^ (w[i - 15] >> 7);
                let s1 = w[i - 2].rotate_right(19) ^ w[i - 2].rotate_right(61) ^ (w[i - 2] >> 6);
                w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
            }
            let mut v = h;
            for i in 0..80 {
                let [a, b, c, d, e, f, g, hh] = v;
                let s1 = e.rotate_right(14) ^ e.rotate_right(18) ^ e.rotate_right(41);
                let t1 = hh.wrapping_add(s1).wrapping_add((e & f) ^ (!e & g)).wrapping_add(K512[i]).wrapping_add(w[i]);
                let s0 = a.rotate_right(28) ^ a.rotate_right(34) ^ a.rotate_right(39);
                let t2 = s0.wrapping_add((a & b) ^ (a & c) ^ (b & c));
                v = [t1.wrapping_add(t2), a, b, c, d.wrapping_add(t1), e, f, g];
            }
            for (x, y) in h.iter_mut().zip(v) { *x = x.wrapping_add(y); }
        }
        h.iter().flat_map(|x| x.to_be_bytes()).collect()
    }

    fn hmac(d: Digest, key: &[u8], data: &[u8]) -> Vec<u8> {
        let mut k = if key.len() > d.block { (d.run)(key) } else { key.to_vec() };
        k.resize(d.block, 0);
        let pad = |x: u8, tail: &[u8]| -> Vec<u8> { k.iter().map(|b| b ^ x).chain(tail.iter().copied()).collect() };
        (d.run)(&pad(0x5c, &(d.run)(&pad(0x36, data))))
    }

    fn pbkdf2(d: Digest, pass: &[u8], salt: &[u8], rounds: u64, len: usize) -> Vec<u8> {
        let mut out = vec![];
        for block in 1u32.. {
            if out.len() >= len { break; }
            let mut u = hmac(d, pass, &[salt, &block.to_be_bytes()].concat());
            let mut t = u.clone();
            for _ in 1..rounds {
                u = hmac(d, pass, &u);
                for (x, y) in t.iter_mut().zip(&u) { *x ^= y; }
            }
            out.extend(t);
        }
        out.truncate(len);
        out
    }

    /// None when the system has no randomness to give; callers must not improvise.
    fn random(n: usize) -> Option<Vec<u8>> {
        use std::io::Read;
        let mut out = vec![0u8; n];
        File::open("/dev/urandom").ok()?.read_exact(&mut out).ok()?;
        Some(out)
    }

    enum Fail { Badarg, Error(&'static str, &'static str, i128, i128, &'static str) }
    use Fail::{Badarg, Error};

    fn iolist(t: &Term) -> Option<Vec<u8>> { let mut v = vec![]; collect_iolist(t, &mut v).ok()?; Some(v) }
    fn binary(t: &Term) -> Option<Vec<u8>> { match t { Term::Bin(b) if b.bit_len % 8 == 0 => Some(b.to_bytes_aligned()), _ => None } }
    fn bin(v: Vec<u8>) -> Term { Term::Bin(BinVal::from_bytes(v)) }

    pub fn call(vm: &mut Vm, index: usize, args: &[Term]) -> Result<Term, Exc> {
        match run(vm, STUBS[index].0, args) {
            Ok(t) => Ok(t),
            Err(Badarg) => Err(vm.make_error("badarg")),
            Err(Error(id, file, line, arg, text)) => {
                // crypto:nif_call turns this map into {Id, {File, Line}, Text}.
                let pairs = [("c_file_name", Term::string(file)), ("c_file_line_num", Term::Int(line)), ("c_function_arg_num", Term::Int(arg))];
                let map = pairs.into_iter().map(|(k, v)| (OrdTerm(Term::Atom(vm.intern(k))), v)).collect();
                let reason = Term::tuple(vec![Term::Atom(vm.intern(id)), Term::Map(Rc::new(map)), Term::string(text)]);
                Err(Exc::new(vm.intern("error"), reason))
            }
        }
    }

    fn run(vm: &mut Vm, name: &str, args: &[Term]) -> Result<Term, Fail> {
        let digest = |vm: &Vm, t: &Term| match t { Term::Atom(a) => DIGESTS.iter().find(|d| d.name == vm.atoms.get(*a)).copied(), _ => None };
        let is = |vm: &Vm, t: &Term, s: &str| matches!(t, Term::Atom(a) if vm.atoms.get(*a) == s);
        // Incremental state: {Tag, Digest, Key, Data}.
        let state = |vm: &Vm, t: &Term, tag: &str| match t {
            Term::Tuple(v) if v.len() == 4 && is(vm, &v[0], tag) => Some((v.clone(), digest(vm, &v[1])?, binary(&v[2])?, binary(&v[3])?)),
            _ => None,
        };
        let atom = |vm: &mut Vm, s: &str| Term::Atom(vm.intern(s));
        Ok(match name {
            "hash_algorithms" => Term::list(DIGESTS.iter().map(|d| Term::Atom(vm.intern(d.name))).collect()),
            "mac_algorithms" => Term::list(vec![atom(vm, "hmac")]),
            "pubkey_algorithms" | "cipher_algorithms" | "kem_algorithms_nif" | "curve_algorithms" | "rsa_opts_algorithms" | "engine_get_all_methods_nif" => Term::Nil,
            "info_fips" => atom(vm, "not_supported"),
            "enable_fips_mode_nif" => { let off = is(vm, &args[0], "false"); if !off && !is(vm, &args[0], "true") { return Err(Fail::Badarg); } atom(vm, if off { "true" } else { "false" }) }
            "info_lib" => Term::list(vec![Term::tuple(vec![bin(b"OpenSSL".to_vec()), Term::Int(810549408), bin(VERSION.into())])]),
            "info_nif" => {
                let pairs = vec![
                    ("compile_type", atom(vm, "normal")), ("link_type", atom(vm, "dynamic")), ("fips_provider_available", atom(vm, "false")),
                    ("cryptolib_version_compiled", Term::string(VERSION)), ("cryptolib_version_linked", Term::string(VERSION)),
                ];
                Term::Map(Rc::new(pairs.into_iter().map(|(k, v)| (OrdTerm(Term::Atom(vm.intern(k))), v)).collect()))
            }
            "hash_info_nif" => {
                let d = digest(vm, &args[0]).ok_or(Badarg)?;
                let pairs = [("size", d.size as i128), ("block_size", d.block as i128), ("type", d.nid)];
                Term::Map(Rc::new(pairs.into_iter().map(|(k, v)| (OrdTerm(Term::Atom(vm.intern(k))), Term::Int(v))).collect()))
            }
            "hash_nif" => {
                let d = digest(vm, &args[0]).ok_or(Error("badarg", "hash.c", 119, 0, "Bad digest type"))?;
                bin((d.run)(&iolist(&args[1]).ok_or(Error("badarg", "hash.c", 123, 1, "Not iolist"))?))
            }
            "hash_init_nif" => {
                digest(vm, &args[0]).ok_or(Error("badarg", "hash.c", 183, 0, "Bad digest type"))?;
                Term::tuple(vec![atom(vm, "crypto_hash_state"), args[0].clone(), bin(vec![]), bin(vec![])])
            }
            "hash_update_nif" | "mac_update_nif" => {
                let (tag, error) = if name == "hash_update_nif" { ("crypto_hash_state", Error("badarg", "hash.c", 227, 0, "Bad state")) } else { ("crypto_mac_state", Error("badarg", "mac.c", 830, 0, "Bad ref")) };
                let (v, _, _, mut data) = state(vm, &args[0], tag).ok_or(error)?;
                data.extend(iolist(&args[1]).ok_or(Badarg)?);
                Term::tuple(vec![v[0].clone(), v[1].clone(), v[2].clone(), bin(data)])
            }
            "hash_final_nif" => {
                let (_, d, _, data) = state(vm, &args[0], "crypto_hash_state").ok_or(Error("badarg", "hash.c", 261, 0, "Bad state"))?;
                bin((d.run)(&data))
            }
            "mac_nif" | "mac_init_nif" => {
                let init = name == "mac_init_nif";
                if !is(vm, &args[0], "hmac") {
                    let known = is(vm, &args[0], "cmac") || is(vm, &args[0], "poly1305");
                    return Err(if known { Error("notsup", "mac.c", 251, 0, "Unsupported mac algorithm") } else { Error("badarg", "mac.c", 251, 0, "Unknown mac algorithm") });
                }
                let d = digest(vm, &args[1]).ok_or(Error("badarg", "mac.c", if init { 633 } else { 281 }, 1, "Bad digest algorithm for HMAC"))?;
                let key = iolist(&args[2]).ok_or(Error("badarg", "mac.c", 189, 2, "Bad key"))?;
                if init { Term::tuple(vec![atom(vm, "crypto_mac_state"), args[1].clone(), bin(key), bin(vec![])]) } else {
                    bin(hmac(d, &key, &iolist(&args[3]).ok_or(Error("badarg", "mac.c", 193, 3, "Bad text"))?))
                }
            }
            "mac_final_nif" => {
                let (_, d, key, data) = state(vm, &args[0], "crypto_mac_state").ok_or(Error("badarg", "mac.c", 860, 0, "Bad ref"))?;
                bin(hmac(d, &key, &data))
            }
            "pbkdf2_hmac_nif" => {
                let error = |line, arg, text| Error("badarg", "pbkdf2_hmac.c", line, arg, text);
                let d = digest(vm, &args[0]).ok_or(error(36, 0, "Bad digest type"))?;
                let pass = binary(&args[1]).ok_or(error(43, 1, "Not binary"))?;
                let salt = binary(&args[2]).ok_or(error(48, 2, "Not binary"))?;
                let positive = |t: &Term, line: i128, arg| match t {
                    Term::Int(n) if *n > 0 && *n <= u32::MAX as i128 => Ok(*n as u64),
                    Term::Int(0) => Err(error(line, arg, "Must be > 0")),
                    _ => Err(error(line - 1, arg, "Not integer")),
                };
                bin(pbkdf2(d, &pass, &salt, positive(&args[3], 87, 3)?, positive(&args[4], 92, 4)? as usize))
            }
            "strong_rand_bytes_nif" => match args[0] {
                Term::Int(n) if (0..=u32::MAX as i128).contains(&n) => match random(n as usize) { Some(v) => bin(v), None => atom(vm, "false") },
                _ => return Err(Badarg),
            },
            "strong_rand_range_nif" => {
                let top = binary(&args[0]).ok_or(Badarg)?;
                let top = &top[top.iter().take_while(|b| **b == 0).count()..];
                if top.is_empty() { return Ok(atom(vm, "false")); }
                // Rejection sampling keeps the distribution uniform.
                let mask = 0xffu8 >> top[0].leading_zeros();
                loop {
                    let Some(mut v) = random(top.len()) else { return Ok(atom(vm, "false")) };
                    v[0] &= mask;
                    if &v[..] < top { return Ok(bin(v)); }
                }
            }
            "rand_seed_nif" => { iolist(&args[0]).ok_or(Badarg)?; atom(vm, "ok") }
            "do_exor" => {
                let (a, b) = (iolist(&args[0]).ok_or(Badarg)?, iolist(&args[1]).ok_or(Badarg)?);
                if a.len() != b.len() { return Err(Badarg); }
                bin(a.iter().zip(&b).map(|(x, y)| x ^ y).collect())
            }
            "hash_equals_nif" => {
                let (a, b) = (binary(&args[0]).ok_or(Badarg)?, binary(&args[1]).ok_or(Badarg)?);
                if a.len() != b.len() { return Err(Badarg); }
                let same = a.iter().zip(&b).fold(0, |d, (x, y)| d | (x ^ y)) == 0;
                atom(vm, if same { "true" } else { "false" })
            }
            _ => return Err(Error("notsup", "crypto_nif.rs", 0, 0, "Not implemented by the Kylix VM")),
        })
    }
}

// The NIFs of OTP's prim_tty module (prim_tty_nif.c): the descriptors behind
// `user` and `standard_error`. Terminfo is not available, so prim_tty falls
// back to cooked mode by itself, as it does with TERM=dumb.
pub mod tty_nif {
    use crate::kylix_bif::collect_iolist;
    use crate::*;
    use std::ffi::{c_char, c_int, c_ulong, CStr};
    use std::io::{Read, Write};
    use std::mem::ManuallyDrop;
    use std::os::fd::FromRawFd;

    /// Functions whose bodies are erlang:nif_error/1 in prim_tty.erl.
    pub const STUBS: &[(&str, usize)] = &[
        ("isatty", 1), ("tty_create", 1), ("tty_init", 2), ("setlocale", 1), ("tty_select", 2), ("tty_window_size", 1),
        ("tty_encoding", 1), ("tty_is_open", 2), ("write_nif", 2), ("read_nif", 3), ("isprint", 1), ("wcwidth", 1),
        ("wcswidth", 1), ("sizeof_wchar", 0), ("setupterm_nif", 0), ("tigetnum_nif", 1), ("tigetflag_nif", 1),
        ("tigetstr_nif", 1), ("tinfo_nif", 0), ("tputs_nif", 2),
    ];

    extern "C" {
        fn isatty(fd: c_int) -> c_int;
        fn ioctl(fd: c_int, request: c_ulong, ...) -> c_int;
        fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
        fn setlocale(category: c_int, locale: *const c_char) -> *const c_char;
        fn nl_langinfo(item: c_int) -> *const c_char;
        fn wcwidth(c: i32) -> c_int;
        fn iswprint(c: u32) -> c_int;
    }
    const TIOCGWINSZ: c_ulong = 0x5413;
    const LC_CTYPE: c_int = 0;
    const CODESET: c_int = 14;
    const F_GETFD: c_int = 1;

    #[derive(Default)]
    pub struct Ttys {
        /// Terminal reference -> output descriptor. Input is always descriptor 0.
        open: HashMap<u64, i32>,
        /// Armed tty_select/2 calls: process, terminal and reader reference.
        pub selects: Vec<(u64, Term, Term)>,
    }

    fn descriptor(vm: &Vm, t: &Term) -> Option<i32> {
        match t {
            Term::Atom(a) => match vm.atoms.get(*a) { "stdin" => Some(0), "stdout" => Some(1), "stderr" => Some(2), _ => None },
            Term::Ref(r) => vm.ttys.open.get(r).copied(),
            _ => None,
        }
    }

    /// Borrow a standard descriptor without closing it on drop.
    fn borrowed(fd: i32) -> ManuallyDrop<std::fs::File> { ManuallyDrop::new(unsafe { std::fs::File::from_raw_fd(fd) }) }

    pub fn call(vm: &mut Vm, pid: u64, index: usize, args: &[Term]) -> Result<Term, Exc> {
        let badarg = |vm: &mut Vm| Err(vm.make_error("badarg"));
        let error = |vm: &mut Vm, reason: &str| Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(reason))]);
        let bool = |vm: &mut Vm, b: bool| Term::Atom(vm.intern(if b { "true" } else { "false" }));
        let name = STUBS[index].0;
        // Everything that takes a terminal needs a valid one.
        let tty = match name {
            "tty_init" | "setlocale" | "tty_select" | "tty_window_size" | "tty_encoding" | "tty_is_open" | "write_nif" | "read_nif" => {
                match &args[0] { Term::Ref(r) if vm.ttys.open.contains_key(r) => vm.ttys.open[r], _ => return badarg(vm) }
            }
            _ => 0,
        };
        Ok(match name {
            "isatty" => {
                let Some(fd) = descriptor(vm, &args[0]) else { return badarg(vm) };
                if unsafe { fcntl(fd, F_GETFD) } < 0 { return Ok(Term::Atom(vm.intern("ebadf"))); }
                bool(vm, unsafe { isatty(fd) } == 1)
            }
            "tty_create" => {
                let fd = match descriptor(vm, &args[0]) { Some(fd @ 1..=2) if matches!(args[0], Term::Atom(_)) => fd, _ => return badarg(vm) };
                let id = vm.next_ref;
                vm.next_ref += 1;
                vm.ttys.open.insert(id, fd);
                Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Ref(id)])
            }
            "tty_init" => {
                let Term::Map(opts) = &args[1] else { return badarg(vm) };
                let (input, raw) = (vm.intern("input"), vm.intern("raw"));
                match opts.get(&OrdTerm(Term::Atom(input))) {
                    Some(Term::Atom(a)) if *a == raw => error(vm, "enotsup"),
                    Some(Term::Atom(_)) => Term::Atom(vm.intern("ok")),
                    _ => return badarg(vm),
                }
            }
            "setlocale" => {
                let utf8 = unsafe {
                    !setlocale(LC_CTYPE, c"".as_ptr()).is_null() && CStr::from_ptr(nl_langinfo(CODESET)).to_bytes() == b"UTF-8"
                };
                bool(vm, utf8)
            }
            "tty_select" => {
                vm.ttys.selects.push((pid, args[0].clone(), args[1].clone()));
                Term::Atom(vm.intern("ok"))
            }
            "tty_encoding" => Term::Atom(vm.intern("utf8")),
            "tty_is_open" => {
                let fd = match descriptor(vm, &args[1]) { Some(0) => 0, Some(1) => tty, _ => return badarg(vm) };
                bool(vm, unsafe { fcntl(fd, F_GETFD) } >= 0)
            }
            "tty_window_size" => {
                let mut size = [0u16; 4];
                if unsafe { ioctl(tty, TIOCGWINSZ, size.as_mut_ptr()) } < 0 { return Ok(error(vm, "enotsup")); }
                let dims = Term::tuple(vec![Term::Int(size[1].into()), Term::Int(size[0].into())]);
                Term::tuple(vec![Term::Atom(vm.intern("ok")), dims])
            }
            "write_nif" => {
                let mut out = vec![];
                if collect_iolist(&args[1], &mut out).is_err() { return badarg(vm); }
                match borrowed(tty).write_all(&out) {
                    Ok(()) => Term::Atom(vm.intern("ok")),
                    Err(e) => error(vm, inet_drv::posix(e.raw_os_error().unwrap_or(5))),
                }
            }
            "read_nif" => {
                let Term::Int(n @ 1..=0x100_0000) = args[2] else { return badarg(vm) };
                let mut buf = vec![0; n as usize];
                match borrowed(0).read(&mut buf) {
                    Ok(0) => return Ok(error(vm, "closed")),
                    Ok(n) => buf.truncate(n),
                    Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::Interrupted) => buf.clear(),
                    Err(e) => return Ok(error(vm, inet_drv::posix(e.raw_os_error().unwrap_or(5)))),
                }
                vm.ttys.selects.push((pid, args[0].clone(), args[1].clone()));
                Term::tuple(vec![Term::Atom(vm.intern("ok")), packet_parser::data(&buf, true)])
            }
            "isprint" | "wcwidth" => {
                let Term::Int(c @ 0..=0x10ffff) = args[0] else { return badarg(vm) };
                if name == "isprint" { bool(vm, unsafe { iswprint(c as u32) } != 0) } else { Term::Int(unsafe { wcwidth(c as i32) }.into()) }
            }
            "wcswidth" => {
                let text = match &args[0] { t @ Term::Bin(_) => t.clone(), _ => return badarg(vm) };
                let mut bytes = vec![];
                if collect_iolist(&text, &mut bytes).is_err() { return badarg(vm); }
                let Ok(text) = String::from_utf8(bytes) else { return badarg(vm) };
                let widths: Vec<i32> = text.chars().map(|c| unsafe { wcwidth(c as i32) }).collect();
                if widths.iter().any(|w| *w < 0) { return Ok(error(vm, "not_printable")); }
                Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(widths.iter().sum::<i32>().into())])
            }
            "sizeof_wchar" => Term::Int(4),
            "setupterm_nif" => error(vm, "enotsup"),
            // What curses answers for a capability the terminal does not have.
            "tigetflag_nif" | "tigetnum_nif" => {
                if collect_iolist(&args[0], &mut vec![]).is_err() { return badarg(vm); }
                if name == "tigetflag_nif" { bool(vm, false) } else { Term::Int(-1) }
            }
            "tinfo_nif" => {
                let keys: Vec<Term> = ["bool", "num", "str"].iter().map(|k| Term::Atom(vm.intern(k))).collect();
                Term::Map(Rc::new(keys.into_iter().map(|k| (OrdTerm(k), Term::Nil)).collect()))
            }
            _ => return badarg(vm),
        })
    }
}

// Regular expressions with the syntax and semantics of PCRE2, the C library
// behind OTP's re module. A pattern becomes a small program run by a
// backtracking matcher that keeps its choices on an explicit stack.
pub mod regex {
    use std::collections::HashMap;
    use std::rc::Rc;
    use std::sync::OnceLock;

    #[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
    pub enum Newline { Lf, Cr, CrLf, AnyCrLf, Any, Nul }

    #[derive(Clone, PartialEq, Eq, Hash, Debug)]
    pub struct Options {
        pub utf: bool, pub ucp: bool, pub anchored: bool, pub caseless: bool, pub dollar_endonly: bool, pub dotall: bool,
        pub extended: bool, pub firstline: bool, pub multiline: bool, pub no_auto_capture: bool, pub dupnames: bool,
        pub ungreedy: bool, pub never_utf: bool, pub bsr_anycrlf: bool, pub newline: Newline,
    }
    impl Default for Options {
        fn default() -> Self {
            Options {
                utf: false, ucp: false, anchored: false, caseless: false, dollar_endonly: false, dotall: false, extended: false,
                firstline: false, multiline: false, no_auto_capture: false, dupnames: false, ungreedy: false, never_utf: false,
                bsr_anycrlf: false, newline: Newline::Lf,
            }
        }
    }

    #[derive(Clone, Copy, Default)]
    pub struct RunOptions {
        pub anchored: bool, pub notbol: bool, pub noteol: bool, pub notempty: bool, pub notempty_atstart: bool,
        pub match_limit: Option<u64>, pub newline: Option<Newline>,
    }

    pub type CompileError = (String, usize);
    type Captures = Vec<Option<(usize, usize)>>;

    // ---- Characters -----------------------------------------------------------

    /// General category of every code point (Unicode 15.0.0, from Python's unicodedata):
    /// a letter from 'A' for the category, then the length of its run in base 36 unless 1.
    const CATEGORIES: &[u8] = b"CcCfCnCoCsLlLmLoLtLuMcMeMnNdNlNoPcPdPePfPiPoPsScSkSmSo--ZpZsZl";
    const CATEGORY_RUNS: &str = "\
Aw^V3XV3WSVZVRV2NaV2Z3V2JqWVSYQYFqWZSZAx^VX4[VY[HUZB[Y[ZP2YFV2YPHTP3VJnZJ7FoZF8JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF2JFJFJFJFJFJFJF\
JF2JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJ2FJFJF3J2FJFJ2FJ3F2J4FJ2FJ3F3J2FJ2FJFJFJ2FJF2JFJ2FJ3FJFJ2F2HJF3H4JIFJIFJIFJFJFJFJFJFJFJFJF2JFJFJFJFJ\
FJFJFJFJF2JIFJFJ3FJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF7J2FJ2F2JFJ4FJFJFJFJF1xHFrGiY4GcYeG5Y7GYGYhM34JFJFGYJFC2GF3VJC4Y2JVJ3CJCJ2\
FJhCJ9FzJF2J3F3JFJFJFJFJFJFJFJFJFJFJFJF5JFZJFJ2F2J1fF1cJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF[M5L2JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJ2\
FJFJFJFJFJFJF2JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFCJ12C2GV6F15VRC2[2XCM19RMVM2VM2VMC8HrC4H\
4V2CbB6Z3V2XV2[2MbVBV3HwGHaMlNaV4H2MH2rVHM7B[M6G2M2[M4H2NaH3[2HVeCBHMHuMrC2H2hMbHCeNaHxM9G2[V3GC2MX2HmM4GM9GM3GM5C2VfCHpM3C2VCHbC5HoYH6CB2C6M8H15GMoBM\
wKH1iMKMHK3M8K4MK2HM7HaM2V2NaVGHfMK2CH8C2H2C2HmCH7CHC3H4C2MHK3M4C2K2C2K2MHC8KC4H2CH3M2C2NaH2X2P6[XHVMC2M2KCH6C4H2C2HmCH7CH2CH2CH2C2MCK3M2C4M2C2M3C3MC7\
H4CHC7NaM2H3MVCaM2KCH9CH3CHmCH7CH2CH5C2MHK3M5CM2KCK2MC2HCfH2M2C2NaVXC7HM6CMK2CH8C2H2C2HmCH7CH2CH5C2MHKMKM4C2K2C2K2MC7M2KC4H2CH3M2C2Na[HP6CaMHCH6C3H3CH\
4C3H2CHCH2C3H2C3H3C3HcC4K2MK2C3K3CK3MC2HC6KCeNaP3[6X[C5MK3MH8CH3CHnCHgC2MHM3K4CM3CM4C7M2CH3C2HC2H2M2C2NaC7VP7[HMK2VH8CH3CHnCHaCH5C2MHKMK5CMK2CK2M2C7K2\
C6H2CH2M2C2NaCH2KCcM2K2H9CH3CH15M2HK3M4CK3CK3MH[C4H3KP7H3M2C2NaP9[H6CMK2CHiC3HoCH9CHC2H7C3MC4K3M3CMCK8C6NaC2K2VCcH1cMH2M7C4XH6GM8VNaV2C11H2CHCH5CHoCHC\
HaMH2M9HC2H5CGCM7CNaC2H4CwH[3Vf[V[3M2[6NaPa[M[M[MWSWSK2H8CH10C4MeKM5VM2H5MbCM10C[8M[6C[2V5[4V2C11H17K2M4KM6KM2K2M2HNaV6H6K2M2H4M3HK3H2K7H3M4HdMK2M2K6M\
HKNaK3M[2J12CJC5JC2F17VGF3H95CH4C2H7CHCH4C2H15CH4C2HxCH4C2H7CHCH4C2HfCH1lCH4C2H1vC2M3V9PkC3Hg[aC6J2eC2F6C2RHh8[VHh^HqWSC3H23V3O3H8C7HiM3KC9HjM2KV2C9Hi\
M2CcHdCH3CM2CcH1gM2KM7K8MK2MbV3GV3XHMC2NaC6PaC6V6RV4M3BMNaC6HzGH1hC7H5M2HyMHC5H1yCaHvCM3K4M2K3C4K2MK6M3C4[C3V2NaHuC2H5CbH18C4HqC6NaPC3[yHnM2K2MC2V2H1h\
KMKM7CMKMK2M8K6MaC2MNaC6NaC6V7GV6C2MeLMgC1dM4KH1bMKM5KMK5MK2H8C3NaV7[aM9[9V2CM2KHuKM4K2M2KM3H2NaH18MKM2K3MKM3K2C8V4H10K8M8K2M2C3V5NaC3H3NaHuG6V2F9C7J1\
7C2J3V8C8M3VMdKM7H4MH6MH2KM2HC5F18G1rFdGFyG11M1sJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF\
JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF9JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF9J8\
F6C2J6C2F8J8F8J8F6C2J6C2F8CJCJCJCJF8J8FeC2F8I8F8I8F8I8F5CF2J4IYFY3F3CF2J4IY3F4C2F2J4CY3F8J5Y3C2F3CF2J4IY2C^bB5R6V2UTWU2TWUV8_]B5^V9UTV4Q2V3ZWSVbZVQVa^\
B5CBaPGC2P6Z3WSGPaZ3WSCGdC3XxCfMdL4ML3McCf[2J[4J[2FJ3F2J3F[J[2ZJ5[6J[J[J[J4[FJ4FH4F[2F2J2Z5JF4[Z[2F[PgOzJFO4P[2C4Z5[5Z2[4Z[2Z[2Z[7Z[vZ2[2Z[Z[vZ7g[8WSW\
S[kZ2[7WS[29Z[uZp[14Z6[1xCp[bClP1o[26Pm[53Z[9Z[1iZ8[33Z[6wWSWSWSWSWSWSWSPu[18Z5WSZvWSWSWSWSWSZg[74Z3nWSWSWSWSWSWSWSWSWSWSWSZ1rWSWSZwWSZ76[1cZl[2Z6[13C\
2[wC[2xJ1cF1cJFJ3F2JFJFJFJ4FJF2JF6G2J3FJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF2[6JFJFM3JFC5\
V4PV2F12CFC5FC2H1kC7GVCeMHnC9H7CH7CH7CH7CH7CH7CH7CH7CMwV2UTUTV3UTVUTV9RV2RVUTV2UTWSWSWSWSV5GVaR2V4RVWVd[2V3WSWSWSWSRCy[qC[2hCc[5yCq[cC4^V3[GHOWSWSWSWS\
WS[2WSWSWSWSRWS2[O9M4K2RG5[2O3GHV[2CH2eC2M2Y2G2HRH2iVG3HC5H17CH2mC[2P4[aHw[10CcHg[vCPa[uP8[Pf[wPa[13Pf[8wH534[1sHg7pGHvrC3[1jC9H14G6V2H7gGV3HgNaH2CkJF\
JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFHML3VMaVGJFJFJFJFJFJFJFJFJFJFJFJFJFJFG2M2H1yOaM2V6C8YnG9Y2JFJFJFJFJFJFJF3JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJ\
FJFJFJFJFJFJFJFJFJFJFJFJFJFJFGF8JFJFJ2FJFJFJFJFGY2JFJFHJFJF3JFJFJFJFJFJFJFJFJFJFJ5FJ5FJFJFJFJFJFJFJFJ4FJFC5JFCFCFJFJFCoG3JFHG2FH7MH3MH4MHnK2M2K[4MC3P6\
[2X[C6H1gV4C8K2H1eKgM2C8V2NaC6MiH6V3HVH2MNaHsM8V2HnMbK2CbVHtC3M3KH1bMK2M4K2M2K3VdCGNaC4V2H5MGH9NaH5CH15M6K2M2K2M2C9H3MH8MKC2NaC2V4HgGH6[3HKMKH1eMHM3H2\
M2H5M2HMHCoH2GV2HbKM2K2V2HG2KMCaH6C2H6C2H6C9H7CH7CF17YG4F9GY2C4F28HzK2MK2MK2VKMC2NaC6H8mcCcHnC4H1dC4E1kwD4xsHa6C2H2yC12F7CcF5C5HMHaZHdCH5CHCH2CH2CH30Y\
hCgHa3SW[gH1sC2H1iC7[CwHcX[3MgV7WSVC6MgVR2Q2WSWSWSWSWSWSWSWSV2WSV4Q3V3CV4RWSWSWSV3ZRZ3CVXV2C4H5CH3rC2BCV3XV3WSVZVRV2NaV2Z3V2JqWVSYQYFqWZSZWSVWSV2HaGH1\
9G2HvC3H6C2H6C2H6C2H3C3X2ZY[X2C[Z4[2CaB3[2C2HcCHqCHjCH2CHfC2HeCyH3fC5V3C4P19C3[9O1hP4[hP2[3C[dC3[C1b[19MC3mHtC3H1dCfMPrC4HwP4C9HkOH8OC5H12M5C5HuCVH10C\
4H8VO5C16J14F14H26C2NaC6J10C4F10C4H14C8H1gCbVJbCJfCJ7CJ2CFbCFfCF7CF2C1vH8nC9HmCaH8CoG6CG16CG9C1xH6C2HCH18CH2C3HC2HnCVP8Hn[2P7HvC8P9C1cHjCH2C5P5HmP6C3V\
HqC5VC1sH1kC4P2H2PgC2P1aHM3CM2C5M4H4CH3CHtC2M3C4MP9C7V9C7HtP2VHtP3CwH8[HsM2C4P5V7C9H1iC3V7HmC2P8HjC5P8HiC7V4CcP7C28H21C1jJ1fCdF1fC7P6H10M4C8NaC86PvCH1\
6CM2RC2H2C23M3HtPaHC8HmMbP4V5CmHiM4V4C12HlP7CkHnC9KMKH1hMfV7C4PkNaMH2M2HC9M3KH19K3M4K2M2V2BV4MCaBC2HpC7NaC6M3H10M5KM8CNaV4HK2HC8HzMV2HC9M2KH1cK3M9K2H4\
V4M4VKMNaHVHV3CPkCbHiCHpK3M3K2MKM2V6MH2MC1qH7CHCH4CHfCHaVC6H1bMK3M8C5NaC6M2K2CH8C2H2C2HmCH7CH2CH5CM2HK2MK4C2K2C2K3C2HC6KC5H5K2C2M7C3M5C3vH1hK3M8K2M3KM\
H4V5NaV2CVMH3CuH1cK3M6KMK4M2KM2H2VHC8NaC4mH1bK3M4C2K4M2KM2VnH4M2CyH1cK3M8K2MKM2V3HCbNaC6VdCjH17MKMK2M6KMHVC6NaC1iHrC2M3K2M4KM5C4NaP2V3[H7C55H18K3M9KM2\
VC2sJwFwNaP9CcH8C2HC2H8CH2CHoK6CK2C2M2KMHKHKMV3C9NaC1yH8C2H13K3M4C2M2K4MHVHKCrHMaH14M6KHM4V8MC8HM6K2M3H1aMdKM2V3HV5CdH21C7VaC6uH9CH11KM7CM6KMHV5CaNaPj\
C3V2HuC2MmCKM7KM2KM2C21H7CH2CH12M6C3MCM2CM7HMC8NaC6H6CH2CHwK5CM2CK2MKMHC7NaC8mHjM2K2V2C7M2HKHdCHyK2M5C3K2MKMVdNaC2eHCfPl[8X4[hCdVHpmC2uO33CV5CbH5gC218\
H2pV2CdHtsBgMH6MfC33eHg7C6ntHftC7HvCNaC4V2H27CNaC6HuC2M5VCaH1cM7V5[4G4V[CaNaCP7CHlC5HjCj4JwFwPnV4C2tH23C4MHK1jC7M4GdC1sG2VGMCbK2CeH4qgC8HyeC16H9C6w7G4\
CG7CG2CH83CfHCtH3C2HCeH4C8Hb0C1s4H2zC5HdC3H9C7HaC2[M2VB4C3mkM1aC2MnC9[38C1o[6uCa[13C2[1oK2M3[3K6B8M8[2M7[uM4[1pCl[1uM3[C3ePkCcPkCc[2fC9PpC3rJqFqJqF7CF\
iJqFqJCJ2C2JC2J2C2J4CJ8F4CFCF7CFbJqFqJ2CJ4C2J8CJ7CFqJ2CJ4CJ5CJC3J7CFqJqFqJqFqJqFqJqFqJqFqJqFsC2JpZFpZF6JpZFpZF6JpZFpZF6JpZFpZF6JpZFpZF6JFC2N1e[e8M1j[4\
M1e[8M[eM[2V5CfM5CMfCuoFaHFkC6F6C5xM7CMhC2M7CM2CM5C5G1qCxMC34H19C3M7G7C2NaC4H[C8wHuMChH18M4NaC5XCcwHrGM4NaCkmH7CH4CH2CHfCH5hC2P9M7C15JyFyM7GC4NaC4V2Cl\
tP1n[P3XP4C24P19[PfC5eH4CHrCH2CHC2HCHaCH4CHCHC6HC4HCHCHCH3CH2CHC2HCHCHCHCHCH2CHC2H4CH7CH4CH4CHCHaCHhC5H3CH5CHhC1gZ2C7i[18C4[2sCc[fC2[fC[fC[11CaPd[4hC1\
k[tCd[18C4[9C7[2Ce[6C4a[6zY5[k8C4[hC3[dC3[3bC4[2nC6[cC4[Cf[cC4[1kC8[aC6[14C8[uC2[2C26[9gCc[eC2[dC3[9C7[1aC[7C8[eC4[9C7[9C7[43C[1jC11NaCsmHwyoCwH37eC6H\
66C2H4g2CeH5rlC2e7Hf2C15uH3t7C5H38gCf975BCuB2oC3kM6oC1e6oD1ekeC2D1ekeC2";

    fn category(c: u32) -> [u8; 2] {
        static RUNS: OnceLock<Vec<(u32, u8)>> = OnceLock::new();
        let runs = RUNS.get_or_init(|| {
            let (mut runs, mut at, mut len) = (vec![], 0, 0);
            for b in CATEGORY_RUNS.bytes() {
                if let Some(d) = (b as char).to_digit(36).filter(|_| !b.is_ascii_uppercase()) { len = len * 36 + d; continue; }
                if !runs.is_empty() { at += len.max(1); }
                runs.push((at, b - b'A'));
                len = 0;
            }
            runs
        });
        let k = 2 * runs[runs.partition_point(|r| r.0 <= c) - 1].1 as usize;
        [CATEGORIES[k], CATEGORIES[k + 1]]
    }

    /// The other cases of a character, itself included.
    fn cases(c: u32, unicode: bool) -> [u32; 3] {
        if c < 128 {
            let b = c as u8;
            if b.is_ascii_alphabetic() {
                let other = (b ^ 0x20) as u32;
                // Kelvin sign and long s
                let third = if !unicode { other } else if b | 0x20 == b'k' { 0x212a } else if b | 0x20 == b's' { 0x17f } else { other };
                return [c, other, third];
            }
            return [c; 3];
        }
        let Some(ch) = char::from_u32(c).filter(|_| unicode) else { return [c; 3] };
        if c == 0xdf { return [c, 0x1e9e, c]; }
        let one = |mut i: Box<dyn Iterator<Item = char>>| { let first = i.next(); if i.next().is_some() { None } else { first } };
        let upper = one(Box::new(ch.to_uppercase())).unwrap_or(ch);
        let lower = one(Box::new(upper.to_lowercase())).unwrap_or(ch);
        let own = one(Box::new(ch.to_lowercase())).unwrap_or(ch);
        [upper as u32, lower as u32, own as u32]
    }

    fn same_letter(a: u32, b: u32, unicode: bool) -> bool {
        a == b || cases(a, unicode).contains(&b) || cases(b, unicode).contains(&a)
    }

    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Class {
        Digit, Word, Space, Horizontal, Vertical,
        Alpha, Lower, Upper, Alnum, Ascii, Blank, Cntrl, Graph, Print, Punct, Xdigit,
        /// General category: one letter or two.
        Category(u8, u8), Cased, AnyChar, Xan, Xps, Xwd, Xuc,
    }

    fn in_class(class: Class, c: u32, ucp: bool) -> bool {
        use Class::*;
        let wide = ucp && c > 127;
        let ascii = |f: fn(&u8) -> bool| c < 128 && f(&(c as u8));
        let first = || category(c)[0];
        match class {
            Digit => ascii(u8::is_ascii_digit) || wide && &category(c) == b"Nd",
            Word => ascii(|b| b.is_ascii_alphanumeric() || *b == b'_') || wide && (matches!(first(), b'L' | b'N') || matches!(&category(c), b"Mn" | b"Pc")),
            Space => matches!(c, 9..=13 | 32) || wide && (c == 0x85 || first() == b'Z'),
            Horizontal => matches!(c, 9 | 32 | 0xa0 | 0x1680 | 0x180e | 0x2000..=0x200a | 0x202f | 0x205f | 0x3000),
            Vertical => matches!(c, 10..=13 | 0x85 | 0x2028 | 0x2029),
            Alpha => ascii(u8::is_ascii_alphabetic) || wide && first() == b'L',
            Lower => ascii(u8::is_ascii_lowercase) || wide && &category(c) == b"Ll",
            Upper => ascii(u8::is_ascii_uppercase) || wide && &category(c) == b"Lu",
            Alnum => ascii(u8::is_ascii_alphanumeric) || wide && matches!(first(), b'L' | b'N'),
            Ascii => c < 128,
            Blank => if ucp { in_class(Horizontal, c, ucp) } else { matches!(c, 9 | 32) },
            Cntrl => ascii(u8::is_ascii_control) || wide && &category(c) == b"Cc",
            Graph => ascii(u8::is_ascii_graphic) || wide && !matches!(&category(c), b"Zs" | b"Zl" | b"Zp" | b"Cc" | b"Cs" | b"Cn"),
            Print => matches!(c, 32..=126) || wide && !matches!(&category(c), b"Zl" | b"Zp" | b"Cc" | b"Cs" | b"Cn"),
            Punct => ascii(u8::is_ascii_punctuation) || wide && first() == b'P',
            Xdigit => ascii(u8::is_ascii_hexdigit),
            Category(a, b) => { let k = category(c); k[0] == a && (b == 0 || k[1] == b) }
            Cased => matches!(&category(c), b"Lu" | b"Ll" | b"Lt"),
            AnyChar => true,
            Xan => matches!(first(), b'L' | b'N'),
            Xps => matches!(c, 9..=13 | 0x85) || first() == b'Z',
            Xwd => c == 95 || matches!(first(), b'L' | b'N') || matches!(&category(c), b"Mn" | b"Pc"),
            Xuc => matches!(c, 0x24 | 0x40 | 0x60 | 0xa0..=0xd7ff | 0xe000..),
        }
    }

    #[derive(Debug)]
    struct Set { bits: [u64; 4], ranges: Vec<(u32, u32)>, classes: Vec<(Class, bool)>, negated: bool, caseless: bool, ucp: bool, unicode: bool }

    impl Set {
        fn new(ranges: Vec<(u32, u32)>, classes: Vec<(Class, bool)>, negated: bool, caseless: bool, o: &Options) -> Self {
            let mut s = Set { bits: [0; 4], ranges, classes, negated, caseless, ucp: o.ucp, unicode: o.utf || o.ucp };
            for c in 0..256u32 { if s.slow(c) { s.bits[c as usize / 64] |= 1 << (c % 64); } }
            s
        }
        fn slow(&self, c: u32) -> bool {
            let has = |c: u32| self.ranges.iter().any(|r| (r.0..=r.1).contains(&c)) || self.classes.iter().any(|(k, neg)| in_class(*k, c, self.ucp) != *neg);
            (has(c) || self.caseless && cases(c, self.unicode).into_iter().any(has)) != self.negated
        }
        fn has(&self, c: u32) -> bool {
            if c < 256 { self.bits[c as usize / 64] >> (c % 64) & 1 == 1 } else { self.slow(c) }
        }
    }

    // ---- Syntax tree ----------------------------------------------------------

    /// Something that consumes exactly one character.
    #[derive(Clone, Debug)]
    enum One { Char(u32), Letter(u32), Dot, All, Byte, Set(Rc<Set>) }

    #[derive(Clone, Copy, PartialEq, Debug)]
    enum Greed { Greedy, Lazy, Possessive }

    #[derive(Clone, Debug)]
    enum Node {
        One(One),
        Seq(Vec<Node>),
        Alt(Vec<Node>),
        Group(usize, Box<Node>),
        Repeat(Box<Node>, u32, u32, Greed),
        Assert(Assertion),
        Keep,
        Look { behind: bool, negated: bool, body: Box<Node>, at: usize },
        Atomic(Box<Node>),
        Cond(Condition, Box<Node>, Box<Node>, Option<CompileError>),
        Call(GroupRef, usize),
        Backref(GroupRef, bool, usize),
        AnyNewline,
        Grapheme,
        Fail, Accept, Commit, Prune, Skip, Then,
    }

    #[derive(Clone, Copy, PartialEq, Debug)]
    enum Assertion { LineStart, LineEnd, Caret, SubjectStart, SubjectEnd, SubjectEndNl, SearchStart, Word, NotWord, StrictEnd }

    #[derive(Clone, Debug)]
    enum GroupRef { Number(usize), Name(String) }

    #[derive(Clone, Debug)]
    enum Condition { Group(GroupRef, usize), Recursion(Option<GroupRef>, usize), Define, Look(Box<Node>), Never }

    const INFINITE: u32 = u32::MAX;

    #[derive(Clone, Copy)]
    struct Flags { i: bool, m: bool, s: bool, x: bool, xx: bool, n: bool, j: bool, u: bool }

    struct Parser<'a> {
        p: Vec<u32>,
        /// Byte offset of each character, for error positions.
        at: Vec<usize>,
        i: usize,
        o: &'a mut Options,
        f: Flags,
        groups: usize,
        names: Vec<(String, usize)>,
        depth: usize,
    }

    const MISSING_DIGITS: &str = "digits missing after \\x or in \\x{} or \\o{} or \\N{U+}";

    type Parsed<T> = Result<T, CompileError>;

    impl Parser<'_> {
        fn error<T>(&self, text: &str) -> Parsed<T> { self.error_at(text, self.i) }
        fn error_at<T>(&self, text: &str, i: usize) -> Parsed<T> { Err((text.into(), self.at[i.min(self.p.len())])) }
        fn peek(&self) -> Option<char> { self.p.get(self.i).map(|c| char::from_u32(*c).unwrap_or('\u{fffd}')) }
        fn is(&self, text: &str) -> bool { self.p[self.i..].iter().copied().take(text.len()).eq(text.bytes().map(u32::from)) }
        fn eat(&mut self, text: &str) -> bool { let yes = self.is(text); if yes { self.i += text.len(); } yes }
        fn unicode(&self) -> bool { self.o.utf || self.o.ucp }

        fn start_options(&mut self) -> Parsed<()> {
            while self.is("(*") {
                let start = self.i;
                let rest: String = self.p[self.i + 2..].iter().take_while(|c| **c != b')' as u32).filter_map(|c| char::from_u32(*c)).collect();
                match rest.as_str() {
                    "UTF" => { if self.o.never_utf { return self.error_at("using UTF is disabled by the application", start + 6); } self.o.utf = true; }
                    "UCP" => self.o.ucp = true,
                    "CR" => self.o.newline = Newline::Cr, "LF" => self.o.newline = Newline::Lf, "CRLF" => self.o.newline = Newline::CrLf,
                    "ANYCRLF" => self.o.newline = Newline::AnyCrLf, "ANY" => self.o.newline = Newline::Any, "NUL" => self.o.newline = Newline::Nul,
                    "BSR_ANYCRLF" => self.o.bsr_anycrlf = true, "BSR_UNICODE" => self.o.bsr_anycrlf = false,
                    "NO_START_OPT" | "NO_AUTO_POSSESS" | "NO_JIT" | "NO_DOTSTAR_ANCHOR" => {}
                    s if s.starts_with("LIMIT_") && s.split_once('=').is_some_and(|(_, n)| n.parse::<u32>().is_ok()) => {}
                    _ => return Ok(()),
                }
                self.i += rest.len() + 3;
            }
            Ok(())
        }

        fn alternatives(&mut self) -> Parsed<Node> {
            self.depth += 1;
            if self.depth > 250 { return self.error("parentheses are too deeply nested"); }
            let saved = self.f;
            let mut alts = vec![];
            loop {
                alts.push(self.sequence()?);
                if !self.eat("|") { break; }
            }
            self.f = saved;
            self.depth -= 1;
            Ok(if alts.len() == 1 { alts.pop().unwrap() } else { Node::Alt(alts) })
        }

        fn skip_extended(&mut self) -> Parsed<()> {
            loop {
                if self.is("(?#") {
                    match self.p[self.i..].iter().position(|c| *c == b')' as u32) {
                        Some(n) => self.i += n + 1,
                        None => { self.i = self.p.len(); return self.error("missing ) after (?# comment"); }
                    }
                } else if self.f.x && self.peek().is_some_and(|c| in_class(Class::Space, c as u32, false)) {
                    self.i += 1;
                } else if self.f.x && self.is("#") {
                    while let Some(c) = self.peek() { self.i += 1; if c == '\n' { break; } }
                } else { return Ok(()); }
            }
        }

        fn sequence(&mut self) -> Parsed<Node> {
            let mut items: Vec<Node> = vec![];
            loop {
                self.skip_extended()?;
                let Some(c) = self.peek() else { break };
                if c == '|' || c == ')' { break; }
                if self.eat("\\E") { continue; }
                if self.eat("\\Q") {
                    let mut quoted = vec![];
                    while self.i < self.p.len() && !self.eat("\\E") { quoted.push(self.literal(self.p[self.i])); self.i += 1; }
                    if let Some(last) = quoted.pop() { items.extend(quoted); let last = self.quantified(last)?; items.push(last); }
                    continue;
                }
                if self.quantifier()?.is_some() {
                    return self.error("quantifier does not follow a repeatable item");
                }
                let node = self.atom()?;
                // Option settings are not items.
                let Some(node) = node else { continue };
                self.skip_extended()?;
                if matches!(node, Node::Assert(_) | Node::Keep | Node::Fail | Node::Accept | Node::Commit | Node::Prune | Node::Skip | Node::Then) {
                    if self.quantifier()?.is_some() { return self.error("quantifier does not follow a repeatable item"); }
                    items.push(node);
                } else { let node = self.quantified(node)?; items.push(node); }
            }
            Ok(if items.len() == 1 { items.pop().unwrap() } else { Node::Seq(items) })
        }

        fn quantified(&mut self, node: Node) -> Parsed<Node> {
            self.skip_extended()?;
            let Some((min, max)) = self.quantifier()? else { return Ok(node) };
            let greed = if self.eat("+") { Greed::Possessive } else if self.eat("?") != self.f.u { Greed::Lazy } else { Greed::Greedy };
            Ok(Node::Repeat(Box::new(node), min, max, greed))
        }

        /// Parse ?, *, + or {n,m}. A malformed {} is literal text.
        fn quantifier(&mut self) -> Parsed<Option<(u32, u32)>> {
            let simple = match self.peek() { Some('?') => (0, 1), Some('*') => (0, INFINITE), Some('+') => (1, INFINITE), Some('{') => {
                let mut j = self.i + 1;
                let digit = |j: usize| self.p.get(j).filter(|c| (48..58).contains(*c));
                let spaces = |j: &mut usize| while matches!(self.p.get(*j), Some(32 | 9)) { *j += 1; };
                let number = |j: &mut usize| -> Parsed<Option<u32>> {
                    let from = *j;
                    let mut n = 0u32;
                    while let Some(c) = digit(*j) {
                        n = n * 10 + c - 48;
                        *j += 1;
                        if n > 65535 { return self.error_at("number too big in {} quantifier", *j); }
                    }
                    Ok((*j > from).then_some(n))
                };
                // Check the shape first: errors only apply to a well-formed quantifier.
                let mut k = j;
                spaces(&mut k); let a = k; while digit(k).is_some() { k += 1; } let has_min = k > a; spaces(&mut k);
                let mut has_max = false;
                if self.p.get(k) == Some(&44) { k += 1; spaces(&mut k); let b = k; while digit(k).is_some() { k += 1; } has_max = k > b; spaces(&mut k); }
                if self.p.get(k) != Some(&125) || !has_min && !has_max { return Ok(None); }
                spaces(&mut j);
                let min = number(&mut j)?;
                spaces(&mut j);
                let (min, max) = if self.p[j] == 44 {
                    j += 1; spaces(&mut j);
                    let max = number(&mut j)?;
                    spaces(&mut j);
                    (min.unwrap_or(0), max.unwrap_or(INFINITE))
                } else { (min.unwrap(), min.unwrap()) };
                if min > max { return self.error_at("numbers out of order in {} quantifier", j); }
                self.i = j + 1;
                return Ok(Some((min, max)));
            } _ => return Ok(None) };
            self.i += 1;
            Ok(Some(simple))
        }

        fn literal(&self, c: u32) -> Node {
            let letter = self.f.i && cases(c, self.unicode()).iter().any(|o| *o != c);
            Node::One(if letter { One::Letter(c) } else { One::Char(c) })
        }

        fn set(&self, class: Class, negated: bool) -> Node { Node::One(One::Set(Rc::new(Set::new(vec![], vec![(class, negated)], false, false, self.o)))) }

        fn atom(&mut self) -> Parsed<Option<Node>> {
            let c = self.p[self.i];
            self.i += 1;
            Ok(Some(match char::from_u32(c).unwrap_or('\u{fffd}') {
                '.' => Node::One(if self.f.s { One::All } else { One::Dot }),
                '^' => Node::Assert(if self.f.m { Assertion::LineStart } else { Assertion::Caret }),
                '$' => Node::Assert(if self.f.m { Assertion::LineEnd } else if self.o.dollar_endonly { Assertion::StrictEnd } else { Assertion::SubjectEndNl }),
                '[' => return self.class().map(Some),
                '(' => return self.group(),
                '\\' => return self.escape().map(Some),
                _ => self.literal(c),
            }))
        }

        fn hex(&mut self, max: usize) -> u32 {
            let mut n = 0;
            for _ in 0..max {
                let Some(d) = self.peek().and_then(|c| c.to_digit(16)) else { break };
                n = n * 16 + d;
                self.i += 1;
            }
            n
        }

        /// Digits in the given base up to the closing brace.
        fn braced_code(&mut self, base: u32) -> Parsed<u32> {
            let (mut n, mut any) = (0u32, false);
            while matches!(self.peek(), Some(' ' | '\t')) { self.i += 1; }
            while let Some(d) = self.peek().and_then(|c| c.to_digit(base)) {
                n = n.saturating_mul(base).saturating_add(d);
                self.i += 1;
                any = true;
                self.check_code(n)?;
            }
            while matches!(self.peek(), Some(' ' | '\t')) { self.i += 1; }
            if !any && self.peek().is_none_or(|c| c == '}') { return self.error(MISSING_DIGITS); }
            if !self.eat("}") {
                self.i = (self.i + 1).min(self.p.len());
                return self.error(if base == 16 { "non-hex character in \\x{} (closing brace missing?)" } else { "non-octal character in \\o{} (closing brace missing?)" });
            }
            if self.o.utf && (0xd800..0xe000).contains(&n) { self.i -= 1; return self.error("disallowed Unicode code point (>= 0xd800 && <= 0xdfff)"); }
            Ok(n)
        }
        fn check_code(&self, n: u32) -> Parsed<()> {
            if n > if self.o.utf { 0x10ffff } else { 255 } { return self.error("character code point value in \\x{} or \\o{} is too large"); }
            Ok(())
        }

        /// Escapes that stand for one character, in or out of a class.
        fn char_escape(&mut self, c: char, in_class: bool) -> Parsed<Option<u32>> {
            Ok(Some(match c {
                'a' => 7, 'e' => 27, 'f' => 12, 'n' => 10, 'r' => 13, 't' => 9,
                'x' => if self.eat("{") { self.braced_code(16)? } else {
                    if !self.peek().is_some_and(|c| c.is_ascii_hexdigit()) { return self.error(MISSING_DIGITS); }
                    self.hex(2)
                },
                'o' => { if !self.eat("{") { return self.error("missing opening brace after \\o"); } self.braced_code(8)? }
                'c' => {
                    let Some(c) = self.peek() else { return self.error("\\c at end of pattern") };
                    self.i += 1;
                    if !(' '..='~').contains(&c) { return self.error("\\c must be followed by a printable ASCII character"); }
                    (c.to_ascii_uppercase() as u32) ^ 64
                }
                '0'..='7' if c == '0' || in_class => {
                    let mut n = c as u32 - 48;
                    for _ in 0..2 { let Some(d) = self.peek().and_then(|c| c.to_digit(8)) else { break }; n = n * 8 + d; self.i += 1; }
                    if n > 255 && !self.o.utf { return self.error("octal value is greater than \\377 in 8-bit non-UTF-8 mode"); }
                    n
                }
                c if !c.is_ascii_alphanumeric() => self.p[self.i - 1],
                _ => return Ok(None),
            }))
        }

        fn class_escape(&mut self, c: char) -> Parsed<Option<(Class, bool)>> {
            let class = match c.to_ascii_lowercase() {
                'd' => Class::Digit, 'w' => Class::Word, 's' => Class::Space, 'h' => Class::Horizontal, 'v' => Class::Vertical,
                'p' => {
                    let mut negated = c == 'P';
                    let bad = "malformed \\P or \\p sequence";
                    let name: String = if self.eat("{") {
                        if self.eat("^") { negated = !negated; }
                        let Some(n) = self.p[self.i..].iter().position(|c| *c == b'}' as u32) else { self.i = self.p.len(); return self.error(bad) };
                        let name = self.p[self.i..self.i + n].iter().filter_map(|c| char::from_u32(*c)).filter(|c| !matches!(c, ' ' | '_' | '-')).collect();
                        self.i += n + 1;
                        name
                    } else {
                        let Some(c) = self.peek() else { return self.error(bad) };
                        self.i += 1;
                        c.to_string()
                    };
                    let class = match name.to_ascii_lowercase().as_str() {
                        "any" => Class::AnyChar, "l&" | "lc" => Class::Cased, "xan" => Class::Xan, "xsp" | "xps" => Class::Xps, "xwd" => Class::Xwd, "xuc" => Class::Xuc,
                        k @ ("c" | "l" | "m" | "n" | "p" | "s" | "z" | "cc" | "cf" | "cn" | "co" | "cs" | "ll" | "lm" | "lo" | "lt" | "lu" | "mc" | "me" | "mn"
                            | "nd" | "nl" | "no" | "pc" | "pd" | "pe" | "pf" | "pi" | "po" | "ps" | "sc" | "sk" | "sm" | "so" | "zl" | "zp" | "zs") => {
                            let k = k.as_bytes();
                            // Caseless matching does not tell the cases apart.
                            if self.f.i && matches!(k, b"lu" | b"ll" | b"lt") { Class::Cased } else { Class::Category(k[0].to_ascii_uppercase(), k.get(1).copied().unwrap_or(0)) }
                        }
                        _ => return self.error("unknown property after \\P or \\p"),
                    };
                    return Ok(Some((class, negated)));
                }
                _ => return Ok(None),
            };
            Ok(Some((class, c.is_ascii_uppercase())))
        }

        fn escape(&mut self) -> Parsed<Node> {
            let Some(c) = self.peek() else { return self.error("\\ at end of pattern") };
            self.i += 1;
            if let Some((class, negated)) = self.class_escape(c)? { return Ok(self.set(class, negated)); }
            if let Some(code) = self.char_escape(c, false)? { return Ok(self.literal(code)); }
            Ok(match c {
                'b' => Node::Assert(Assertion::Word), 'B' => Node::Assert(Assertion::NotWord),
                'A' => Node::Assert(Assertion::SubjectStart), 'z' => Node::Assert(Assertion::StrictEnd),
                'Z' => Node::Assert(Assertion::SubjectEnd), 'G' => Node::Assert(Assertion::SearchStart),
                'K' => Node::Keep, 'R' => Node::AnyNewline, 'X' => Node::Grapheme, 'C' => Node::One(One::Byte),
                'N' => {
                    if self.is("{U+") {
                        self.i += 3;
                        if !self.o.utf { while self.peek().is_some_and(|c| c.is_ascii_hexdigit()) { self.i += 1; } if self.is("}") { self.i += 1; }
                            return self.error("\\N{U+dddd} is supported only in Unicode (UTF) mode"); }
                        let code = self.braced_code(16)?;
                        return Ok(self.literal(code));
                    }
                    if self.is("{") && { let at = self.i; let q = self.quantifier()?.is_none(); self.i = at; q } { self.i += 1; return self.unsupported(); }
                    Node::One(One::Dot)
                }
                'F' | 'L' | 'l' | 'U' | 'u' => return self.unsupported(),
                '1'..='9' => {
                    // A back reference if below 10 or if that many groups exist; else octal.
                    let from = self.i - 1;
                    let mut n = c as usize - 48;
                    while let Some(d) = self.peek().and_then(|c| c.to_digit(10)) { n = (n * 10 + d as usize).min(1 << 20); self.i += 1; }
                    if n < 10 || c >= '8' || n <= self.groups { return Ok(Node::Backref(GroupRef::Number(n), self.f.i, self.at[self.i])); }
                    self.i = from;
                    let mut code = 0;
                    for _ in 0..3 { let Some(d) = self.peek().and_then(|c| c.to_digit(8)) else { break }; code = code * 8 + d; self.i += 1; }
                    if code > 255 && !self.o.utf { return self.error("octal value is greater than \\377 in 8-bit non-UTF-8 mode"); }
                    self.literal(code)
                }
                'g' => {
                    let missing = "\\g is not followed by a braced, angle-bracketed, or quoted name/number or by a plain number";
                    match self.peek() {
                        Some(open @ ('<' | '\'')) => {
                            self.i += 1;
                            let close = if open == '<' { '>' } else { '\'' };
                            let start = self.i;
                            let target = if self.peek().is_some_and(|c| c.is_ascii_digit() || c == '+' || c == '-') { self.group_number()? } else { GroupRef::Name(self.name(close)?) };
                            if matches!(target, GroupRef::Number(_)) && !self.eat(&close.to_string()) { return self.error("syntax error in subpattern number (missing terminator?)"); }
                            Node::Call(target, self.at[start])
                        }
                        Some('{') => {
                            self.i += 1;
                            let numeric = self.peek().is_some_and(|c| c.is_ascii_digit() || c == '-' || c == '+');
                            let open = self.i - 1;
                            let target = if numeric { let n = self.group_number().map_err(|(t, at)| if t.starts_with("reference") { (t, self.at[open]) } else { (t, at) })?; if !self.eat("}") { return self.error(missing); } n } else { GroupRef::Name(self.name('}')?) };
                            if matches!(target, GroupRef::Number(0)) { return self.error("reference to non-existent subpattern"); }
                            Node::Backref(target, self.f.i, self.at[self.i])
                        }
                        Some(c) if c.is_ascii_digit() || c == '-' || c == '+' => { let n = self.group_number()?; Node::Backref(n, self.f.i, self.at[self.i]) }
                        _ => return self.error(missing),
                    }
                }
                'k' => {
                    let close = match self.peek() { Some('<') => '>', Some('{') => '}', Some('\'') => '\'', _ => return self.error("\\k is not followed by a braced, angle-bracketed, or quoted name") };
                    self.i += 1;
                    let at = self.at[self.i];
                    let name = self.name(close)?;
                    Node::Backref(GroupRef::Name(name), self.f.i, at)
                }
                _ => return self.error("unrecognized character follows \\"),
            })
        }

        fn unsupported<T>(&self) -> Parsed<T> { self.error("PCRE2 does not support \\F, \\L, \\l, \\N{name}, \\U, or \\u") }

        /// An absolute or relative group number.
        fn group_number(&mut self) -> Parsed<GroupRef> {
            let sign = self.peek().filter(|c| matches!(c, '+' | '-'));
            if sign.is_some() { self.i += 1; }
            let (mut n, mut any) = (0usize, false);
            while let Some(d) = self.peek().and_then(|c| c.to_digit(10)) {
                n = n * 10 + d as usize; self.i += 1; any = true;
                if n > 65535 { return self.error("subpattern number is too big"); }
            }
            if !any { return self.error("digit expected after (?+ or (?-"); }
            if sign.is_some() && n == 0 { return self.error("a relative value of zero is not allowed"); }
            Ok(GroupRef::Number(match sign {
                Some('-') => { if n > self.groups { return self.error("reference to non-existent subpattern"); } self.groups + 1 - n }
                Some(_) => self.groups + n,
                None => n,
            }))
        }

        fn name(&mut self, close: char) -> Parsed<String> {
            let mut name = String::new();
            if self.peek().is_some_and(|c| c.is_ascii_digit()) { self.i += 1; return self.error("subpattern name must start with a non-digit"); }
            while let Some(c) = self.peek().filter(|c| in_class(Class::Word, *c as u32, self.o.utf)) {
                name.push(c);
                self.i += 1;
                if name.chars().count() > 128 { return self.error("subpattern name is too long (maximum 128 code units)"); }
            }
            if name.is_empty() { return self.error("subpattern name expected"); }
            if close == ')' && self.peek().is_none() { return self.error("missing closing parenthesis"); }
            if self.peek() != Some(close) { return self.error("syntax error in subpattern name (missing terminator?)"); }
            self.i += 1;
            Ok(name)
        }

        fn close(&mut self) -> Parsed<()> { if self.eat(")") { Ok(()) } else { self.error("missing closing parenthesis") } }

        fn capture(&mut self, name: Option<String>) -> Parsed<Node> {
            self.groups += 1;
            let n = self.groups;
            if let Some(name) = name {
                let clash = self.names.iter().any(|(old, i)| *old == name && *i != n);
                if clash && !self.f.j { return self.error_at("two named subpatterns have the same name (PCRE2_DUPNAMES not set)", self.i); }
                if self.names.iter().any(|(old, i)| *i == n && *old != name) { return self.error_at("different names for subpatterns of the same number are not allowed", self.i); }
                if !self.names.contains(&(name.clone(), n)) { self.names.push((name, n)); }
            }
            let body = self.alternatives()?;
            self.close()?;
            Ok(Node::Group(n, Box::new(body)))
        }

        fn look(&mut self, behind: bool, negated: bool) -> Parsed<Node> {
            let start = self.at[self.p[..self.i].iter().rposition(|c| *c == b'(' as u32).unwrap_or(0)];
            let body = self.alternatives()?;
            self.close()?;
            Ok(Node::Look { behind, negated, body: Box::new(body), at: start })
        }

        fn verb(&mut self) -> Parsed<Node> {
            let start = self.i;
            while self.peek().is_some_and(|c| c != ')') { self.i += 1; }
            let name: String = self.p[start..self.i].iter().filter_map(|c| char::from_u32(*c)).collect();
            let word_end = start + name.chars().take_while(|c| c.is_ascii_uppercase() || *c == '_').count();
            // Marks have no visible effect in Erlang.
            let (verb, mark) = name.split_once(':').map_or((name.as_str(), None), |(v, m)| (v, Some(m)));
            let node = match verb {
                "" | "MARK" if mark.is_some_and(|m| !m.is_empty()) => Node::Look { behind: false, negated: false, body: Box::new(Node::Seq(vec![])), at: 0 },
                "ACCEPT" => Node::Accept, "F" | "FAIL" => Node::Fail, "COMMIT" => Node::Commit, "PRUNE" => Node::Prune, "SKIP" => Node::Skip, "THEN" => Node::Then,
                "MARK" | "" if self.i < self.p.len() && mark.is_none_or(str::is_empty) && (verb == "MARK" || mark.is_some()) => return self.error_at("(*MARK) must have an argument", start + verb.len()),
                _ => return self.error_at("(*VERB) not recognized or malformed", word_end),
            };
            self.close()?;
            Ok(node)
        }

        fn group(&mut self) -> Parsed<Option<Node>> {
            if self.eat("*") {
                if self.i == self.p.len() { return self.error("quantifier does not follow a repeatable item"); }
                if self.peek().is_some_and(|c| c.is_ascii_lowercase()) {
                    // The long spellings of (?= and the like.
                    let name: String = self.p[self.i..].iter().map_while(|c| char::from_u32(*c).filter(|c| in_class(Class::Word, *c as u32, false))).collect();
                    self.i += name.len();
                    if self.i == self.p.len() { return self.error("missing closing parenthesis"); }
                    let look = match name.as_str() {
                        "atomic" => None,
                        "pla" | "positive_lookahead" => Some((false, false)), "nla" | "negative_lookahead" => Some((false, true)),
                        "plb" | "positive_lookbehind" => Some((true, false)), "nlb" | "negative_lookbehind" => Some((true, true)),
                        _ => return self.error("(*alpha_assertion) not recognized"),
                    };
                    if !self.eat(":") { return self.error("(*alpha_assertion) not recognized"); }
                    return if let Some((behind, negated)) = look { self.look(behind, negated).map(Some) } else {
                        let body = self.alternatives()?;
                        self.close()?;
                        Ok(Some(Node::Atomic(Box::new(body))))
                    };
                }
                return self.verb().map(Some);
            }
            if !self.eat("?") {
                if self.f.n { let body = self.alternatives()?; self.close()?; return Ok(Some(non_capturing(body))); }
                return self.capture(None).map(Some);
            }
            let Some(c) = self.peek() else { return self.error("missing closing parenthesis") };
            self.i += 1;
            Ok(Some(match c {
                ':' => { let body = self.alternatives()?; self.close()?; non_capturing(body) }
                '>' => { let body = self.alternatives()?; self.close()?; Node::Atomic(Box::new(body)) }
                '|' => {
                    // Every alternative numbers its groups from the same point.
                    let (first, saved) = (self.groups, self.f);
                    let (mut most, mut alts) = (first, vec![]);
                    loop {
                        self.groups = first;
                        alts.push(self.sequence()?);
                        most = most.max(self.groups);
                        if !self.eat("|") { break; }
                    }
                    self.groups = most;
                    self.f = saved;
                    self.close()?;
                    Node::Alt(alts)
                }
                '=' => self.look(false, false)?,
                '!' => self.look(false, true)?,
                '<' if self.eat("=") => self.look(true, false)?,
                '<' if self.eat("!") => self.look(true, true)?,
                '<' | '\'' => { let name = self.name(if c == '<' { '>' } else { '\'' })?; self.capture(Some(name))? }
                'P' => match self.peek() {
                    Some('<') => { self.i += 1; let name = self.name('>')?; self.capture(Some(name))? }
                    Some('=') => { self.i += 1; let at = self.at[self.i]; let name = self.name(')')?; Node::Backref(GroupRef::Name(name), self.f.i, at) }
                    Some('>') => { self.i += 1; let at = self.at[self.i]; let name = self.name(')')?; Node::Call(GroupRef::Name(name), at) }
                    None => return self.error("missing closing parenthesis"),
                    _ => { self.i += 1; return self.error("unrecognized character after (?P"); }
                },
                '&' => { let at = self.at[self.i]; let name = self.name(')')?; Node::Call(GroupRef::Name(name), at) }
                'R' => { if !self.eat(")") { return self.error("(?R (recursive pattern call) must be followed by a closing parenthesis"); } Node::Call(GroupRef::Number(0), 0) }
                'C' => {
                    while self.peek().is_some_and(|c| c.is_ascii_digit()) { self.i += 1; }
                    if !self.eat(")") { return self.error("closing parenthesis for (?C expected"); }
                    return Ok(None);
                }
                '(' => self.conditional()?,
                c if c.is_ascii_digit() || matches!(c, '+' | '-') && self.peek().is_some_and(|d| d.is_ascii_digit()) => {
                    self.i -= 1;
                    let n = self.group_number()?;
                    let at = self.at[self.i];
                    self.close()?;
                    Node::Call(n, at)
                }
                _ => { self.i -= 1; return self.settings(); }
            }))
        }

        /// (?ims) for the rest of the group, or (?ims:...).
        fn settings(&mut self) -> Parsed<Option<Node>> {
            let saved = self.f;
            let mut on = true;
            if self.eat("^") { self.f = Flags { i: false, m: false, s: false, x: false, xx: false, n: false, ..self.f }; }
            loop {
                let Some(c) = self.peek() else { return self.error("missing closing parenthesis") };
                self.i += 1;
                match c {
                    '-' if on => on = false,
                    '-' => return self.error("invalid hyphen in option setting"),
                    '+' if self.peek().is_none() => return self.error("missing closing parenthesis"),
                    'i' => self.f.i = on, 'm' => self.f.m = on, 's' => self.f.s = on, 'n' => self.f.n = on, 'a' => { if self.peek().is_some_and(|c| matches!(c, 'D' | 'S' | 'W' | 'P' | 'T')) { self.i += 1; } } 'J' => self.f.j = on, 'U' => self.f.u = on,
                    'x' => { self.f.x = on; self.f.xx = self.eat("x") && on; }
                    ')' => return Ok(None),
                    ':' => { let body = self.alternatives()?; self.close()?; self.f = saved; return Ok(Some(non_capturing(body))); }
                    _ => return self.error("unrecognized character after (? or (?-"),
                }
            }
        }

        fn conditional(&mut self) -> Parsed<Node> {
            let start = self.i;
            if self.i == self.p.len() { return self.error("missing closing parenthesis"); }
            let open = self.at[start - 3];
            let condition = if self.is("?=") || self.is("?!") || self.is("?<=") || self.is("?<!") {
                Condition::Look(Box::new(self.group()?.unwrap()))
            } else {
                let named = self.p[self.i..].iter().position(|c| in_class(Class::Word, *c, true)).unwrap_or(0);
                let named = if self.is("R&") { 2 } else { named };
                let at = if self.peek().is_some_and(|c| c.is_ascii_digit() || matches!(c, '+' | '-')) { self.at[self.i - 1] } else { self.at[self.i + named] };
                let condition = if self.eat("DEFINE)") { self.i -= 1; Condition::Define }
                else if self.eat("R&") { let name = self.name(')')?; self.i -= 1; Condition::Recursion(Some(GroupRef::Name(name)), at) }
                else if self.is("R") && self.p.get(self.i + 1).is_some_and(|c| *c == 41 || (48..58).contains(c)) {
                    self.i += 1;
                    if self.is(")") { Condition::Recursion(None, at) } else { Condition::Recursion(Some(self.group_number()?), at) }
                }
                else if self.peek().is_some_and(|c| c.is_ascii_digit() || matches!(c, '+' | '-')) {
                    let n = self.group_number()?;
                    if matches!(n, GroupRef::Number(0)) { return self.error("reference to non-existent subpattern"); }
                    Condition::Group(n, at)
                }
                else if let Some(open @ ('<' | '\'')) = self.peek() { self.i += 1; let name = self.name(if open == '<' { '>' } else { '\'' })?; Condition::Group(GroupRef::Name(name), at) }
                else if self.is("VERSION") { while self.peek().is_some_and(|c| c != ')') { self.i += 1; } Condition::Never }
                else { let name = self.name(')')?; self.i -= 1; Condition::Group(GroupRef::Name(name), at) };
                if !self.eat(")") { return self.error("missing closing parenthesis for condition"); }
                condition
            };
            let saved = self.f;
            let yes = self.sequence()?;
            let no = if self.eat("|") { self.sequence()? } else { Node::Seq(vec![]) };
            self.f = saved;
            // Reported after unknown references.
            let mut bad = None;
            if define_has_branch(&condition, &no) { bad = Some(("DEFINE subpattern contains more than one branch", self.at[start])); }
            while self.eat("|") { self.sequence()?; bad = Some(("conditional subpattern contains more than two branches", open)); }
            self.f = saved;
            let bad = bad.map(|(text, at)| (text.to_string(), at));
            self.close()?;
            Ok(Node::Cond(condition, Box::new(yes), Box::new(no), bad))
        }

        fn class(&mut self) -> Parsed<Node> {
            if self.is("[:<:]]") || self.is("[:>:]]") {
                let start = self.is("[:<:]]");
                self.i += 6;
                let word = |negated| Box::new(self.set(Class::Word, negated));
                let look = |behind, negated, body| Node::Look { behind, negated, body, at: 0 };
                return Ok(Node::Seq(vec![look(true, start, word(false)), look(false, !start, word(false))]));
            }
            let negated = self.eat("^");
            let (mut ranges, mut classes, mut first) = (vec![], vec![], true);
            let mut quoting = false;
            loop {
                let Some(c) = self.peek() else { return self.error("missing terminating ] for character class") };
                if quoting { if self.eat("\\E") { quoting = false; continue; } }
                else if self.eat("\\Q") { quoting = true; continue; }
                else if self.eat("\\E") { continue; }
                if c == ']' && !first && !quoting { self.i += 1; break; }
                first = false;
                if !quoting && self.f.xx && matches!(c, ' ' | '\t') { self.i += 1; continue; }
                if !quoting && (self.is("[:") || self.is("[.") || self.is("[=")) {
                    if let Some(class) = self.posix()? { classes.push(class); self.no_range()?; continue; }
                }
                let low = if quoting { self.i += 1; c as u32 } else {
                    match self.class_item()? { Ok(c) => c, Err(class) => { classes.push(class); self.no_range()?; continue; } }
                };
                // a-z, unless the hyphen comes last
                if !quoting && self.is("-") && self.p.get(self.i + 1).is_some_and(|c| *c != b']' as u32) {
                    self.i += 1;
                    if self.is("[:") { if self.posix()?.is_some() { return self.error("invalid range in character class"); } }
                    let high = match self.class_item()? { Ok(c) => c, Err(_) => return self.error("invalid range in character class") };
                    if high < low { return self.error("range out of order in character class"); }
                    ranges.push((low, high));
                } else { ranges.push((low, low)); }
            }
            Ok(Node::One(One::Set(Rc::new(Set::new(ranges, classes, negated, self.f.i, self.o)))))
        }

        /// A hyphen after \d or [:alpha:] must not look like a range.
        fn no_range(&mut self) -> Parsed<()> {
            if self.is("-") && self.p.get(self.i + 1).is_some_and(|c| *c != b']' as u32) { self.i += 1; return self.error("invalid range in character class"); }
            Ok(())
        }

        fn class_item(&mut self) -> Parsed<Result<u32, (Class, bool)>> {
            let c = self.p[self.i];
            self.i += 1;
            if c != b'\\' as u32 { return Ok(Ok(c)); }
            let Some(c) = self.peek() else { return self.error("\\ at end of pattern") };
            self.i += 1;
            if let Some(class) = self.class_escape(c)? { return Ok(Err(class)); }
            if c == 'b' { return Ok(Ok(8)); }
            if let Some(code) = self.char_escape(c, true)? { return Ok(Ok(code)); }
            match c {
                'N' => self.error("\\N is not supported in a class"),
                'R' | 'X' | 'B' => self.error("escape sequence is invalid in character class"),
                'F' | 'L' | 'l' | 'U' | 'u' => self.unsupported(),
                _ => self.error("unrecognized character follows \\"),
            }
        }

        fn posix(&mut self) -> Parsed<Option<(Class, bool)>> {
            let kind = self.p[self.i + 1];
            let from = self.i + 2;
            let mut j = from;
            while self.p.get(j).is_some_and(|c| *c != kind && !matches!(*c, 93 | 92 | 91)) { j += 1; }
            if self.p.get(j) != Some(&kind) || self.p.get(j + 1) != Some(&93) { return Ok(None); }
            if kind != b':' as u32 { return self.error_at("POSIX collating elements are not supported", j + 2); }
            let mut name: String = self.p[from..j].iter().filter_map(|c| char::from_u32(*c)).collect();
            let negated = name.starts_with('^');
            if negated { name.remove(0); }
            let class = match name.as_str() {
                "alpha" => Class::Alpha, "lower" => Class::Lower, "upper" => Class::Upper, "alnum" => Class::Alnum, "ascii" => Class::Ascii,
                "blank" => Class::Blank, "cntrl" => Class::Cntrl, "digit" => Class::Digit, "graph" => Class::Graph, "print" => Class::Print,
                "punct" => Class::Punct, "space" => Class::Space, "word" => Class::Word, "xdigit" => Class::Xdigit,
                _ => return self.error_at("unknown POSIX class name", j + 2),
            };
            self.i = j + 2;
            Ok(Some((class, negated)))
        }
    }

    fn define_has_branch(c: &Condition, no: &Node) -> bool { matches!(c, Condition::Define) && !matches!(no, Node::Seq(v) if v.is_empty()) }

    /// Keeps a quantifier from reaching into the group.
    fn non_capturing(body: Node) -> Node { if matches!(body, Node::Alt(_)) { body } else { Node::Alt(vec![body]) } }

    /// The most characters a node can match, None if unlimited or unknown.
    fn max_length(n: &Node, groups: &HashMap<usize, &Node>, depth: usize) -> Option<usize> {
        Some(match n {
            Node::One(_) => 1,
            Node::Seq(v) => v.iter().map(|n| max_length(n, groups, depth)).sum::<Option<usize>>()?,
            Node::Alt(v) => v.iter().map(|n| max_length(n, groups, depth)).collect::<Option<Vec<_>>>()?.into_iter().max().unwrap_or(0),
            Node::Group(_, b) | Node::Atomic(b) => max_length(b, groups, depth)?,
            Node::Repeat(b, _, max, _) => { let n = max_length(b, groups, depth)?; if n == 0 { 0 } else if *max == INFINITE { return None } else { n * *max as usize } }
            Node::Cond(_, a, b, _) => max_length(a, groups, depth)?.max(max_length(b, groups, depth)?),
            Node::AnyNewline => 2,
            Node::Call(GroupRef::Number(g), _) | Node::Backref(GroupRef::Number(g), ..) if depth < 20 => max_length(groups.get(g)?, groups, depth + 1)?,
            Node::Call(..) | Node::Backref(..) | Node::Grapheme => return None,
            _ => 0,
        })
    }

    // ---- Program --------------------------------------------------------------

    #[derive(Debug)]
    enum Op {
        One(One),
        /// Repetition of a single character.
        Run(One, u32, u32, Greed),
        Jump(usize),
        /// Try the first address, then the second.
        Split(usize, usize),
        Save(usize),
        /// End of a group that can be called as a subroutine.
        Return(usize),
        LoopStart(usize),
        /// Slot, min, max, lazy, exit address. The body follows a LoopEnter.
        Loop(usize, u32, u32, bool, usize),
        LoopEnter(usize),
        Assert(Assertion),
        Keep,
        /// Lookaround: behind, negated, longest match, address after it.
        Look(bool, bool, usize, usize),
        Atomic(usize),
        SubEnd,
        IfGroup(Vec<usize>, usize),
        IfRecursion(Option<Vec<usize>>, usize),
        /// Address of the lookaround and of the other branch.
        IfLook(usize),
        Call(usize),
        Backref(Vec<usize>, bool),
        AnyNewline,
        Grapheme,
        Fail, Accept, Commit, Prune, Skip,
        /// Start of the last alternative; go to the next alternative after a failure.
        Branch, Then(usize),
        Match,
    }

    pub struct Regex {
        code: Vec<Op>,
        entries: Vec<usize>,
        loops: usize,
        pub groups: usize,
        /// Whether the unicode option was given, rather than (*UTF).
        pub unicode: bool,
        /// Sorted by name.
        pub names: Vec<(String, usize)>,
        pub options: Options,
        /// Bytes a match can start with, when known.
        first: Option<[bool; 256]>,
    }

    struct Emitter<'a> {
        code: Vec<Op>, entries: Vec<usize>, loops: usize, names: &'a [(String, usize)], groups: usize,
        bodies: HashMap<usize, &'a Node>,
        /// The enclosing alternative, for (*THEN).
        branch: usize,
        /// Enclosing groups, which (*ACCEPT) closes.
        open: Vec<usize>,
    }

    impl Emitter<'_> {
        fn resolve(&self, r: &GroupRef, at: usize) -> Parsed<Vec<usize>> {
            let found: Vec<usize> = match r {
                GroupRef::Number(n) => if *n <= self.groups { vec![*n] } else { vec![] },
                GroupRef::Name(name) => self.names.iter().filter(|(n, _)| n == name).map(|(_, i)| *i).collect(),
            };
            if found.is_empty() { Err(("reference to non-existent subpattern".into(), at)) } else { Ok(found) }
        }

        fn emit(&mut self, node: &Node) -> Parsed<()> {
            match node {
                Node::One(o) => self.code.push(Op::One(o.clone())),
                Node::Seq(v) => for n in v { self.emit(n)?; },
                Node::Alt(v) => {
                    let (mut ends, outer) = (vec![], self.branch);
                    for (i, n) in v.iter().enumerate() {
                        // A single alternative is only a group.
                        if v.len() > 1 { self.branch = self.code.len(); self.code.push(Op::Branch); }
                        self.emit(n)?;
                        if i + 1 == v.len() { break; }
                        ends.push(self.code.len());
                        self.code.push(Op::Fail);
                        self.code[self.branch] = Op::Split(self.branch + 1, self.code.len());
                    }
                    self.branch = outer;
                    let end = self.code.len();
                    for e in ends { self.code[e] = Op::Jump(end); }
                }
                Node::Group(n, body) => {
                    self.entries[*n] = self.code.len();
                    self.code.push(Op::Save(2 * n));
                    self.open.push(*n);
                    self.emit(body)?;
                    self.open.pop();
                    self.code.push(Op::Save(2 * n + 1));
                    self.code.push(Op::Return(*n));
                }
                Node::Repeat(_, _, 0, _) => {
                    // Never runs, but its groups can still be called.
                    let Node::Repeat(body, ..) = node else { unreachable!() };
                    let jump = self.code.len();
                    self.code.push(Op::Fail);
                    self.emit(body)?;
                    self.code[jump] = Op::Jump(self.code.len());
                }
                Node::Repeat(body, min, max, greed) => {
                    if let Node::One(o) = &**body { self.code.push(Op::Run(o.clone(), *min, *max, *greed)); return Ok(()); }
                    if (*min, *max) == (1, 1) { return self.emit(body); }
                    let atomic = self.code.len();
                    if *greed == Greed::Possessive { self.code.push(Op::Fail); }
                    let slot = self.loops;
                    self.loops += 1;
                    self.code.push(Op::LoopStart(slot));
                    let test = self.code.len();
                    self.code.push(Op::Fail);
                    self.code.push(Op::LoopEnter(slot));
                    self.emit(body)?;
                    self.code.push(Op::Jump(test));
                    self.code[test] = Op::Loop(slot, *min, *max, *greed == Greed::Lazy, self.code.len());
                    if *greed == Greed::Possessive { self.code.push(Op::SubEnd); self.code[atomic] = Op::Atomic(self.code.len()); }
                }
                Node::Assert(a) => self.code.push(Op::Assert(*a)),
                Node::Keep => self.code.push(Op::Keep),
                Node::Look { behind, negated, body, at: start } => {
                    let at = self.code.len();
                    self.code.push(Op::Fail);
                    self.emit(body)?;
                    self.code.push(Op::SubEnd);
                    let longest = if *behind {
                        match max_length(body, &self.bodies, 0) {
                            None => return Err(("length of lookbehind assertion is not limited".into(), *start)),
                            Some(n) if n > 255 => return Err(("branch too long in variable-length lookbehind assertion".into(), *start)),
                            Some(n) => n,
                        }
                    } else { 0 };
                    self.code[at] = Op::Look(*behind, *negated, longest, self.code.len());
                }
                Node::Atomic(body) => {
                    let at = self.code.len();
                    self.code.push(Op::Fail);
                    self.emit(body)?;
                    self.code.push(Op::SubEnd);
                    self.code[at] = Op::Atomic(self.code.len());
                }
                Node::Cond(condition, yes, no, bad) => {
                    let test = self.code.len();
                    self.code.push(Op::Fail);
                    if let Condition::Look(look) = condition { self.emit(look)?; }
                    self.emit(yes)?;
                    let jump = self.code.len();
                    self.code.push(Op::Fail);
                    let other = self.code.len();
                    self.code[test] = match condition {
                        Condition::Group(r, at) => Op::IfGroup(self.resolve(r, *at)?, other),
                        Condition::Recursion(None, _) => Op::IfRecursion(None, other),
                        Condition::Recursion(Some(r), at) => Op::IfRecursion(Some(self.resolve(r, *at)?), other),
                        Condition::Look(_) => Op::IfLook(other),
                        Condition::Define | Condition::Never => Op::Jump(other),
                    };
                    if let Some(e) = bad { return Err(e.clone()); }
                    self.emit(no)?;
                    self.code[jump] = Op::Jump(self.code.len());
                }
                Node::Call(r, at) => { let g = self.resolve(r, *at)?[0]; self.code.push(Op::Call(g)); }
                Node::Backref(r, caseless, at) => { let g = self.resolve(r, *at)?; self.code.push(Op::Backref(g, *caseless)); }
                Node::AnyNewline => self.code.push(Op::AnyNewline),
                Node::Grapheme => self.code.push(Op::Grapheme),
                Node::Fail => self.code.push(Op::Fail),
                Node::Accept => {
                    self.code.extend(self.open.iter().rev().map(|n| Op::Save(2 * n + 1)));
                    self.code.push(Op::Accept);
                }
                Node::Commit => self.code.push(Op::Commit),
                Node::Prune => self.code.push(Op::Prune),
                Node::Skip => self.code.push(Op::Skip),
                Node::Then => self.code.push(if self.branch == usize::MAX { Op::Prune } else { Op::Then(self.branch) }),
            }
            Ok(())
        }
    }

    fn collect_groups<'a>(n: &'a Node, found: &mut HashMap<usize, &'a Node>) {
        match n {
            Node::Group(g, body) => { found.insert(*g, body); collect_groups(body, found); }
            Node::Seq(v) | Node::Alt(v) => v.iter().for_each(|n| collect_groups(n, found)),
            Node::Repeat(b, ..) | Node::Atomic(b) | Node::Look { body: b, .. } => collect_groups(b, found),
            Node::Cond(_, a, b, _) => { collect_groups(a, found); collect_groups(b, found); }
            _ => {}
        }
    }

    /// Add the bytes a node can start with. Returns whether it may match nothing,
    /// or None when the set cannot be told.
    fn first_bytes(n: &Node, o: &Options, set: &mut [bool; 256]) -> Option<bool> {
        match n {
            Node::One(one) => {
                for b in 0..256u32 {
                    // In UTF-8 a non-ASCII character starts with some byte above 127.
                    if o.utf && b > 127 { set[b as usize] |= !matches!(one, One::Char(c) if *c < 128); continue; }
                    set[b as usize] |= match one {
                        One::Char(c) => *c == b, One::Letter(c) => same_letter(*c, b, o.utf || o.ucp), One::Set(s) => s.has(b), _ => true,
                    };
                }
                Some(false)
            }
            Node::Seq(v) => { for n in v { if !first_bytes(n, o, set)? { return Some(false); } } Some(true) }
            Node::Alt(v) => { let mut empty = false; for n in v { empty |= first_bytes(n, o, set)?; } Some(empty) }
            Node::Group(_, b) | Node::Atomic(b) => first_bytes(b, o, set),
            Node::Repeat(b, min, _, _) => Some(first_bytes(b, o, set)? || *min == 0),
            Node::Assert(_) => Some(true),
            _ => None,
        }
    }

    fn decode(bytes: &[u8]) -> (u32, usize) {
        let b = bytes[0] as u32;
        let tail = |i: usize| bytes.get(i).map_or(0, |b| *b as u32 & 63);
        match b {
            0..=0xbf => (b, 1),
            0xc0..=0xdf => ((b & 31) << 6 | tail(1), 2),
            0xe0..=0xef => ((b & 15) << 12 | tail(1) << 6 | tail(2), 3),
            _ => ((b & 7) << 18 | tail(1) << 12 | tail(2) << 6 | tail(3), 4),
        }
    }

    fn check_utf8(bytes: &[u8]) -> Parsed<()> {
        let Err(e) = std::str::from_utf8(bytes) else { return Ok(()) };
        let at = e.valid_up_to();
        let rest = &bytes[at..];
        let len = match rest[0] { 0x80..=0xbf => 0, 0xc0..=0xdf => 2, 0xe0..=0xef => 3, 0xf0..=0xf7 => 4, 0xf8..=0xfb => 5, 0xfc | 0xfd => 6, _ => 7 };
        let good = rest.iter().skip(1).take_while(|b| **b & 0xc0 == 0x80).count() + 1;
        let text = match len {
            0 => "isolated byte with 0x80 bit set".to_string(),
            7 => "illegal byte (0xfe or 0xff)".into(),
            _ if good < len && good == rest.len() => format!("{} byte{} missing at end", len - good, if len - good == 1 { "" } else { "s" }),
            _ if good < len => format!("byte {} top bits not 0x80", good + 1),
            5 | 6 => format!("{len}-byte character is not allowed (RFC 3629)"),
            _ => match decode(rest).0 {
                0xd800..=0xdfff => "code points 0xd800-0xdfff are not defined".into(),
                0x110000.. => "code points greater than 0x10ffff are not defined".into(),
                _ => format!("overlong {len}-byte sequence"),
            },
        };
        Err((format!("UTF-8 error: {text}"), at))
    }

    impl Regex {
        /// `pattern` is UTF-8 when `options.utf`, otherwise any bytes.
        pub fn new(pattern: &[u8], mut options: Options) -> Result<Regex, CompileError> {
            let unicode = options.utf;
            let (mut p, mut at, mut i) = (vec![], vec![], 0);
            let utf = options.utf || !options.never_utf && pattern.starts_with(b"(*UTF)");
            if utf { check_utf8(pattern)?; }
            while i < pattern.len() {
                let (c, n) = if utf { decode(&pattern[i..]) } else { (pattern[i] as u32, 1) };
                p.push(c); at.push(i); i += n;
            }
            at.push(pattern.len());
            let o = &options;
            let f = Flags { i: o.caseless, m: o.multiline, s: o.dotall, x: o.extended, xx: false, n: o.no_auto_capture, j: o.dupnames, u: o.ungreedy };
            let mut parser = Parser { p, at, i: 0, o: &mut options, f, groups: 0, names: vec![], depth: 0 };
            parser.start_options()?;
            let node = parser.alternatives()?;
            if parser.eat(")") { return parser.error("unmatched closing parenthesis"); }
            let (groups, mut names) = (parser.groups, std::mem::take(&mut parser.names));
            names.sort();
            let mut bodies = HashMap::new();
            collect_groups(&node, &mut bodies);
            let mut e = Emitter { code: vec![], entries: vec![0; groups + 1], loops: 0, names: &names, groups, bodies, branch: usize::MAX, open: vec![] };
            e.emit(&node)?;
            e.code.push(Op::Match);
            let (code, entries, loops) = (e.code, e.entries, e.loops);
            let mut set = [false; 256];
            let first = (first_bytes(&node, &options, &mut set) == Some(false)).then_some(set);
            Ok(Regex { unicode, code, entries, loops, groups, names, options, first })
        }

        /// Search from a byte offset. Err means that the match limit was reached.
        pub fn run(&self, subject: &[u8], offset: usize, run: RunOptions) -> Result<Option<Captures>, ()> {
            let mut m = Matcher {
                re: self, s: subject, run, newline: run.newline.unwrap_or(self.options.newline), offset, start: offset,
                caps: vec![usize::MAX; 2 * self.groups + 2], loops: vec![(0, usize::MAX); self.loops], stack: vec![], frame: None,
                steps: 0, limit: run.match_limit.unwrap_or(10_000_000), control: Control::None,
            };
            let anchored = run.anchored || self.options.anchored;
            let mut start = offset;
            loop {
                if !anchored {
                    if let Some(first) = &self.first {
                        match subject[start..].iter().position(|b| first[*b as usize]) { Some(n) => start += n, None => return Ok(None) }
                        if self.options.utf { while start < subject.len() && subject[start] & 0xc0 == 0x80 { start += 1; } }
                    }
                }
                if self.options.firstline && (offset..start).any(|i| m.newline_at(i).is_some()) { return Ok(None); }
                m.start = start;
                m.caps.fill(usize::MAX);
                m.loops.fill((0, usize::MAX));
                m.caps[0] = start;
                m.control = Control::None;
                // Endless recursion is an error of its own, not the match limit.
                let end = match m.exec(0, start) { Err(()) if m.limit == 0 && run.match_limit != Some(0) => return Ok(None), r => r? };
                if let Some(end) = end {
                    m.caps[1] = end;
                    let pair = |c: &[usize]| (c[0] != usize::MAX && c[1] != usize::MAX).then_some((c[0], c[1]));
                    return Ok(Some(m.caps[..2 * self.groups + 2].chunks(2).map(pair).collect()));
                }
                m.stack.clear();
                m.frame = None;
                match m.control { Control::Commit => return Ok(None), Control::Skip(to) if to > start => { start = to; if anchored { return Ok(None); } continue; } _ => {} }
                if anchored || start >= subject.len() { return Ok(None); }
                start += if self.options.utf { decode(&subject[start..]).1 } else { 1 };
                // A match cannot start in the middle of CRLF.
                if subject[start - 1] == b'\r' && subject.get(start) == Some(&b'\n') && matches!(m.newline, Newline::CrLf | Newline::Any | Newline::AnyCrLf)
                    && !matches!(self.code[0], Op::One(One::Char(10 | 13))) && m.newline_at(start - 1) == Some(2) { start += 1; }
            }
        }
    }

    // ---- Matcher --------------------------------------------------------------

    /// A subroutine call: where to continue and what to restore.
    struct Frame { group: usize, back: usize, pos: usize, caps: Vec<usize>, loops: Vec<(u32, usize)>, prev: Option<Rc<Frame>> }

    enum Choice {
        Try(usize, usize, Option<Rc<Frame>>),
        /// Give back one character at a time: address after, lowest and current position.
        Shrink(usize, usize, usize, Option<Rc<Frame>>),
        /// Take one more character: address of the Run, position, how many are left.
        Grow(usize, usize, u32, Option<Rc<Frame>>),
        Cap(usize, usize),
        Loop(usize, (u32, usize)),
        AllCaps(Vec<usize>, Vec<(u32, usize)>),
        Stop(Control),
        Branch(usize), Then(usize),
    }

    #[derive(Clone, Copy, PartialEq)]
    enum Control { None, Commit, Prune, Skip(usize) }

    struct Matcher<'a> {
        re: &'a Regex, s: &'a [u8], run: RunOptions, newline: Newline,
        /// Where the search and this attempt started.
        offset: usize, start: usize,
        caps: Vec<usize>, loops: Vec<(u32, usize)>, stack: Vec<Choice>, frame: Option<Rc<Frame>>,
        steps: u64, limit: u64, control: Control,
    }

    impl Matcher<'_> {
        fn next(&self, pos: usize) -> Option<(u32, usize)> {
            let b = *self.s.get(pos)?;
            if b < 128 || !self.re.options.utf { return Some((b as u32, pos + 1)); }
            let (c, n) = decode(&self.s[pos..]);
            Some((c, pos + n))
        }
        fn back(&self, mut pos: usize) -> usize {
            pos -= 1;
            if self.re.options.utf { while pos > 0 && self.s[pos] & 0xc0 == 0x80 { pos -= 1; } }
            pos
        }

        /// Length of the newline at a position.
        fn newline_at(&self, pos: usize) -> Option<usize> {
            let crlf = self.s[pos.min(self.s.len())..].starts_with(b"\r\n");
            let (c, end) = self.next(pos)?;
            let one = Some(end - pos);
            match self.newline {
                Newline::Lf => if c == 10 { one } else { None },
                Newline::Cr => if c == 13 { one } else { None },
                Newline::Nul => if c == 0 { one } else { None },
                Newline::CrLf => crlf.then_some(2),
                Newline::AnyCrLf => if crlf { Some(2) } else if matches!(c, 10 | 13) { one } else { None },
                Newline::Any => if crlf { Some(2) } else if in_class(Class::Vertical, c, false) { one } else { None },
            }
        }
        fn after_newline(&self, pos: usize) -> bool {
            if pos == 0 { return false; }
            let prev = self.back(pos);
            if self.newline == Newline::CrLf { return pos >= 2 && &self.s[pos - 2..pos] == b"\r\n"; }
            // Between CR and LF is not after a newline.
            self.newline_at(prev).is_some_and(|n| prev + n == pos)
        }

        fn one(&self, one: &One, pos: usize) -> Option<usize> {
            if let One::Byte = one { return (pos < self.s.len()).then_some(pos + 1); }
            let (c, end) = self.next(pos)?;
            let yes = match one {
                One::Char(x) => *x == c,
                One::Letter(x) => same_letter(*x, c, self.re.options.utf || self.re.options.ucp),
                One::Set(s) => s.has(c),
                One::Dot => self.newline_at(pos).is_none(),
                One::All | One::Byte => true,
            };
            yes.then_some(end)
        }

        fn word(&self, pos: usize) -> bool { self.next(pos).is_some_and(|(c, _)| in_class(Class::Word, c, self.re.options.ucp)) }

        fn holds(&self, a: Assertion, pos: usize) -> bool {
            let end = self.s.len();
            let before_last = || self.newline_at(pos).is_some_and(|n| pos + n == end);
            match a {
                Assertion::SubjectStart => pos == 0,
                Assertion::Caret => pos == 0 && !self.run.notbol,
                Assertion::LineStart => if pos == 0 { !self.run.notbol } else { pos < end && self.after_newline(pos) },
                Assertion::LineEnd => if pos == end { !self.run.noteol } else { self.newline_at(pos).is_some() && !(self.s[pos] == b'\n' && pos > 0 && self.s[pos - 1] == b'\r' && self.newline_at(pos - 1) == Some(2)) },
                Assertion::SubjectEndNl => !self.run.noteol && (pos == end || before_last()),
                Assertion::SubjectEnd => pos == end || before_last(),
                Assertion::StrictEnd => pos == end,
                Assertion::SearchStart => pos == self.offset,
                Assertion::Word | Assertion::NotWord => {
                    let around = (pos > 0 && self.word(self.back(pos))) != self.word(pos);
                    around == (a == Assertion::Word)
                }
            }
        }
        fn set_cap(&mut self, slot: usize, value: usize) { self.stack.push(Choice::Cap(slot, self.caps[slot])); self.caps[slot] = value; }
        fn set_loop(&mut self, slot: usize, value: (u32, usize)) { self.stack.push(Choice::Loop(slot, self.loops[slot])); self.loops[slot] = value; }

        /// Undo everything done since `base`.
        fn unwind(&mut self, base: usize) { while self.stack.len() > base { let c = self.stack.pop().unwrap(); self.undo(c); } }
        fn undo(&mut self, c: Choice) {
            match c {
                Choice::Cap(i, v) => self.caps[i] = v,
                Choice::Loop(i, v) => self.loops[i] = v,
                Choice::AllCaps(c, l) => { self.caps = c; self.loops = l; }
                _ => {}
            }
        }

        /// Go back to the latest choice above `base`.
        fn retry(&mut self, base: usize) -> Option<(usize, usize)> {
            while self.stack.len() > base {
                match self.stack.pop().unwrap() {
                    Choice::Try(pc, pos, frame) => { self.frame = frame; return Some((pc, pos)); }
                    Choice::Shrink(pc, low, pos, frame) => {
                        let pos = self.back(pos);
                        self.frame = frame.clone();
                        if pos > low { self.stack.push(Choice::Shrink(pc, low, pos, frame)); }
                        return Some((pc, pos));
                    }
                    Choice::Grow(pc, pos, left, frame) => {
                        let Op::Run(one, ..) = &self.re.code[pc] else { unreachable!() };
                        let Some(pos) = self.one(one, pos) else { continue };
                        self.frame = frame.clone();
                        if left > 1 { self.stack.push(Choice::Grow(pc, pos, if left == INFINITE { left } else { left - 1 }, frame)); }
                        return Some((pc + 1, pos));
                    }
                    Choice::Then(branch) => {
                        let next = if let Op::Split(_, next) = self.re.code[branch] { next } else { usize::MAX };
                        while self.stack.len() > base {
                            match self.stack.last() {
                                Some(Choice::Try(pc, ..)) if *pc == next => break,
                                Some(Choice::Branch(b)) if *b == branch => break,
                                _ => { let c = self.stack.pop().unwrap(); self.undo(c); }
                            }
                        }
                    }
                    Choice::Stop(c) => { self.control = c; self.unwind(base); return None; }
                    other => self.undo(other),
                }
            }
            None
        }

        /// Run a nested program. On success only its captures stay on the stack.
        fn nested(&mut self, pc: usize, pos: usize) -> Result<Option<usize>, ()> {
            let base = self.stack.len();
            let frame = self.frame.clone();
            let result = self.exec(pc, pos)?;
            self.frame = frame;
            if result.is_some() {
                let kept: Vec<Choice> = self.stack.drain(base..).filter(|c| matches!(c, Choice::Cap(..) | Choice::Loop(..) | Choice::AllCaps(..))).collect();
                self.stack.extend(kept);
            }
            Ok(result)
        }

        fn look(&mut self, pc: usize, pos: usize) -> Result<bool, ()> {
            let Op::Look(behind, negated, longest, _) = self.re.code[pc] else { unreachable!() };
            let base = self.stack.len();
            let mut found = false;
            if behind {
                let mut from = pos;
                for n in 0..=longest {
                    if n > 0 { if from == 0 { break; } from = self.back(from); }
                    // The body must end exactly here.
                    let mark = self.stack.len();
                    let frame = self.frame.clone();
                    let mut end = self.exec(pc + 1, from)?;
                    while end.is_some_and(|e| e != pos) {
                        end = match self.retry(mark) { Some((pc, p)) => self.exec_from(pc, p, mark)?, None => None };
                    }
                    self.frame = frame;
                    if end.is_some() { found = true; break; }
                    self.unwind(mark);
                    if self.control != Control::None { break; }
                }
                if found {
                    let kept: Vec<Choice> = self.stack.drain(base..).filter(|c| matches!(c, Choice::Cap(..) | Choice::Loop(..) | Choice::AllCaps(..))).collect();
                    self.stack.extend(kept);
                }
            } else { found = self.nested(pc + 1, pos)?.is_some(); }
            if self.control != Control::None && negated { self.control = Control::None; }
            if negated && found { self.unwind(base); }
            Ok(found != negated)
        }

        fn exec(&mut self, pc: usize, pos: usize) -> Result<Option<usize>, ()> { let base = self.stack.len(); self.exec_from(pc, pos, base) }

        fn exec_from(&mut self, mut pc: usize, mut pos: usize, base: usize) -> Result<Option<usize>, ()> {
            let re = self.re;
            'run: loop {
                let ok = 'step: {
                    match &re.code[pc] {
                        Op::One(one) => match self.one(one, pos) { Some(p) => pos = p, None => break 'step false },
                        Op::Run(one, min, max, greed) => {
                            let mut n = 0;
                            while n < *min { match self.one(one, pos) { Some(p) => pos = p, None => break 'step false } n += 1; }
                            if n < *max {
                                if *greed == Greed::Lazy {
                                    self.stack.push(Choice::Grow(pc, pos, if *max == INFINITE { INFINITE } else { max - n }, self.frame.clone()));
                                } else {
                                    let low = pos;
                                    while n < *max { let Some(p) = self.one(one, pos) else { break }; pos = p; n = n.saturating_add(1); }
                                    if pos > low && *greed == Greed::Greedy { self.stack.push(Choice::Shrink(pc + 1, low, pos, self.frame.clone())); }
                                }
                            }
                        }
                        Op::Jump(to) => { pc = *to; continue 'run; }
                        Op::Split(a, b) => { self.stack.push(Choice::Try(*b, pos, self.frame.clone())); pc = *a; continue 'run; }
                        Op::Save(slot) => {
                            // The start is only visible once the group ends.
                            if slot % 2 == 0 { self.set_loop_start(*slot, pos); } else { self.close_group(*slot, pos); }
                        }
                        Op::Return(group) => {
                            if self.frame.as_ref().is_some_and(|f| f.group == *group) { pc = self.leave(); continue 'run; }
                        }
                        Op::LoopStart(slot) => self.set_loop(*slot, (0, usize::MAX)),
                        Op::Loop(slot, min, max, lazy, exit) => {
                            let (n, last) = self.loops[*slot];
                            if n >= *min && (n >= *max || last == pos && n > 0) { pc = *exit; continue 'run; }
                            if n >= *min {
                                let other = if *lazy { pc + 1 } else { *exit };
                                self.stack.push(Choice::Try(other, pos, self.frame.clone()));
                                if *lazy { pc = *exit; continue 'run; }
                            }
                        }
                        Op::LoopEnter(slot) => { let n = self.loops[*slot].0; self.set_loop(*slot, (n.saturating_add(1), pos)); }
                        Op::Assert(a) => if !self.holds(*a, pos) { break 'step false },
                        Op::Keep => self.set_cap(0, pos),
                        Op::Look(.., after) => { if !self.look(pc, pos)? { break 'step false } pc = *after; continue 'run; }
                        Op::Atomic(after) => match self.nested(pc + 1, pos)? { Some(p) => { pos = p; pc = *after; continue 'run; } None => break 'step false },
                        Op::SubEnd => return Ok(Some(pos)),
                        Op::IfGroup(groups, other) => if !groups.iter().any(|g| self.caps[2 * g + 1] != usize::MAX) { pc = *other; continue 'run; },
                        Op::IfRecursion(groups, other) => {
                            let inside = match (&self.frame, groups) { (Some(f), Some(g)) => g.contains(&f.group), (Some(_), None) => true, _ => false };
                            if !inside { pc = *other; continue 'run; }
                        }
                        Op::IfLook(other) => {
                            let Op::Look(.., after) = re.code[pc + 1] else { unreachable!() };
                            pc = if self.look(pc + 1, pos)? { after } else { *other };
                            continue 'run;
                        }
                        Op::Call(group) => {
                            // The same call at the same place would never end.
                            let (mut f, mut depth) = (&self.frame, 0);
                            while let Some(frame) = f { depth += 1; if frame.group == *group && frame.pos == pos || depth > 5000 { self.limit = 0; return Err(()); } f = &frame.prev; }
                            self.frame = Some(Rc::new(Frame { group: *group, back: pc + 1, pos, caps: self.caps.clone(), loops: self.loops.clone(), prev: self.frame.take() }));
                            pc = re.entries[*group];
                            continue 'run;
                        }
                        Op::Backref(groups, caseless) => {
                            let Some(g) = groups.iter().find(|g| self.caps[2 * **g + 1] != usize::MAX) else { break 'step false };
                            let (from, to) = (self.caps[2 * g], self.caps[2 * g + 1]);
                            let mut at = from;
                            while at < to {
                                let (Some((a, n)), Some((b, p))) = (self.next(at), self.next(pos)) else { break 'step false };
                                if a != b && !(*caseless && same_letter(a, b, re.options.utf || re.options.ucp)) { break 'step false }
                                (at, pos) = (n, p);
                            }
                        }
                        Op::AnyNewline => {
                            // Atomic: CRLF is never split.
                            if self.s[pos..].starts_with(b"\r\n") { pos += 2; } else {
                                match self.next(pos) {
                                    Some((c, p)) if if re.options.bsr_anycrlf { matches!(c, 10 | 13) } else { in_class(Class::Vertical, c, false) } => pos = p,
                                    _ => break 'step false,
                                }
                            }
                        }
                        Op::Grapheme => match self.grapheme(pos) { Some(p) => pos = p, None => break 'step false },
                        Op::Fail => break 'step false,
                        Op::Branch => self.stack.push(Choice::Branch(pc)),
                        Op::Then(branch) => self.stack.push(Choice::Then(*branch)),
                        Op::Commit => self.stack.push(Choice::Stop(Control::Commit)),
                        Op::Prune => self.stack.push(Choice::Stop(Control::Prune)),
                        Op::Skip => self.stack.push(Choice::Stop(Control::Skip(pos))),
                        Op::Accept | Op::Match => {
                            if self.frame.is_some() && matches!(re.code[pc], Op::Match | Op::Accept) { pc = self.leave(); continue 'run; }
                            let empty = pos == self.caps[0];
                            if matches!(re.code[pc], Op::Match) && empty && (self.run.notempty || self.run.notempty_atstart && pos == self.offset) { break 'step false }
                            return Ok(Some(pos));
                        }
                    }
                    true
                };
                if ok { pc += 1; continue 'run; }
                // A verb inside an assertion or atomic group ends the attempt.
                if self.control != Control::None { self.unwind(base); return Ok(None); }
                self.steps += 1;
                if self.steps > self.limit { return Err(()); }
                match self.retry(base) { Some(next) => (pc, pos) = next, None => return Ok(None) }
            }
        }

        // While a group is open its new start waits in the slot after the captures.
        fn set_loop_start(&mut self, slot: usize, pos: usize) {
            let waiting = 2 * self.re.groups + 2 + slot / 2;
            if self.caps.len() <= waiting { self.caps.resize(3 * self.re.groups + 3, usize::MAX); }
            self.set_cap(waiting, pos);
        }
        fn close_group(&mut self, slot: usize, pos: usize) {
            let start = self.caps[2 * self.re.groups + 2 + slot / 2];
            self.set_cap(slot - 1, start);
            self.set_cap(slot, pos);
        }

        /// Return from a subroutine: captures go back to what they were.
        fn leave(&mut self) -> usize {
            let frame = self.frame.take().unwrap();
            let caps = std::mem::replace(&mut self.caps, frame.caps.clone());
            let loops = std::mem::replace(&mut self.loops, frame.loops.clone());
            self.stack.push(Choice::AllCaps(caps, loops));
            self.frame = frame.prev.clone();
            frame.back
        }

        /// A character and everything that extends it, for \X.
        fn grapheme(&self, pos: usize) -> Option<usize> {
            let (first, mut end) = self.next(pos)?;
            if first == 13 && self.s.get(end) == Some(&10) { return Some(end + 1); }
            let control = |c: u32| matches!(&category(c), b"Cc" | b"Zl" | b"Zp") || c == 0xad;
            if control(first) { return Some(end); }
            let regional = |c: u32| (0x1f1e6..=0x1f1ff).contains(&c);
            let hangul = |c: u32| match c { 0x1100..=0x115f | 0xa960..=0xa97c => 1, 0x1160..=0x11a7 | 0xd7b0..=0xd7c6 => 2, 0x11a8..=0x11ff | 0xd7cb..=0xd7fb => 3,
                0xac00..=0xd7a3 => if (c - 0xac00) % 28 == 0 { 4 } else { 5 }, _ => 0 };
            let (mut last, mut flags) = (first, regional(first) as u32);
            while let Some((c, e)) = self.next(end) {
                let extends = matches!(&category(c), b"Mn" | b"Me" | b"Mc") || c == 0x200d || c == 0x200c || (0x1f3fb..=0x1f3ff).contains(&c);
                let joined = last == 0x200d && (0x2190..=0x2bff).contains(&c) || last == 0x200d && (0x1f000..=0x1faff).contains(&c);
                let syllable = matches!((hangul(last), hangul(c)), (1, 1 | 2 | 4 | 5) | (2 | 4, 2 | 3) | (3 | 5, 3));
                let pair = flags == 1 && regional(c);
                if !(extends || joined || syllable || pair) { break; }
                if pair { flags = 2; }
                (last, end) = (c, e);
            }
            Some(end)
        }
    }
}
