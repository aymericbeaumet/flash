//! i3/AeroSpace-style nested tiling container tree.
//!
//! Pure value state with deterministic normalization after every transition:
//! empty containers drop, single-child containers collapse (the root keeps a
//! lone window and unwraps a lone container), and nested containers take the
//! opposite orientation.

use std::fmt::{self, Display};
use std::hash::Hash;

use serde::de::{self, Deserializer, MapAccess, Visitor};
use serde::ser::{SerializeMap, Serializer};
use serde::{Deserialize, Serialize};

use crate::geometry::WindowFocusDirection;
use crate::settings::{TilingLayoutKind, TilingOrientation};

/// Index path from root to a descendant container (`[]` is root).
pub type TreePath = Vec<usize>;

#[derive(Debug, Clone, PartialEq)]
pub struct Container<ID> {
    pub layout: TilingLayoutKind,
    pub orientation: TilingOrientation,
    pub children: Vec<Node<ID>>,
    /// Relative size of each child along `orientation`; always positive and finite.
    pub weights: Vec<f64>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Node<ID> {
    Window(ID),
    Container(Container<ID>),
}

impl<ID> Container<ID> {
    pub fn new(layout: TilingLayoutKind, orientation: TilingOrientation) -> Self {
        Self {
            layout,
            orientation,
            children: Vec::new(),
            weights: Vec::new(),
        }
    }

    pub fn windows(&self) -> Vec<ID>
    where
        ID: Clone,
    {
        let mut out = Vec::new();
        self.collect_windows(&mut out);
        out
    }

    fn collect_windows(&self, out: &mut Vec<ID>)
    where
        ID: Clone,
    {
        for child in &self.children {
            match child {
                Node::Window(id) => out.push(id.clone()),
                Node::Container(inner) => inner.collect_windows(out),
            }
        }
    }

    pub fn shape(&self) -> String
    where
        ID: Display,
    {
        let axis = match self.orientation {
            TilingOrientation::Horizontal => "h",
            TilingOrientation::Vertical => "v",
        };
        let items: Vec<String> = self
            .children
            .iter()
            .map(|child| match child {
                Node::Window(id) => id.to_string(),
                Node::Container(inner) => inner.shape(),
            })
            .collect();
        format!("{axis}_{}[{}]", self.layout.as_str(), items.join(", "))
    }

    pub fn path(&self, id: &ID) -> Option<TreePath>
    where
        ID: Eq,
    {
        for (index, child) in self.children.iter().enumerate() {
            match child {
                Node::Window(found) if found == id => return Some(vec![index]),
                Node::Container(inner) => {
                    if let Some(mut rest) = inner.path(id) {
                        let mut full = Vec::with_capacity(rest.len() + 1);
                        full.push(index);
                        full.append(&mut rest);
                        return Some(full);
                    }
                }
                Node::Window(_) => {}
            }
        }
        None
    }

    pub fn mutate<T, F>(&mut self, path: &[usize], body: F) -> Option<T>
    where
        F: FnOnce(&mut Container<ID>) -> T,
    {
        let Some((&index, rest)) = path.split_first() else {
            return Some(body(self));
        };
        match self.children.get_mut(index) {
            Some(Node::Container(inner)) => inner.mutate(rest, body),
            _ => None,
        }
    }

    pub fn insert_child(&mut self, child: Node<ID>, index: usize) {
        let weight = if self.weights.is_empty() {
            1.0
        } else {
            self.weights.iter().sum::<f64>() / self.weights.len() as f64
        };
        let at = index.min(self.children.len());
        self.children.insert(at, child);
        self.weights.insert(at, weight);
    }

    pub fn remove_child(&mut self, index: usize) {
        if index < self.children.len() {
            self.children.remove(index);
            self.weights.remove(index);
        }
    }

    pub fn balance(&mut self) {
        self.weights = vec![1.0; self.children.len()];
        for child in &mut self.children {
            if let Node::Container(inner) = child {
                inner.balance();
            }
        }
    }

