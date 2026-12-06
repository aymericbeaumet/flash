//! Turns a tiling tree into whole-point window frames in NSScreen coordinates (y up).

use std::collections::HashMap;
use std::hash::Hash;

use crate::geometry::{Frame, Point};
use crate::settings::{TilingGaps, TilingLayoutKind, TilingOrientation};
use crate::tree::{Container, Node, TilingTree, TreePath};

pub const MINIMUM_SIDE: f64 = 40.0;

pub fn frames<ID: Clone + Eq + Hash>(
    tree: &TilingTree<ID>,
    usable: Frame,
    gaps: TilingGaps,
    accordion_padding: f64,
) -> HashMap<ID, Frame> {
    solve(tree, usable, gaps, accordion_padding).0
}

/// Each container's area, by path: what `tile resize` measures a step in points against.
pub fn container_frames<ID: Clone + Eq + Hash>(
    tree: &TilingTree<ID>,
    usable: Frame,
    gaps: TilingGaps,
    accordion_padding: f64,
) -> HashMap<TreePath, Frame> {
    solve(tree, usable, gaps, accordion_padding).1
}

/// The tiled window a hand drag of `dragged` lands on at `point`.
pub fn drop_target<ID: Clone + Eq + Hash>(
    dragged: &ID,
    point: Point,
    tree: &TilingTree<ID>,
    frames: &HashMap<ID, Frame>,
) -> Option<ID> {
    let parent = tree.parent(dragged);
    let stacked = parent
        .as_deref()
        .and_then(|p| tree.container(p))
        .is_some_and(|c| c.layout == TilingLayoutKind::Accordion);

    let mut best: Option<(ID, f64)> = None;
    for id in tree.windows() {
        if &id == dragged {
            continue;
        }
        let Some(&frame) = frames.get(&id) else {
            continue;
        };
        if !frame.contains_point(point) {
            continue;
        }
        if stacked && tree.parent(&id) == parent {
            continue;
        }
        let area = frame.width * frame.height;
        if best.as_ref().is_none_or(|(_, best_area)| area < *best_area) {
            best = Some((id, area));
        }
    }
    best.map(|(id, _)| id)
}

fn solve<ID: Clone + Eq + Hash>(
    tree: &TilingTree<ID>,
    usable: Frame,
    gaps: TilingGaps,
    accordion_padding: f64,
) -> (HashMap<ID, Frame>, HashMap<TreePath, Frame>) {
    let area = Frame::new(
        usable.min_x() + gaps.outer_left,
        usable.min_y() + gaps.outer_bottom,
        usable.width - gaps.outer_left - gaps.outer_right,
        usable.height - gaps.outer_top - gaps.outer_bottom,
    );
    let mut out_frames = HashMap::new();
    let mut out_containers = HashMap::new();

    fn place<ID: Clone + Eq + Hash>(
        container: &Container<ID>,
        path: TreePath,
        rect: Frame,
        gaps: TilingGaps,
        accordion_padding: f64,
        out_frames: &mut HashMap<ID, Frame>,
        out_containers: &mut HashMap<TreePath, Frame>,
    ) {
        out_containers.insert(path.clone(), rect);
        if container.children.is_empty() {
            return;
        }
        let rects = match container.layout {
            TilingLayoutKind::Tiles => {
                let gap = match container.orientation {
                    TilingOrientation::Horizontal => gaps.inner_horizontal,
                    TilingOrientation::Vertical => gaps.inner_vertical,
                };
                tiles(rect, &container.weights, container.orientation, gap)
            }
            TilingLayoutKind::Accordion => accordion(
                rect,
                container.children.len(),
                container.orientation,
                accordion_padding,
            ),
        };
        for (index, (child, child_rect)) in container.children.iter().zip(rects).enumerate() {
            match child {
                Node::Window(id) => {
                    out_frames.insert(id.clone(), child_rect);
                }
                Node::Container(inner) => {
                    let mut child_path = path.clone();
                    child_path.push(index);
                    place(
                        inner,
                        child_path,
                        child_rect,
                        gaps,
                        accordion_padding,
                        out_frames,
                        out_containers,
                    );
                }
            }
        }
    }

    place(
        tree.root(),
        Vec::new(),
        area,
        gaps,
        accordion_padding,
        &mut out_frames,
        &mut out_containers,
    );
    (out_frames, out_containers)
}

