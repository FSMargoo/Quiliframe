//! Resolve a source caret against the shaped glyphs of the PDF snapshot.

use std::collections::HashMap;
use std::num::NonZeroUsize;
use std::ops::Range;

use typst::layout::{Abs, Dir, Frame, FrameItem, PagedDocument, Point, Position, Transform};
use typst::syntax::{LinkedNode, Source, Span, SyntaxKind};
use typst::text::is_default_ignorable;
use typst::visualize::{Curve, FillRule};

/// Typst's span lookup returns the first glyph in the syntax node, which can
/// be an entire wrapped paragraph. The offsets and advances in the PDF frames
/// let us target the actual rendered character instead.
pub(crate) fn from_cursor(
    document: &PagedDocument,
    source: &Source,
    cursor: usize,
) -> Option<Position> {
    let source_text = source.text();
    if !source_text.is_char_boundary(cursor) {
        return None;
    }
    let line = source
        .lines()
        .line_to_range(source.lines().byte_to_line(cursor)?)?;
    let mut spans = HashMap::new();
    collect_spans(&LinkedNode::new(source.root()), &line, &mut spans);
    if spans.is_empty() {
        return None;
    }

    let mut search = Search {
        cursor,
        source_text,
        spans,
        best: None,
    };
    let mut clips = Vec::new();
    for (index, page) in document.pages.iter().enumerate() {
        let number = NonZeroUsize::new(index + 1)?;
        search.visit(&page.frame, Transform::identity(), &mut clips, number);
        if search.best.is_some_and(|(rank, _)| rank == (0, false)) {
            break;
        }
    }
    search.best.map(|(_, position)| position)
}

struct TextSpan {
    bytes: Range<usize>,
    // Escapes, shorthands, and smart quotes render as units, potentially
    // with a different number of bytes than their spelling in the source.
    verbatim: bool,
}

fn collect_spans(node: &LinkedNode<'_>, line: &Range<usize>, spans: &mut HashMap<Span, TextSpan>) {
    let bytes = node.range();
    if bytes.start >= line.end || bytes.end <= line.start {
        return;
    }
    let verbatim = match node.kind() {
        SyntaxKind::Text | SyntaxKind::MathText => true,
        SyntaxKind::Escape
        | SyntaxKind::Shorthand
        | SyntaxKind::MathShorthand
        | SyntaxKind::SmartQuote => false,
        _ => {
            for child in node
                .children()
                .take_while(|child| child.offset() < line.end)
            {
                collect_spans(&child, line, spans);
            }
            return;
        }
    };
    spans.insert(node.span(), TextSpan { bytes, verbatim });
}

struct Search<'a> {
    cursor: usize,
    source_text: &'a str,
    spans: HashMap<Span, TextSpan>,
    best: Option<((usize, bool), Position)>,
}

