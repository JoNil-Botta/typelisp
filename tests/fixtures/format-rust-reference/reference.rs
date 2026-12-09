// Inputs paired with tests/format_conformance/runtime/*.tl. Rust writes the
// bytes from std::fmt and the actual stdio macros, including empty streams.
use std::cell::Cell;
use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::fs;
use std::io::{self, Write};
use std::path::Path;

struct Signals(i8);

impl fmt::Debug for Signals {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_list().entry(&self.0).entry(&"line\nbreak").finish()
    }
}

struct Id(i8);

impl fmt::Debug for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_tuple("").field(&self.0).finish()
    }
}

struct Flags(i8);

impl fmt::Debug for Flags {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_set().entry(&true).entry(&Id(self.0)).finish()
    }
}

struct Lookup(i8);

impl fmt::Debug for Lookup {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_map()
            .entry(&Id(self.0), &Signals(self.0))
            .entry(&"off\tline", &Flags(-17))
            .finish()
    }
}

struct Report(i8);

impl fmt::Debug for Report {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Report")
            .field("lookup", &Lookup(self.0))
            .field("active", &true)
            .finish()
    }
}

fn runtime(output: &Path) -> io::Result<()> {
    let save = |id, rendered: String| fs::write(output.join(id), rendered);

    struct Item {
        name: &'static str,
        value: i64,
    }
    impl fmt::Display for Item {
        fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
            out.write_str("item-display")
        }
    }
    impl fmt::Debug for Item {
        fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
            out.debug_struct("Item")
                .field("name", &self.name)
                .field("value", &self.value)
                .finish()
        }
    }
    #[derive(Debug)]
    struct Envelope {
        item: Item,
    }
    struct Direct;
    impl fmt::Display for Direct {
        fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
            out.write_str("direct")
        }
    }
    let item = Item { name: "parcel", value: 42 };
    let envelope = Envelope { item: Item { name: "nested", value: 15 } };
    let tag = Some(42);
    let empty: Option<i32> = None;
    save(
        "package-owner",
        format!("{}|{Direct}|{item:?}|{envelope:#X?}\n{tag:X?}/{empty:?}\n", envelope.item),
    )?;

    save("align-center", format!("[{:^4}]", "x"))?;
    save("align-default", format!("[{0:4}][{1:4}]", "x", 7))?;
    save("align-fill", format!("[{:_^5}]", "xy"))?;
    save("align-left", format!("[{:<4}]", 7))?;
    save("align-right", format!("[{:>4}]", "x"))?;
    save("alternate", format!("{:#X}", 171))?;
    let r#type = 7;
    save("argument-capture", format!("{type}/{type}"))?;
    save(
        "argument-cursor",
        format!("{1} {name} {} {0} {}", 3, 4, name = 5),
    )?;
    let order = Cell::new(0);
    let record = |digit| {
        order.set(order.get() * 10 + digit);
        digit
    };
    let rendered = format!(
        "{1} {0} {1} {name} {name}",
        record(1),
        record(2),
        name = record(3)
    );
    save(
        "argument-evaluation",
        format!("{rendered}\n{}\n", order.get()),
    )?;
    save("argument-implicit", format!("{} {}", 3, 4))?;
    save("argument-indexed", format!("{01} {0} {01}", 3, 4))?;
    save("argument-named", format!("{name}/{name}", name = 7))?;
    let mut bytes = Vec::with_capacity(64);
    bytes.extend([0u8, 9, 255]);
    let owner = format!("{bytes:?}|{bytes:#?}|{bytes:x?}|{bytes:X?}|{bytes:#X?}");
    let shared = format!("{0:?}|{0:#?}|{0:x?}|{0:X?}", &bytes[1..]);
    let mutable = format!("{0:?}|{0:#?}|{0:x?}|{0:X?}", &mut bytes[..2]);
    save("debug-bytes", format!("{owner}\n{shared}\n{mutable}\n"))?;
    // HashMap/HashSet order is unspecified; TypeLisp orders generated Map/Set
    // entries by rendered bytes, which these inputs share with BTree order.
    #[derive(Debug)]
    #[allow(dead_code)] // Fields are only read through Debug.
    struct Point {
        x: i64,
        y: i64,
    }
    let text = BTreeMap::from([("a", 1), ("e", 2)]);
    let points = BTreeMap::from([("q", Point { x: 1, y: 2 }), ("p", Point { x: 3, y: 4 })]);
    let hex = BTreeMap::from([(9i64, 16i64), (5, 255)]);
    let empty_map: BTreeMap<i64, i64> = BTreeMap::new();
    save(
        "debug-map",
        format!(
            "{0:?}|{0:?}|{1:?}|{2:?}|{2:x?}|{2:X?}|{3:?}|{3:#?}\n{1:#?}\n",
            text, points, hex, empty_map
        ),
    )?;
    let ints = BTreeSet::from([9i64, 5]);
    let texts = BTreeSet::from(["i", "a", "e"]);
    let empty_set: BTreeSet<i64> = BTreeSet::new();
    save(
        "debug-set",
        format!(
            "{0:?}|{0:?}|{0:x?}|{0:X?}|{1:?}|{2:?}|{2:#?}\n{0:#?}\n",
            ints, texts, empty_set
        ),
    )?;
    let report = Report(42);
    save(
        "debug-owner-builders",
        format!("{report:?}\n{report:#?}\n{report:x?}\n{report:X?}\n{report:#X?}\n"),
    )?;
    save("escape-close", format!("{}}}", 7))?;
    save("escape-open", format!("{{{}", 7))?;
    save(
        "precision-half-even",
        format!("{:.0} {:.0} {:.1}", 2.5, 3.5, 1.25),
    )?;
    save("precision-indexed", format!("[{:1$.1$}] {}", "abc", 2usize))?;
    save(
        "precision-literal",
        format!("[{:>5.2}] [{:.0}]", "abcd", "abcd"),
    )?;
    save(
        "precision-star-implicit",
        format!("{:.*} {}", 2usize, "abcd", 7),
    )?;
    save(
        "precision-star-indexed",
        format!("{2:.*} {}", 2usize, "next", "abcd"),
    )?;
    save(
        "precision-star-named",
        format!("{value:.*} {}", 2usize, "next", value = "abcd"),
    )?;

    let arguments = format_args!("inner={:#06X}/{:.2}", 42i64, "text");
    save("replay-debug", format!("{arguments:?}"))?;
    save("replay-display", format!("{arguments}"))?;
    save("replay-lower-hex", format!("{arguments:x?}"))?;
    save("replay-outer-options", format!("{arguments:_^+#24.0X?}"))?;
    save("replay-pretty", format!("{arguments:#?}"))?;
    save("replay-upper-hex", format!("{arguments:X?}"))?;

    let value = 7i64;
    let arguments = format_args!("{name}/{name}", name = value);
    save("replay-named", fmt::format(arguments))?;

    let arguments = format_args!("inner={:03}", 7i64);
    let mut writer = Vec::with_capacity(64);
    writer.write_fmt(arguments)?;
    writeln!(writer, "[{arguments:#20X?}]")?;
    fs::write(output.join("replay-writer"), writer)?;

    save("selector-binary", format!("{:b}", 42))?;
    save("selector-lower-exp", format!("{:e}", 1250))?;
    save("selector-lower-hex", format!("{:x}", -16i8))?;
    save("selector-octal", format!("{:o}", 42))?;
    save("selector-upper-exp", format!("{:E}", 1250))?;
    save("selector-upper-hex", format!("{:X}", -16i8))?;
    save("sign-minus", format!("{:-} {:-}", 7, -7))?;
    save("sign-plus", format!("{:+}", 7))?;
    save("text-empty", format!(""))?;
    save("text-literal", format!("hello world\n"))?;
    save("whitespace-trailing", format!("{0 \t\n\r}", 7))?;
    save("width-indexed", format!("[{:1$}] {}", "x", 4usize))?;
    save("width-literal", format!("[{0:2}][{0:5}]", "abc"))?;
    save("zero-padding", format!("{:_<+#08x} {:06}", 42, -42))?;

    save(
        "debug-float",
        format!(
            "{:?}|{:?}|{:?}|{:?}|{:?}|{:?}|{:?}|{:?}|{:?}\n",
            1.0,
            -0.0,
            0.0001,
            0.00001,
            1e15,
            1e16,
            123456789012345680.0,
            f64::NAN,
            0.1f32
        ),
    )?;
    save(
        "debug-lower-hex",
        format!("{:x?}|{:#x?}|{:x?}|{:x?}|{:x?}|{:08x?}\n", 255, 255, -1i8, 1.5, "AB", 171),
    )?;
    save(
        "debug-options",
        format!(
            "[{:>8?}][{:<5?}][{:>6?}][{:+?}][{:08.2?}][{:^9?}][{:_<6?}]\n",
            "ab", 'c', 42, 5, -1.5, true, ()
        ),
    )?;
    save(
        "debug-pretty-primitive",
        format!("{:#?}|{:#?}|{:#?}|{:#?}|{:#?}|{:#?}\n", -7, false, (), 'x', "ab", 1.5),
    )?;
    save(
        "debug-primitive",
        format!("{:?}|{:?}|{:?}|{:?}|{:?}|{:?}|{:?}\n", 7, -7, true, (), 'x', "ab", 255u8),
    )?;
    save(
        "debug-str-escapes",
        format!("{:?}|{:?}|{:?}|{:?}|{:?}\n", "q\"t\tn\nr\rb\\", "it's", '\'', '"', '\n'),
    )?;
    save(
        "debug-upper-hex",
        format!("{:X?}|{:#X?}|{:X?}|{:X?}|{:X?}|{:#08X?}\n", 255, 255, -1i16, 1.5, 'a', 171),
    )?;
    save(
        "display-bool-char",
        format!("[{:>6}][{:^7}][{:5}][{:-<3}][{:.2}][{:#}]\n", true, false, 'c', 'z', true, 'q'),
    )?;
    save(
        "display-float",
        format!(
            "{}|{}|{}|{}|{}|{}|{}|{}\n",
            1.0,
            -0.0,
            1e21,
            0.0000001,
            0.1,
            0.1 + 0.2,
            0.1f32,
            16777217.0f64 as f32
        ),
    )?;
    save(
        "display-integer-extremes",
        format!(
            "{}|{}|{}|{}|{}|{}|{}|{}|{}\n",
            i8::MIN,
            i16::MIN,
            i32::MIN,
            i64::MIN,
            i64::MAX,
            u8::MAX,
            u16::MAX,
            u32::MAX,
            u64::MAX
        ),
    )?;
    save(
        "float-special",
        format!(
            "[{}][{}][{}][{:+}][{:>6}][{:<6}][{:.2}][{:e}][{:?}]\n",
            f64::INFINITY,
            f64::NEG_INFINITY,
            f64::NAN,
            f64::INFINITY,
            f64::INFINITY,
            f64::NAN,
            f64::NEG_INFINITY,
            f64::INFINITY,
            f32::INFINITY
        ),
    )?;
    save(
        "precision-debug-float",
        format!("{:.1?}|{:.0?}|{:.3?}|{:.2?}|{:.1?}\n", 2.25, 0.5, 1e21, 0.00001, 7i64),
    )?;
    save(
        "precision-integer-ignored",
        format!("[{:.3}][{:8.3}][{:.0}][{:<5.1}][{:.2}]\n", 42, -7, 0, 9u8, true),
    )?;
    save(
        "selector-exp-values",
        format!(
            "{:e}|{:e}|{:.2e}|{:E}|{:e}|{:e}|{:.0e}|{:+e}|{:e}\n",
            0.0, 1234, 1234.5, 0.00012, -5, 100, 2500, 7, 1.5f32
        ),
    )?;
    save(
        "selector-radix-widths",
        format!(
            "{:x}|{:x}|{:b}|{:o}|{:X}|{:b}|{:o}\n",
            -1,
            -1i64,
            -2i8,
            -8i16,
            4294967295u32,
            0u64,
            u64::MAX
        ),
    )?;
    save(
        "sign-zero-float",
        format!(
            "[{:+}][{:+}][{}][{:08.3}][{:+.0}][{:+}][{:+05}]\n",
            -0.0, 0.0, -0.0, -1.5, 2.5, f64::NAN, 0.5
        ),
    )?;
    save(
        "zero-padding-overrides-align",
        format!("[{:<05}][{:^+06}][{:_>06}][{:<07.2}][{:*^05}]\n", 42, 7, -3, -1.5, "ab"),
    )?;
    save(
        "zero-padding-prefix",
        format!(
            "[{:#010x}][{:#06b}][{:#08o}][{:+#010X}][{:#04x}][{:#03b}]\n",
            42, 5, 8, 255, 255, 5
        ),
    )?;

    documented_examples(output)
}