pub fn tiles(rect: Frame, weights: &[f64], orientation: TilingOrientation, gap: f64) -> Vec<Frame> {
    let count = weights.len();
    if count == 0 {
        return Vec::new();
    }
    let total = weights.iter().sum::<f64>().max(f64::EPSILON);
    let length = match orientation {
        TilingOrientation::Horizontal => rect.width,
        TilingOrientation::Vertical => rect.height,
    };
    let available = (length - gap * (count - 1) as f64).max(0.0);
    let mut result = Vec::with_capacity(count);
    let mut cumulative = 0.0_f64;
    let mut start = 0.0_f64;
    for (index, &weight) in weights.iter().enumerate() {
        cumulative += weight;
        let end = if index == count - 1 {
            available
        } else {
            (available * (cumulative / total)).round()
        };
        let size = (end - start).max(MINIMUM_SIDE);
        let offset = start + gap * index as f64;
        let frame = match orientation {
            TilingOrientation::Horizontal => Frame::new(
                (rect.min_x() + offset).round(),
                rect.min_y().round(),
                size.round(),
                rect.height.round(),
            ),
            TilingOrientation::Vertical => Frame::new(
                rect.min_x().round(),
                (rect.max_y() - offset - size).round(),
                rect.width.round(),
                size.round(),
            ),
        };
        result.push(frame);
        start = end;
    }
    result
}

