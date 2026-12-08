//! Rust-generated `.dart_tool/package_config.json` for standard-world
//! plugins: the pub-free resolution the compile service's standard path
//! compiles against.
//!
//! Why: `dart pub get --offline` was the last `bin/dart` on the standard
//! path. A standard plugin needs exactly three packages — itself, the
//! configured wasm.dart checkout's `wasm_components` (the runtime the
//! pre-generated bindings import) and `meta` (the annotation package the
//! bindings and `wasm_components` import, vendored in the host binary) —
//! and pub's resolver would only ever reproduce that one file. So the host
//! writes the file itself (version 2 of the package_config schema, the
//! same shape `dart pub get` emits) and dart2wasm reads it through
//! `--packages`.
//!
//! The pubspec reader is deliberately minimal: enough of YAML to find
//! `name:`, the `environment.sdk` constraint and the direct
//! `dependencies:` keys. Anything it does not positively understand is
//! reported as `exotic`, and a plugin declaring dependencies beyond the
//! three above is reported as `extra`: both route to the consented
//! fallback ([`Resolution::PubGet`]), which runs `dart pub get --offline`
//! exactly as before. The standard world never reaches it.

use std::path::Path;

/// The wasm.dart runtime package the generated bindings import.
pub const WASM_COMPONENTS: &str = "wasm_components";
/// The annotation package vendored in the host binary.
pub const META: &str = "meta";

/// The facts the generator reads from a pubspec.yaml.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Pubspec {
    /// The `name:` value, if the pubspec carries one.
    pub name: Option<String>,
    /// The package's default language version (the `major.minor` of the
    /// `environment.sdk` lower bound), if the pubspec constrains the SDK.
    pub language_version: Option<String>,
    /// The direct `dependencies:` names. Dev dependencies never matter:
    /// dart2wasm compiles `bin/` and `lib/`, which a plugin's build hooks
    /// never serve.
    pub dependencies: Vec<String>,
    /// The pubspec uses YAML this reader does not model (anchors, flow
    /// collections, documents, tabs, list-shaped dependency blocks).
    pub exotic: bool,
}

/// What the compile service should do about package resolution.
#[derive(Debug, PartialEq, Eq)]
pub enum Resolution {
    /// Write the config in-process: these are the only packages involved.
    Generated {
        name: String,
        language_version: Option<String>,
    },
    /// Fall back to `dart pub get --offline` as before; `reason` explains.
    PubGet { reason: String },
}

/// Parses the pubspec subset the generator needs (see the module docs).
pub fn parse_pubspec(text: &str) -> Pubspec {
    let mut spec = Pubspec::default();
    // (indent, key) of the block mappings currently open.
    let mut stack: Vec<(usize, String)> = Vec::new();
    for raw in text.lines() {
        // Documents and anchors are outside the modelled subset.
        if raw.trim_start().starts_with("---")
            || raw.trim_start().starts_with("...")
            || raw.contains("&")
            || raw.contains("*")
            || raw.contains("<<:")
        {
            spec.exotic = true;
            continue;
        }
        if raw.contains('\t') {
            spec.exotic = true;
            continue;
        }
        let indent = raw.len() - raw.trim_start().len();
        let line = strip_comment(raw.trim_start());
        if line.is_empty() {
            continue;
        }
        let Some((key, value)) = split_key(&line) else {
            // A list item or a scalar where a mapping is expected.
            spec.exotic = true;
            continue;
        };
        while stack.last().is_some_and(|(open, _)| *open >= indent) {
            stack.pop();
        }
        let path: Vec<String> = stack.iter().map(|(_, key)| key.clone()).collect();
        let in_dependencies = path.last().is_some_and(|key| key == "dependencies");
        let in_environment = path.last().is_some_and(|key| key == "environment");
        let in_pubspec_keys = path.is_empty();
        if in_environment && key == "sdk" {
            spec.language_version = language_version(&value);
        } else if in_dependencies {
            // A dependency entry (`name: constraint` or `name:` followed by
            // a source block); deeper keys (`path:`, `git:`) are ignored.
            // An inline value must be a version constraint (digits,
            // operators, prerelease identifiers); a flow collection is
            // beyond the modelled subset.
            spec.dependencies.push(key.to_owned());
            if value.starts_with('{') || value.starts_with('[') {
                spec.exotic = true;
            }
        } else if in_pubspec_keys && key == "name" {
            spec.name = Some(unquote(&value));
        } else if in_pubspec_keys && key == "dependencies" {
            // `dependencies:` with an inline value: `{}`, `[]`, `null` and
            // `~` mean "none"; anything else is a flow collection.
            let inline = value.trim();
            if !inline.is_empty() && !matches!(inline, "{}" | "[]" | "null" | "~") {
                spec.exotic = true;
            }
        }
        if value.is_empty() {
            stack.push((indent, key.to_owned()));
        } else {
            // An inline value opens a virtual block so a (malformed) deeper
            // line would nest under it instead of under the pubspec.
            stack.push((indent + 1, key.to_owned()));
        }
    }
    spec.dependencies.sort();
    spec.dependencies.dedup();
    spec
}