fn approved_differences(output: &Path) -> io::Result<()> {
    let save = |id, rendered: String| fs::write(output.join(id), rendered);
    save("rust-doc-format", documented_format())?;
    save("precision-bytes", format!("{:.1}", "é"))?;
    save(
        "precision-named",
        format!("{value:.limit$}", value = "abc", limit = 2usize),
    )?;
    save("selector-pointer", format!("{:p}", std::ptr::null::<i64>()))?;
    save(
        "width-named",
        format!("[{name:width$}]", name = "x", width = 4usize),
    )?;

    let value = format!("{}", "held");
    let inner = format_args!("inner={:>6}", value);
    let outer = format_args!("[{inner:X?}]");
    save("replay-nested", format!("{outer}{outer}"))
}

fn documented_format() -> String {
    fn make_string(a: u32, b: &str) -> String {
        format!("{b} {a}")
    }
    let people = "Rustaceans";
    let argument = 2 + 2;
    let (x, y) = (1, 2);
    [
        format!("Hello"),
        format!("Hello, {}!", "world"),
        format!("The number is {}", 1),
        format!("{value}", value = 4),
        format!("Hello {people}!"),
        format!("{1} {} {0} {}", 1, 2),
        format!("{argument}", argument = "test"),
        format!("{name} {}", 1, name = 2),
        format!("{a} {c} {b}", a = "a", b = 'b', c = 3),
        format!("{argument}"),
        make_string(927, "label"),
        format!("test"),
        format!("hello {}", "world!"),
        format!("x = {}, y = {val}", 10, val = 30),
        format!("{x} + {y} = 3"),
    ]
    .join("\n")
        + "\n"
}

