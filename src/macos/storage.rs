use super::*;
use layout::{MUTED, RED, TEXT, green, tr};
use quant::mac::tools::{self, Bundle};
use std::{
    collections::HashSet,
    os::{macos::fs::MetadataExt as _, unix::fs::MetadataExt as _},
    sync::atomic::AtomicUsize,
};

fn human(n: u64) -> String {
    let mut x = n as f64;
    let mut u = 0;
    while x >= 1024. && u < 5 {
        x /= 1024.;
        u += 1;
    }
    if u == 0 {
        format!("{n} B")
    } else {
        format!("{x:.1} {}", ["B", "KB", "MB", "GB", "TB", "PB"][u])
    }
}
// Flat name storage and one child list per directory, not per file.
#[derive(Default)]
struct Entry {
    name_at: usize,
    parent: usize,
    group: usize,
    size: u64,
}
impl Entry {
    fn dir(&self) -> bool {
        self.group != 0
    }
}
#[derive(Default)]
struct Tree {
    root: PathBuf,
    nodes: Vec<Entry>,
    names: String,
    groups: Vec<Vec<usize>>,
    inaccessible: usize,
    links: usize,
    examples: Vec<PathBuf>,
    largest: Vec<usize>,
    removed: usize,
}
impl Tree {
    fn new(root: PathBuf) -> Self {
        Self {
            root,
            nodes: vec![Entry {
                group: 1,
                ..Default::default()
            }],
            groups: vec![vec![], vec![]],
            ..Default::default()
        }
    }
    fn add(&mut self, parent: usize, name: &str, dir: bool, size: u64) -> usize {
        let id = self.nodes.len();
        let group = if dir {
            self.groups.push(vec![]);
            self.groups.len() - 1
        } else {
            0
        };
        self.nodes.push(Entry {
            name_at: self.names.len(),
            parent,
            group,
            size,
        });
        self.names.push_str(name);
        self.groups[self.nodes[parent].group].push(id);
        id
    }
    fn name(&self, id: usize) -> &str {
        &self.names[self.nodes[id].name_at
            ..self
                .nodes
                .get(id + 1)
                .map_or(self.names.len(), |e| e.name_at)]
    }
    fn children(&self, id: usize) -> &[usize] {
        &self.groups[self.nodes[id].group]
    }
    fn path(&self, mut id: usize) -> PathBuf {
        let mut parts = Vec::new();
        while id != 0 {
            parts.push(self.name(id));
            id = self.nodes[id].parent;
        }
        let mut path = self.root.clone();
        for p in parts.into_iter().rev() {
            path.push(p);
        }
        path
    }
    fn denied(&mut self, path: &Path) {
        self.inaccessible += 1;
        if self.examples.len() < 50 {
            self.examples.push(path.to_owned());
        }
    }
    fn prune(&mut self, id: usize) {
        let size = self.nodes[id].size;
        let mut parent = self.nodes[id].parent;
        self.groups[self.nodes[parent].group].retain(|i| *i != id);
        loop {
            self.nodes[parent].size = self.nodes[parent].size.saturating_sub(size);
            if parent == 0 {
                break;
            }
            parent = self.nodes[parent].parent;
        }
        let mut stack = vec![id];
        while let Some(i) = stack.pop() {
            self.removed += 1;
            stack.extend_from_slice(self.children(i));
            self.nodes[i].size = 0;
        }
        self.largest.retain(|i| self.nodes[*i].size != 0);
    }
    fn scan(root: PathBuf, stop: &AtomicBool, progress: &AtomicUsize) -> Result<Self> {
        Self::scan_with_status(root, stop, progress, &Mutex::default())
    }
    fn scan_with_status(
        root: PathBuf,
        stop: &AtomicBool,
        progress: &AtomicUsize,
        status: &Mutex<Progress>,
    ) -> Result<Self> {
        let top = fs::symlink_metadata(&root).map_err(err)?;
        if !top.is_dir() {
            return Err("root".into());
        }
        // The startup disk is a sealed system volume plus a data volume joined by firmlinks.
        let mut volumes = vec![top.dev()];
        if fs::metadata("/").is_ok_and(|m| m.dev() == top.dev()) {
            volumes.extend(fs::metadata("/System/Volumes/Data").map(|m| m.dev()));
        }
        let mut hard = HashSet::new();
        let mut tree = Self::new(root);
        let mut stack = vec![0];
        let mut bytes = 0u64;
        while let Some(parent) = stack.pop() {
            if stop.load(SeqCst) {
                return Err("cancel".into());
            }
            let path = tree.path(parent);
            let entries = match fs::read_dir(&path) {
                Ok(v) => v,
                Err(_) if parent == 0 => return Err("access".into()),
                Err(_) => {
                    tree.denied(&path);
                    continue;
                }
            };
            for item in entries {
                if stop.load(SeqCst) {
                    return Err("cancel".into());
                }
                let Ok(e) = item else {
                    tree.denied(&path);
                    continue;
                };
                let Ok(meta) = e.metadata() else {
                    tree.denied(&e.path());
                    continue;
                };
                // Never follow symlinks, leave the volume, count the data volume twice
                // or make iCloud download a folder (SF_DATALESS).
                if meta.file_type().is_symlink()
                    || meta.is_dir()
                        && (!volumes.contains(&meta.dev())
                            || meta.st_flags() & 0x4000_0000 != 0
                            || e.path() == Path::new("/System/Volumes"))
                {
                    tree.links += 1;
                    continue;
                }
                let Ok(name) = e.file_name().into_string() else {
                    tree.denied(&e.path());
                    continue;
                };
                let id = tree.add(
                    parent,
                    &name,
                    meta.is_dir(),
                    // Allocated size, and a hard linked file only once.
                    if meta.is_file()
                        && (meta.nlink() == 1 || hard.insert((meta.dev(), meta.ino())))
                    {
                        meta.blocks() * 512
                    } else {
                        0
                    },
                );
                if meta.is_dir() {
                    stack.push(id);
                }
                bytes = bytes.saturating_add(tree.nodes[id].size);
                if id % 512 == 0 {
                    *status.lock().unwrap() = Progress {
                        bytes,
                        path: path.clone(),
                        skipped: tree.inaccessible + tree.links,
                        sorting: false,
                    };
                    progress.store(id, SeqCst);
                }
            }
        }
        progress.store(tree.nodes.len() - 1, SeqCst);
        *status.lock().unwrap() = Progress {
            bytes,
            path: tree.root.clone(),
            skipped: tree.inaccessible + tree.links,
            sorting: true,
        };
        tree.finish(stop)?;
        Ok(tree)
    }
    fn finish(&mut self, stop: &AtomicBool) -> Result<()> {
        use std::{cmp::Reverse, collections::BinaryHeap};
        let nodes = &mut self.nodes;
        let mut top = BinaryHeap::new();
        for i in (0..nodes.len()).rev() {
            if stop.load(SeqCst) {
                return Err("cancel".into());
            }
            if nodes[i].dir() {
                self.groups[nodes[i].group].sort_unstable_by_key(|&j| Reverse(nodes[j].size));
            } else if top.len() < 500
                || top
                    .peek()
                    .is_some_and(|&Reverse((size, _))| size < nodes[i].size)
            {
                top.push(Reverse((nodes[i].size, i)));
                if top.len() > 500 {
                    top.pop();
                }
            }
            if i != 0 {
                let parent = nodes[i].parent;
                nodes[parent].size = nodes[parent].size.saturating_add(nodes[i].size);
            }
        }
        self.largest = top
            .into_sorted_vec()
            .into_iter()
            .map(|Reverse((_, id))| id)
            .collect();
        Ok(())
    }
}
#[derive(Default)]
struct Progress {
    bytes: u64,
    path: PathBuf,
    skipped: usize,
    sorting: bool,
}
struct Scan {
    since: Instant,
    status: Arc<Mutex<Progress>>,
    stop: Arc<AtomicBool>,
    count: Arc<AtomicUsize>,
    rx: mpsc::Receiver<Result<Tree>>,
}
impl Drop for Scan {
    fn drop(&mut self) {
        self.stop.store(true, SeqCst)
    }
}