impl Search<'_> {
    fn visit<'a>(
        &mut self,
        frame: &'a Frame,
        transform: Transform,
        clips: &mut Vec<(Transform, &'a Curve)>,
        page: NonZeroUsize,
    ) {
        for &(mut pen, ref item) in frame.items() {
            match item {
                FrameItem::Group(group) => {
                    let child = transform
                        .pre_concat(Transform::translate(pen.x, pen.y))
                        .pre_concat(group.transform);
                    if let Some(clip) = &group.clip {
                        let Some(inverse) = child.invert() else {
                            continue;
                        };
                        clips.push((inverse, clip));
                    }
                    self.visit(&group.frame, child, clips, page);
                    if group.clip.is_some() {
                        clips.pop();
                    }
                }
                FrameItem::Text(text) => {
                    // Typst stores glyphs in visual order, but range offsets
                    // are in logical order (descending for an RTL run).
                    let rtl = match text.glyphs.first().zip(text.glyphs.last()) {
                        Some((first, last)) if first.range.start != last.range.start => {
                            first.range.start > last.range.start
                        }
                        _ => text.lang.dir() == Dir::RTL,
                    };
                    for glyph in &text.glyphs {
                        let origin = pen;
                        let width = glyph.x_advance.at(text.size);
                        pen.x += width;
                        pen.y -= glyph.y_advance.at(text.size);
                        let Some(span) = self.spans.get(&glyph.span.0) else {
                            continue;
                        };
                        let Some(rendered) = text.text.get(glyph.range()) else {
                            continue;
                        };
                        if width <= Abs::zero()
                            || rendered
                                .chars()
                                .all(|c| c.is_whitespace() || is_default_ignorable(c))
                        {
                            continue;
                        }

                        let mut bytes = span.bytes.clone();
                        if span.verbatim {
                            bytes.start += usize::from(glyph.span.1);
                            if bytes.start >= bytes.end
                                || !self.source_text.is_char_boundary(bytes.start)
                            {
                                continue;
                            }
                            let end = (bytes.start + rendered.len()).min(bytes.end);
                            bytes.end = self.source_text.ceil_char_boundary(end);
                        }

                        let offset = self.cursor.clamp(bytes.start, bytes.end);
                        // Prefer the following glyph at a shared edge. After a
                        // trimmed line ending, the last visible glyph wins.
                        let rank = (self.cursor.abs_diff(offset), bytes.end <= self.cursor);
                        if self.best.is_some_and(|(best, _)| best <= rank) {
                            continue;
                        }

                        let whole = self.source_text[bytes.clone()].chars().count();
                        let before = self.source_text[bytes.start..offset].chars().count();
                        let fraction = (before as f64 / whole as f64).clamp(0.125, 0.875);
                        let fraction = if rtl { 1.0 - fraction } else { fraction };
                        // Inset from the exact edge so Option-click can still
                        // hit the same glyph, even at the very end of a line.
                        let point = Point::new(
                            origin.x + width * fraction,
                            origin.y - glyph.y_offset.at(text.size) - text.size * 0.3,
                        )
                        .transform(transform);
                        if clips.iter().all(|(inverse, clip)| {
                            clip.contains(FillRule::NonZero, point.transform(*inverse))
                        }) {
                            self.best = Some((rank, Position { page, point }));
                        }
                    }
                }
                _ => {}
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::{Path, PathBuf};
    use typst::World;
    use typst::foundations::Bytes;
    use typst_ide::{Jump, jump_from_click};

    use crate::world::{CompileWorld, Snapshot};

    fn render(text: &str) -> (Snapshot, Source, PagedDocument) {
        let mut world = CompileWorld::new();
        world
            .begin(
                None,
                Path::new("main.typ"),
                HashMap::from([(
                    PathBuf::from("main.typ"),
                    Bytes::from_string(text.to_owned()),
                )]),
                false,
            )
            .unwrap();
        let document = typst::compile::<PagedDocument>(&world).output.unwrap();
        (
            world.snapshot(),
            world.source(world.main()).unwrap(),
            document,
        )
    }

    #[track_caller]
    fn assert_round_trip(
        world: &Snapshot,
        source: &Source,
        document: &PagedDocument,
        cursor: usize,
        position: Position,
    ) {
        let frame = &document.pages[position.page.get() - 1].frame;
        assert_eq!(
            jump_from_click(world, document, frame, position.point),
            Some(Jump::File(source.id(), cursor))
        );
    }

    #[test]
    fn resolves_positions_within_heading_and_wrapped_paragraph() {
        let heading = "Introduction";
        let paragraph = "Begin with the problem you want to solve and why it matters.";
        let text = format!(
            "#set page(width: 164pt, height: auto, margin: 12pt)\n= {heading}\n\n{paragraph}\n"
        );
        let (world, source, document) = render(&text);
        let heading_start = text.find(heading).unwrap();
        let heading_end = heading_start + heading.len();
        let start = from_cursor(&document, &source, heading_start).unwrap();
        let end = from_cursor(&document, &source, heading_end).unwrap();
        assert_eq!(start.point.y, end.point.y);
        assert!(end.point.x > start.point.x);
        assert_round_trip(&world, &source, &document, heading_end, end);
        assert_eq!(
            from_cursor(&document, &source, heading_start - 2),
            Some(start)
        );

        let paragraph_start = text.find(paragraph).unwrap();
        let paragraph_end = paragraph_start + paragraph.len();
        let start = from_cursor(&document, &source, paragraph_start).unwrap();
        let end = from_cursor(&document, &source, paragraph_end).unwrap();
        assert!(
            end.point.y > start.point.y,
            "the rendered paragraph must wrap"
        );
        assert_round_trip(&world, &source, &document, paragraph_end, end);
    }

    #[test]
    fn handles_utf8_ligatures_and_trailing_spaces() {
        let text = "Café A\u{0301} office naïve   \n";
        let (world, source, document) = render(text);
        for word in ["Café", "A\u{0301}", "office", "naïve"] {
            let cursor = text.find(word).unwrap() + word.len();
            let position = from_cursor(&document, &source, cursor).unwrap();
            assert_round_trip(&world, &source, &document, cursor, position);
        }
        let visible_end = text.trim_end().len();
        assert_eq!(
            from_cursor(&document, &source, visible_end),
            from_cursor(&document, &source, text.len() - 1)
        );
        assert_eq!(from_cursor(&document, &source, text.len()), None);
        assert_eq!(
            from_cursor(&document, &source, text.find('é').unwrap() + 1),
            None
        );
        let office = text.find("office").unwrap();
        let first = from_cursor(&document, &source, office + 1).unwrap();
        let inside = from_cursor(&document, &source, office + 2).unwrap();
        let after = from_cursor(&document, &source, office + 4).unwrap();
        assert!(first.point.x < inside.point.x && inside.point.x < after.point.x);
    }

    #[test]
    fn follows_transformed_pdf_text() {
        let text = "#rotate(90deg, reflow: true)[Rotated text]";
        let (world, source, document) = render(text);
        let first = text.find("Rotated").unwrap();
        let last = text.find(']').unwrap();
        let start = from_cursor(&document, &source, first).unwrap();
        let end = from_cursor(&document, &source, last).unwrap();
        assert!(end.point.y > start.point.y);
        assert_round_trip(&world, &source, &document, last, end);
    }
}