    pub fn normalize_children(&mut self) {
        let mut kept_children = Vec::with_capacity(self.children.len());
        let mut kept_weights = Vec::with_capacity(self.weights.len());
        let old_children = std::mem::take(&mut self.children);
        let old_weights = std::mem::take(&mut self.weights);
        for (child, weight) in old_children.into_iter().zip(old_weights) {
            match child {
                Node::Window(id) => {
                    kept_children.push(Node::Window(id));
                    kept_weights.push(weight);
                }
                Node::Container(mut inner) => {
                    inner.normalize_children();
                    if inner.children.len() == 1 {
                        if let Some(only) = inner.children.into_iter().next() {
                            kept_children.push(only);
                            kept_weights.push(weight);
                        }
                    } else if !inner.children.is_empty() {
                        kept_children.push(Node::Container(inner));
                        kept_weights.push(weight);
                    }
                }
            }
        }
        self.children = kept_children;
        self.weights = kept_weights;
    }

    pub fn orient_children(&mut self) {
        let parent_orientation = self.orientation;
        for child in &mut self.children {
            if let Node::Container(inner) = child {
                if inner.orientation == parent_orientation {
                    inner.orientation = parent_orientation.opposite();
                }
                inner.orient_children();
            }
        }
    }

    pub fn compact_map_windows<T, F>(&self, transform: &mut F) -> Container<T>
    where
        F: FnMut(&ID) -> Option<T>,
    {
        let mut children = Vec::with_capacity(self.children.len());
        let mut weights = Vec::with_capacity(self.weights.len());
        for (child, &w) in self.children.iter().zip(&self.weights) {
            match child {
                Node::Window(id) => {
                    if let Some(mapped) = transform(id) {
                        children.push(Node::Window(mapped));
                        weights.push(w);
                    }
                }
                Node::Container(inner) => {
                    children.push(Node::Container(inner.compact_map_windows(transform)));
                    weights.push(w);
                }
            }
        }
        Container {
            layout: self.layout,
            orientation: self.orientation,
            children,
            weights,
        }
    }
}

/// One workspace's tiling tree.
#[derive(Debug, Clone, PartialEq)]
pub struct TilingTree<ID> {
    root: Container<ID>,
}

impl<ID> Default for TilingTree<ID> {
    fn default() -> Self {
        Self::new(TilingLayoutKind::Tiles, TilingOrientation::Horizontal)
    }
}

impl<ID> TilingTree<ID> {
    pub fn new(layout: TilingLayoutKind, orientation: TilingOrientation) -> Self {
        Self {
            root: Container::new(layout, orientation),
        }
    }

    pub fn from_root(root: Container<ID>) -> Self {
        let mut tree = Self { root };
        tree.normalize();
        tree
    }

    pub fn window(id: ID) -> Self {
        Self::from_root(Container {
            layout: TilingLayoutKind::Tiles,
            orientation: TilingOrientation::Horizontal,
            children: vec![Node::Window(id)],
            weights: vec![1.0],
        })
    }

    pub fn root(&self) -> &Container<ID> {
        &self.root
    }

    pub fn is_empty(&self) -> bool {
        self.root.children.is_empty()
    }

    pub fn windows(&self) -> Vec<ID>
    where
        ID: Clone,
    {
        self.root.windows()
    }

    pub fn shape(&self) -> String
    where
        ID: Display,
    {
        self.root.shape()
    }

    pub fn contains(&self, id: &ID) -> bool
    where
        ID: Eq,
    {
        self.root.path(id).is_some()
    }

    pub fn parent(&self, id: &ID) -> Option<TreePath>
    where
        ID: Eq,
    {
        let mut full = self.root.path(id)?;
        full.pop();
        Some(full)
    }

    pub fn container(&self, path: &[usize]) -> Option<&Container<ID>> {
        let mut current = &self.root;
        for &index in path {
            match current.children.get(index) {
                Some(Node::Container(inner)) => current = inner,
                _ => return None,
            }
        }
        Some(current)
    }

    pub fn layout_around(&self, id: Option<&ID>) -> (TilingLayoutKind, TilingOrientation)
    where
        ID: Eq,
    {
        let target = id
            .and_then(|key| self.parent(key))
            .and_then(|path| self.container(&path))
            .unwrap_or(&self.root);
        (target.layout, target.orientation)
    }

    pub fn compact_map_windows<T, F>(&self, mut transform: F) -> TilingTree<T>
    where
        F: FnMut(&ID) -> Option<T>,
    {
        TilingTree::from_root(self.root.compact_map_windows(&mut transform))
    }