fn documented_examples(output: &Path) -> io::Result<()> {
    let save_lines = |id, lines: &[String]| fs::write(output.join(id), lines.join("\n") + "\n");
    save_lines(
        "rust-doc-fill-alignment",
        &[
            format!("Hello {:<5}!", "x"),
            format!("Hello {:-<5}!", "x"),
            format!("Hello {:^5}!", "x"),
            format!("Hello {:>5}!", "x"),
        ],
    )?;
    save_lines(
        "rust-doc-sign-zero",
        &[
            format!("Hello {:+}!", 5),
            format!("{:#x}!", 27),
            format!("{:04}", 42),
            format!("Hello {:05}!", 5),
            format!("Hello {:05}!", -5),
            format!("{:#010x}!", 27),
        ],
    )?;
    save_lines(
        "rust-doc-escaping",
        &[format!("Hello {{}}"), format!("{{ Hello")],
    )?;
    save_lines(
        "rust-doc-primitive-traits",
        &[
            format!("{} {:?}", 3, 4),
            format!("{} {:?}", 'a', 'b'),
            format!("{} {:?}", "foo\n", "bar\n"),
            format!("The value is {}", 1.5),
        ],
    )?;
    let args = format_args!("{} foo {:?}", 1, 2);
    save_lines(
        "rust-doc-format-args",
        &[
            format!("{args:?}"),
            format!("{args}"),
            fmt::format(format_args!("hello {}", "world")),
        ],
    )?;

    struct Vector2D {
        x: isize,
        y: isize,
    }

    impl fmt::Display for Vector2D {
        fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            write!(f, "({}, {})", self.x, self.y)
        }
    }
    let vector = Vector2D { x: 3, y: 4 };
    save_lines("rust-doc-owner-display", &[format!("{vector}")])?;

    let mut writer = Vec::new();
    write!(writer, "Hello {}!", "world")?;
    writeln!(writer)?;
    write!(writer, "test")?;
    write!(writer, "formatted {}", "arguments")?;
    writeln!(writer)?;
    writeln!(writer, "test")?;
    writeln!(writer, "formatted {}", "arguments")?;
    let mut text = String::new();
    use std::fmt::Write as _;
    write!(text, "{} {}", "abc", 123).expect("write to String");
    write!(writer, "s = {text:?}")?;
    fs::write(output.join("rust-doc-writer"), writer)?;
    let mut writer = Vec::new();
    writeln!(writer)?;
    fs::write(output.join("rust-doc-writer-empty"), writer)?;
    fs::write(
        output.join("rust-doc-raw-text"),
        format!("a{}é  \r\n", "\0"),
    )
}

