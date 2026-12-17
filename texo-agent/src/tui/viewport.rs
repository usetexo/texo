use unicode_width::UnicodeWidthChar;

pub fn clean(s: &str) -> String {
    s.chars()
        .filter(|c| *c == '\n' || !c.is_control())
        .collect()
}

// Each visual line keeps its source byte offset. A resize can locate the same
// character even when its former screen line no longer exists.
pub(super) fn wrap(text: &str, width: usize) -> Vec<(usize, &str)> {
    let mut lines = Vec::new();
    let (mut start, mut cells) = (0, 0);
    for (i, c) in text.char_indices() {
        if c == '\n' {
            lines.push((start, &text[start..i]));
            start = i + 1;
            cells = 0;
        } else {
            let w = c.width().unwrap_or(0);
            if cells > 0 && cells + w > width {
                lines.push((start, &text[start..i]));
                start = i;
                cells = 0;
            }
            cells += w;
        }
    }
    lines.push((start, &text[start..]));
    lines
}

#[derive(Default)]
pub struct Viewport {
    rows: Vec<String>,
    anchor: Option<(usize, usize)>,
    unread_rows: std::collections::HashSet<usize>,
}

impl Viewport {
    pub fn push(&mut self, text: &str) -> usize {
        let i = self.rows.len();
        self.rows.push(clean(text));
        self.changed(i);
        i
    }
    pub fn replace(&mut self, i: usize, text: &str) {
        self.rows[i] = clean(text);
        self.changed(i);
    }
    pub fn unread(&self) -> usize {
        self.unread_rows.len()
    }
    fn changed(&mut self, i: usize) {
        if self.anchor.is_some() {
            self.unread_rows.insert(i);
        }
    }
    pub fn bottom(&mut self) {
        self.anchor = None;
        self.unread_rows.clear();
    }
    pub fn browsing(&self) -> bool {
        self.anchor.is_some()
    }
    fn start(&self, width: usize, height: usize) -> (usize, usize) {
        if let Some((row, byte)) = self.anchor {
            let lines = wrap(&self.rows[row], width);
            return (
                row,
                lines.partition_point(|(i, _)| *i <= byte).saturating_sub(1),
            );
        }
        let mut remaining = height;
        for (row, text) in self.rows.iter().enumerate().rev() {
            let count = wrap(text, width).len();
            if count >= remaining {
                return (row, count - remaining);
            }
            remaining -= count;
        }
        (0, 0)
    }
    pub fn page(&mut self, up: bool, width: usize, height: usize) {
        if self.rows.is_empty() {
            return;
        }
        let (mut row, mut line) = self.start(width, height);
        let mut lines = wrap(&self.rows[row], width);
        for _ in 0..height.saturating_sub(1).max(1) {
            if up && line > 0 {
                line -= 1;
            } else if up && row > 0 {
                row -= 1;
                lines = wrap(&self.rows[row], width);
                line = lines.len() - 1;
            } else if !up && line + 1 < lines.len() {
                line += 1;
            } else if !up && row + 1 < self.rows.len() {
                row += 1;
                line = 0;
                lines = wrap(&self.rows[row], width);
            } else {
                break;
            }
        }
        self.anchor = Some((row, lines[line].0));
    }
    pub fn reveal(&mut self, id: &str, width: usize, height: usize) {
        // The overlay is a single logical row. Search before wrapping so long
        // task identifiers on narrow terminals can still be selected.
        if let Some(byte) = self
            .rows
            .first()
            .and_then(|s| s.find(&format!("› Background {id}")))
        {
            let lines = wrap(&self.rows[0], width);
            let i = lines.partition_point(|(b, _)| *b <= byte).saturating_sub(1);
            let (_, first) = self.start(width, height);
            if i < first || i >= first + height {
                self.anchor = Some((0, lines[i].0));
            }
        }
    }
    pub fn top(&mut self) {
        if !self.rows.is_empty() {
            self.anchor = Some((0, 0));
        }
    }
    pub fn screen(&self, width: usize, height: usize) -> Vec<String> {
        let (first, line) = self.start(width, height.max(1));
        let mut visible = Vec::new();
        for (i, row) in self.rows.iter().enumerate().skip(first) {
            for (_, s) in wrap(row, width)
                .into_iter()
                .skip(if i == first { line } else { 0 })
            {
                visible.push(s.to_owned());
                if visible.len() == height {
                    return visible;
                }
            }
        }
        visible
    }
}