    fn ancestor_steps(&self, id: &ID) -> Vec<(TreePath, usize)>
    where
        ID: Eq,
    {
        let Some(full) = self.root.path(id) else {
            return Vec::new();
        };
        (0..full.len())
            .rev()
            .map(|depth| (full[..depth].to_vec(), full[depth]))
            .collect()
    }

    // -- Transitions ---------------------------------------------------------

    pub fn insert(&mut self, id: ID, focused: Option<&ID>)
    where
        ID: Eq,
    {
        if self.contains(&id) {
            return;
        }
        if let Some(focused_id) = focused
            && let Some(full) = self.root.path(focused_id)
            && let Some(&index) = full.last()
        {
            let parent_path = &full[..full.len() - 1];
            self.root.mutate(parent_path, |c| {
                c.insert_child(Node::Window(id), index + 1);
            });
        } else {
            let end = self.root.children.len();
            self.root.insert_child(Node::Window(id), end);
        }
        self.normalize();
    }

    pub fn remove(&mut self, id: &ID)
    where
        ID: Eq,
    {
        let Some(full) = self.root.path(id) else {
            return;
        };
        let Some(&index) = full.last() else {
            return;
        };
        let parent_path = &full[..full.len() - 1];
        self.root.mutate(parent_path, |c| c.remove_child(index));
        self.normalize();
    }

    pub fn swap(&mut self, a: &ID, b: &ID)
    where
        ID: Clone + Eq,
    {
        if a == b {
            return;
        }
        let (Some(path_a), Some(path_b)) = (self.root.path(a), self.root.path(b)) else {
            return;
        };
        let (Some(&index_a), Some(&index_b)) = (path_a.last(), path_b.last()) else {
            return;
        };
        let parent_a = &path_a[..path_a.len() - 1];
        let parent_b = &path_b[..path_b.len() - 1];
        self.root.mutate(parent_a, |c| {
            c.children[index_a] = Node::Window(b.clone());
        });
        self.root.mutate(parent_b, |c| {
            c.children[index_b] = Node::Window(a.clone());
        });
    }

    pub fn move_window(&mut self, id: &ID, direction: WindowFocusDirection) -> bool
    where
        ID: Clone + Eq,
    {
        let axis = TilingOrientation::from_direction(direction);
        let to_start = direction.toward_start();
        let steps = self.ancestor_steps(id);
        let Some((own_container, own_index)) = steps.first().cloned() else {
            return false;
        };

        for (level, (step_container, step_index)) in steps.iter().enumerate() {
            let Some(c) = self.container(step_container) else {
                continue;
            };
            if c.orientation != axis {
                continue;
            }
            let target_signed = *step_index as isize + if to_start { -1 } else { 1 };
            if level == 0 {
                if target_signed < 0 || (target_signed as usize) >= c.children.len() {
                    continue;
                }
                let target = target_signed as usize;
                let sibling_is_container = matches!(c.children[target], Node::Container(_));
                if sibling_is_container {
                    let mut sibling_path = step_container.clone();
                    sibling_path.push(target);
                    let window_clone = id.clone();
                    self.root.mutate(&sibling_path, |inner| {
                        let at = if to_start { inner.children.len() } else { 0 };
                        inner.insert_child(Node::Window(window_clone), at);
                    });
                    self.root
                        .mutate(&own_container, |own| own.remove_child(own_index));
                } else {
                    self.root.mutate(step_container, |c| {
                        c.children.swap(*step_index, target);
                        c.weights.swap(*step_index, target);
                    });
                }
            } else {
                self.root
                    .mutate(&own_container, |own| own.remove_child(own_index));
                let window_clone = id.clone();
                let insert_at = if to_start {
                    *step_index
                } else {
                    *step_index + 1
                };
                self.root.mutate(step_container, |c| {
                    c.insert_child(Node::Window(window_clone), insert_at);
                });
            }
            self.normalize();
            return true;
        }

        if self.root.orientation == axis || self.windows().len() <= 1 {
            return false;
        }
        self.root
            .mutate(&own_container, |own| own.remove_child(own_index));
        let root_layout = self.root.layout;
        let old_root = std::mem::replace(&mut self.root, Container::new(root_layout, axis));
        let mut wrapper = Container::new(old_root.layout, axis);
        wrapper.insert_child(Node::Container(old_root), 0);
        wrapper.insert_child(Node::Window(id.clone()), if to_start { 0 } else { 1 });
        self.root = wrapper;
        self.normalize();
        true
    }