fn replay_evaluation() {
    let order = Cell::new(0);
    let record = |digit| {
        order.set(order.get() * 10 + digit);
        digit
    };
    let args = format_args!("{1}/{0}/{1}", record(1), record(2));
    println!("{}", order.get());
    println!("{args}");
    println!("{args}");
    println!("{}", order.get());
}

fn documented_width() {
    println!("Hello {:5}!", "x");
    println!("Hello {:1$}!", "x", 5);
    println!("Hello {1:0$}!", 5, "x");
    println!("Hello {:width$}!", "x", width = 5);
    let width = 5;
    println!("Hello {:width$}!", "x");
}

fn documented_precision() {
    println!("Hello {0} is {1:.5}", "x", 0.01);
    println!("Hello {1} is {2:.0$}", 5, "x", 0.01);
    println!("Hello {0} is {2:.1$}", "x", 5, 0.01);
    println!("Hello {} is {:.*}", "x", 5, 0.01);
    println!("Hello {1} is {2:.*}", 5, "x", 0.01);
    println!("Hello {} is {2:.*}", "x", 5, 0.01);
    println!("Hello {} is {number:.prec$}", "x", prec = 5, number = 0.01);
    println!(
        "{}, `{name:.*}` has 3 fractional digits",
        "Hello",
        3,
        name = 1234.56
    );
    println!(
        "{}, `{name:.*}` has 3 characters",
        "Hello",
        3,
        name = "1234.56"
    );
    println!(
        "{}, `{name:>8.*}` has 3 right-aligned characters",
        "Hello",
        3,
        name = "1234.56"
    );
}

