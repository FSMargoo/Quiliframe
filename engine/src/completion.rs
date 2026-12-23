use std::collections::HashMap;
use std::ops::Range;
use std::path::PathBuf;

use serde::{Deserialize, Serialize};
use typst::World;
use typst::foundations::{Bytes, Value};
use typst::syntax::{LinkedNode, Side, Source, SyntaxKind, ast, is_ident};
use typst_ide::{Completion, CompletionKind, NamedItem, autocomplete, named_items};

use crate::world::{CompileWorld, file_id, relative_path};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Request {
    #[serde(deserialize_with = "Deserialize::deserialize")]
    root: Option<PathBuf>,
    entry: String,
    overlays: HashMap<String, String>,
    // Accept the shared request field, but never use it to grant network access.
    #[serde(rename = "allowNetwork")]
    _allow_network: bool,
    path: String,
    cursor_byte: usize,
    explicit: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Response {
    replace_start_byte: usize,
    replace_end_byte: usize,
    items: Vec<Item>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Item {
    label: String,
    apply: Option<String>,
    kind: &'static str,
    detail: Option<String>,
}

impl Response {
    pub(crate) fn empty() -> Self {
        Self {
            replace_start_byte: 0,
            replace_end_byte: 0,
            items: Vec::new(),
        }
    }
}

pub(crate) fn complete(world: &mut CompileWorld, request: Request) -> Response {
    let Some(entry) = relative_path(&request.entry) else {
        return Response::empty();
    };
    let Some(path) = relative_path(&request.path) else {
        return Response::empty();
    };

    if request
        .root
        .as_ref()
        .is_some_and(|root| !root.is_absolute() || root.as_os_str().as_encoded_bytes().contains(&0))
    {
        return Response::empty();
    }
    let mut overlays = HashMap::with_capacity(request.overlays.len());
    for (path, text) in request.overlays {
        let Some(path) = relative_path(&path) else {
            return Response::empty();
        };
        overlays.insert(path.to_owned(), Bytes::from_string(text));
    }

    // The completion service is intentionally offline even if the field is
    // true; unlike compilation, completion must be safe to call on every key
    // stroke and must not trigger registry traffic.
    if world
        .begin(request.root.as_deref(), entry, overlays, false)
        .is_err()
    {
        return Response::empty();
    }
    let source = match world.source(file_id(path)) {
        Ok(source) => source,
        Err(_) => return Response::empty(),
    };
    let cursor = request.cursor_byte;
    if cursor > source.text().len() || !source.text().is_char_boundary(cursor) {
        return Response::empty();
    }

    if let Some((repaired, close_quote)) = repair_at_eof(&source, cursor) {
        let mut response = world.with_completion_source(&repaired, |world| {
            suggestions(world, &repaired, cursor, request.explicit)
        });
        if response.items.is_empty()
            && let Some(math) = math_suggestions(world, &repaired, cursor, request.explicit)
        {
            response = math;
        }
        if !response.items.is_empty() {
            if close_quote {
                // The official IDE omits a closing quote if one follows the
                // caret. The temporary quote is not in the user's buffer.
                for item in &mut response.items {
                    if let Some(quoted) = item.label.strip_suffix('"')
                        && item.label.starts_with('"')
                        && item.apply.as_deref() == Some(quoted)
                    {
                        item.apply = None;
                    }
                }
            }
            return response;
        }
    }
    let response = suggestions(world, &source, cursor, request.explicit);
    if !response.items.is_empty() {
        return response;
    }
    math_suggestions(world, &source, cursor, request.explicit).unwrap_or(response)
}

/// Typst IDE recognizes math scope by the leaf's immediate parent. A solitary
/// argument, a callee followed by `(`, and the operand of `√` can instead be
/// direct children of an argument/call/root node. Group just the math token in
/// a temporary copy so the official completer sees the correct lexical scope.
fn math_suggestions(
    world: &mut CompileWorld,
    source: &Source,
    cursor: usize,
    explicit: bool,
) -> Option<Response> {
    let leaf = LinkedNode::new(source.root()).leaf_at(cursor, Side::Before)?;
    let scope = math_scope_suggestions(world, source, &leaf, cursor, explicit);
    let params = math_param_suggestions(world, source, &leaf, cursor, explicit);
    match (params, scope) {
        (Some(mut params), Some(scope))
            if params.replace_start_byte == scope.replace_start_byte
                && params.replace_end_byte == scope.replace_end_byte =>
        {
            params.items.extend(scope.items);
            Some(params)
        }
        (params, scope) => params.or(scope),
    }
}

fn math_scope_suggestions(
    world: &mut CompileWorld,
    source: &Source,
    leaf: &LinkedNode,
    cursor: usize,
    explicit: bool,
) -> Option<Response> {
    let range = leaf.range();
    let parent = leaf.parent()?;
    let (edit_range, grouped, shift, replaced) = match leaf.kind() {
        SyntaxKind::MathIdent | SyntaxKind::MathText
            if matches!(
                parent.kind(),
                SyntaxKind::Args
                    | SyntaxKind::Named
                    | SyntaxKind::Spread
                    | SyntaxKind::Array
                    | SyntaxKind::FuncCall
                    | SyntaxKind::MathRoot
                    | SyntaxKind::FieldAccess
            ) && is_ident(leaf.text()) =>
        {
            (range.clone(), format!("({} x)", leaf.text()), 1, range)
        }
        // Interpolated code still uses code scope, not math scope, even when
        // it is a solitary expression inside a math call's argument list.
        SyntaxKind::Ident if math_call_args(parent).is_some() => {
            let hash = leaf.prev_sibling()?;
            if hash.kind() != SyntaxKind::Hash || hash.range().end != range.start {
                return None;
            }
            (
                hash.offset()..range.end,
                format!("(#{} x)", leaf.text()),
                1,
                range,
            )
        }
        SyntaxKind::Hash if math_call_args(parent).is_some() => {
            (range, "(# x)".to_owned(), 1, cursor..cursor)
        }
        _ if explicit && is_math_argument_gap(leaf) && math_call_args(parent).is_some() => {
            // Put the virtual caret between two math atoms. Leading/trailing
            // trivia in `( | )` would instead belong to the delimiter node.
            (cursor..cursor, "(x  x)".to_owned(), 3, cursor..cursor)
        }
        _ => return None,
    };
    let mut repaired = source.clone();
    repaired.edit(edit_range, &grouped);
    let mut response = world.with_completion_source(&repaired, |world| {
        suggestions(world, &repaired, cursor + shift, explicit)
    });
    if response.items.is_empty()
        || response.replace_start_byte != replaced.start + shift
        || response.replace_end_byte > replaced.end + shift
    {
        return None;
    }
    response.replace_start_byte -= shift;
    response.replace_end_byte -= shift;
    if source.text()[replaced.end..].starts_with(['(', '[', '.']) {
        // The grouping hides the real suffix from the IDE. Only insert the
        // function name when a call or field chain already follows it.
        for item in &mut response.items {
            if item.kind == "func" {
                item.apply = None;
            }
        }
    }
    Some(response)
}

fn is_math_argument_gap(leaf: &LinkedNode) -> bool {
    let previous = if leaf.kind() == SyntaxKind::Space {
        leaf.prev_sibling()
    } else {
        Some(leaf.clone())
    };
    previous.is_some_and(|node| {
        matches!(
            node.kind(),
            SyntaxKind::LeftParen | SyntaxKind::Comma | SyntaxKind::Semicolon | SyntaxKind::Colon
        ) || (node.kind().is_error() && node.text() == "(")
    })
}

/// Typst IDE 0.14.2 resolves parameters for code callees, not MathIdent.
/// Ask it for the equivalent qualified built-in call. Include placeholder
/// values for already-present named arguments so the IDE can suppress them.
fn math_param_suggestions(
    world: &CompileWorld,
    source: &Source,
    leaf: &LinkedNode,
    cursor: usize,
    explicit: bool,
) -> Option<Response> {
    if leaf.parent_kind() != Some(SyntaxKind::Args) {
        return None;
    }
    let range: Range<usize> = if matches!(leaf.kind(), SyntaxKind::MathIdent | SyntaxKind::MathText)
        && is_ident(leaf.text())
    {
        leaf.range()
    } else if explicit && is_math_argument_gap(leaf) {
        cursor..cursor
    } else {
        return None;
    };
    let (args, callee) = math_call_args(leaf.parent()?)?;
    if callee.kind() != SyntaxKind::MathIdent {
        return None;
    }
    let name = callee.text();
    let binding = world.library().math.scope().get(name)?;
    if !matches!(binding.read(), Value::Func(_))
        || named_items(world, callee.clone(), |item| {
            let local = match item {
                NamedItem::Var(ident) | NamedItem::Fn(ident) => ident.get(),
                NamedItem::Module(name, ..) | NamedItem::Import(name, ..) => name,
            };
            (local == name).then_some(())
        })
        .is_some()
    {
        return None;
    }

    let mut probe = format!("#math.{name}(");
    let probe_start = probe.len();
    probe.push_str(&source.text()[range.clone()]);
    for named in args
        .children()
        .filter_map(|child| child.get().cast::<ast::Named>())
    {
        probe.push_str(", ");
        probe.push_str(named.name().as_str());
        probe.push_str(": none");
    }
    probe.push(')');
    let probe = Source::new(source.id(), probe);
    // The probe uses only the static global signature; it does not evaluate
    // this synthetic file or alter the caller's live source.
    let (start, mut completions) = autocomplete(
        world,
        None,
        &probe,
        probe_start + cursor - range.start,
        explicit,
    )?;
    if start != probe_start {
        return None;
    }
    let prefix = &source.text()[range.start..cursor];
    completions.retain(|item| item.kind == CompletionKind::Param && item.label.starts_with(prefix));
    if completions.is_empty() {
        return None;
    }
    completions.sort_by_key(|item| item.label.len());
    Some(Response {
        replace_start_byte: range.start,
        replace_end_byte: range.end,
        items: completions.into_iter().map(Item::from).collect(),
    })
}

/// Find the argument list and callee of a math call, excluding code calls
/// interpolated with `#`. These have an `Ident` at the start of their callee.
fn math_call_args<'a>(node: &LinkedNode<'a>) -> Option<(LinkedNode<'a>, LinkedNode<'a>)> {
    let args = match node.kind() {
        SyntaxKind::Args => node,
        SyntaxKind::Named | SyntaxKind::Spread | SyntaxKind::Array => node.parent()?,
        _ => return None,
    };
    let call = args.parent()?;
    if args.kind() != SyntaxKind::Args || call.kind() != SyntaxKind::FuncCall {
        return None;
    }
    let callee = call.children().next()?;
    if callee.leftmost_leaf()?.kind() == SyntaxKind::MathIdent {
        Some((args.clone(), callee))
    } else {
        None
    }
}

fn suggestions(world: &CompileWorld, source: &Source, cursor: usize, explicit: bool) -> Response {
    let Some((from, mut completions)) = autocomplete(world, None, source, cursor, explicit) else {
        return Response::empty();
    };
    let Some(prefix) = source.text().get(from..cursor) else {
        return Response::empty();
    };

    // Replace a complete identifier when invoked inside it. Ask Typst at its
    // actual end for the snippet so it can see existing `(` or `[` and avoid
    // adding another set of delimiters. Preserve an existing string quote.
    let mut end = cursor;
    if let Some(leaf) = LinkedNode::new(source.root()).leaf_at(cursor, Side::After)
        && leaf.offset() == from
    {
        let candidate_end = match leaf.kind() {
            SyntaxKind::Ident | SyntaxKind::MathIdent => leaf.range().end,
            SyntaxKind::Str => leaf.range().end.saturating_sub(1),
            _ => cursor,
        };
        if candidate_end > cursor
            && let Some((same_from, alternative)) =
                autocomplete(world, None, source, candidate_end, explicit)
            && same_from == from
        {
            end = candidate_end;
            completions = alternative;
        }
    }

    // Typst supplies the entire context scope. Filter by the user's prefix and
    // prefer shorter matches (e.g. `align` before `alignment` for `#al`).
    completions.retain(|item| {
        item.label.starts_with(prefix)
            || item
                .apply
                .as_ref()
                .is_some_and(|apply| apply.trim_start().starts_with(prefix))
    });
    if !prefix.is_empty() {
        completions.sort_by_key(|item| item.label.len());
    }
    Response {
        replace_start_byte: from,
        replace_end_byte: end,
        items: completions.into_iter().map(Item::from).collect(),
    }
}

/// Recover a partially typed argument list or quoted value at EOF. Use the
/// official parser's errors to close only known unclosed tokens. The recovered
/// source is a temporary copy; it is never saved or used for PDF compilation.
fn repair_at_eof(source: &Source, cursor: usize) -> Option<(Source, bool)> {
    if cursor != source.text().len() || !source.root().erroneous() {
        return None;
    }
    let mut close_quote = false;
    let suffix: String = source
        .root()
        .errors()
        .into_iter()
        .rev()
        .filter_map(|error| {
            let node = source.find(error.span)?;
            let range = node.range();
            match (error.message.as_str(), &source.text()[range.clone()]) {
                ("unclosed string", text) if !close_quote && is_unclosed_quote(text) => {
                    close_quote = true;
                    Some('"')
                }
                // In markup, an unfinished import/include path may be lexed
                // as ordinary text after the statement's missing expression.
                ("expected expression", "")
                    if !close_quote
                        && matches!(
                            node.parent_kind(),
                            Some(SyntaxKind::ModuleImport | SyntaxKind::ModuleInclude)
                        )
                        && is_unclosed_quote(
                            source.text()[range.end..].trim_start_matches([' ', '\t']),
                        ) =>
                {
                    close_quote = true;
                    Some('"')
                }
                ("unclosed delimiter", "(") => Some(')'),
                ("unclosed delimiter", "[") => Some(']'),
                ("unclosed delimiter", "{") => Some('}'),
                ("unclosed delimiter", "$") => Some('$'),
                _ => None,
            }
        })
        .take(9)
        .collect();
    if suffix.is_empty() || suffix.len() > 8 {
        return None;
    }
    let mut repaired = source.clone();
    repaired.edit(cursor..cursor, &suffix);
    Some((repaired, close_quote))
}

fn is_unclosed_quote(text: &str) -> bool {
    let Some(rest) = text.strip_prefix('"') else {
        return false;
    };
    let mut escaped = false;
    for ch in rest.chars() {
        if ch == '"' && !escaped {
            return false;
        }
        escaped = ch == '\\' && !escaped;
    }
    !escaped
}

impl From<Completion> for Item {
    fn from(completion: Completion) -> Self {
        Self {
            label: completion.label.to_string(),
            apply: completion.apply.map(|value| value.to_string()),
            kind: completion_kind(&completion.kind),
            detail: completion.detail.map(|value| value.to_string()),
        }
    }
}

fn completion_kind(kind: &CompletionKind) -> &'static str {
    match kind {
        CompletionKind::Syntax => "syntax",
        CompletionKind::Func => "func",
        CompletionKind::Type => "type",
        CompletionKind::Param => "param",
        CompletionKind::Constant => "constant",
        CompletionKind::Path => "path",
        CompletionKind::Package => "package",
        CompletionKind::Label => "label",
        CompletionKind::Font => "font",
        CompletionKind::Symbol(_) => "symbol",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn request(text: &str, cursor: usize) -> Request {
        serde_json::from_value(json!({
            "root": null,
            "entry": "main.typ",
            "overlays": {"main.typ": text},
            "allowNetwork": false,
            "path": "main.typ",
            "cursorByte": cursor,
            "explicit": false,
        }))
        .unwrap()
    }

    #[test]
    fn hash_prefix_returns_align_and_replaces_only_identifier() {
        let mut world = CompileWorld::new();
        let text = "#al";
        let response = complete(&mut world, request(text, text.len()));
        assert_eq!(response.replace_start_byte, 1);
        assert_eq!(response.replace_end_byte, 3);
        assert!(
            response
                .items
                .iter()
                .any(|item| item.label == "align" && item.kind == "func")
        );
    }

    #[test]
    fn local_binding_and_unicode_cursor_use_utf8_byte_offsets() {
        let mut world = CompileWorld::new();
        let text = "#let quill_local = 7\n中文🙂 #quill_lo";
        let response = complete(&mut world, request(text, text.len()));
        let prefix_start = text.rfind("#quill_lo").unwrap() + 1;
        assert_eq!(response.replace_start_byte, prefix_start);
        assert_eq!(response.replace_end_byte, text.len());
        assert!(response.items.iter().any(|item| {
            item.label == "quill_local" && item.kind == "constant" && item.apply.is_none()
        }));
    }

    #[test]
    fn malformed_request_inputs_return_empty_completion() {
        let mut world = CompileWorld::new();
        let mut invalid = request("#al", 3);
        invalid.path = "../main.typ".into();
        assert!(complete(&mut world, invalid).items.is_empty());
        let invalid_cursor = request("🙂 #al", 2);
        assert!(complete(&mut world, invalid_cursor).items.is_empty());
    }
}