    pub fn join(&mut self, id: &ID, direction: WindowFocusDirection) -> bool
    where
        ID: Clone + Eq,
    {
        let Some(full) = self.root.path(id) else {
            return false;
        };
        let Some(&index) = full.last() else {
            return false;
        };
        let parent_path = &full[..full.len() - 1];
        let joined = self
            .root
            .mutate(parent_path, |c| {
                if c.orientation != TilingOrientation::from_direction(direction) {
                    return false;
                }
                let target_signed = index as isize + if direction.toward_start() { -1 } else { 1 };
                if target_signed < 0 || (target_signed as usize) >= c.children.len() {
                    return false;
                }
                let target = target_signed as usize;
                let sibling = c.children[target].clone();
                let split_children = if direction.toward_start() {
                    vec![sibling, Node::Window(id.clone())]
                } else {
                    vec![Node::Window(id.clone()), sibling]
                };
                let split = Container {
                    layout: c.layout,
                    orientation: c.orientation.opposite(),
                    children: split_children,
                    weights: vec![1.0, 1.0],
                };
                c.children[target] = Node::Container(split);
                c.remove_child(index);
                true
            })
            .unwrap_or(false);
        if joined {
            self.normalize();
        }
        joined
    }

    pub fn resize_edge_target(&self, id: &ID, direction: WindowFocusDirection) -> Option<TreePath>
    where
        ID: Eq,
    {
        let axis = TilingOrientation::from_direction(direction);
        self.ancestor_steps(id)
            .into_iter()
            .find(|(container_path, index)| {
                let Some(c) = self.container(container_path) else {
                    return false;
                };
                if c.orientation != axis {
                    return false;
                }
                let neighbor = *index as isize + if direction.toward_start() { -1 } else { 1 };
                neighbor >= 0 && (neighbor as usize) < c.children.len()
            })
            .map(|(container_path, _)| container_path)
    }

    pub fn resize_edge(&mut self, id: &ID, direction: WindowFocusDirection, fraction: f64) -> bool
    where
        ID: Eq,
    {
        let Some(target_path) = self.resize_edge_target(id, direction) else {
            return false;
        };
        let Some((_, index)) = self
            .ancestor_steps(id)
            .into_iter()
            .find(|(path, _)| *path == target_path)
        else {
            return false;
        };
        let neighbor = (index as isize + if direction.toward_start() { -1 } else { 1 }) as usize;
        self.root
            .mutate(&target_path, |c| {
                let total: f64 = c.weights.iter().sum();
                let floor = total * 0.05;
                let delta = (fraction * total)
                    .max(floor - c.weights[index])
                    .min(c.weights[neighbor] - floor);
                if delta.abs() <= 1e-9 {
                    return false;
                }
                c.weights[index] += delta;
                c.weights[neighbor] -= delta;
                true
            })
            .unwrap_or(false)
    }

    pub fn resize_target(&self, id: &ID, orientation: TilingOrientation) -> Option<TreePath>
    where
        ID: Eq,
    {
        self.ancestor_steps(id)
            .into_iter()
            .find(|(container_path, _)| {
                self.container(container_path)
                    .is_some_and(|c| c.orientation == orientation && c.children.len() > 1)
            })
            .map(|(container_path, _)| container_path)
    }

    pub fn resize(&mut self, id: &ID, orientation: TilingOrientation, fraction: f64) -> bool
    where
        ID: Eq,
    {
        let Some(target_path) = self.resize_target(id, orientation) else {
            return false;
        };
        let Some((_, index)) = self
            .ancestor_steps(id)
            .into_iter()
            .find(|(path, _)| *path == target_path)
        else {
            return false;
        };
        self.root
            .mutate(&target_path, |c| {
                let total: f64 = c.weights.iter().sum();
                let floor = total * 0.05;
                let current = c.weights[index];
                let others = total - current;
                let wanted = (current + fraction * total)
                    .max(floor)
                    .min(total - floor * (c.children.len() - 1) as f64);
                let delta = wanted - current;
                if delta.abs() <= 1e-9 || others <= 0.0 {
                    return false;
                }
                for (i, w) in c.weights.iter_mut().enumerate() {
                    if i != index {
                        *w = (*w - delta * (*w / others)).max(floor);
                    }
                }
                c.weights[index] = wanted;
                true
            })
            .unwrap_or(false)
    }