/// Decides between the in-process config and the pub fallback for [spec].
pub fn plan(spec: &Pubspec) -> Resolution {
    let Some(name) = spec.name.as_deref().filter(|name| !name.is_empty()) else {
        return Resolution::PubGet {
            reason: "the pubspec has no name".into(),
        };
    };
    if spec.exotic {
        return Resolution::PubGet {
            reason: "the pubspec uses YAML the host's reader does not model".into(),
        };
    }
    let extra: Vec<&str> = spec
        .dependencies
        .iter()
        .map(String::as_str)
        .filter(|dep| *dep != WASM_COMPONENTS && *dep != META)
        .collect();
    if !extra.is_empty() {
        return Resolution::PubGet {
            reason: format!(
                "the plugin declares dependencies the host cannot resolve \
                 without pub: {}",
                extra.join(", ")
            ),
        };
    }
    Resolution::Generated {
        name: name.to_owned(),
        language_version: spec.language_version.clone(),
    }
}

/// A package entry: the package name, its root directory and its default
/// language version (the wasm.dart package's own pubspec decides).
pub struct PackageRoot<'a> {
    pub name: &'a str,
    pub root: &'a Path,
    pub language_version: Option<String>,
}

/// Serializes package_config.json (schema version 2). `plugin_root` is the
/// staged package; the config lands in `<plugin_root>/.dart_tool/`, so the
/// plugin's own entry is the relative `../` exactly as pub writes it (no
/// path leaks), while the host-provided packages are absolute file URIs.
pub fn render(
    plugin: &Pubspec,
    packages: &[PackageRoot<'_>],
    generator_version: &str,
) -> Result<String, String> {
    let mut packages_json = Vec::new();
    let mut push = |name: &str, root_uri: &str, package_uri: &str, language: Option<&str>| {
        let mut entry = serde_json::Map::new();
        entry.insert("name".into(), serde_json::Value::String(name.into()));
        entry.insert("rootUri".into(), serde_json::Value::String(root_uri.into()));
        entry.insert(
            "packageUri".into(),
            serde_json::Value::String(package_uri.into()),
        );
        if let Some(version) = language {
            entry.insert(
                "languageVersion".into(),
                serde_json::Value::String(version.into()),
            );
        }
        packages_json.push(serde_json::Value::Object(entry));
    };
    push(
        plugin.name.as_deref().unwrap_or_default(),
        "../",
        "lib/",
        plugin.language_version.as_deref(),
    );
    for package in packages {
        push(
            package.name,
            &file_uri(package.root)?,
            "lib/",
            package.language_version.as_deref(),
        );
    }
    let mut config = serde_json::Map::new();
    config.insert(
        "configVersion".into(),
        serde_json::Value::Number(2.into()),
    );
    config.insert("packages".into(), serde_json::Value::Array(packages_json));
    config.insert(
        "generator".into(),
        serde_json::Value::String("tina-wasm-host".into()),
    );
    config.insert(
        "generatorVersion".into(),
        serde_json::Value::String(generator_version.into()),
    );
    serde_json::to_string_pretty(&serde_json::Value::Object(config))
        .map_err(|error| error.to_string())
}

/// `file://<absolute path>/` for a package root, percent-encoded outside
/// the URI unreserved set. Relative roots resolve against the process's
/// working directory (the dev flags accept relative paths); a missing
/// directory still renders, so dart2wasm reports the real failure.
pub fn file_uri(root: &Path) -> Result<String, String> {
    let absolute = if root.is_absolute() {
        root.to_path_buf()
    } else {
        std::env::current_dir()
            .map_err(|error| format!("resolving {} against the cwd: {error}", root.display()))?
            .join(root)
    };
    let absolute = std::fs::canonicalize(&absolute).unwrap_or(absolute);
    let mut uri = String::from("file://");
    uri.push_str(&percent_encode_uri_path(&absolute.to_string_lossy()));
    if !uri.ends_with('/') {
        uri.push('/');
    }
    Ok(uri)
}

/// A path for a `file://` URI: every byte outside the unreserved set
/// (`A-Z a-z 0-9 - . _ ~`) and `/` as `%XX` — a space, `#`, `%`, or a
/// non-ASCII byte in a work dir would otherwise make a URI the frontend
/// parses differently from the path it was built from. The add-on's shim
/// (`dart_aot_embedder.cc`, `file_uri_path`) applies the same rule to
/// `-Ddart.wasm.baseUri`, and so does the SDK path's base URI here.
pub fn percent_encode_uri_path(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for byte in text.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' | b'/' => {
                out.push(byte as char)
            }
            _ => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
}