#[derive(Clone, Default)]
struct Program {
    id: String,
    name: String,
    publisher: String,
    version: String,
    folder: Option<PathBuf>,
    estimate: u64,
    bundle: Bundle,
}
// shortcut: reading ~70 bundles takes ~0.6 s on the UI thread, move to a thread if it is felt.
fn installed() -> Vec<Program> {
    tools::apps()
        .into_iter()
        .filter(tools::removable_app)
        .map(|b| Program {
            id: b.path.to_string_lossy().into_owned(),
            name: b.name.clone(),
            publisher: b.developer.clone(),
            version: b.version.clone(),
            folder: Some(b.path.clone()),
            estimate: 0,
            bundle: b,
        })
        .collect()
}
// Checked again right before the move: same app, still allowed, not running.
fn uninstall(app: &Program) -> std::result::Result<(), &'static str> {
    let path = &app.bundle.path;
    let same =
        tools::bundle(path).is_some_and(|b| b.id == app.bundle.id && tools::removable_app(&b));
    if !same {
        return Err("changed");
    }
    let real = tools::real(path);
    if quant::mac::processes()
        .iter()
        .any(|(_, exe)| tools::real(exe).starts_with(&real))
    {
        return Err("running");
    }
    system::trash(path).map_err(|_| "trash")
}
fn leftovers(app: &Program) -> (bool, Vec<PathBuf>) {
    let all = tools::apps();
    let present = fs::symlink_metadata(&app.bundle.path).is_ok()
        || !app.bundle.id.is_empty()
            && all
                .iter()
                .any(|a| a.id.eq_ignore_ascii_case(&app.bundle.id));
    let found = tools::leftovers(&app.bundle, &all, &tools::home().join("Library"));
    (present, found)
}
/// The identity of a file or folder the map may move to the Trash.
fn recycle_stamp(path: &Path) -> Option<u64> {
    // A symlink anywhere in the path would point the move somewhere else.
    if tools::protected(path) || tools::real(path) != path {
        return None;
    }
    let meta = fs::symlink_metadata(path).ok()?;
    // UF_IMMUTABLE, SF_IMMUTABLE, SF_RESTRICTED.
    if meta.file_type().is_symlink() || meta.st_flags() & 0x000a_0002 != 0 {
        return None;
    }
    let lower = |p: &Path| PathBuf::from(p.to_string_lossy().to_lowercase());
    let whole = lower(path);
    let keep = [std::env::current_exe().ok()?, dir(), tools::home()];
    if keep
        .iter()
        .any(|k| lower(&tools::real(k)).starts_with(&whole))
    {
        return None;
    }
    Some(meta.ino())
}
fn matching(apps: &[Program], path: &Path) -> Option<usize> {
    let mut best = None;
    let mut depth = 0;
    let lower = path.to_string_lossy().to_lowercase();
    for (i, p) in apps.iter().enumerate() {
        let Some(dir) = &p.folder else { continue };
        if dir.components().count() < 3 {
            continue;
        }
        let base = dir.to_string_lossy().trim_end_matches('/').to_lowercase();
        if Path::new(&lower).starts_with(&base) {
            if base.len() > depth {
                depth = base.len();
                best = Some(i)
            } else if base.len() == depth {
                best = None;
            }
        }
    }
    best
}
fn button(ui: &mut Ui, label: &str, active: bool) -> bool {
    let r = ui.allocate_space(vec2(ui.available_width(), 31.)).1;
    controls::button(ui, r, label, active, active).clicked()
}
fn line(ui: &mut Ui, name: &str, size: &str) -> bool {
    let r = ui.allocate_space(vec2(ui.available_width(), 31.)).1;
    let res = ui
        .interact(r, ui.next_auto_id().with("entry"), Sense::click())
        .on_hover_cursor(CursorIcon::PointingHand);
    let over = controls::hover(ui.ctx(), res.id, res.hovered());
    ui.painter().rect_filled(r, 6, layout::field_bg().gamma_multiply(over));
    let g = controls::single_line(ui, name, controls::font(13., true), TEXT, r.width() - 95.);
    ui.painter()
        .galley(r.left_center() + vec2(5., -g.size().y / 2.), g, TEXT);
    ui.painter().text(
        r.right_center() - vec2(5., 0.),
        Align2::RIGHT_CENTER,
        size,
        controls::font(12., false),
        MUTED,
    );
    res.on_hover_text(name).clicked()
}