    pub fn balance(&mut self) {
        self.root.balance();
    }

    pub fn flatten(&mut self)
    where
        ID: Clone,
    {
        let all = self.windows();
        let count = all.len();
        self.root = Container {
            layout: self.root.layout,
            orientation: self.root.orientation,
            children: all.into_iter().map(Node::Window).collect(),
            weights: vec![1.0; count],
        };
    }

    pub fn set_layout(&mut self, layout: TilingLayoutKind, around: Option<&ID>)
    where
        ID: Eq,
    {
        let target = around.and_then(|id| self.parent(id)).unwrap_or_default();
        self.root.mutate(&target, |c| c.layout = layout);
    }

    pub fn set_orientation(&mut self, orientation: TilingOrientation, around: Option<&ID>)
    where
        ID: Eq,
    {
        let mut target = around.and_then(|id| self.parent(id)).unwrap_or_default();
        self.root.mutate(&target, |c| c.orientation = orientation);
        let mut child_orientation = orientation;
        while !target.is_empty() {
            target.pop();
            if self.container(&target).map(|c| c.orientation) != Some(child_orientation) {
                break;
            }
            let flipped = child_orientation.opposite();
            self.root.mutate(&target, |c| c.orientation = flipped);
            child_orientation = flipped;
        }
        self.normalize();
    }

    fn normalize(&mut self) {
        self.root.normalize_children();
        while self.root.children.len() == 1
            && matches!(self.root.children.first(), Some(Node::Container(_)))
        {
            if let Some(Node::Container(only)) = self.root.children.pop() {
                self.root = only;
            }
        }
        self.root.orient_children();
    }
}

// -- Serde (matches Swift TilingTree Codable schema) -------------------------

impl<ID: Serialize> Serialize for Container<ID> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(4))?;
        map.serialize_entry("children", &self.children)?;
        map.serialize_entry("layout", &self.layout)?;
        map.serialize_entry("orientation", &self.orientation)?;
        map.serialize_entry("weights", &self.weights)?;
        map.end()
    }
}

impl<'de, ID: Deserialize<'de>> Deserialize<'de> for Container<ID> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct RawContainer<ID> {
            layout: TilingLayoutKind,
            orientation: TilingOrientation,
            children: Vec<Node<ID>>,
            weights: Vec<f64>,
        }
        let raw = RawContainer::<ID>::deserialize(deserializer)?;
        validate_container(raw.layout, raw.orientation, raw.children, raw.weights)
            .map_err(de::Error::custom)
    }
}

fn validate_container<ID>(
    layout: TilingLayoutKind,
    orientation: TilingOrientation,
    children: Vec<Node<ID>>,
    weights: Vec<f64>,
) -> Result<Container<ID>, &'static str> {
    if weights.len() != children.len() || !weights.iter().all(|w| w.is_finite() && *w > 0.0) {
        return Err("one positive weight per child");
    }
    Ok(Container {
        layout,
        orientation,
        children,
        weights,
    })
}

impl<ID: Serialize> Serialize for Node<ID> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Node::Window(id) => {
                let mut map = serializer.serialize_map(Some(1))?;
                map.serialize_entry("window", id)?;
                map.end()
            }
            Node::Container(inner) => inner.serialize(serializer),
        }
    }
}

