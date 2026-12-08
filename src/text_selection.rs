//! 页面文字选择。坐标与 MuPDF 渲染页面一致，原点在旋转和裁剪后的左上角。

use mupdf::text_page::TextBlockType;
use mupdf::{Document, Point, Quad, TextPageFlags};

#[derive(Clone, Debug, Default, PartialEq)]
pub struct TextSelection {
    pub page: usize,
    pub text: String,
    /// PDF 标记批注的四角，按左上、右上、左下、右下排列。
    pub quads: Vec<[f32; 8]>,
}

struct Glyph {
    text: char,
    quad: Quad,
    size: f32,
}

/// 只提取 PDF 页面的正文。已有的批注外观不会混入文字选择。
pub(crate) fn select_text(
    doc: &Document,
    page: usize,
    start: [f32; 2],
    end: [f32; 2],
) -> Result<TextSelection, String> {
    if !start.into_iter().chain(end).all(f32::is_finite) {
        return Err("文字选择坐标无效".into());
    }
    let number = i32::try_from(page).map_err(|_| "页码超出范围".to_owned())?;
    let page_text = doc
        .load_page(number)
        .and_then(|page| page.to_text_page(TextPageFlags::CLIP))
        .map_err(|error| error.to_string())?;
    let mut lines = Vec::new();
    for block in page_text
        .blocks()
        .filter(|block| block.r#type() == TextBlockType::Text)
    {
        for line in block.lines() {
            let glyphs: Vec<_> = line
                .chars()
                .filter_map(|item| {
                    let ch = item.char()?;
                    let text = if ch.is_control() && ch != '\t' {
                        '\u{fffd}'
                    } else {
                        ch
                    };
                    Some(Glyph {
                        text,
                        quad: item.quad(),
                        size: item.size(),
                    })
                })
                .collect();
            if !glyphs.is_empty() {
                lines.push(glyphs);
            }
        }
    }

    Ok(selection_between(
        page,
        &lines,
        Point::new(start[0], start[1]),
        Point::new(end[0], end[1]),
    ))
}

fn selection_between(page: usize, lines: &[Vec<Glyph>], start: Point, end: Point) -> TextSelection {
    let empty = TextSelection {
        page,
        ..Default::default()
    };
    let (Some(start), Some(end)) = (caret(lines, start), caret(lines, end)) else {
        return empty;
    };
    let ((first, from), (last, until)) = (start.min(end), start.max(end));
    let mut selection = empty.clone();
    for (index, line) in lines.iter().enumerate().take(last + 1).skip(first) {
        let start = if index == first { from } else { 0 };
        let end = if index == last { until } else { line.len() };
        let glyphs = &line[start..end];
        if glyphs.is_empty() {
            continue;
        }
        if !selection.text.is_empty() {
            selection.text.push('\n');
        }
        selection.text.extend(glyphs.iter().map(|glyph| glyph.text));

        let mut merged: Vec<Quad> = Vec::new();
        for glyph in glyphs.iter().filter(|glyph| usable_quad(&glyph.quad)) {
            if let Some(previous) = merged.last_mut() {
                if merge_neighbor(previous, glyph) {
                    continue;
                }
            }
            merged.push(glyph.quad.clone());
        }
        selection.quads.extend(merged.iter().map(flatten_quad));
    }
    if selection.quads.is_empty() || selection.text.trim().is_empty() {
        empty
    } else {
        selection
    }
}

/// 在拉起点和落点附近找最近的字形边界。限制吸附距离，以免拖过栏间或页边空白
/// 时跳到远处的文字。返回 (行索引, 字符间隙索引)，保留 MuPDF 的文字顺序。
fn caret(lines: &[Vec<Glyph>], point: Point) -> Option<(usize, usize)> {
    let mut best: Option<(f32, usize, usize)> = None;
    for (row, line) in lines.iter().enumerate() {
        for (index, glyph) in line.iter().enumerate() {
            if !usable_quad(&glyph.quad) {
                continue;
            }
            let distance = distance_to_quad_squared(point, &glyph.quad);
            let reach = (glyph.size * 0.72).clamp(4.0, 20.0);
            // NaN 的 size 会让 reach 为 NaN，两个比较条件都为 false（保护被
            // 绕过）；先判有限性再比距离。
            if !reach.is_finite() || !distance.is_finite() || distance > reach * reach {
                continue;
            }
            if best.is_none_or(|(old, ..)| distance < old) {
                best = Some((distance, row, index));
            }
        }
    }
    let (_, row, index) = best?;
    let line = &lines[row];
    let quad = &line[index].quad;
    let first = midpoint(quad.ul, quad.ll);
    let last = midpoint(quad.ur, quad.lr);
    let advance = last - first;
    let mut after = dot(point - midpoint(first, last), advance) > 0.0;

    // 字形的左右边按绘制方向排列。右到左的文字保留提取顺序，
    // 根据相邻字形的推进方向判断哪个几何边对应下一字符。
    let position = midpoint(first, last);
    let order = line
        .get(index + 1)
        .filter(|glyph| usable_quad(&glyph.quad))
        .map(|glyph| midpoint(glyph.quad.ul, glyph.quad.lr) - position)
        .or_else(|| {
            index
                .checked_sub(1)
                .and_then(|i| line.get(i))
                .filter(|glyph| usable_quad(&glyph.quad))
                .map(|glyph| position - midpoint(glyph.quad.ul, glyph.quad.lr))
        });
    if order.is_some_and(|order| dot(order, advance) < 0.0) {
        after = !after;
    }

    Some((row, index + usize::from(after)))
}

fn dot(a: Point, b: Point) -> f32 {
    a.x * b.x + a.y * b.y
}

fn cross(a: Point, b: Point) -> f32 {
    a.x * b.y - a.y * b.x
}

fn midpoint(a: Point, b: Point) -> Point {
    Point::new((a.x + b.x) * 0.5, (a.y + b.y) * 0.5)
}

fn flatten_quad(quad: &Quad) -> [f32; 8] {
    [
        quad.ul.x, quad.ul.y, quad.ur.x, quad.ur.y, quad.ll.x, quad.ll.y, quad.lr.x, quad.lr.y,
    ]
}

fn usable_quad(quad: &Quad) -> bool {
    let area =
        cross(quad.ur - quad.ul, quad.ll - quad.ul) + cross(quad.lr - quad.ll, quad.lr - quad.ur);
    flatten_quad(quad).into_iter().all(f32::is_finite) && area.is_finite() && area.abs() > 0.01
}

fn distance_to_quad_squared(point: Point, quad: &Quad) -> f32 {
    let clockwise = [quad.ul, quad.ur, quad.lr, quad.ll, quad.ul];
    let mut left = false;
    let mut right = false;
    let mut nearest = f32::INFINITY;
    for edge in clockwise.windows(2) {
        let offset = point - edge[0];
        let side = edge[1] - edge[0];
        let turn = cross(side, offset);
        left |= turn > 0.0;
        right |= turn < 0.0;
        let length_sq = dot(side, side);
        if length_sq > 0.0 {
            let t = (dot(side, offset) / length_sq).clamp(0.0, 1.0);
            let delta = offset - side * t;
            nearest = nearest.min(dot(delta, delta));
        }
    }
    if left && right { nearest } else { 0.0 }
}

/// 只合并同一行中真正邻接的字形。四角随字形方向延伸，旋转或竖排文本不会
/// 被扩大为屏幕轴对齐的矩形。
fn merge_neighbor(previous: &mut Quad, glyph: &Glyph) -> bool {
    let quad = &glyph.quad;
    let side = previous.lr - previous.ll;
    let width = side.length();
    if width < 0.01 || !width.is_finite() {
        return false;
    }
    let axis = side * (1.0 / width);
    let horizontal = (glyph.size * 0.5).clamp(1.0, 12.0);
    let vertical = (glyph.size * 0.15).clamp(0.5, 4.0);
    let adjacent = |old_edge: Point, new_edge: Point, other_edge: Point| {
        let delta = new_edge - old_edge;
        let along = dot(delta, axis).abs();
        along <= horizontal
            && cross(delta, axis).abs() <= vertical
            && along < dot(other_edge - old_edge, axis).abs()
    };
    if adjacent(previous.ur, quad.ul, quad.ur) && adjacent(previous.lr, quad.ll, quad.lr) {
        previous.ur = quad.ur;
        previous.lr = quad.lr;
        true
    } else if adjacent(previous.ul, quad.ur, quad.ul) && adjacent(previous.ll, quad.lr, quad.ll) {
        previous.ul = quad.ul;
        previous.ll = quad.ll;
        true
    } else {
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mupdf::{
        Rect, Size,
        pdf::PdfDocument,
        shape::{Shape, TextOptions},
    };

    fn line(text: &str, y: f32) -> Vec<Glyph> {
        text.chars()
            .enumerate()
            .map(|(index, text)| {
                let x = 40.0 + index as f32 * 8.0;
                Glyph {
                    text,
                    quad: Rect::new(x, y, x + 8.0, y + 12.0).quad(),
                    size: 12.0,
                }
            })
            .collect()
    }

    #[test]
    fn multiline_reverse_selection_keeps_text_order_and_line_quads() {
        let lines = [line("alpha", 30.0), line("beta", 50.0)];
        let start = Point::new(56.0, 35.0);
        let end = Point::new(56.0, 55.0);
        let selected = selection_between(2, &lines, start, end);
        assert_eq!(selected.text, "pha\nbe");
        assert_eq!(selected.page, 2);
        assert_eq!(
            selected.quads,
            vec![
                [56.0, 30.0, 80.0, 30.0, 56.0, 42.0, 80.0, 42.0],
                [40.0, 50.0, 56.0, 50.0, 40.0, 62.0, 56.0, 62.0],
            ]
        );
        assert_eq!(selected, selection_between(2, &lines, end, start));
    }

    #[test]
    fn whitespace_drags_and_pages_without_text_do_not_select_distant_letters() {
        let lines = [line("text", 30.0)];
        let from_blank = Point::new(160.0, 30.0);
        let blank_end = Point::new(250.0, 40.0);
        assert!(
            selection_between(0, &lines, from_blank, blank_end)
                .text
                .is_empty()
        );
        assert!(
            selection_between(0, &lines, Point::new(41.0, 34.0), blank_end)
                .quads
                .is_empty()
        );
        assert!(
            selection_between(0, &[], from_blank, blank_end)
                .quads
                .is_empty()
        );
    }

    #[test]
    fn rotated_and_cropped_pdf_selection_uses_visible_quad_coordinates() {
        let mut doc = PdfDocument::new();
        let mut page = doc.new_page(Size::new(300.0, 400.0)).unwrap();
        let mut shape = Shape::new(&mut page).unwrap();
        shape
            .insert_text(Point::new(60.0, 120.0), "Rotate", &TextOptions::default())
            .unwrap();
        shape.commit(&mut doc, true).unwrap();
        drop(shape);
        page.set_crop_box(Rect::new(20.0, 20.0, 220.0, 320.0))
            .unwrap();
        page.set_rotation(90).unwrap();

        drop(page);
        let words = doc.load_page(0).unwrap().words(Default::default()).unwrap();
        let area = words[0].bounds;
        let center_x = (area.x0 + area.x1) * 0.5;
        let selected = select_text(&doc, 0, [center_x, area.y0], [center_x, area.y1]).unwrap();
        assert_eq!(selected.text, "Rotate");
        assert_eq!(selected.quads.len(), 1);
        let [ulx, uly, urx, ury, ..] = selected.quads[0];
        assert!((ulx - urx).abs() < 0.2);
        assert!((uly - ury).abs() > 10.0);
    }
}
