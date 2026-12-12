//! The Swift target: golden output, a build of that output against a stub of
//! the runtime, target selection in the CLI, and the names it refuses. The
//! TypeScript and Dart outputs are checked against the generated files
//! committed beside the integration suites.
use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Output},
};

fn repo() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}

fn scratch(tag: &str) -> PathBuf {
    let root = std::env::temp_dir().join(format!("axton-swift-{tag}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    fs::create_dir_all(&root).unwrap();
    root
}

fn copy_dir(from: &Path, to: &Path) {
    fs::create_dir_all(to).unwrap();
    for entry in fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_dir(&entry.path(), &target);
        } else {
            fs::copy(entry.path(), target).unwrap();
        }
    }
}

/// Copy a model directory (with its committed history) so a compile cannot write into the repository.
fn model_dir(fixture: &str, root: &Path) -> PathBuf {
    let input = root.join("input");
    copy_dir(&repo().join(fixture), &input);
    input
}

fn axton(input: &Path, out: &Path, extra: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_axton"))
        .arg("compile")
        .arg(input)
        .arg(out)
        .args(extra)
        .output()
        .unwrap()
}

fn stderr(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}

fn file_names(dir: &Path) -> Vec<String> {
    let mut names: Vec<_> = fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .collect();
    names.sort();
    names
}

/// Model directories whose Swift output is kept as a golden file.
const GOLDEN: &[(&str, &str)] = &[
    ("sample", "fixtures/swift/sample"),
    ("names", "fixtures/swift/names"),
    ("compiler", "fixtures/compiler"),
];

fn generate_swift(fixture: &str, tag: &str) -> (PathBuf, PathBuf) {
    let root = scratch(tag);
    let input = model_dir(fixture, &root);
    let out = root.join("out");
    let result = axton(&input, &out, &["--target", "swift"]);
    assert!(result.status.success(), "{}", stderr(&result));
    (root, out.join("generated.swift"))
}

#[test]
fn swift_output_matches_the_golden_files() {
    let update = std::env::var_os("AXTON_UPDATE_GOLDEN").is_some();
    for (name, fixture) in GOLDEN {
        let (root, generated) = generate_swift(fixture, name);
        let golden = repo().join(format!("fixtures/swift/golden/{name}.swift"));
        let actual = fs::read_to_string(&generated).unwrap();
        if update {
            fs::create_dir_all(golden.parent().unwrap()).unwrap();
            fs::write(&golden, &actual).unwrap();
        }
        assert_eq!(
            actual,
            fs::read_to_string(&golden).unwrap(),
            "{name}: regenerate with AXTON_UPDATE_GOLDEN=1 and review the diff"
        );
        // Deterministic: a second compile of the same input is byte-identical.
        let again = root.join("again");
        let result = axton(&root.join("input"), &again, &["--target", "swift"]);
        assert!(result.status.success(), "{}", stderr(&result));
        assert_eq!(
            fs::read(again.join("generated.swift")).unwrap(),
            actual.as_bytes()
        );
        fs::remove_dir_all(root).unwrap();
    }
}