impl<'de, ID: Deserialize<'de>> Deserialize<'de> for Node<ID> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct NodeVisitor<ID>(std::marker::PhantomData<ID>);

        impl<'de, ID: Deserialize<'de>> Visitor<'de> for NodeVisitor<ID> {
            type Value = Node<ID>;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("a tiling window leaf or container object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut window: Option<ID> = None;
                let mut layout: Option<TilingLayoutKind> = None;
                let mut orientation: Option<TilingOrientation> = None;
                let mut children: Option<Vec<Node<ID>>> = None;
                let mut weights: Option<Vec<f64>> = None;

                while let Some(key) = map.next_key::<String>()? {
                    match key.as_str() {
                        "window" => {
                            if window.is_some() {
                                return Err(de::Error::duplicate_field("window"));
                            }
                            window = Some(map.next_value()?);
                        }
                        "layout" => {
                            if layout.is_some() {
                                return Err(de::Error::duplicate_field("layout"));
                            }
                            layout = Some(map.next_value()?);
                        }
                        "orientation" => {
                            if orientation.is_some() {
                                return Err(de::Error::duplicate_field("orientation"));
                            }
                            orientation = Some(map.next_value()?);
                        }
                        "children" => {
                            if children.is_some() {
                                return Err(de::Error::duplicate_field("children"));
                            }
                            children = Some(map.next_value()?);
                        }
                        "weights" => {
                            if weights.is_some() {
                                return Err(de::Error::duplicate_field("weights"));
                            }
                            weights = Some(map.next_value()?);
                        }
                        _ => {
                            let _: de::IgnoredAny = map.next_value()?;
                        }
                    }
                }

                if let Some(id) = window {
                    return Ok(Node::Window(id));
                }
                let layout = layout.ok_or_else(|| de::Error::missing_field("layout"))?;
                let orientation =
                    orientation.ok_or_else(|| de::Error::missing_field("orientation"))?;
                let children = children.ok_or_else(|| de::Error::missing_field("children"))?;
                let weights = weights.ok_or_else(|| de::Error::missing_field("weights"))?;
                let container = validate_container(layout, orientation, children, weights)
                    .map_err(de::Error::custom)?;
                Ok(Node::Container(container))
            }
        }

        deserializer.deserialize_map(NodeVisitor(std::marker::PhantomData))
    }
}

impl<ID: Serialize> Serialize for TilingTree<ID> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        self.root.serialize(serializer)
    }
}

