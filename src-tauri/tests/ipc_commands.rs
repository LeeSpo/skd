use std::{collections::BTreeSet, fs, path::Path};
use syn::{
    parse::Parser, punctuated::Punctuated, visit::Visit, GenericArgument, ItemFn, Macro,
    PathArguments, ReturnType, Token, Type,
};

#[derive(Default)]
struct Commands {
    declared: BTreeSet<String>,
    registered: BTreeSet<String>,
}

impl<'ast> Visit<'ast> for Commands {
    fn visit_item_fn(&mut self, function: &'ast ItemFn) {
        if function
            .attrs
            .iter()
            .any(|attribute| is_tauri_path(attribute.path(), "command"))
        {
            let name = &function.sig.ident;
            assert!(
                self.declared.insert(name.to_string()),
                "duplicate IPC command {name}"
            );
            if let ReturnType::Type(_, output) = &function.sig.output {
                if let Type::Path(output) = output.as_ref() {
                    let result = output.path.segments.last().unwrap();
                    if result.ident == "Result" {
                        assert!(
                            matches!(&result.arguments, PathArguments::AngleBracketed(args)
                                if args.args.len() == 2 && matches!(&args.args[1],
                                    GenericArgument::Type(Type::Path(error))
                                        if error.path.segments.last().is_some_and(|segment| segment.ident == "String"))),
                            "IPC command {name} must return Result<T, String> when fallible"
                        );
                    }
                }
            }
        }
        syn::visit::visit_item_fn(self, function);
    }

    fn visit_macro(&mut self, invocation: &'ast Macro) {
        if !is_tauri_path(&invocation.path, "generate_handler") {
            return;
        }
        let paths = Punctuated::<syn::Path, Token![,]>::parse_terminated
            .parse2(invocation.tokens.clone())
            .expect("parse Tauri handler paths");
        for path in paths {
            assert!(path.segments.len() == 2 && path.segments[0].ident == "commands");
            let name = path.segments[1].ident.to_string();
            assert!(
                self.registered.insert(name.clone()),
                "duplicate handler {name}"
            );
        }
    }
}

fn is_tauri_path(path: &syn::Path, item: &str) -> bool {
    path.segments.len() == 2 && path.segments[0].ident == "tauri" && path.segments[1].ident == item
}

fn source_files(directory: &Path) -> impl Iterator<Item = std::path::PathBuf> {
    fs::read_dir(directory).unwrap().flat_map(|entry| {
        let path = entry.unwrap().path();
        if path.is_dir() {
            Box::new(source_files(&path)) as Box<dyn Iterator<Item = _>>
        } else {
            Box::new(
                (path.extension().is_some_and(|ext| ext == "rs"))
                    .then_some(path)
                    .into_iter(),
            )
        }
    })
}

#[test]
fn every_ipc_command_has_one_handler() {
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut commands = Commands::default();
    for path in source_files(&source) {
        let count_before = commands.declared.len();
        let file = syn::parse_file(&fs::read_to_string(&path).unwrap()).unwrap();
        commands.visit_file(&file);
        if path != source.join("commands.rs") {
            assert_eq!(
                commands.declared.len(),
                count_before,
                "IPC commands belong in commands.rs: {path:?}"
            );
        }
    }
    assert!(!commands.declared.is_empty());
    assert_eq!(commands.declared, commands.registered);
}
