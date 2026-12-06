//! Procedural macros for standalone zero-unsafe Flash Rust plugin binaries:
//!
//! - `#[flash_plugin::main]` / `#[flash_plugin::main(sync)]` — generates a
//!   standalone `fn main()` entrypoint and automatically embeds
//!   `FLASH_PLUGIN_META_V1` (magic + SHA-256 + `manifest.json`) into the binary
//!   with zero `unsafe`.
//! - `flash_plugin::metadata!("manifest.json")` — builds a magic-framed,
//!   SHA-256-verified `FLSHMETA` v1 byte slice from a manifest path.
//! - `#[flash_plugin::commands]` + `#[command("topic subcommand")]` — generates
//!   ergonomic `dispatch_command` and `perform_command` routers on an `impl`
//!   block with compile-time two-word command validation.
//! - `#[derive(FlashSettings)]` — generates typed `from_config` decoders over
//!   `&BTreeMap<String, flash_plugin::BinaryValue>`.

use std::path::{Path, PathBuf};

use proc_macro::TokenStream;
use proc_macro2::{Span, TokenStream as TokenStream2};
use quote::{format_ident, quote};
use syn::parse::{Parse, ParseStream};
use syn::punctuated::Punctuated;
use syn::{
    Attribute, Data, DeriveInput, Fields, FnArg, GenericArgument, Ident, ImplItem, ImplItemFn,
    Item, ItemImpl, LitByteStr, LitStr, PatType, PathArguments, ReturnType, Token, Type,
    parse_macro_input,
};

// ---------------------------------------------------------------------------
// Pure-Rust zero-dep SHA-256 + FLSHMETA v1 envelope builder
// ---------------------------------------------------------------------------

const META_MAGIC: &[u8; 8] = b"FLSHMETA";
const META_TRAILER: &[u8; 8] = b"ATEMHSLF";
const META_VERSION: u32 = 1;
const META_MAX_PAYLOAD_BYTES: usize = 1_048_576;

const SHA256_K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