impl<'de, ID: Deserialize<'de> + Clone + Eq + Hash> Deserialize<'de> for TilingTree<ID> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        match Node::<ID>::deserialize(deserializer)? {
            Node::Window(id) => Ok(TilingTree::window(id)),
            Node::Container(container) => Ok(TilingTree::from_root(container)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
    fn windows_insert_after_the_focused_one_in_its_container() {
        let mut t = htree(&["a", "b", "c"]);
        assert_eq!(t.shape(), "h_tiles[a, b, c]");
        t.insert("d".to_owned(), Some(&"a".to_owned()));
        assert_eq!(t.shape(), "h_tiles[a, d, b, c]");
        t.insert("d".to_owned(), Some(&"c".to_owned()));
        assert_eq!(t.shape(), "h_tiles[a, d, b, c]");
        assert_eq!(t.windows(), vec!["a", "d", "b", "c"]);
    }

    #[test]
    fn removing_a_window_normalizes_its_container() {
        let mut t = htree(&["a", "b", "c"]);
        assert!(t.join(&"c".to_owned(), WindowFocusDirection::Left));
        assert_eq!(t.shape(), "h_tiles[a, v_tiles[b, c]]");
        t.remove(&"c".to_owned());
        assert_eq!(t.shape(), "h_tiles[a, b]");
        t.remove(&"a".to_owned());
        t.remove(&"b".to_owned());
        assert!(t.is_empty());
        assert_eq!(t.shape(), "h_tiles[]");
    }

    #[test]
    fn move_passes_siblings_and_stops_at_the_workspace_edge() {
        let mut t = htree(&["a", "b", "c"]);
        assert!(t.move_window(&"a".to_owned(), WindowFocusDirection::Right));
        assert_eq!(t.shape(), "h_tiles[b, a, c]");
        assert!(t.move_window(&"a".to_owned(), WindowFocusDirection::Right));
        assert_eq!(t.shape(), "h_tiles[b, c, a]");
        assert!(!t.move_window(&"a".to_owned(), WindowFocusDirection::Right));
    }

    #[test]
    fn move_enters_a_sibling_container_at_its_near_end() {
        let mut t = htree(&["a", "b", "c"]);
        t.join(&"c".to_owned(), WindowFocusDirection::Left);
        assert_eq!(t.shape(), "h_tiles[a, v_tiles[b, c]]");
        assert!(t.move_window(&"a".to_owned(), WindowFocusDirection::Right));
        assert_eq!(t.shape(), "v_tiles[a, b, c]");
    }

    #[test]
    fn move_out_of_a_nested_container_lands_beside_it() {
        let mut t = htree(&["a", "b", "c"]);
        t.join(&"c".to_owned(), WindowFocusDirection::Left);
        assert_eq!(t.shape(), "h_tiles[a, v_tiles[b, c]]");
        assert!(t.move_window(&"c".to_owned(), WindowFocusDirection::Right));
        assert_eq!(t.shape(), "h_tiles[a, b, c]");
        t.join(&"b".to_owned(), WindowFocusDirection::Left);
        assert_eq!(t.shape(), "h_tiles[v_tiles[a, b], c]");
        assert!(t.move_window(&"a".to_owned(), WindowFocusDirection::Right));
        assert_eq!(t.shape(), "h_tiles[b, a, c]");
    }

    #[test]
    fn move_across_the_roots_axis_wraps_the_root() {
        let mut t = htree(&["a", "b"]);
        assert!(t.move_window(&"b".to_owned(), WindowFocusDirection::Down));
        assert_eq!(t.shape(), "v_tiles[a, b]");
        assert!(!t.move_window(&"b".to_owned(), WindowFocusDirection::Down));
    }

    #[test]
    fn swap_exchanges_two_windows() {
        let mut t = htree(&["a", "b", "c"]);
        t.join(&"c".to_owned(), WindowFocusDirection::Left);
        t.swap(&"a".to_owned(), &"c".to_owned());
        assert_eq!(t.shape(), "h_tiles[c, v_tiles[b, a]]");
    }

    #[test]
    fn join_needs_a_sibling_along_the_parents_axis() {
        let mut t = htree(&["a", "b"]);
        assert!(!t.join(&"a".to_owned(), WindowFocusDirection::Left));
        assert!(!t.join(&"a".to_owned(), WindowFocusDirection::Down));
        assert!(t.join(&"a".to_owned(), WindowFocusDirection::Right));
        assert_eq!(t.shape(), "v_tiles[a, b]");
    }

    #[test]
    fn nested_containers_take_the_opposite_orientation() {
        let mut t = htree(&["a", "b", "c"]);
        t.join(&"c".to_owned(), WindowFocusDirection::Left);
        t.set_orientation(TilingOrientation::Horizontal, Some(&"c".to_owned()));
        assert_eq!(t.shape(), "v_tiles[a, h_tiles[b, c]]");
        t.set_layout(TilingLayoutKind::Accordion, Some(&"c".to_owned()));
        assert_eq!(t.shape(), "v_tiles[a, h_accordion[b, c]]");
        assert_eq!(
            t.layout_around(Some(&"c".to_owned())).0,
            TilingLayoutKind::Accordion
        );
        assert_eq!(
            t.layout_around(Some(&"a".to_owned())).1,
            TilingOrientation::Vertical
        );
    }

    #[test]
    fn resize_trades_length_with_siblings_and_balance_evens_it() {
        let mut t = htree(&["a", "b", "c"]);
        assert!(t.resize(&"a".to_owned(), TilingOrientation::Horizontal, 0.2));
        let weights = &t.root().weights;
        assert!((weights.iter().sum::<f64>() - 3.0).abs() < 1e-9);
        assert!((weights[0] - 1.6).abs() < 1e-9);
        assert!((weights[1] - 0.7).abs() < 1e-9);
        assert!(!t.resize(&"a".to_owned(), TilingOrientation::Vertical, 0.2));
        assert!(t.resize(&"a".to_owned(), TilingOrientation::Horizontal, 5.0));
        assert!(t.root().weights[1] > 0.0);
        t.balance();
        assert_eq!(t.root().weights, vec![1.0, 1.0, 1.0]);
    }

    #[test]
    fn dragged_edge_trades_length_with_the_neighbor_across_it() {
        let mut row = htree(&["a", "b", "c"]);
        assert_eq!(
            row.resize_edge_target(&"a".to_owned(), WindowFocusDirection::Right),
            Some(vec![])
        );
        assert_eq!(
            row.resize_edge_target(&"a".to_owned(), WindowFocusDirection::Left),
            None
        );
        assert_eq!(
            row.resize_edge_target(&"a".to_owned(), WindowFocusDirection::Down),
            None
        );
        assert!(row.resize_edge(&"a".to_owned(), WindowFocusDirection::Right, 0.1));
        assert!((row.root().weights[0] - 1.3).abs() < 1e-9);
        assert!((row.root().weights[1] - 0.7).abs() < 1e-9);
        assert!((row.root().weights[2] - 1.0).abs() < 1e-9);
        assert!(!row.resize_edge(&"a".to_owned(), WindowFocusDirection::Left, 0.1));
        assert!(!row.resize_edge(&"a".to_owned(), WindowFocusDirection::Up, 0.1));
        assert!(row.resize_edge(&"a".to_owned(), WindowFocusDirection::Right, 5.0));
        assert!((row.root().weights[1] - 0.15).abs() < 1e-9);
        assert!((row.root().weights.iter().sum::<f64>() - 3.0).abs() < 1e-9);

        let mut nested = htree(&["a", "b", "c"]);
        nested.join(&"c".to_owned(), WindowFocusDirection::Left);
        assert_eq!(nested.shape(), "h_tiles[a, v_tiles[b, c]]");
        assert!(nested.resize_edge(&"c".to_owned(), WindowFocusDirection::Left, 0.25));
        assert_eq!(nested.root().weights, vec![0.5, 1.5]);
        assert!(nested.resize_edge(&"c".to_owned(), WindowFocusDirection::Up, 0.1));
        let split = nested.parent(&"c".to_owned()).unwrap();
        let split_c = nested.container(&split).unwrap();
        assert!((split_c.weights[0] - 0.8).abs() < 1e-9);
        assert!((split_c.weights[1] - 1.2).abs() < 1e-9);
        assert!(!nested.resize_edge(&"c".to_owned(), WindowFocusDirection::Right, 0.1));
    }

    #[test]
    fn flatten_keeps_the_order_in_one_container() {
        let mut t = htree(&["a", "b", "c", "d"]);
        t.join(&"b".to_owned(), WindowFocusDirection::Right);
        t.join(&"d".to_owned(), WindowFocusDirection::Left);
        assert_eq!(t.shape(), "h_tiles[a, v_tiles[h_tiles[b, c], d]]");
        t.flatten();
        assert_eq!(t.shape(), "h_tiles[a, b, c, d]");
    }

    #[test]
    fn tree_round_trips_through_stored_json_and_bare_leaf() {
        let mut original = htree(&["a", "b", "c", "d"]);
        original.join(&"b".to_owned(), WindowFocusDirection::Right);
        original.join(&"d".to_owned(), WindowFocusDirection::Left);
        original.set_layout(TilingLayoutKind::Accordion, Some(&"b".to_owned()));
        assert!(original.resize(&"a".to_owned(), TilingOrientation::Horizontal, 0.2));
        assert_eq!(
            original.shape(),
            "h_tiles[a, v_tiles[h_accordion[b, c], d]]"
        );
        let data = serde_json::to_vec(&original).unwrap();
        let restored: TilingTree<String> = serde_json::from_slice(&data).unwrap();
        assert_eq!(restored.shape(), original.shape());
        assert_eq!(restored, original);
        assert!((restored.root().weights[0] - 1.4).abs() < 1e-9);

        let bare_leaf: TilingTree<String> = serde_json::from_str(r#"{"window":"solo"}"#).unwrap();
        assert_eq!(bare_leaf.shape(), "h_tiles[solo]");
    }

    #[test]
    fn dropping_windows_from_stored_tree_keeps_rest_in_place() {
        let mut original = htree(&["a", "b", "c"]);
        original.join(&"c".to_owned(), WindowFocusDirection::Left);
        let kept =
            original.compact_map_windows(|id| if id == "b" { None } else { Some(id.clone()) });
        assert_eq!(kept.shape(), "h_tiles[a, c]");
        let renamed = original.compact_map_windows(|id| match id.as_str() {
            "a" => Some(0usize),
            "b" => Some(1),
            "c" => Some(2),
            _ => None,
        });
        assert_eq!(renamed.shape(), "h_tiles[0, v_tiles[1, 2]]");
        assert!(
            TilingTree::window("a".to_owned())
                .compact_map_windows(|_| None::<String>)
                .is_empty()
        );
    }
}