fn documented_stdout() -> io::Result<()> {
    print!("Hello {}!", "world");
    println!("I have a newline {}", "character at the end");
    for word in ["this ", "will ", "be ", "on ", "the ", "same ", "line "] {
        print!("{word}");
    }
    io::stdout().flush()?;
    print!("this string has a newline, why not choose println! instead?\n");
    println!("hello there!");
    println!("format {} arguments", "some");
    let local_variable = "some";
    println!("format {local_variable} arguments");
    write!(io::stdout(), "{}", format_args!("print with a {}", "macro"))?;

    fn my_fmt_fn(args: fmt::Arguments<'_>) -> io::Result<()> {
        write!(io::stdout(), "{args}")
    }
    my_fmt_fn(format_args!(", or a {} too", "function"))
}

fn main() -> io::Result<()> {
    let mut args = std::env::args_os().skip(1);
    let mode = args.next().expect("reference mode");
    match mode.to_str().expect("UTF-8 mode") {
        "runtime" => runtime(Path::new(&args.next().expect("output directory"))),
        "approved-differences" => {
            approved_differences(Path::new(&args.next().expect("output directory")))
        }
        "replay-stdout" => {
            let arguments = format_args!("<{:03}>", 7i64);
            print!("{arguments}");
            println!("{arguments:#20?}");
            Ok(())
        }
        "replay-stderr" => {
            let arguments = format_args!("<{:03}>", 7i64);
            eprint!("{arguments}");
            eprintln!("{arguments:#20x?}");
            Ok(())
        }
        "replay-evaluation" => {
            replay_evaluation();
            Ok(())
        }
        "rust-doc-width" => {
            documented_width();
            Ok(())
        }
        "rust-doc-precision" => {
            documented_precision();
            Ok(())
        }
        "rust-doc-exponent" => {
            print!("{0:.1$e}", 12345, 3);
            print!("{0:.1$e}", 12355, 3);
            Ok(())
        }
        "rust-doc-stdout" => documented_stdout(),
        "rust-doc-stdout-empty" => {
            println!();
            Ok(())
        }
        "rust-doc-stderr" => {
            eprint!("Error: Could not complete task");
            eprintln!("Error: Could not complete task");
            Ok(())
        }
        "rust-doc-stderr-empty" => {
            eprintln!();
            Ok(())
        }
        _ => panic!("unknown reference mode"),
    }
}