pub fn accordion(
    rect: Frame,
    count: usize,
    orientation: TilingOrientation,
    padding: f64,
) -> Vec<Frame> {
    if count == 0 {
        return Vec::new();
    }
    if count == 1 {
        return vec![rect.integral()];
    }
    let length = match orientation {
        TilingOrientation::Horizontal => rect.width,
        TilingOrientation::Vertical => rect.height,
    };
    let inset = padding.min(((length - MINIMUM_SIDE) / 2.0).max(0.0));
    (0..count)
        .map(|index| {
            let leading = if index == 0 { 0.0 } else { inset };
            let trailing = if index == count - 1 { 0.0 } else { inset };
            match orientation {
                TilingOrientation::Horizontal => Frame::new(
                    (rect.min_x() + leading).round(),
                    rect.min_y().round(),
                    (rect.width - leading - trailing).round(),
                    rect.height.round(),
                ),
                TilingOrientation::Vertical => Frame::new(
                    rect.min_x().round(),
                    (rect.min_y() + trailing).round(),
                    rect.width.round(),
                    (rect.height - leading - trailing).round(),
                ),
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::geometry::WindowFocusDirection;

    const USABLE: Frame = Frame::new(0.0, 0.0, 1000.0, 600.0);

    fn tree(windows: &[&str], orientation: TilingOrientation) -> TilingTree<String> {
        let mut t = TilingTree::new(TilingLayoutKind::Tiles, orientation);
        for w in windows {
            t.insert((*w).to_owned(), None);
        }
        t
    }

    fn htree(windows: &[&str]) -> TilingTree<String> {
        tree(windows, TilingOrientation::Horizontal)
    }

    #[test]
    fn tiles_split_the_area_evenly_with_gaps() {
        let solved = frames(
            &htree(&["a", "b"]),
            USABLE,
            TilingGaps::uniform(10.0, 20.0),
            30.0,
        );
        assert_eq!(solved["a"], Frame::new(20.0, 20.0, 475.0, 560.0));
        assert_eq!(solved["b"], Frame::new(505.0, 20.0, 475.0, 560.0));
    }

    #[test]
    fn vertical_container_puts_first_child_on_top() {
        let solved = frames(
            &tree(&["a", "b"], TilingOrientation::Vertical),
            USABLE,
            TilingGaps::ZERO,
            30.0,
        );
        assert_eq!(solved["a"], Frame::new(0.0, 300.0, 1000.0, 300.0));
        assert_eq!(solved["b"], Frame::new(0.0, 0.0, 1000.0, 300.0));
    }

    #[test]
    fn nested_containers_split_their_share() {
        let mut nested = htree(&["a", "b", "c"]);
        nested.join(&"c".to_owned(), WindowFocusDirection::Left);
        let solved = frames(&nested, USABLE, TilingGaps::ZERO, 30.0);
        assert_eq!(solved["a"], Frame::new(0.0, 0.0, 500.0, 600.0));
        assert_eq!(solved["b"], Frame::new(500.0, 300.0, 500.0, 300.0));
        assert_eq!(solved["c"], Frame::new(500.0, 0.0, 500.0, 300.0));
    }

    #[test]
    fn drop_lands_on_the_tile_under_the_point() {
        let tiles_tree = htree(&["a", "b", "c"]);
        let solved = frames(&tiles_tree, USABLE, TilingGaps::uniform(10.0, 0.0), 30.0);
        assert_eq!(
            drop_target(
                &"a".to_owned(),
                Point::new(800.0, 300.0),
                &tiles_tree,
                &solved
            ),
            Some("c".to_owned())
        );
        assert_eq!(
            drop_target(
                &"a".to_owned(),
                Point::new(100.0, 300.0),
                &tiles_tree,
                &solved
            ),
            None
        );
        assert_eq!(
            drop_target(
                &"a".to_owned(),
                Point::new(333.0, 300.0),
                &tiles_tree,
                &solved
            ),
            None
        );
        assert_eq!(
            drop_target(
                &"a".to_owned(),
                Point::new(1200.0, 300.0),
                &tiles_tree,
                &solved
            ),
            None
        );

        let mut nested = htree(&["a", "b", "c"]);
        nested.join(&"c".to_owned(), WindowFocusDirection::Left);
        nested.set_layout(TilingLayoutKind::Accordion, Some(&"c".to_owned()));
        let stacked = frames(&nested, USABLE, TilingGaps::ZERO, 30.0);
        assert_eq!(
            drop_target(&"b".to_owned(), Point::new(750.0, 100.0), &nested, &stacked),
            None
        );
        assert_eq!(
            drop_target(&"a".to_owned(), Point::new(750.0, 20.0), &nested, &stacked),
            Some("c".to_owned())
        );
    }

    #[test]
    fn weights_size_tiles_and_edges_meet_exactly() {
        let mut weighted = htree(&["a", "b", "c"]);
        weighted.resize(&"a".to_owned(), TilingOrientation::Horizontal, 1.0 / 6.0);
        let solved = frames(&weighted, USABLE, TilingGaps::ZERO, 30.0);
        assert_eq!(solved["a"].width, 500.0);
        assert_eq!(solved["a"].max_x(), solved["b"].min_x());
        assert_eq!(solved["b"].max_x(), solved["c"].min_x());
        assert_eq!(solved["c"].max_x(), USABLE.max_x());
    }

    #[test]
    fn accordion_insets_each_window_on_the_sides_with_siblings() {
        let mut acc = htree(&["a", "b", "c"]);
        acc.set_layout(TilingLayoutKind::Accordion, Some(&"a".to_owned()));
        let solved = frames(&acc, USABLE, TilingGaps::ZERO, 30.0);
        assert_eq!(solved["a"], Frame::new(0.0, 0.0, 970.0, 600.0));
        assert_eq!(solved["b"], Frame::new(30.0, 0.0, 940.0, 600.0));
        assert_eq!(solved["c"], Frame::new(30.0, 0.0, 970.0, 600.0));

        let single = frames(&htree(&["a"]), USABLE, TilingGaps::ZERO, 30.0);
        assert_eq!(single["a"], USABLE);
    }

    #[test]
    fn solving_twice_gives_the_same_whole_point_frames() {
        let mut nested = htree(&["a", "b", "c", "d"]);
        nested.join(&"d".to_owned(), WindowFocusDirection::Left);
        nested.resize(&"a".to_owned(), TilingOrientation::Horizontal, 0.137);
        let area = Frame::new(13.4, 7.7, 1511.3, 941.9);
        let gaps = TilingGaps::uniform(7.0, 9.0);
        assert_eq!(
            frames(&nested, area, gaps, 30.0),
            frames(&nested, area, gaps, 30.0)
        );
        for frame in frames(&nested, area, TilingGaps::ZERO, 30.0).values() {
            assert_eq!(*frame, frame.integral());
        }
    }
}
