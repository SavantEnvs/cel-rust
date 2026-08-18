// mayhem/kat — known-answer-test probe for mayhem/test.sh.
//
// See mayhem/kat/Cargo.toml for why this exists as a separate, dynamically
// linked binary rather than relying on `cargo test`.
//
// Evaluates a handful of FIXED CEL expressions through cel::Program and
// prints the exact computed value for each as `KAT_<NAME>=<value>`.
// mayhem/test.sh matches each line EXACTLY (grep -qxF). A parser/evaluator
// regression, or a neutered ("sabotaged") binary that prints nothing, fails
// every one of these checks.
use cel::{Context, Program, Value};

fn eval(src: &str) -> Value {
    let program = Program::compile(src)
        .unwrap_or_else(|e| panic!("kat: failed to compile {src:?}: {e}"));
    let context = Context::default();
    program
        .execute(&context)
        .unwrap_or_else(|e| panic!("kat: failed to execute {src:?}: {e}"))
}

fn main() {
    // 1) Arithmetic — operator precedence (* binds tighter than +).
    match eval("1 + 2 * 3") {
        Value::Int(v) => println!("KAT_ARITH={v}"),
        other => {
            eprintln!("kat: KAT_ARITH: unexpected value: {other:?}");
            std::process::exit(1);
        }
    }

    // 2) String concatenation.
    match eval("\"ab\" + \"cd\"") {
        Value::String(v) => println!("KAT_STRCAT={v}"),
        other => {
            eprintln!("kat: KAT_STRCAT: unexpected value: {other:?}");
            std::process::exit(1);
        }
    }

    // 3) List indexing.
    match eval("[10, 20, 30][1]") {
        Value::Int(v) => println!("KAT_LIST_INDEX={v}"),
        other => {
            eprintln!("kat: KAT_LIST_INDEX: unexpected value: {other:?}");
            std::process::exit(1);
        }
    }

    // 4) Map indexing.
    match eval("{\"a\": 1, \"b\": 2}[\"b\"]") {
        Value::Int(v) => println!("KAT_MAP_INDEX={v}"),
        other => {
            eprintln!("kat: KAT_MAP_INDEX: unexpected value: {other:?}");
            std::process::exit(1);
        }
    }
}