fn tiles(
    ids: &[usize],
    sums: &[f64],
    rect: Rect,
    visible: Rect,
    draw: &mut impl FnMut(usize, Rect),
) {
    if ids.is_empty() || !rect.intersects(visible) || rect.width() < 1. || rect.height() < 1. {
        return;
    }
    if ids.len() == 1 {
        draw(ids[0], rect);
        return;
    }
    let total = sums[ids.len()] - sums[0];
    if total <= 0. {
        return;
    }
    let cut = sums
        .partition_point(|s| *s - sums[0] < total * 0.5)
        .clamp(1, ids.len() - 1);
    let mut a = rect;
    let mut b = rect;
    let axis = usize::from(rect.height() > rect.width());
    let pos = rect.min[axis] + rect.size()[axis] * ((sums[cut] - sums[0]) / total) as f32;
    a.max[axis] = pos;
    b.min[axis] = pos;
    tiles(&ids[..cut], &sums[..=cut], a, visible, draw);
    tiles(&ids[cut..], &sums[cut..], b, visible, draw);
}
const COLORS: [[u8; 3]; 10] = [
    [29, 112, 89],
    [41, 85, 138],
    [108, 76, 151],
    [155, 83, 56],
    [37, 108, 132],
    [145, 63, 100],
    [74, 94, 153],
    [92, 110, 57],
    [74, 67, 119],
    [35, 103, 114],
];
#[derive(Default)]
struct Map {
    zoom: f32,
    offset: Vec2,
    ids: Vec<usize>,
    sums: Vec<f64>,
    sub: HashMap<usize, Vec<f64>>,
    details: bool,
}
impl Map {
    fn load(&mut self, tree: &Tree, id: usize) {
        self.sub.clear();
        self.details = false;
        self.zoom = 1.;
        self.offset = Vec2::ZERO;
        self.ids.clear();
        self.sums.clear();
        self.sums.push(0.);
        let mut sum = 0.;
        for &i in tree.children(id) {
            let n = tree.nodes[i].size;
            if n == 0 {
                continue;
            }
            self.ids.push(i);
            sum += n as f64;
            self.sums.push(sum);
        }
    }
    fn scale(&mut self, factor: f32, at: Vec2) {
        let zoom = (self.zoom * factor).clamp(1., 128.);
        self.offset = at - (at - self.offset) * zoom / self.zoom;
        self.zoom = zoom;
    }
    fn show(&mut self, ui: &mut Ui, tree: &Tree, here: usize, en: bool) -> Option<usize> {
        let small = controls::compact(ui);
        let w = ui.available_width();
        let size = vec2(
            w,
            (ui.ctx().screen_rect().height() - if small { 163. } else { 266. }).max(124.),
        );
        let (r, res) = ui.allocate_exact_size(size, Sense::click_and_drag());
        let pointer = res.hover_pos();
        if let Some(at) = pointer {
            let delta = ui.input_mut(|i| std::mem::take(&mut i.smooth_scroll_delta.y));
            if delta != 0. {
                self.scale((delta * 0.005).exp(), at - r.center());
            }
        }
        if res.dragged() {
            self.offset += res.drag_delta();
        }
        let edge = size * (self.zoom - 1.) * 0.5;
        self.offset = self.offset.clamp(-edge, edge);
        let visible = r.intersect(ui.clip_rect());
        let canvas = Rect::from_center_size(r.center() + self.offset, size * self.zoom);
        let p = ui.painter_at(r);
        p.rect_filled(r, 6, layout::field_bg());
        let mut hover = None;
        let mut pending = Vec::new();
        tiles(&self.ids, &self.sums, canvas, visible, &mut |i, r| {
            pending.push((i, r, 0usize))
        });
        while let Some((id, tile, depth)) = pending.pop() {
            let node = &tree.nodes[id];
            if node.size == 0 {
                continue;
            }
            let hit = pointer.is_some_and(|point| tile.contains(point));
            if hit {
                hover = Some(id);
            }
            let [a, b, c] =
                COLORS[(id.wrapping_mul(7) + tree.name(id).len() + depth * 3) % COLORS.len()];
            let base = Color32::from_rgb(a, b, c);
            let bg = if hit {
                base.lerp_to_gamma(TEXT, 0.12)
            } else {
                base
            };
            let block = tile.shrink(if tile.width().min(tile.height()) < 6. {
                0.15
            } else {
                1.
            });
            if !block.is_positive() {
                continue;
            }
            p.rect_filled(block, 4, bg);
            if hit {
                p.rect_stroke(block, 4, Stroke::new(1.3_f32, green()), StrokeKind::Inside);
            }
            let children = tree.children(id);
            let area = block.intersect(visible);
            let split =
                block.width() > 88. && block.height() > 61. && !children.is_empty() && depth < 32;
            if split {
                let header = if block.width() > 148. { 24. } else { 19. };
                let inside = block.shrink(2.).with_min_y(block.top() + header);
                let wide = block.width() > 158.;
                let title = controls::single_line(
                    ui,
                    tree.name(id),
                    controls::font(if wide { 13. } else { 11.5 }, true),
                    TEXT,
                    block.width() - if wide { 86. } else { 10. },
                );
                p.galley(
                    block.left_center()
                        + vec2(5., (header - block.height() - title.size().y) * 0.5),
                    title,
                    TEXT,
                );
                if wide {
                    p.text(
                        block.right_top() + vec2(-6., header / 2.),
                        Align2::RIGHT_CENTER,
                        human(node.size),
                        controls::font(11.5, false),
                        TEXT,
                    );
                }
                let sums = self.sub.entry(id).or_insert_with(|| {
                    let mut v = Vec::with_capacity(children.len() + 1);
                    v.push(0.);
                    let mut sum = 0.;
                    for &j in children {
                        sum += tree.nodes[j].size as f64;
                        v.push(sum);
                    }
                    v
                });
                tiles(children, sums, inside, visible, &mut |child, r| {
                    pending.push((child, r, depth + 1))
                });
            } else if area.width() > 32. && area.height() > 17. {
                let tall = area.height() >= 42. && area.width() >= 66.;
                let title = controls::single_line(
                    ui,
                    tree.name(id),
                    controls::font(
                        if area.width() > 140. && area.height() > 75. {
                            16.
                        } else {
                            12.
                        },
                        true,
                    ),
                    TEXT,
                    area.width() - 8.,
                );
                p.galley(
                    area.center() - title.size() * 0.5 - vec2(0., if tall { 8. } else { 0. }),
                    title,
                    TEXT,
                );
                if tall {
                    p.text(
                        area.center() + vec2(0., 10.),
                        Align2::CENTER_CENTER,
                        human(node.size),
                        controls::font(12., false),
                        TEXT,
                    );
                }
            }
        }
        if self.ids.is_empty() {
            p.text(
                r.center(),
                Align2::CENTER_CENTER,
                tr(en, "Žádná data. Zkus seznam.", "No data. Try List."),
                controls::font(13., false),
                MUTED,
            );
        }
        if let Some(i) = hover {
            let n = &tree.nodes[i];
            if res.clicked() || res.secondary_clicked() {
                self.details = res.secondary_clicked();
                return Some(i);
            }
            if !res.dragged() {
                res.on_hover_cursor(CursorIcon::PointingHand)
                    .on_hover_text(format!(
                        "{}\n{}  ·  {:.2} %",
                        tree.path(i).display(),
                        human(n.size),
                        n.size as f64 * 100. / tree.nodes[here].size.max(1) as f64
                    ));
            }
        }
        let row = ui.allocate_space(vec2(w, 28.)).1;
        let z = |x, len| Rect::from_min_size(row.min + vec2(x, 0.), vec2(len, 28.));
        if controls::choice(ui, z(0., 31.), "−", false).clicked() {
            self.scale(0.625, Vec2::ZERO)
        }
        if controls::choice(ui, z(36., 72.), &format!("{:.0}%", self.zoom * 100.), false).clicked()
        {
            self.zoom = 1.;
            self.offset = Vec2::ZERO;
        }
        if controls::choice(ui, z(113., 31.), "+", false).clicked() {
            self.scale(1.6, Vec2::ZERO)
        }
        ui.painter().text(
            row.right_center(),
            Align2::RIGHT_CENTER,
            human(tree.nodes[here].size),
            controls::font(14., true),
            green(),
        );
        None
    }
}
#[derive(Default)]
pub struct Panel {
    entry: String,
    tab: usize,
    tree: Option<Tree>,
    map: Map,
    scan: Option<Scan>,
    scan_error: Option<&'static str>,
    here: usize,
    selected: Option<usize>,
    apps: Vec<Program>,
    sizes: Option<mpsc::Receiver<(String, u64)>>,
    found: Option<(bool, Vec<PathBuf>)>,
    program: Option<Program>,
    pending: Option<Program>,
    review: bool,
    confirm: bool,
    trash: Option<PathBuf>,
    recycle: Option<(usize, u64)>,
    recycling: Option<(usize, mpsc::Receiver<bool>)>,
    query: String,
    sort: bool,
    big: bool,
    notice: String,
    choose: bool,
}
impl Panel {
    pub fn recycling(&self) -> bool {
        self.recycling.is_some()
    }
    pub fn screen(&self) -> (usize, usize, bool, bool, bool, bool, bool, bool) {
        (
            self.tab,
            self.here,
            self.selected.is_some(),
            self.program.is_some(),
            self.confirm,
            self.review,
            self.trash.is_some(),
            self.choose,
        )
    }
    pub fn leave(&mut self) {
        // Keep the map, list filters and worker, never a destructive confirmation.
        self.recycle = None;
        self.confirm = false;
        self.trash = None;
        self.choose = false;
        self.review = false;
        self.program = None;
        if self.tab == 2 {
            self.query.clear();
        }
        self.entry.clear();
        self.apps.clear();
        self.sizes = None;
    }
    pub fn scanning(&self) -> bool {
        self.scan.is_some()
    }
    pub fn poll(&mut self, en: bool) {
        if let Some((id, rx)) = &self.recycling {
            match rx.try_recv() {
                Ok(true) => {
                    self.tree.as_mut().unwrap().prune(*id);
                    self.enter(self.here);
                }
                Err(mpsc::TryRecvError::Empty) => return,
                _ => {
                    self.notice = tr(
                        en,
                        "Přesun se nezdařil. Obnov mapu.",
                        "Could not recycle. Refresh the map.",
                    )
                    .into()
                }
            }
            self.recycling = None;
        }
        let Some(scan) = &self.scan else { return };
        match scan.rx.try_recv() {
            Ok(Ok(tree)) => {
                self.map.load(&tree, 0);
                self.tree = Some(tree);
            }
            Err(mpsc::TryRecvError::Empty) => return,
            _ => {
                self.scan_error = Some(tr(
                    en,
                    "Složka není přístupná.",
                    "Cannot access this folder.",
                ))
            }
        }
        self.scan = None;
    }
    pub fn resume_button(&self, ui: &mut Ui, en: bool) -> bool {
        let label = if let Some(scan) = &self.scan {
            ui.ctx().request_repaint_after(Duration::from_secs(1));
            format!(
                "{} · {}",
                tr(en, "Probíhá sken disku", "Scanning disk"),
                scan.count.load(SeqCst)
            )
        } else if let Some(tree) = &self.tree {
            format!(
                "{} · {}",
                tr(en, "Zpět na mapu disku", "Resume disk map"),
                human(tree.nodes[0].size)
            )
        } else if self.scan_error.is_some() {
            tr(en, "Sken disku se nezdařil", "Disk scan failed").into()
        } else {
            return false;
        };
        let clicked = button(ui, &label, false);
        ui.add_space(5.);
        clicked
    }
    fn load_apps(&mut self) {
        self.apps = installed();
        let folders: Vec<_> = self
            .apps
            .iter()
            .map(|p| (p.id.clone(), p.bundle.path.clone()))
            .collect();
        let (tx, rx) = mpsc::channel();
        self.sizes = Some(rx);
        std::thread::spawn(move || {
            for (id, path) in folders {
                let size = Tree::scan(path, &AtomicBool::new(false), &AtomicUsize::new(0))
                    .map_or(0, |t| t.nodes[0].size);
                // The list was closed or reloaded.
                if tx.send((id, size)).is_err() {
                    break;
                }
            }
        });
    }
    fn reset(&mut self) {
        self.found = None;
        self.selected = None;
        self.recycle = None;
        self.program = None;
        self.review = false;
        self.confirm = false;
        self.trash = None;
        self.query.clear();
        self.notice.clear();
        self.choose = false;
        self.big = false;
    }
    fn enter(&mut self, id: usize) {
        self.reset();
        self.here = id;
        if let Some(t) = &self.tree {
            self.map.load(t, id)
        }
    }
    fn start(&mut self, root: PathBuf, ctx: &Context) {
        self.reset();
        self.tree = None;
        self.scan_error = None;
        self.map = Map::default();
        self.here = 0;
        let (tx, rx) = mpsc::channel();
        let stop = Arc::new(AtomicBool::new(false));
        let count = Arc::new(AtomicUsize::new(0));
        let status = Arc::new(Mutex::new(Progress {
            path: root.clone(),
            ..Default::default()
        }));
        self.scan = Some(Scan {
            since: Instant::now(),
            status: status.clone(),
            count: count.clone(),
            stop: stop.clone(),
            rx,
        });
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            let _ = tx.send(Tree::scan_with_status(root, &stop, &count, &status));
            ctx.request_repaint();
        });
    }
    fn choose_root(&mut self, ui: &mut Ui, en: bool) {
        let t = |a, b| tr(en, a, b);
        if self.tree.is_some() && button(ui, t("Zpět na mapu", "Return to scan"), true) {
            self.choose = false;
            return;
        }
        if button(ui, t("Vybrat složku", "Choose folder"), self.tree.is_none()) {
            if let Some(root) = rfd::FileDialog::new().pick_folder() {
                self.start(root, ui.ctx());
            }
            return;
        }
        for volume in tools::volumes() {
            let (total, free) = (volume.total, volume.free);
            if total == 0 {
                continue;
            }
            let used = total.saturating_sub(free);
            let (r, res) = ui.allocate_exact_size(vec2(ui.available_width(), 53.), Sense::click());
            let over = controls::hover(ui.ctx(), res.id, res.hovered());
            let p = ui.painter();
            p.rect_filled(r, 8, layout::field_bg().lerp_to_gamma(layout::edge(), over));
            p.text(
                r.min + vec2(10., 7.),
                Align2::LEFT_TOP,
                &volume.name,
                controls::font(14., true),
                TEXT,
            );
            p.text(
                r.right_top() + vec2(-10., 7.),
                Align2::RIGHT_TOP,
                format!("{} / {}", human(used), human(total)),
                controls::font(13., false),
                MUTED,
            );
            let track =
                Rect::from_min_size(r.left_bottom() + vec2(10., -16.), vec2(r.width() - 20., 6.));
            p.rect_filled(track, 3, layout::edge());
            p.rect_filled(
                track.with_max_x(track.left() + track.width() * used as f32 / total as f32),
                3,
                green(),
            );
            if res.on_hover_cursor(CursorIcon::PointingHand).clicked() {
                self.start(volume.path, ui.ctx());
                return;
            }
        }
        controls::hint(
            ui,
            t(
                "Vyber disk nebo složku. Skenování soubory nemění.",
                "Pick a drive or folder. Scanning does not change files.",
            ),
        );
        if self.tree.is_some()
            && button(
                ui,
                t("Zahodit sken z paměti", "Discard scan from memory"),
                false,
            )
        {
            self.reset();
            self.tree = None;
            self.map = Map::default();
            self.here = 0;
        }
    }
    pub fn ui(&mut self, ui: &mut Ui, en: bool, entry: &str, real: bool) {
        let t = |a, b| tr(en, a, b);
        if self.entry != entry {
            self.entry = entry.to_owned();
            if entry == "uninstall" || self.tab == 2 {
                self.reset();
                self.tab = if entry == "uninstall" { 2 } else { 0 };
            }
            if real && self.tab == 2 {
                self.load_apps();
            }
        }
        if self.recycling() {
            ui.spinner();
            ui.label(t("Přesouvám do Koše…", "Moving to Trash…"));
            ui.ctx().request_repaint_after(Duration::from_millis(150));
            return;
        }
        if self.tab != 2 {
            if let Some(error) = self.scan_error.take() {
                self.notice = error.into();
            }
            if let Some(scan) = &self.scan {
                let info = scan.status.lock().unwrap();
                let elapsed = scan.since.elapsed().as_secs();
                let count = scan.count.load(SeqCst);
                ui.horizontal(|ui| {
                    ui.spinner();
                    ui.strong(if info.sorting {
                        t("Sestavuji mapu", "Building map")
                    } else {
                        t("Procházím disk", "Scanning disk")
                    });
                    ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                        ui.label(format!("{}:{:02}", elapsed / 60, elapsed % 60));
                    });
                });
                ui.add_space(6.);
                Frame::new()
                    .fill(layout::field_bg())
                    .corner_radius(9)
                    .inner_margin(10)
                    .show(ui, |ui| {
                        ui.set_width(ui.available_width());
                        ui.columns(2, |cols| {
                            cols[0].small(t("Položky", "Entries"));
                            cols[0].label(RichText::new(count.to_string()).size(19.).strong());
                            cols[1].small(t("Velikost", "Size"));
                            cols[1].label(
                                RichText::new(human(info.bytes))
                                    .size(19.)
                                    .color(green())
                                    .strong(),
                            );
                        });
                        ui.separator();
                        ui.add(
                            Label::new(
                                RichText::new(info.path.to_string_lossy())
                                    .size(12.)
                                    .color(MUTED),
                            )
                            .truncate(),
                        )
                        .on_hover_text(info.path.to_string_lossy());
                        ui.small(format!(
                            "{} {}   ·   {} {}",
                            count / elapsed.max(1) as usize,
                            t("položek/s", "entries/s"),
                            info.skipped,
                            t("přeskočeno", "skipped")
                        ));
                    });
                drop(info);
                ui.add_space(5.);
                controls::hint(
                    ui,
                    t(
                        "Klidně přepni nástroj. Ke skenu se vrátíš z přehledu nástrojů.",
                        "You can switch tools. Return to this scan from Tools.",
                    ),
                );
                if button(ui, t("Zastavit", "Cancel"), false) {
                    self.scan = None;
                }
                ui.ctx().request_repaint_after(Duration::from_millis(150));
                return;
            }
        }
        if controls::tabs(
            ui,
            "storage",
            &mut self.tab,
            &[t("Mapa", "Map"), t("Seznam", "List"), t("Aplikace", "Apps")],
        ) {
            self.reset();
            if real && self.tab == 2 {
                self.load_apps();
            }
        }
        ui.add_space(5.);
        if !self.notice.is_empty() {
            ui.colored_label(RED, &self.notice);
        }
        if self.review {
            self.review_ui(ui, en);
            return;
        }
        if self.program.is_some() {
            self.program_ui(ui, en);
            return;
        }
        if self.tab == 2 {
            self.app_list(ui, en);
            return;
        }
        if self.choose || self.tree.is_none() {
            self.choose_root(ui, en);
            return;
        }
        if self.selected.is_some() {
            if real && self.apps.is_empty() {
                self.apps = installed();
            }
            self.details(ui, en);
            return;
        }
        let tree = self.tree.as_ref().unwrap();
        let path = tree.path(self.here);
        let row = ui.allocate_space(vec2(ui.available_width(), 28.)).1;
        if controls::choice(ui, row.with_max_x(row.left() + 36.), "↑", false).clicked() {
            if self.here == 0 {
                self.choose = true
            } else {
                self.enter(tree.nodes[self.here].parent)
            }
            return;
        }
        if controls::choice(
            ui,
            row.with_min_x(row.right() - 73.),
            t("Obnovit", "Refresh"),
            false,
        )
        .clicked()
        {
            self.start(tree.root.clone(), ui.ctx());
            return;
        }
        let label = path.to_string_lossy();
        let g = controls::single_line(
            ui,
            if self.here == 0 {
                &label
            } else {
                tree.name(self.here)
            },
            controls::font(13., true),
            TEXT,
            row.width() - 133.,
        );
        ui.painter()
            .galley(row.left_center() + vec2(46., -g.size().y / 2.), g, TEXT);
        if ui
            .interact(
                row.with_min_x(row.left() + 40.)
                    .with_max_x(row.right() - 78.),
                ui.id().with("root"),
                Sense::click(),
            )
            .on_hover_text(label)
            .clicked()
        {
            self.choose = true;
        }
        if self.tab == 0 {
            if let Some(id) = self.map.show(ui, tree, self.here, en) {
                if tree.nodes[id].dir() && !self.map.details {
                    self.enter(id);
                } else {
                    self.selected = Some(id);
                }
                return;
            }
            controls::hint(
                ui,
                t(
                    "Kliknutím otevři složku. Pravé tlačítko otevře detail a Koš. Kolečkem přibliž, tažením posuň.",
                    "Click to open a folder. Right-click for details and Trash. Scroll to zoom, drag to pan.",
                ),
            );
        } else {
            controls::checkbox(
                ui,
                &mut self.big,
                t(
                    "Největší soubory v celém skenu",
                    "Largest files in the scan",
                ),
            );
            search(ui, &mut self.query, en);
            let q = self.query.to_lowercase();
            let ids: &[usize] = if self.big {
                &tree.largest
            } else {
                tree.children(self.here)
            };
            let filtered;
            let ids = if q.is_empty() {
                ids
            } else {
                filtered = ids
                    .iter()
                    .copied()
                    .filter(|&i| tree.name(i).to_lowercase().contains(&q))
                    .collect::<Vec<_>>();
                &filtered
            };
            let h = (ui.ctx().screen_rect().height() - 255.).max(130.);
            ScrollArea::vertical()
                .id_salt(("files", self.here, self.big, &q))
                .max_height(h)
                .show_rows(ui, 31., ids.len(), |ui, range| {
                    for &i in &ids[range] {
                        let n = &tree.nodes[i];
                        let label = if n.dir() {
                            format!("{}  /", tree.name(i))
                        } else {
                            tree.name(i).to_owned()
                        };
                        if line(ui, &label, &human(n.size)) {
                            self.selected = Some(i);
                        }
                    }
                });
            if ids.is_empty() {
                ui.label(t("Žádné položky", "No entries"));
            }
        }
        ui.label(
            RichText::new(format!(
                "{} · {} {}",
                t("Velikost na disku", "Size on disk"),
                tree.nodes.len() - 1 - tree.removed,
                t("položek", "entries")
            ))
            .color(MUTED)
            .size(12.),
        );
        if tree.inaccessible + tree.links > 0 {
            ui.collapsing(
                format!(
                    "{} {} · {} {}",
                    tree.inaccessible,
                    t("nepřístupných", "unreadable"),
                    tree.links,
                    t("odkazů a jiných svazků", "links and other volumes")
                ),
                |ui| {
                    ui.label(t(
                        "Odkazy, jiné svazky a nestažené složky iCloudu se neprocházejí. Klony APFS se počítají u každé kopie. Pro chráněné složky povol QUANT v Nastavení systému → Soukromí a zabezpečení → Plný přístup k disku. Prvních 50 nedostupných cest:",
                        "Links, other volumes and iCloud folders that are not downloaded are skipped. APFS clones count once per copy. For protected folders, allow QUANT in System Settings → Privacy & Security → Full Disk Access. First 50 unreadable paths:",
                    ));
                    for path in &tree.examples {
                        ui.add(Label::new(path.to_string_lossy()).wrap());
                    }
                },
            );
        }
    }

    fn details(&mut self, ui: &mut Ui, en: bool) {
        let t = |a, b| tr(en, a, b);
        let id = self.selected.unwrap();
        let tree = self.tree.as_ref().unwrap();
        let n = &tree.nodes[id];
        let path = tree.path(id);
        if line(ui, t("← Zpět", "← Back"), &human(n.size)) {
            self.selected = None;
            self.recycle = None;
            return;
        }
        ui.add(
            Label::new(RichText::new(path.to_string_lossy()).strong())
                .wrap()
                .selectable(true),
        );
        if let Some((selected, stamp)) = self.recycle.filter(|(i, _)| *i == id) {
            ui.colored_label(
                RED,
                if n.dir() {
                    t(
                        "Přesunout celou složku včetně obsahu do Koše?",
                        "Move the entire folder and its contents to the Trash?",
                    )
                } else {
                    t("Přesunout soubor do Koše?", "Move this file to the Trash?")
                },
            );
            ui.columns(2, |cols| {
                if button(&mut cols[0], t("Zrušit", "Cancel"), false) {
                    self.recycle = None;
                }
                if button(&mut cols[1], t("Do Koše", "Trash"), false) {
                    self.recycle = None;
                    let (tx, rx) = mpsc::channel();
                    self.recycling = Some((selected, rx));
                    let ctx = cols[1].ctx().clone();
                    std::thread::spawn(move || {
                        let ok =
                            recycle_stamp(&path) == Some(stamp) && system::trash(&path).is_ok();
                        let _ = tx.send(ok);
                        ctx.request_repaint();
                    });
                }
            });
            return;
        }
        if id != 0 && button(ui, t("Přesunout do Koše", "Move to Trash"), false) {
            if let Some(stamp) = recycle_stamp(&path) {
                self.recycle = Some((id, stamp));
                self.notice.clear();
            } else {
                self.notice = t(
                    "Chráněná nebo nedostupná cesta.",
                    "Protected or unavailable path.",
                )
                .into();
            }
            return;
        }
        if n.dir() && button(ui, t("Prozkoumat složku", "Explore folder"), true) {
            self.enter(id);
            return;
        }
        if let Some(i) = matching(&self.apps, &path) {
            if button(
                ui,
                &format!("{} · {}", t("Odinstalovat", "Uninstall"), self.apps[i].name),
                false,
            ) {
                self.program = Some(self.apps[i].clone());
                return;
            }
        } else if n.dir() {
            let below = self
                .apps
                .iter()
                .filter(|a| a.folder.as_ref().is_some_and(|p| p.starts_with(&path)))
                .count();
            if below > 0
                && button(
                    ui,
                    &format!("{} ({below})", t("Aplikace zde", "Apps here")),
                    false,
                )
            {
                self.tab = 2;
                self.selected = None;
                self.query = path.to_string_lossy().into();
                return;
            }
        }
        let row = ui.allocate_space(vec2(ui.available_width(), 31.)).1;
        if controls::choice(
            ui,
            row.with_max_x(row.center().x - 3.),
            t("Ukázat ve Finderu", "Show in Finder"),
            false,
        )
        .clicked()
        {
            if system::explore(&path, true).is_err() {
                self.notice = t("Cesta není dostupná.", "Path unavailable.").into()
            }
        }
        if controls::choice(
            ui,
            row.with_min_x(row.center().x + 3.),
            t("Kopírovat cestu", "Copy path"),
            false,
        )
        .clicked()
        {
            ui.ctx().copy_text(path.to_string_lossy().into());
        }
        if !n.dir()
            && button(
                ui,
                t("Zobrazit nadřazenou složku", "View parent folder"),
                false,
            )
        {
            self.enter(n.parent);
        }
    }
    fn app_list(&mut self, ui: &mut Ui, en: bool) {
        let t = |a, b| tr(en, a, b);
        if self.pending.is_some() && button(ui, t("Zkontrolovat zbytky", "Review leftovers"), true)
        {
            self.review = true;
            self.found = None;
            return;
        }
        if let Some(rx) = &self.sizes {
            loop {
                match rx.try_recv() {
                    Ok((id, size)) => {
                        if let Some(p) = self.apps.iter_mut().find(|p| p.id == id) {
                            p.estimate = size;
                        }
                    }
                    Err(mpsc::TryRecvError::Empty) => {
                        ui.ctx().request_repaint_after(Duration::from_millis(300));
                        break;
                    }
                    Err(mpsc::TryRecvError::Disconnected) => {
                        self.sizes = None;
                        break;
                    }
                }
            }
        }
        search(ui, &mut self.query, en);
        let q = self.query.to_lowercase();
        let row = ui.allocate_space(vec2(ui.available_width(), 28.)).1;
        let mut ids = self
            .apps
            .iter()
            .enumerate()
            .filter(|(_, p)| {
                q.is_empty()
                    || p.name.to_lowercase().contains(&q)
                    || p.publisher.to_lowercase().contains(&q)
                    || p.folder
                        .as_ref()
                        .is_some_and(|f| f.to_string_lossy().to_lowercase().contains(&q))
            })
            .map(|(i, _)| i)
            .collect::<Vec<_>>();
        if self.sort {
            ids.sort_by_key(|&i| std::cmp::Reverse(self.apps[i].estimate));
        }
        if controls::choice(
            ui,
            row.with_max_x(row.left() + 110.),
            if self.sort {
                t("Velikost ↓", "Size ↓")
            } else {
                "A – Z"
            },
            false,
        )
        .clicked()
        {
            self.sort = !self.sort;
        }
        if controls::choice(
            ui,
            row.with_min_x(row.right() - 90.),
            t("Obnovit", "Refresh"),
            false,
        )
        .clicked()
        {
            self.load_apps();
            return;
        }
        ui.painter().text(
            row.center(),
            Align2::CENTER_CENTER,
            ids.len().to_string(),
            controls::font(13., true),
            MUTED,
        );
        ScrollArea::vertical()
            .id_salt(("apps", self.sort, &q))
            .max_height((ui.ctx().screen_rect().height() - 245.).max(130.))
            .show_rows(ui, 31., ids.len(), |ui, range| {
                for &i in &ids[range] {
                    let p = &self.apps[i];
                    let size = if p.estimate > 0 {
                        human(p.estimate)
                    } else {
                        "—".into()
                    };
                    if line(ui, &p.name, &size) {
                        self.program = Some(p.clone());
                    }
                }
            });
        controls::hint(
            ui,
            t(
                "Aplikace z Aplikací, které lze odebrat. Systémové aplikace tu nejsou.",
                "Apps in your Applications folders that can be removed. System apps are not listed.",
            ),
        );
        if button(
            ui,
            t("Otevřít složku Aplikace", "Open Applications folder"),
            false,
        ) && system::explore(Path::new("/Applications"), false).is_err()
        {
            self.notice = t("Cesta není dostupná.", "Path unavailable.").into();
        }
    }
    fn program_ui(&mut self, ui: &mut Ui, en: bool) {
        let t = |a, b| tr(en, a, b);
        let p = self.program.clone().unwrap();
        let back = t("← Zpět", "← Back");
        if line(
            ui,
            back,
            if self.confirm {
                t("Potvrzení", "Confirm")
            } else {
                ""
            },
        ) {
            if self.confirm {
                self.confirm = false;
            } else {
                self.program = None;
            }
            self.notice.clear();
            return;
        }
        ui.add(Label::new(RichText::new(&p.name).strong().size(16.)).wrap());
        ui.add(
            Label::new(RichText::new(format!("{}  {}", p.publisher, p.version)).color(MUTED))
                .wrap(),
        );
        if self.confirm {
            ui.label(t(
                "Přesunout aplikaci do Koše? Nejdřív ji ukonči. Z Koše ji můžeš vrátit.",
                "Move this app to the Trash? Quit it first. You can put it back from the Trash.",
            ));
            if button(ui, t("Přesunout do Koše", "Move to Trash"), true) {
                match uninstall(&p) {
                    Ok(()) => {
                        self.apps.retain(|a| a.id != p.id);
                        self.pending = Some(p);
                        self.program = None;
                        self.confirm = false;
                        self.review = true;
                        self.found = None;
                        self.tree = None;
                        self.selected = None;
                        self.notice.clear();
                    }
                    Err("running") => {
                        self.notice = t(
                            "Aplikace běží. Nejdřív ji ukonči.",
                            "The app is running. Quit it first.",
                        )
                        .into();
                    }
                    Err("changed") => {
                        self.notice = t(
                            "Seznam se změnil. Obnov aplikace.",
                            "App list changed. Refresh first.",
                        )
                        .into();
                    }
                    Err(_) => {
                        self.notice = t(
                            "Aplikaci se nepodařilo přesunout. Přetáhni ji do Koše ve Finderu, ten se zeptá na heslo.",
                            "Could not move the app. Drag it to the Trash in Finder, which asks for a password.",
                        )
                        .into();
                        if let Some(folder) = &p.folder {
                            let _ = system::explore(folder, true);
                        }
                    }
                }
            }
            return;
        }
        if button(ui, t("Odinstalovat…", "Uninstall…"), true) {
            self.confirm = true;
            return;
        }
        if let Some(folder) = p.folder {
            ui.add(Label::new(folder.to_string_lossy()).wrap().selectable(true));
            if folder.is_dir()
                && button(ui, t("Změřit složku na mapě", "Scan folder on map"), false)
            {
                self.tab = 0;
                self.start(folder, ui.ctx());
            }
        }
    }
    fn review_ui(&mut self, ui: &mut Ui, en: bool) {
        let t = |a, b| tr(en, a, b);
        let Some(p) = self.pending.clone() else {
            self.reset();
            return;
        };
        if button(ui, t("← Zpět", "← Back"), false) {
            if self.trash.take().is_none() {
                self.review = false;
            }
            self.notice.clear();
            return;
        }
        ui.add(Label::new(RichText::new(&p.name).strong()).wrap());
        if let Some(path) = self.trash.clone() {
            ui.add(Label::new(path.to_string_lossy()).wrap());
            ui.colored_label(RED,t("Celá položka včetně nastavení a případných uložených her půjde do Koše. Zkontroluj její obsah.","The whole item, including settings and possible game saves, will go to the Trash. Review its contents."));
            if button(ui, t("Prohlédnout ve Finderu", "Inspect in Finder"), false) {
                let _ = system::explore(&path, true);
            }
            if button(ui, t("Přesunout do Koše", "Move to Trash"), false) {
                if !leftovers(&p).1.contains(&path) || system::trash(&path).is_err() {
                    self.notice = t(
                        "Položku se nepodařilo přesunout.",
                        "Could not move the item to the Trash.",
                    )
                    .into();
                } else {
                    self.notice.clear();
                    self.tree = None;
                    self.selected = None;
                }
                self.trash = None;
                self.found = None;
            }
            return;
        }
        if button(ui, t("Zkontrolovat znovu", "Check again"), true) {
            self.found = None;
        }
        let (present, matches) = self.found.get_or_insert_with(|| leftovers(&p)).clone();
        if present {
            ui.label(t(
                "Aplikace je stále nainstalovaná. Dokonči odebrání a zkontroluj znovu.",
                "App is still installed. Finish removing it, then check again.",
            ));
        } else if matches.is_empty() {
            ui.label(t(
                "V Knihovně nejsou soubory s identifikátorem této aplikace.",
                "No files in your Library carry this app's identifier.",
            ));
        } else {
            ui.label(t(
                "Možné zbytky. Před odebráním zkontroluj obsah.",
                "Possible leftovers. Inspect before removing.",
            ));
            for path in matches {
                ui.add(Label::new(path.to_string_lossy()).wrap());
                if button(ui, t("Zkontrolovat…", "Review…"), false) {
                    self.trash = Some(path);
                }
            }
        }
        if button(ui, t("Ukončit kontrolu", "End review"), false) {
            self.pending = None;
            self.reset();
            self.selected = None;
        }
    }
}