fn sha256(data: &[u8]) -> [u8; 32] {
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity(data.len() + 72);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in padded.as_chunks::<64>().0 {
        let mut w = [0u32; 64];
        for (slot, bytes) in w.iter_mut().take(16).zip(chunk.as_chunks::<4>().0) {
            *slot = u32::from_be_bytes(*bytes);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(SHA256_K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut out = [0u8; 32];
    for (i, word) in h.iter().enumerate() {
        out[i * 4..(i + 1) * 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

fn build_metadata_envelope(payload: &[u8]) -> Result<Vec<u8>, String> {
    if payload.is_empty() {
        return Err("embedded manifest metadata must not be empty".into());
    }
    if payload.len() > META_MAX_PAYLOAD_BYTES {
        return Err(format!(
            "embedded manifest metadata exceeds {META_MAX_PAYLOAD_BYTES} bytes"
        ));
    }
    let digest = sha256(payload);
    let mut out = Vec::with_capacity(60 + payload.len());
    out.extend_from_slice(META_MAGIC);
    out.extend_from_slice(&META_VERSION.to_le_bytes());
    out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&digest);
    out.extend_from_slice(payload);
    out.extend_from_slice(META_TRAILER);
    Ok(out)
}

#[allow(clippy::disallowed_methods)]
fn embed_manifest_tokens(manifest_path: &Path, span: Span) -> syn::Result<(TokenStream2, bool)> {
    let payload = std::fs::read(manifest_path).map_err(|err| {
        syn::Error::new(
            span,
            format!(
                "failed to read manifest metadata at {}: {err}",
                manifest_path.display()
            ),
        )
    })?;
    let envelope = build_metadata_envelope(&payload).map_err(|msg| syn::Error::new(span, msg))?;
    let len = envelope.len();
    let lit = LitByteStr::new(&envelope, span);
    let path_str = manifest_path.to_string_lossy().into_owned();
    Ok((
        quote! {
            const _: &[u8] = ::core::include_bytes!(#path_str);
            #[used]
            #[allow(dead_code)]
            static FLASH_PLUGIN_META_V1: [u8; #len] = *#lit;
        },
        true,
    ))
}

/// Embed a SHA-256-verified `FLSHMETA` v1 envelope from a manifest path relative
/// to `CARGO_MANIFEST_DIR`, expanding to `&'static [u8]`.
#[proc_macro]
#[allow(clippy::disallowed_methods)]
pub fn metadata(input: TokenStream) -> TokenStream {
    let rel = parse_macro_input!(input as LitStr);
    let span = rel.span();
    let base = match std::env::var("CARGO_MANIFEST_DIR") {
        Ok(dir) => PathBuf::from(dir),
        Err(_) => {
            return syn::Error::new(span, "CARGO_MANIFEST_DIR is not set")
                .to_compile_error()
                .into();
        }
    };
    let path = base.join(rel.value());
    let payload = match std::fs::read(&path) {
        Ok(bytes) => bytes,
        Err(err) => {
            return syn::Error::new(
                span,
                format!("failed to read metadata file {}: {err}", path.display()),
            )
            .to_compile_error()
            .into();
        }
    };
    let envelope = match build_metadata_envelope(&payload) {
        Ok(bytes) => bytes,
        Err(msg) => return syn::Error::new(span, msg).to_compile_error().into(),
    };
    let lit = LitByteStr::new(&envelope, span);
    let path_str = path.to_string_lossy().into_owned();
    quote! {{
        const _: &[u8] = ::core::include_bytes!(#path_str);
        #lit.as_slice()
    }}
    .into()
}

// ---------------------------------------------------------------------------
// #[flash_plugin::main(...)]
// ---------------------------------------------------------------------------

#[derive(Default)]
struct MainArgs {
    sync: bool,
}

impl Parse for MainArgs {
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mut args = Self::default();
        if !input.is_empty() {
            let key: Ident = input.parse()?;
            match key.to_string().as_str() {
                "sync" => args.sync = true,
                "async" => args.sync = false,
                other => {
                    return Err(syn::Error::new(
                        key.span(),
                        format!("unknown main option `{other}` (expected `sync` or `async`)"),
                    ));
                }
            }
            if !input.is_empty() {
                return Err(syn::Error::new(
                    input.span(),
                    "unexpected extra tokens in #[flash_plugin::main]",
                ));
            }
        }
        Ok(args)
    }
}

/// Generate a standalone `fn main()` for a Flash Rust plugin binary and
/// automatically embed `<CARGO_MANIFEST_DIR>/manifest.json` as a safe,
/// SHA-256-verified `FLSHMETA` v1 static when present.
///
/// Place on a zero-argument constructor function `fn plugin() -> MyPlugin`
/// or on a `Default` plugin struct `struct MyPlugin`.
///
/// Modes:
/// - `#[flash_plugin::main]` (default): runs an async `Plugin` on a
///   `current_thread` Tokio runtime via `flash_plugin::run`.
/// - `#[flash_plugin::main(sync)]`: runs a blocking `SyncPlugin` with zero
///   Tokio overhead via `flash_plugin::run_sync`.
#[proc_macro_attribute]
pub fn main(attr: TokenStream, item: TokenStream) -> TokenStream {
    let args = parse_macro_input!(attr as MainArgs);
    let parsed_item = parse_macro_input!(item as Item);

    match expand_main(args, parsed_item) {
        Ok(tokens) => tokens.into(),
        Err(err) => err.to_compile_error().into(),
    }
}

fn expand_main(args: MainArgs, item: Item) -> syn::Result<TokenStream2> {
    let create_expr: TokenStream2 = match &item {
        Item::Fn(func) => {
            if !func.sig.inputs.is_empty() {
                return Err(syn::Error::new_spanned(
                    &func.sig.inputs,
                    "#[flash_plugin::main] constructor function must take no arguments",
                ));
            }
            if func.sig.asyncness.is_some() {
                return Err(syn::Error::new_spanned(
                    func.sig.asyncness,
                    "#[flash_plugin::main] constructor function must be synchronous",
                ));
            }
            if matches!(func.sig.output, ReturnType::Default) {
                return Err(syn::Error::new_spanned(
                    &func.sig,
                    "#[flash_plugin::main] constructor function must return a plugin type",
                ));
            }
            let fn_ident = &func.sig.ident;
            quote! { #fn_ident() }
        }
        Item::Struct(st) => {
            let ident = &st.ident;
            quote! { <#ident as ::core::default::Default>::default() }
        }
        other => {
            return Err(syn::Error::new_spanned(
                other,
                "#[flash_plugin::main] can only be applied to a constructor `fn` or `struct`",
            ));
        }
    };

    let runner = if args.sync {
        quote! { ::flash_plugin::run_sync }
    } else {
        quote! { ::flash_plugin::run }
    };

    let (meta_static, has_meta) = if let Ok(dir) = std::env::var("CARGO_MANIFEST_DIR") {
        let candidate = PathBuf::from(dir).join("manifest.json");
        if candidate.is_file() {
            embed_manifest_tokens(&candidate, Span::call_site())?
        } else {
            (TokenStream2::new(), false)
        }
    } else {
        (TokenStream2::new(), false)
    };

    let keep_meta = if has_meta {
        quote! { ::core::hint::black_box(&FLASH_PLUGIN_META_V1); }
    } else {
        TokenStream2::new()
    };

    Ok(quote! {
        #meta_static
        #item

        fn main() {
            #keep_meta
            #runner(#create_expr);
        }
    })
}

// ---------------------------------------------------------------------------
// #[derive(FlashSettings)]
// ---------------------------------------------------------------------------

/// Derive a typed `from_config(&BTreeMap<String, BinaryValue>) -> Result<Self, String>`
/// decoder on a settings struct.
///
/// Supported field types: `String`, `bool`, `i32`, `i64`, `u32`, `u64`, `usize`,
/// `f64`, `Vec<String>`, and `Option<T>` of any of those.
///
/// Field attributes:
/// - `#[setting(key = "custom_key")]` — override config map key (default: field ident).
/// - `#[setting(default = <expr>)]` — fallback expression when absent (non-Option fields default via `Default::default()` if omitted).
#[proc_macro_derive(FlashSettings, attributes(setting))]
pub fn derive_flash_settings(input: TokenStream) -> TokenStream {
    let input = parse_macro_input!(input as DeriveInput);
    match expand_flash_settings(input) {
        Ok(tokens) => tokens.into(),
        Err(err) => err.to_compile_error().into(),
    }
}

fn expand_flash_settings(input: DeriveInput) -> syn::Result<TokenStream2> {
    let ident = &input.ident;
    let Data::Struct(data) = &input.data else {
        return Err(syn::Error::new_spanned(
            &input,
            "#[derive(FlashSettings)] can only be applied to a struct",
        ));
    };
    let Fields::Named(fields) = &data.fields else {
        return Err(syn::Error::new_spanned(
            &input,
            "#[derive(FlashSettings)] requires named fields",
        ));
    };

    let mut field_inits = Vec::with_capacity(fields.named.len());
    for field in &fields.named {
        let fident = field.ident.as_ref().expect("named field");
        let mut key_name = fident.to_string();
        let mut default_expr: Option<syn::Expr> = None;

        for attr in &field.attrs {
            if !attr.path().is_ident("setting") {
                continue;
            }
            attr.parse_nested_meta(|meta| {
                if meta.path.is_ident("key") {
                    let lit: LitStr = meta.value()?.parse()?;
                    key_name = lit.value();
                    Ok(())
                } else if meta.path.is_ident("default") {
                    let expr: syn::Expr = meta.value()?.parse()?;
                    default_expr = Some(expr);
                    Ok(())
                } else {
                    Err(meta.error("expected `key = \"...\"` or `default = ...`"))
                }
            })?;
        }

        let (is_opt, inner_ty) = unwrap_option_type(&field.ty);
        let extract = emit_value_extract(inner_ty, &key_name)?;
        if is_opt {
            field_inits.push(quote! {
                #fident: match __cfg.get(#key_name) {
                    ::core::option::Option::Some(::flash_plugin::BinaryValue::Null)
                    | ::core::option::Option::None => ::core::option::Option::None,
                    ::core::option::Option::Some(__v) => ::core::option::Option::Some({ #extract }),
                }
            });
        } else {
            let fallback = match default_expr {
                Some(expr) => quote! { #expr },
                None => quote! { ::core::default::Default::default() },
            };
            field_inits.push(quote! {
                #fident: match __cfg.get(#key_name) {
                    ::core::option::Option::Some(::flash_plugin::BinaryValue::Null)
                    | ::core::option::Option::None => { #fallback },
                    ::core::option::Option::Some(__v) => { #extract },
                }
            });
        }
    }

    Ok(quote! {
        impl #ident {
            pub fn from_config(
                __cfg: &::std::collections::BTreeMap<::std::string::String, ::flash_plugin::BinaryValue>,
            ) -> ::core::result::Result<Self, ::std::string::String> {
                ::core::result::Result::Ok(Self {
                    #(#field_inits,)*
                })
            }
        }
    })
}

fn unwrap_option_type(ty: &Type) -> (bool, &Type) {
    if let Type::Path(tp) = ty
        && let Some(seg) = tp.path.segments.last()
        && seg.ident == "Option"
        && let PathArguments::AngleBracketed(args) = &seg.arguments
        && let Some(GenericArgument::Type(inner)) = args.args.first()
    {
        return (true, inner);
    }
    (false, ty)
}

fn emit_value_extract(ty: &Type, key: &str) -> syn::Result<TokenStream2> {
    let Type::Path(tp) = ty else {
        return Err(syn::Error::new_spanned(
            ty,
            "unsupported FlashSettings field type",
        ));
    };
    let Some(seg) = tp.path.segments.last() else {
        return Err(syn::Error::new_spanned(
            ty,
            "unsupported FlashSettings field type",
        ));
    };
    let name = seg.ident.to_string();
    match name.as_str() {
        "String" => Ok(quote! {
            __v.as_str()
                .map(::std::borrow::ToOwned::to_owned)
                .ok_or_else(|| format!("setting `{}` must be a string", #key))?
        }),
        "bool" => Ok(quote! {
            __v.as_bool()
                .ok_or_else(|| format!("setting `{}` must be a bool", #key))?
        }),
        "i64" => Ok(quote! {
            __v.as_i64()
                .ok_or_else(|| format!("setting `{}` must be an integer", #key))?
        }),
        "i32" => Ok(quote! {
            __v.as_i64()
                .and_then(|n| i32::try_from(n).ok())
                .ok_or_else(|| format!("setting `{}` must be an i32", #key))?
        }),
        "u64" => Ok(quote! {
            __v.as_u64()
                .ok_or_else(|| format!("setting `{}` must be an unsigned integer", #key))?
        }),
        "u32" => Ok(quote! {
            __v.as_u64()
                .and_then(|n| u32::try_from(n).ok())
                .ok_or_else(|| format!("setting `{}` must be a u32", #key))?
        }),
        "usize" => Ok(quote! {
            __v.as_u64()
                .and_then(|n| usize::try_from(n).ok())
                .ok_or_else(|| format!("setting `{}` must be a usize", #key))?
        }),
        "f64" => Ok(quote! {
            __v.as_f64()
                .ok_or_else(|| format!("setting `{}` must be a float", #key))?
        }),
        "Vec" => Ok(quote! {{
            let __arr = __v
                .as_array()
                .ok_or_else(|| format!("setting `{}` must be a string array", #key))?;
            let mut __out = ::std::vec::Vec::with_capacity(__arr.len());
            for __item in __arr {
                let __s = __item
                    .as_str()
                    .ok_or_else(|| format!("setting `{}` entries must be strings", #key))?;
                __out.push(__s.to_owned());
            }
            __out
        }}),
        _ => Err(syn::Error::new_spanned(
            ty,
            format!("unsupported FlashSettings field type `{name}`"),
        )),
    }
}

// ---------------------------------------------------------------------------
// #[flash_plugin::commands] + #[command("topic subcommand")]
// ---------------------------------------------------------------------------

struct CommandRoute {
    command: String,
    subcommand: String,
    span: Span,
    method: Ident,
    is_async: bool,
    call_style: CallStyle,
}

#[derive(Clone, Copy)]
enum CallStyle {
    None,
    CallOnly,
    CallRefOnly,
    CmdOnly,
    CallAndCmd,
    CallRefAndCmd,
}

struct FallbackHandler {
    method: Ident,
    is_async: bool,
    call_style: CallStyle,
}

/// Declare typed command handlers on an `impl` block with `#[command("topic subcommand")]`.
///
/// Generates `pub async fn dispatch_command(&self, call: CallCtx, cmd: CommandView<'_>) -> PerformOutcome`
/// and `pub async fn perform_command(&self, call: CallCtx, params: PerformParams) -> PerformOutcome`.
#[proc_macro_attribute]
pub fn commands(attr: TokenStream, item: TokenStream) -> TokenStream {
    if !attr.is_empty() {
        return syn::Error::new(
            Span::call_site(),
            "#[flash_plugin::commands] does not take arguments",
        )
        .to_compile_error()
        .into();
    }
    let impl_block = parse_macro_input!(item as ItemImpl);
    match expand_commands(impl_block) {
        Ok(tokens) => tokens.into(),
        Err(err) => err.to_compile_error().into(),
    }
}

fn expand_commands(mut impl_block: ItemImpl) -> syn::Result<TokenStream2> {
    let mut exact_routes: Vec<CommandRoute> = Vec::new();
    let mut wildcard_routes: Vec<CommandRoute> = Vec::new();
    let mut fallback: Option<FallbackHandler> = None;

    for impl_item in &mut impl_block.items {
        let ImplItem::Fn(method) = impl_item else {
            continue;
        };

        let mut cmd_specs: Vec<(String, String, Span)> = Vec::new();
        let mut is_fallback = false;
        let mut kept_attrs: Vec<Attribute> = Vec::with_capacity(method.attrs.len());

        for attr in method.attrs.drain(..) {
            if attr.path().is_ident("command") {
                let specs = parse_command_attr(&attr)?;
                cmd_specs.extend(specs);
            } else if attr.path().is_ident("command_fallback") {
                if fallback.is_some() || is_fallback {
                    return Err(syn::Error::new_spanned(
                        attr,
                        "duplicate #[command_fallback] attribute",
                    ));
                }
                is_fallback = true;
            } else {
                kept_attrs.push(attr);
            }
        }
        method.attrs = kept_attrs;

        if cmd_specs.is_empty() && !is_fallback {
            continue;
        }

        let call_style = classify_handler_signature(method)?;
        let is_async = method.sig.asyncness.is_some();
        let ident = method.sig.ident.clone();

        if is_fallback {
            fallback = Some(FallbackHandler {
                method: ident.clone(),
                is_async,
                call_style,
            });
        }

        for (command, subcommand, span) in cmd_specs {
            let route = CommandRoute {
                command,
                subcommand,
                span,
                method: ident.clone(),
                is_async,
                call_style,
            };
            if route.subcommand == "*" {
                wildcard_routes.push(route);
            } else {
                exact_routes.push(route);
            }
        }
    }

    if exact_routes.is_empty() && wildcard_routes.is_empty() {
        return Err(syn::Error::new_spanned(
            &impl_block.self_ty,
            "#[flash_plugin::commands] requires at least one #[command(\"topic subcommand\")] method",
        ));
    }

    for (idx, a) in exact_routes.iter().enumerate() {
        for b in &exact_routes[idx + 1..] {
            if a.command == b.command && a.subcommand == b.subcommand {
                return Err(syn::Error::new(
                    b.span,
                    format!("duplicate command route `{} {}`", b.command, b.subcommand),
                ));
            }
        }
    }
    for (idx, a) in wildcard_routes.iter().enumerate() {
        for b in &wildcard_routes[idx + 1..] {
            if a.command == b.command {
                return Err(syn::Error::new(
                    b.span,
                    format!("duplicate wildcard command route `{} *`", b.command),
                ));
            }
        }
    }

    let exact_arms = exact_routes.iter().map(|r| {
        let cmd = &r.command;
        let sub = &r.subcommand;
        let invoke = emit_invocation(&r.method, r.is_async, r.call_style);
        quote! { (#cmd, #sub) => #invoke, }
    });

    let wildcard_arms = wildcard_routes.iter().map(|r| {
        let cmd = &r.command;
        let invoke = emit_invocation(&r.method, r.is_async, r.call_style);
        quote! { (#cmd, _) => #invoke, }
    });

    let fallback_expr = match fallback {
        Some(fb) => emit_invocation(&fb.method, fb.is_async, fb.call_style),
        None => quote! {
            ::flash_plugin::PerformOutcome::fail(format!("unknown command: {}", __cmd.name()))
        },
    };

    let call_ident = format_ident!("__call");
    let cmd_ident = format_ident!("__cmd");

    let generated_methods: ImplItem = syn::parse_quote! {
        pub async fn dispatch_command(
            &self,
            #call_ident: ::flash_plugin::CallCtx,
            #cmd_ident: ::flash_plugin::CommandView<'_>,
        ) -> ::flash_plugin::PerformOutcome {
            match (#cmd_ident.command, #cmd_ident.subcommand) {
                #(#exact_arms)*
                #(#wildcard_arms)*
                _ => #fallback_expr,
            }
        }
    };

    let generated_perform: ImplItem = syn::parse_quote! {
        pub async fn perform_command(
            &self,
            call: ::flash_plugin::CallCtx,
            params: ::flash_plugin::PerformParams,
        ) -> ::flash_plugin::PerformOutcome {
            let ::core::option::Option::Some(cmd) =
                ::flash_plugin::CommandView::from_params(&params)
            else {
                return ::flash_plugin::PerformOutcome::unhandled();
            };
            self.dispatch_command(call, cmd).await
        }
    };

    impl_block.items.push(generated_methods);
    impl_block.items.push(generated_perform);

    Ok(quote! { #impl_block })
}

fn parse_command_attr(attr: &Attribute) -> syn::Result<Vec<(String, String, Span)>> {
    let literals: Punctuated<LitStr, Token![,]> =
        attr.parse_args_with(Punctuated::parse_terminated)?;
    if literals.is_empty() {
        return Err(syn::Error::new_spanned(
            attr,
            "#[command(...)] requires a \"topic subcommand\" string literal",
        ));
    }
    let mut out = Vec::with_capacity(literals.len());
    for lit in literals {
        let value = lit.value();
        let parts: Vec<&str> = value.split_whitespace().collect();
        if parts.len() != 2 || parts[0].is_empty() || parts[1].is_empty() {
            return Err(syn::Error::new(
                lit.span(),
                "#[command(\"...\")] must name exactly two words: \"<command> <subcommand>\" (or \"<command> *\")",
            ));
        }
        out.push((parts[0].to_owned(), parts[1].to_owned(), lit.span()));
    }
    Ok(out)
}

fn classify_handler_signature(method: &ImplItemFn) -> syn::Result<CallStyle> {
    let mut args = method.sig.inputs.iter();
    match args.next() {
        Some(FnArg::Receiver(r)) if r.reference.is_some() && r.mutability.is_none() => {}
        _ => {
            return Err(syn::Error::new_spanned(
                &method.sig,
                "#[command] handler must take `&self` as its first parameter",
            ));
        }
    }

    let rest: Vec<&PatType> = args
        .map(|arg| match arg {
            FnArg::Typed(pt) => Ok(pt),
            FnArg::Receiver(r) => Err(syn::Error::new_spanned(r, "unexpected receiver")),
        })
        .collect::<syn::Result<Vec<_>>>()?;

    match rest.as_slice() {
        [] => Ok(CallStyle::None),
        [one] => {
            if is_command_view_ty(&one.ty) {
                Ok(CallStyle::CmdOnly)
            } else if is_ref_ty(&one.ty) {
                Ok(CallStyle::CallRefOnly)
            } else {
                Ok(CallStyle::CallOnly)
            }
        }
        [first, second] => {
            if !is_command_view_ty(&second.ty) {
                return Err(syn::Error::new_spanned(
                    &second.ty,
                    "second parameter of a #[command] handler must be `CommandView<'_>`",
                ));
            }
            if is_ref_ty(&first.ty) {
                Ok(CallStyle::CallRefAndCmd)
            } else {
                Ok(CallStyle::CallAndCmd)
            }
        }
        _ => Err(syn::Error::new_spanned(
            &method.sig.inputs,
            "#[command] handler accepts at most (&self, call, cmd)",
        )),
    }
}

fn is_ref_ty(ty: &Type) -> bool {
    matches!(ty, Type::Reference(_))
}

fn is_command_view_ty(ty: &Type) -> bool {
    let inner = match ty {
        Type::Reference(r) => &*r.elem,
        other => other,
    };
    let Type::Path(tp) = inner else {
        return false;
    };
    tp.path
        .segments
        .last()
        .is_some_and(|seg| seg.ident == "CommandView")
}

fn emit_invocation(method: &Ident, is_async: bool, style: CallStyle) -> TokenStream2 {
    let call_expr = match style {
        CallStyle::None => quote! { self.#method() },
        CallStyle::CallOnly => quote! { self.#method(__call) },
        CallStyle::CallRefOnly => quote! { self.#method(&__call) },
        CallStyle::CmdOnly => quote! { self.#method(__cmd) },
        CallStyle::CallAndCmd => quote! { self.#method(__call, __cmd) },
        CallStyle::CallRefAndCmd => quote! { self.#method(&__call, __cmd) },
    };
    if is_async {
        quote! { #call_expr.await }
    } else {
        call_expr
    }
}