fn strip_comment(line: &str) -> &str {
    let mut quote: Option<char> = None;
    for (index, ch) in line.char_indices() {
        match quote {
            Some(open) if ch == open => quote = None,
            Some(_) => {}
            None if ch == '"' || ch == '\'' => quote = Some(ch),
            None if ch == '#' && (index == 0 || line[..index].ends_with(' ')) => {
                return line[..index].trim_end();
            }
            None => {}
        }
    }
    line.trim_end()
}

fn split_key(line: &str) -> Option<(&str, &str)> {
    let colon = line.find(':')?;
    let key = line[..colon].trim();
    if key.is_empty() || !key.chars().all(|ch| ch.is_ascii_alphanumeric() || "_.-".contains(ch)) {
        return None;
    }
    Some((key, line[colon + 1..].trim()))
}

fn unquote(value: &str) -> String {
    let value = value.trim();
    if value.len() >= 2
        && ((value.starts_with('"') && value.ends_with('"'))
            || (value.starts_with('\'') && value.ends_with('\'')))
    {
        value[1..value.len() - 1].to_owned()
    } else {
        value.to_owned()
    }
}

/// The default language version pub derives from an SDK constraint: the
/// `major.minor` of its lower bound (`^3.14.0` -> `3.14`). None when the
/// constraint names no version (`any`); the compiler then uses the SDK
/// default, exactly as a package_config entry without `languageVersion`.
fn language_version(constraint: &str) -> Option<String> {
    let digits: String = constraint
        .chars()
        .skip_while(|ch| !ch.is_ascii_digit())
        .take_while(|ch| ch.is_ascii_digit() || *ch == '.')
        .collect();
    let mut parts = digits.split('.').filter(|part| !part.is_empty());
    let major = parts.next()?;
    let minor = parts.next().unwrap_or("0");
    Some(format!("{major}.{minor}"))
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_uri_path_is_percent_encoded_outside_the_unreserved_set() {
        assert_eq!(super::percent_encode_uri_path("/a b/c#d%/é"), "/a%20b/c%23d%25/%C3%A9");
        assert_eq!(super::percent_encode_uri_path("/plain/path-1.2_~"), "/plain/path-1.2_~");
    }

    use super::*;

    const GREET: &str = "name: wasm_author_slice_plugin\npublish_to: none\nenvironment:\n  sdk: ^3.14.0\ndependencies:\n  wasm_components: ^0.1.1-preview.0\ndev_dependencies:\n  wasm_tools: ^0.1.1-preview.0\n";

    #[test]
    fn the_greet_pubspec_reads_name_version_and_direct_dependencies() {
        let spec = parse_pubspec(GREET);
        assert_eq!(spec.name.as_deref(), Some("wasm_author_slice_plugin"));
        assert_eq!(spec.language_version.as_deref(), Some("3.14"));
        assert_eq!(spec.dependencies, ["wasm_components"]);
        assert!(!spec.exotic, "{spec:?}");
        assert_eq!(
            plan(&spec),
            Resolution::Generated {
                name: "wasm_author_slice_plugin".into(),
                language_version: Some("3.14".into()),
            }
        );
    }

    #[test]
    fn quoted_names_comments_and_path_dependencies_parse() {
        let spec = parse_pubspec(
            "# comment\nname: 'quoted_name' # trailing\nenvironment:\n  sdk: \">=3.5.0 <4.0.0\"\ndependencies:\n  meta:\n    path: ../meta # a path dep\n  wasm_components: any\n",
        );
        assert_eq!(spec.name.as_deref(), Some("quoted_name"));
        assert_eq!(spec.language_version.as_deref(), Some("3.5"));
        assert_eq!(spec.dependencies, ["meta", "wasm_components"]);
        assert!(!spec.exotic, "{spec:?}");
        assert!(matches!(plan(&spec), Resolution::Generated { .. }));
    }

    #[test]
    fn extra_dependencies_route_to_pub() {
        let spec = parse_pubspec("name: p\ndependencies:\n  wasm_components: ^0.1.0\n  path: ^1.9.0\n");
        let Resolution::PubGet { reason } = plan(&spec) else {
            panic!("extra deps must fall back");
        };
        assert!(reason.contains("path"), "{reason}");
    }

    #[test]
    fn exotic_pubspecs_route_to_pub() {
        for text in [
            "name: p\ndependencies:\n  - wasm_components\n",
            "name: p\ndependencies: {wasm_components: ^0.1.0}\n",
            "name: p\ndependencies:\n  <<: *base\n",
            "name: p\n\tx: 1\n",
        ] {
            let spec = parse_pubspec(text);
            assert!(spec.exotic, "{text:?} -> {spec:?}");
            assert!(matches!(plan(&spec), Resolution::PubGet { .. }), "{text:?}");
        }
    }

    #[test]
    fn a_missing_name_routes_to_pub() {
        let spec = parse_pubspec("environment:\n  sdk: ^3.14.0\n");
        assert!(matches!(plan(&spec), Resolution::PubGet { reason } if reason.contains("name")));
    }

    #[test]
    fn an_empty_dependency_block_is_not_exotic() {
        for text in ["name: p\n", "name: p\ndependencies: {}\n", "name: p\ndependencies:\n"] {
            let spec = parse_pubspec(text);
            assert!(!spec.exotic, "{text:?} -> {spec:?}");
            assert!(spec.dependencies.is_empty());
        }
    }

    #[test]
    fn language_versions_follow_the_lower_bound() {
        assert_eq!(language_version("^3.14.0").as_deref(), Some("3.14"));
        assert_eq!(language_version(">=3.5.0 <4.0.0").as_deref(), Some("3.5"));
        assert_eq!(language_version(">=3.14.0-251.0.dev <4.0.0").as_deref(), Some("3.14"));
        assert_eq!(language_version("any"), None);
    }

    #[test]
    fn the_rendered_config_matches_the_pub_shape() {
        let spec = parse_pubspec(GREET);
        let packages = [
            PackageRoot {
                name: WASM_COMPONENTS,
                root: Path::new("/wasm dart/pkg/wasm_components"),
                language_version: Some("3.13".into()),
            },
            PackageRoot {
                name: META,
                root: Path::new("/work/embedded-packages/meta"),
                language_version: Some("3.5".into()),
            },
        ];
        let json = render(&spec, &packages, "0.1.0").expect("renders");
        let value: serde_json::Value = serde_json::from_str(&json).expect("valid json");
        assert_eq!(value["configVersion"], 2);
        assert_eq!(value["generator"], "tina-wasm-host");
        let packages = value["packages"].as_array().expect("packages");
        assert_eq!(packages.len(), 3);
        assert_eq!(packages[0]["name"], "wasm_author_slice_plugin");
        assert_eq!(packages[0]["rootUri"], "../");
        assert_eq!(packages[0]["packageUri"], "lib/");
        assert_eq!(packages[0]["languageVersion"], "3.14");
        assert_eq!(
            packages[1]["rootUri"],
            "file:///wasm%20dart/pkg/wasm_components/"
        );
        assert_eq!(packages[2]["rootUri"], "file:///work/embedded-packages/meta/");
        assert_eq!(packages[2]["languageVersion"], "3.5");
    }
}