fn search(ui: &mut Ui, q: &mut String, en: bool) {
    let r = ui.allocate_space(vec2(ui.available_width(), 31.)).1;
    controls::place(
        ui,
        r,
        TextEdit::singleline(q)
            .hint_text(tr(en, "Hledat…", "Search…"))
            .desired_width(r.width() - 20.)
            .margin(Margin::symmetric(10, 6)),
    );
}

#[cfg(test)]
impl Panel {
    pub fn demo(&mut self, name: &str) {
        *self = Self::default();
        if !matches!(name, "disk" | "disklist" | "uninstall") {
            return;
        }
        self.entry = if name == "uninstall" {
            "uninstall"
        } else {
            "disk"
        }
        .into();
        self.tab = match name {
            "disklist" => 1,
            "uninstall" => 2,
            _ => 0,
        };
        let mut tree = Tree::new("/".into());
        for (i, (label, gb)) in [
            ("Games", 124),
            ("Users", 81),
            ("System", 46),
            ("Applications", 33),
            ("Videos", 27),
            ("Library", 16),
            ("Photos", 12),
            ("Other", 9),
            ("Tools", 6),
            ("Drivers", 3),
        ]
        .into_iter()
        .enumerate()
        {
            tree.add(0, label, true, if i < 2 { 0 } else { gb << 30 });
        }
        let profile = tree.add(2, "Demo", true, 0);
        for (i, (name, gb)) in [
            ("Online", 60),
            ("Racing", 38),
            ("Indie", 26),
            ("Videos", 46),
            ("Downloads", 24),
            ("Pictures", 11),
        ]
        .into_iter()
        .enumerate()
        {
            tree.add(if i < 3 { 1 } else { profile }, name, true, gb << 30);
        }
        tree.finish(&AtomicBool::new(false)).unwrap();
        self.tree = Some(tree);
        self.enter(0);
        self.apps = [
            "Audio Studio",
            "Cloud Drive",
            "Editor",
            "Photo Lab",
            "Video Studio",
            "Workspace",
        ]
        .iter()
        .enumerate()
        .map(|(i, name)| Program {
            name: name.to_string(),
            estimate: (i as u64 + 1) * 125 << 20,
            ..Default::default()
        })
        .collect();
    }
}
#[test]
fn nested_sizes_and_cancel() {
    let tmp = tempfile::tempdir().unwrap();
    let folder = tmp.path().join("test");
    fs::create_dir(&folder).unwrap();
    fs::write(folder.join("example"), [8u8; 50_000]).unwrap();
    fs::write(tmp.path().join("tiny"), [1u8; 200]).unwrap();
    let scan = |cancel| {
        Tree::scan(
            tmp.path().into(),
            &AtomicBool::new(cancel),
            &AtomicUsize::new(0),
        )
    };
    assert!(scan(true).is_err());
    let tree = scan(false).unwrap();
    let used = |p: PathBuf| fs::metadata(p).unwrap().blocks() * 512;
    assert_eq!(
        tree.nodes[0].size,
        used(folder.join("example")) + used(tmp.path().join("tiny"))
    );
    assert_eq!(tree.path(tree.largest[0]), folder.join("example"));
    assert_eq!(tree.path(tree.children(0)[0]), folder);
}
#[test]
fn scan_survives_switching_tools() {
    let dir = tempfile::tempdir().unwrap();
    fs::write(dir.path().join("test"), b"abcd").unwrap();
    let mut panel = Panel::default();
    panel.start(dir.path().into(), &Context::default());
    panel.leave();
    assert!(panel.scanning());
    for _ in 0..250 {
        panel.poll(true);
        if !panel.scanning() {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(
        panel.tree.as_ref().unwrap().nodes[0].size,
        fs::metadata(dir.path().join("test")).unwrap().blocks() * 512
    );
    panel.tab = 1;
    panel.query = "test".into();
    panel.leave();
    assert_eq!(panel.query, "test");
    assert_eq!(panel.tab, 1);
    let (tx, rx) = mpsc::channel();
    panel.recycling = Some((1, rx));
    panel.leave();
    tx.send(true).unwrap();
    panel.poll(true);
    assert!(!panel.recycling());
    assert_eq!(panel.tree.as_ref().unwrap().nodes[0].size, 0);
    assert!(dir.path().join("test").exists());
}
#[test]
fn layout_ratios() {
    let r = Rect::from_min_size(Pos2::ZERO, vec2(600., 400.));
    let mut sizes = [0.; 3];
    tiles(&[0, 1, 2], &[0., 3., 5., 6.], r, r, &mut |i, t| {
        sizes[i] = t.area()
    });
    for (size, expected) in sizes.into_iter().zip([120000., 80000., 40000.]) {
        assert!((size - expected).abs() < 0.05, "area {size} vs {expected}");
    }
}
#[test]
fn ambiguous_folders() {
    let a = Program {
        folder: Some("/Apps/Example".into()),
        ..Default::default()
    };
    let path = Path::new("/apps/Example/bin");
    assert_eq!(matching(&[a.clone()], path), Some(0));
    assert_eq!(matching(&[a.clone(), a], path), None);
}

#[test]
fn map_navigation_without_window() {
    let ctx = Context::default();
    layout::theme(&ctx);
    let mut panel = Panel::default();
    panel.demo("disk");
    let frame = |p: &mut Panel, events| {
        let _ = ctx.run(
            RawInput {
                screen_rect: Some(Rect::from_min_size(Pos2::ZERO, vec2(476., 300.))),
                events,
                ..Default::default()
            },
            |ctx| {
                CentralPanel::default().show(ctx, |ui| {
                    ui.set_width(319.);
                    let tree = p.tree.as_ref().unwrap();
                    if let Some(i) = p.map.show(ui, tree, 0, true) {
                        p.selected = Some(i);
                    }
                });
            },
        );
    };
    frame(&mut panel, vec![]);
    let at = pos2(45., 16.);
    for pressed in [true, false] {
        frame(
            &mut panel,
            vec![
                eframe::egui::Event::PointerMoved(at),
                eframe::egui::Event::PointerButton {
                    pos: at,
                    button: PointerButton::Primary,
                    pressed,
                    modifiers: Default::default(),
                },
            ],
        );
    }
    assert_eq!(panel.selected, Some(1));
    panel.enter(1);
    assert_eq!(panel.map.ids.len(), 3);
    panel.map.scale(4., vec2(25., 0.));
    assert_eq!(panel.map.offset.x, -75.);
    panel.recycle = Some((1, 0));
    panel.leave();
    assert!(panel.recycle.is_none());
    assert_eq!(panel.here, 1);
    assert_eq!(panel.map.zoom, 4.);
    assert_eq!(panel.map.offset.x, -75.);
    assert!(panel.tree.is_some());
    panel.enter(0);
    assert_eq!(panel.map.zoom, 1.);
}
#[test]
fn inventory_read_only() {
    if std::env::var_os("QUANT_TEST_INVENTORY").is_none() {
        return;
    }
    let programs = installed();
    assert!(!programs.is_empty());
    assert!(
        programs
            .iter()
            .all(|p| !p.name.is_empty() && !p.id.is_empty())
    );
}

#[test]
fn no_entry_limit() {
    let mut tree = Tree::new(PathBuf::from("/"));
    let profile = tree.add(0, "Demo", true, 0);
    for _ in 0..1_500_001 {
        tree.add(profile, "x", false, 1);
    }
    let late = tree.add(0, "after", true, 0);
    let last = tree.add(late, "big.dat", false, 10_000_000);
    tree.finish(&AtomicBool::new(false)).unwrap();
    assert_eq!(tree.nodes[0].size, 11_500_001);
    assert_eq!(tree.name(last), "big.dat");
    assert_eq!(tree.largest.len(), 500);
    assert_eq!(tree.largest[0], last);
}
#[test]
fn actual_volume_metadata() {
    let Some(root) = std::env::var_os("QUANT_TEST_VOLUME") else {
        return;
    };
    let tree = Tree::scan(
        PathBuf::from(root),
        &AtomicBool::new(false),
        &AtomicUsize::new(0),
    )
    .unwrap();
    println!(
        "Entries {} | logical {} | unreadable {} | links {}",
        tree.nodes.len() - 1,
        human(tree.nodes[0].size),
        tree.inaccessible,
        tree.links
    );
    assert_eq!(
        tree.nodes[0].size,
        tree.children(0)
            .iter()
            .map(|&i| tree.nodes[i].size)
            .sum::<u64>()
    );
}

#[test]
fn recycle_updates_map_without_touching_disk() {
    let mut t = Tree::new(PathBuf::from("Demo"));
    let folder = t.add(0, "Pictures", true, 0);
    t.add(folder, "one", false, 10);
    t.add(0, "two", false, 23);
    t.finish(&AtomicBool::new(false)).unwrap();
    t.prune(folder);
    assert_eq!(t.nodes[0].size, 23);
    assert_eq!(t.children(0).len(), 1);
    assert_eq!(t.removed, 2);
    assert!(recycle_stamp(Path::new("/System")).is_none());
}

#[test]
fn links_are_not_followed_and_only_own_files_can_be_recycled() {
    use std::os::unix::fs::symlink;
    let tmp = tempfile::tempdir().unwrap();
    let dir = fs::canonicalize(tmp.path()).unwrap();
    let outside = tempfile::tempdir().unwrap();
    fs::write(outside.path().join("big"), [1u8; 100_000]).unwrap();
    fs::write(dir.join("a"), [1u8; 100_000]).unwrap();
    fs::hard_link(dir.join("a"), dir.join("b")).unwrap();
    symlink(outside.path(), dir.join("out")).unwrap();
    symlink(&dir, dir.join("loop")).unwrap();
    let scan = |p: PathBuf| Tree::scan(p, &AtomicBool::new(false), &AtomicUsize::new(0));
    let tree = scan(dir.clone()).unwrap();
    assert_eq!(tree.links, 2);
    assert_eq!(
        tree.nodes[0].size,
        fs::metadata(dir.join("a")).unwrap().blocks() * 512
    );
    assert!(scan(dir.join("out")).is_err());

    assert!(recycle_stamp(&dir.join("a")).is_some());
    assert!(recycle_stamp(&dir.join("out")).is_none());
    assert!(recycle_stamp(&dir.join("out/big")).is_none());
    let home = tools::home();
    let exe = std::env::current_exe().unwrap();
    for path in [
        PathBuf::from("/"),
        "/Users".into(),
        "/Applications".into(),
        home.clone(),
        home.join("Library"),
        home.join("Library/Preferences"),
        exe.parent().unwrap().into(),
    ] {
        assert!(recycle_stamp(&path).is_none(), "{}", path.display());
    }
}