#[test]
fn swift_output_follows_the_runtime_contract() {
    let (root, generated) = generate_swift("fixtures/swift/sample", "contract");
    let swift = fs::read_to_string(generated).unwrap();
    // Section 5.3: the generated code names the contract version it was written against.
    assert!(swift.contains("private typealias _AxtonContract = Axton.GeneratedContract.V1"));
    // Section 5.2 rule 1: nothing generated or standard is referenced unqualified.
    assert!(swift.contains("public var day: Swift.String"));
    assert!(swift.contains("public var createdAt: Foundation.Date"));
    assert!(!swift.contains(": String") && !swift.contains(": UUID"));
    // Section 5.2 rule 7: client only.
    assert!(!swift.contains("HandlerInput") && !swift.contains("Handlers"));
    // Section 3.9: a nullable field is a FieldValue in filters and updates, `T?` in a create without a default.
    assert!(swift.contains("public var text: Axton.FieldValue<Swift.String>"));
    assert!(swift.contains("public var text: Swift.String?"));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn swift_names_that_need_escaping_are_escaped_and_keep_their_wire_names() {
    let (root, generated) = generate_swift("fixtures/swift/names", "escapes");
    let swift = fs::read_to_string(generated).unwrap();
    assert!(swift.contains("case `default`"));
    assert!(swift.contains("public var `default`: Swift.String"));
    assert!(swift.contains("\"default\": `default`.jsonValue"));
    assert!(swift.contains("public func `in`("));
    // A model may take the name of a Swift or Foundation type: the output qualifies its own uses.
    assert!(swift.contains("public struct Task: Axton.Model"));
    assert!(swift.contains("public struct Data: Axton.Model"));
    assert!(swift.contains("public struct Date: Axton.Model"));
    // Deprecation is carried to Swift without a warning inside the generated file.
    assert!(swift.contains("@available(*, deprecated, message: \"no longer shown\")"));
    assert!(swift.contains("private var _note: Swift.String?"));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn swift_refuses_names_that_break_the_output_and_other_targets_accept_them() {
    let cases: &[(&str, &str, &str)] = &[
        (
            "model Swift { id String @@id(id) }",
            "Swift",
            "reserved for the Swift target",
        ),
        (
            "model Foundation { id String @@id(id) }",
            "Foundation",
            "reserved for the Swift target",
        ),
        (
            "model Axton { id String @@id(id) }",
            "Axton",
            "reserved for the Swift target",
        ),
        (
            "model ModelFilter { id String @@id(id) }",
            "ModelFilter",
            "reserved for the Swift target",
        ),
        (
            "model ModelIdentity { id String @@id(id) }",
            "ModelIdentity",
            "reserved for the Swift target",
        ),
        (
            "model ModelOrder { id String @@id(id) }",
            "ModelOrder",
            "reserved for the Swift target",
        ),
        (
            "enum Axton { a } model A { id String @@id(id) }",
            "Axton",
            "reserved for the Swift target",
        ),
        (
            "model ApplicationTransaction { id String @@id(id) }",
            "ApplicationTransaction",
            "reserved for the Swift target",
        ),
        (
            "model A { id String record String @@id(id) }",
            "A.record",
            "collides with a member",
        ),
        (
            "model A { id String createRecord String @@id(id) }",
            "A.createRecord",
            "collides with a member",
        ),
        (
            "model A { id String jsonValue String @@id(id) }",
            "A.jsonValue",
            "collides with a member",
        ),
        (
            "model A { id String identity String @@id(id) }",
            "A.identity",
            "collides with a member",
        ),
        (
            "model A { id String hashValue String @@id(id) }",
            "A.hashValue",
            "collides with a member",
        ),
        (
            "model A { id String self String @@id(id) }",
            "A.self",
            "cannot be a Swift identifier",
        ),
        (
            "enum E { a rawValue } model A { id String @@id(id) }",
            "E.rawValue",
            "collides with a Swift member",
        ),
        (
            "model A { id String @@id(id) } mutation Port(a String)",
            "Port",
            "reserved for the Swift target",
        ),
        (
            "model A { id String @@id(id) } mutation M(record String)",
            "M.record",
            "cannot be used by the Swift target",
        ),
    ];
    for (n, (source, name, message)) in cases.iter().enumerate() {
        let root = scratch(&format!("refuse{n}"));
        let input = root.join("input");
        fs::create_dir_all(&input).unwrap();
        fs::write(input.join("a.model"), source).unwrap();
        let swift = axton(&input, &root.join("swift"), &["--target", "swift"]);
        assert!(!swift.status.success(), "{source} should be refused");
        let error = stderr(&swift);
        assert!(
            error.contains(name) && error.contains(message),
            "{source}: {error}"
        );
        assert!(
            !root.join("swift").join("generated.swift").exists(),
            "a refused compile writes nothing"
        );
        // The same schema compiles for the targets that existed before, or is refused for its own reason.
        let default = axton(&input, &root.join("default"), &[]);
        if default.status.success() {
            assert!(root.join("default").join("generated.dart").exists());
        } else {
            assert!(
                !stderr(&default).contains("Swift"),
                "{source}: {}",
                stderr(&default)
            );
        }
        fs::remove_dir_all(root).unwrap();
    }
}

#[test]
fn targets_are_selected_with_target() {
    let root = scratch("select");
    let input = model_dir("fixtures/swift/sample", &root);
    let all = [
        "backend.json",
        "backend.ts",
        "client.ts",
        "generated.dart",
        "generated.swift",
        "generated.ts",
        "schema.json",
    ];
    let expect = |args: &[&str], names: &[&str]| {
        let out = root.join(format!("out-{}", args.join("-")));
        let result = axton(&input, &out, args);
        assert!(result.status.success(), "{args:?}: {}", stderr(&result));
        assert_eq!(file_names(&out), names, "{args:?}");
    };
    // No `--target`: what was written before targets existed.
    expect(
        &[],
        &[
            "backend.json",
            "backend.ts",
            "client.ts",
            "generated.dart",
            "generated.ts",
            "schema.json",
        ],
    );
    expect(
        &["--target", "swift"],
        &["backend.json", "generated.swift", "schema.json"],
    );
    expect(
        &["--target", "dart"],
        &["backend.json", "generated.dart", "schema.json"],
    );
    expect(
        &["--target", "typescript"],
        &[
            "backend.json",
            "backend.ts",
            "client.ts",
            "generated.ts",
            "schema.json",
        ],
    );
    expect(
        &[
            "--target",
            "typescript",
            "--target",
            "dart",
            "--target",
            "swift",
        ],
        &all,
    );
    // Repeating a target changes nothing; the order does not matter.
    expect(
        &["--target", "swift", "--target", "swift", "--target", "dart"],
        &[
            "backend.json",
            "generated.dart",
            "generated.swift",
            "schema.json",
        ],
    );
    let unknown = axton(&input, &root.join("unknown"), &["--target", "kotlin"]);
    assert!(!unknown.status.success());
    assert!(stderr(&unknown).contains("unknown target kotlin; supported: typescript, dart, swift"));
    let missing = axton(&input, &root.join("missing"), &["--target"]);
    assert!(!missing.status.success());
    // History is written for every selection, so the targets share one version history.
    assert!(input.join("history/actions.json").exists());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn typescript_and_dart_output_is_unchanged() {
    // The generated files committed beside the integration suites are the
    // golden files of the TypeScript and Dart emitters.
    let runtimes = [
        "--backend-runtime",
        "../../packages/backend/server/index.mts",
        "--client-runtime",
        "../../packages/frontend/client-js/index.mts",
    ];
    for (name, fixture, committed) in [
        (
            "generated-api",
            "fixtures/compiler",
            "integration/generated-api",
        ),
        (
            "action-contract",
            "integration/action-contract",
            "integration/action-contract",
        ),
    ] {
        let root = scratch(name);
        let input = model_dir(fixture, &root);
        let out = root.join("out");
        let result = axton(&input, &out, &runtimes);
        assert!(result.status.success(), "{}", stderr(&result));
        assert_eq!(
            file_names(&out),
            [
                "backend.json",
                "backend.ts",
                "client.ts",
                "generated.dart",
                "generated.ts",
                "schema.json"
            ]
        );
        for file in file_names(&out) {
            assert_eq!(
                fs::read_to_string(out.join(&file)).unwrap(),
                fs::read_to_string(repo().join(committed).join(&file)).unwrap(),
                "{committed}/{file} differs from the compiler's output"
            );
        }
        fs::remove_dir_all(root).unwrap();
    }
}

// The build of generated Swift needs a Swift 6 toolchain and macOS: the runtime
// stub is compiled for macOS 15, the minimum the contract names.

fn swiftc() -> Option<String> {
    if !cfg!(target_os = "macos") {
        return None;
    }
    let found = Command::new("swiftc").arg("--version").output().ok()?;
    found.status.success().then(|| "swiftc".to_string())
}

fn triple() -> String {
    let arch = match std::env::consts::ARCH {
        "aarch64" => "arm64",
        other => other,
    };
    format!("{arch}-apple-macos15.0")
}

fn swift(args: &[&str]) -> Output {
    let mut command = Command::new("swiftc");
    command
        .args(["-swift-version", "6", "-target", &triple()])
        .args(args);
    command.output().unwrap()
}

fn assert_swift(output: &Output, what: &str) {
    assert!(
        output.status.success(),
        "{what}\n{}",
        String::from_utf8_lossy(&output.stderr)
            .lines()
            .filter(|l| !l.contains("public let schema"))
            .map(|l| &l[..l.len().min(300)])
            .collect::<Vec<_>>()
            .join("\n")
    );
}

#[test]
fn generated_swift_builds_runs_and_refuses_misuse() {
    let Some(_) = swiftc() else {
        eprintln!("skipped: needs swiftc on macOS");
        return;
    };
    let root = scratch("build");
    let stub = root.join("stub");
    fs::create_dir_all(&stub).unwrap();
    let stub_dir = stub.to_str().unwrap();
    let stub_source = repo().join("fixtures/swift/runtime-stub/Axton.swift");
    assert_swift(
        &swift(&[
            "-parse-as-library",
            "-module-name",
            "Axton",
            "-emit-module",
            "-emit-module-path",
            &format!("{stub_dir}/Axton.swiftmodule"),
            "-c",
            stub_source.to_str().unwrap(),
            "-o",
            &format!("{stub_dir}/Axton.o"),
        ]),
        "the runtime stub",
    );
    // Every golden file builds in Swift 6 mode without a warning.
    for (name, _) in GOLDEN {
        let golden = repo().join(format!("fixtures/swift/golden/{name}.swift"));
        assert_swift(
            &swift(&[
                "-warnings-as-errors",
                "-I",
                stub_dir,
                "-typecheck",
                golden.to_str().unwrap(),
            ]),
            name,
        );
    }
    // The sample is also built and run, and built as a module the misuse files import.
    let sample = repo().join("fixtures/swift/golden/sample.swift");
    let driver = repo().join("fixtures/swift/driver/main.swift");
    let program = root.join("driver");
    assert_swift(
        &swift(&[
            "-warnings-as-errors",
            "-I",
            stub_dir,
            sample.to_str().unwrap(),
            driver.to_str().unwrap(),
            &format!("{stub_dir}/Axton.o"),
            "-o",
            program.to_str().unwrap(),
        ]),
        "the driver",
    );
    let ran = Command::new(&program).output().unwrap();
    assert!(
        ran.status.success() && String::from_utf8_lossy(&ran.stdout).contains("swift driver: ok"),
        "{}{}",
        String::from_utf8_lossy(&ran.stdout),
        String::from_utf8_lossy(&ran.stderr)
    );
    let app = root.join("app");
    fs::create_dir_all(&app).unwrap();
    let app_dir = app.to_str().unwrap();
    assert_swift(
        &swift(&[
            "-parse-as-library",
            "-module-name",
            "App",
            "-I",
            stub_dir,
            "-emit-module",
            "-emit-module-path",
            &format!("{app_dir}/App.swiftmodule"),
            "-c",
            sample.to_str().unwrap(),
            "-o",
            &format!("{app_dir}/App.o"),
        ]),
        "the sample as a module",
    );
    let negatives = repo().join("fixtures/swift/negative");
    let mut checked = 0;
    for file in file_names(&negatives) {
        let path = negatives.join(&file);
        let source = fs::read_to_string(&path).unwrap();
        let expected = source
            .lines()
            .next()
            .and_then(|l| l.strip_prefix("// expect: "))
            .unwrap_or_else(|| panic!("{file}: the first line must say `// expect: <message>`"));
        let result = swift(&[
            "-I",
            stub_dir,
            "-I",
            app_dir,
            "-typecheck",
            path.to_str().unwrap(),
        ]);
        assert!(!result.status.success(), "{file} must not compile");
        assert!(
            String::from_utf8_lossy(&result.stderr).contains(expected),
            "{file}: expected `{expected}`, got {}",
            String::from_utf8_lossy(&result.stderr)
        );
        checked += 1;
    }
    assert!(checked >= 4);
    fs::remove_dir_all(root).unwrap();
}
