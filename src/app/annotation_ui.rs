use super::{SmartPdfApp, page_placeholder};
use crate::annotations::{Annotation, AnnotationCommand, AnnotationHitGeometry, AnnotationKind};
use crate::text_selection::TextSelection;
use eframe::egui::{
    self, Color32, Context, CursorIcon, DragValue, Event, Id, Modal, PointerButton, Pos2, Rect,
    Response, ScrollArea, Sense, Shape, Stroke, StrokeKind, Ui, Vec2,
};
use egui::load::SizedTexture;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, TryRecvError};

#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub(super) enum AnnotationTool {
    #[default]
    Select,
    Note,
    Rectangle,
    TextSelect,
    Highlight,
    Underline,
    StrikeOut,
    Ink,
    FreeText,
}

impl AnnotationTool {
    fn markup(self) -> Option<AnnotationKind> {
        match self {
            Self::Highlight => Some(AnnotationKind::Highlight),
            Self::Underline => Some(AnnotationKind::Underline),
            Self::StrikeOut => Some(AnnotationKind::StrikeOut),
            _ => None,
        }
    }

    fn selects_text(self) -> bool {
        self == Self::TextSelect || self.markup().is_some()
    }

    fn needs_drag(self) -> bool {
        self.selects_text() || matches!(self, Self::Rectangle | Self::Ink | Self::FreeText)
    }
}

struct AnnotationDrag {
    page: usize,
    start: Pos2,
    ink_points: Vec<Pos2>,
}

pub(super) struct PendingTextSelection {
    path: PathBuf,
    page: usize,
    response: Receiver<Result<TextSelection, String>>,
}

pub(super) struct AnnotationDraft {
    path: PathBuf,
    id: Option<u64>,
    page: usize,
    kind: AnnotationKind,
    bounds: [f32; 4],
    text: String,
    focus_text: bool,
    submitted: bool,
    submission_error: Option<String>,
}

#[derive(Clone)]
pub(super) enum CloseTarget {
    Tab(PathBuf),
    Window,
}

#[derive(Default)]
pub(super) struct AnnotationUi {
    panel_open: bool,
    list_requested_for: Option<PathBuf>,
    tool: AnnotationTool,
    selection: Option<u64>,
    drag: Option<AnnotationDrag>,
    text_selection: Option<TextSelection>,
    pending_text: Option<PendingTextSelection>,
    draft: Option<AnnotationDraft>,
    pub(super) close_target: Option<CloseTarget>,
    pub(super) window_close_allowed: bool,
}

impl AnnotationUi {
    pub(super) fn close_panel(&mut self) {
        self.panel_open = false;
        self.reset_selection();
    }

    pub(super) fn reset_selection(&mut self) {
        self.tool = AnnotationTool::Select;
        self.selection = None;
        self.drag = None;
        self.text_selection = None;
        self.pending_text = None;
        self.list_requested_for = None;
    }

    /// 文字选区使用页面坐标，切视图/布局时可以跨帧保留。
    pub(super) fn take_pdf_text_state(
        &mut self,
    ) -> (Option<TextSelection>, Option<PendingTextSelection>) {
        (self.text_selection.take(), self.pending_text.take())
    }

    pub(super) fn restore_pdf_text_state(
        &mut self,
        selection: Option<TextSelection>,
        pending: Option<PendingTextSelection>,
    ) {
        self.text_selection = selection;
        self.pending_text = pending;
    }

    fn select_tool(&mut self, tool: AnnotationTool) {
        self.tool = tool;
        self.drag = None;
        self.pending_text = None;
        if !tool.selects_text() {
            self.text_selection = None;
        }
    }

    pub(super) fn dialog_open(&self) -> bool {
        self.draft.is_some() || self.close_target.is_some()
    }

    pub(super) fn has_draft_for(&self, path: &std::path::Path) -> bool {
        self.draft.as_ref().is_some_and(|draft| draft.path == path)
    }

    /// 把取出的草稿放回（目标 tab 找不到时避免丢失用户输入）。
    pub(super) fn restore_draft(&mut self, draft: AnnotationDraft) {
        self.draft = Some(draft);
    }

    pub(super) fn finish_draft_submission(&mut self, path: &std::path::Path, error: Option<&str>) {
        let Some(draft) = self
            .draft
            .as_mut()
            .filter(|draft| draft.submitted && draft.path == path)
        else {
            return;
        };
        if let Some(error) = error {
            draft.submitted = false;
            draft.submission_error = Some(error.to_owned());
        } else {
            self.draft = None;
        }
    }
}

fn kind_label(kind: &AnnotationKind) -> &'static str {
    match kind {
        AnnotationKind::Note => "便笺",
        AnnotationKind::Rectangle => "矩形",
        AnnotationKind::Highlight => "高亮",
        AnnotationKind::Underline => "下划线",
        AnnotationKind::StrikeOut => "删除线",
        AnnotationKind::Ink => "自由画笔",
        AnnotationKind::FreeText => "文本框",
    }
}

/// MuPDF uses coordinates relative to the top-left of the rotated crop box.
/// The response rectangle is the full image, including any clipped portion.
pub(super) struct PageCoordinates {
    image: Rect,
    size: Vec2,
}

impl PageCoordinates {
    pub(super) fn new(image: Rect, (width, height): (f32, f32)) -> Option<Self> {
        (image.is_positive()
            && width.is_finite()
            && height.is_finite()
            && width > 0.0
            && height > 0.0)
            .then_some(Self {
                image,
                size: egui::vec2(width, height),
            })
    }

    pub(super) fn to_page(&self, screen: Pos2) -> Pos2 {
        let fraction = (self.image.clamp(screen) - self.image.min) / self.image.size();
        (fraction * self.size).to_pos2()
    }

    fn point_to_screen(&self, point: Pos2) -> Pos2 {
        self.image.min + point.to_vec2() / self.size * self.image.size()
    }

    pub(super) fn to_screen(&self, bounds: [f32; 4]) -> Rect {
        Rect::from_two_pos(
            self.point_to_screen(egui::pos2(bounds[0], bounds[1])),
            self.point_to_screen(egui::pos2(bounds[2], bounds[3])),
        )
    }

    fn quad_to_screen(&self, quad: [f32; 8]) -> Vec<Pos2> {
        // MuPDF 给的是左上、右上、左下、右下，绘制多边形需要顺着轮廓。
        [0, 2, 6, 4]
            .into_iter()
            .map(|i| self.point_to_screen(egui::pos2(quad[i], quad[i + 1])))
            .collect()
    }

    fn note_bounds(&self, position: Pos2) -> [f32; 4] {
        let size = self.size.min(Vec2::splat(24.0));
        let start = position.to_vec2().min(self.size - size);
        [start.x, start.y, start.x + size.x, start.y + size.y]
    }
}

pub(super) fn rectangle_between(a: Pos2, b: Pos2) -> [f32; 4] {
    let rect = Rect::from_two_pos(a, b);
    [rect.min.x, rect.min.y, rect.max.x, rect.max.y]
}

pub(super) fn choose_pdf_copy(source: &Path, title: &str, suffix: &str) -> Option<PathBuf> {
    let stem = source
        .file_stem()
        .and_then(|part| part.to_str())
        .unwrap_or("文档");
    let mut picker = rfd::FileDialog::new()
        .set_title(title)
        .set_file_name(format!("{stem}-{suffix}.pdf"))
        .add_filter("PDF", &["pdf"]);
    if let Some(parent) = source.parent() {
        picker = picker.set_directory(parent);
    }
    let mut path = picker.save_file()?;
    if !path
        .extension()
        .and_then(|ext| ext.to_str())
        .is_some_and(|ext| ext.eq_ignore_ascii_case("pdf"))
    {
        path.set_extension("pdf");
    }
    Some(path)
}

impl SmartPdfApp {
    pub(super) fn toggle_annotations(&mut self, ctx: &Context) {
        if self.annotations.panel_open {
            self.annotations.close_panel();
        } else {
            self.set_annotation_tool(AnnotationTool::Select, ctx);
        }
    }

    pub(super) fn set_annotation_tool(&mut self, tool: AnnotationTool, ctx: &Context) {
        if self.presenting || self.annotations.dialog_open() {
            return;
        }
        let Some(index) = self.active_idx() else {
            self.set_status("请先打开 PDF 文档".to_owned());
            return;
        };
        if !self.tabs[index].supports_annotations() {
            self.set_status("当前文档不可编辑批注".to_owned());
            return;
        }
        self.page_editor.close();
        self.annotations.panel_open = true;
        self.annotations.select_tool(tool);
        self.load_active_annotations(ctx);
        if let Some(kind) = tool.markup() {
            self.apply_text_markup(index, kind, ctx);
        }
    }

    pub(super) fn has_pdf_text_selection(&self) -> bool {
        self.annotations.text_selection.is_some()
    }

    pub(super) fn can_cancel_pdf_gesture(&self) -> bool {
        self.has_pdf_text_selection()
            || self.annotations.pending_text.is_some()
            || self.annotations.drag.is_some()
    }

    pub(super) fn copy_pdf_text(&self, ctx: &Context) {
        if let Some(selection) = &self.annotations.text_selection {
            ctx.copy_text(selection.text.clone());
        }
    }

    pub(super) fn clear_pdf_text_selection(&mut self) {
        self.annotations.text_selection = None;
        self.annotations.pending_text = None;
        self.annotations.drag = None;
    }

    fn apply_text_markup(&mut self, index: usize, kind: AnnotationKind, ctx: &Context) {
        let Some(selection) = &self.annotations.text_selection else {
            return;
        };
        let command = AnnotationCommand::AddMarkup {
            page: selection.page,
            kind,
            quads: selection.quads.clone(),
            text: selection.text.clone(),
        };
        if self.send_annotation_command_to(index, command, ctx) {
            self.annotations.text_selection = None;
        }
    }

    pub(super) fn poll_pdf_text_selection(&mut self, _ctx: &Context) {
        let Some(pending) = self.annotations.pending_text.take() else {
            return;
        };
        let Some(_) = self
            .active_idx()
            .filter(|&index| self.tabs[index].path == pending.path)
        else {
            return;
        };
        let result = match pending.response.try_recv() {
            Ok(result) => result,
            Err(TryRecvError::Empty) => {
                self.annotations.pending_text = Some(pending);
                return;
            }
            Err(TryRecvError::Disconnected) => Err("文字选择请求未完成".to_owned()),
        };
        match result {
            Ok(selection) if selection.page == pending.page => {
                if selection.quads.is_empty() || selection.text.trim().is_empty() {
                    self.set_status("未选中文字。没有文字层的页面可以使用画笔或矩形".to_owned());
                    return;
                }
                self.annotations.text_selection = Some(selection);
            }
            Ok(_) => {}
            Err(error) => self.set_status(error),
        }
    }

    pub(super) fn load_active_annotations(&mut self, ctx: &Context) {
        if !self.annotations.panel_open || self.presenting {
            return;
        }
        let Some(index) = self.active_idx() else {
            return;
        };
        let tab = &mut self.tabs[index];
        if !tab.supports_annotations()
            || tab.annotation_state().is_some()
            || tab.annotation_busy()
            || self.annotations.list_requested_for.as_ref() == Some(&tab.path)
        {
            return;
        }
        self.annotations.list_requested_for = Some(tab.path.clone());
        if let Err(error) = tab.load_annotations(ctx) {
            self.set_status(error);
        }
    }

    pub(super) fn annotation_panel_visible(&self) -> bool {
        self.annotations.panel_open
            && self
                .active_idx()
                .is_some_and(|index| self.tabs[index].supports_annotations())
    }

    pub(super) fn annotation_panel(&mut self, ui: &mut Ui) {
        let Some(index) = self.active_idx() else {
            return;
        };
        let ctx = ui.ctx().clone();
        let mut close = false;
        ui.horizontal(|ui| {
            ui.heading("批注");
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                close = ui.small_button("×").on_hover_text("关闭批注面板").clicked();
            });
        });
        if close {
            self.toggle_annotations(&ctx);
            return;
        }
        let tab = &self.tabs[index];
        let state = tab.annotation_state();
        let busy = tab.annotation_busy();
        let tool = self.annotations.tool;
        let mut requested_tool = None;
        let mut copy = false;
        let mut command = None;
        let mut save = false;
        let mut import = false;
        let mut jump = None;
        let mut edit = None;
        for choices in [
            &[
                (AnnotationTool::Select, "选择批注"),
                (AnnotationTool::Note, "便笺"),
                (AnnotationTool::Rectangle, "矩形"),
                (AnnotationTool::Ink, "画笔"),
                (AnnotationTool::FreeText, "文本框"),
            ][..],
            &[
                (AnnotationTool::TextSelect, "选文字"),
                (AnnotationTool::Highlight, "高亮"),
                (AnnotationTool::Underline, "下划线"),
                (AnnotationTool::StrikeOut, "删除线"),
            ][..],
        ] {
            ui.horizontal_wrapped(|ui| {
                for &(choice, title) in choices {
                    if ui
                        .add_enabled(
                            state.is_some() || choice == AnnotationTool::TextSelect,
                            egui::Button::selectable(tool == choice, title),
                        )
                        .clicked()
                    {
                        requested_tool = Some(choice);
                    }
                }
            });
        }
        match tool {
            AnnotationTool::Note => {
                ui.weak("在页面上点击以添加便笺");
            }
            AnnotationTool::Rectangle => {
                ui.weak("在页面上拖动以绘制矩形");
            }
            AnnotationTool::Ink => {
                ui.weak("按住鼠标在页面上绘制");
            }
            AnnotationTool::FreeText => {
                ui.weak("拖出文本框，再输入文字");
            }
            AnnotationTool::TextSelect => {
                ui.weak("在一页内拖动选中文字");
            }
            AnnotationTool::Highlight | AnnotationTool::Underline | AnnotationTool::StrikeOut => {
                ui.weak("拖动选择要标记的文字");
            }
            AnnotationTool::Select => {}
        }
        if self.annotations.pending_text.is_some() {
            ui.horizontal(|ui| {
                ui.spinner();
                ui.weak("正在选取文字");
            });
        }
        if let Some(selection) = &self.annotations.text_selection {
            ui.horizontal_wrapped(|ui| {
                ui.weak(format!("第 {} 页的选区", selection.page + 1));
                copy = ui.small_button("复制文字").clicked();
            });
        }
        let Some(state) = state else {
            if busy {
                ui.spinner();
                ui.label("正在读取批注…");
            } else {
                ui.label("批注编辑不可用");
                if let Some(error) = self.tabs[index].annotation_error() {
                    ui.colored_label(ui.visuals().error_fg_color, error);
                }
                if ui.button("重试").clicked() {
                    self.annotations.list_requested_for = None;
                    self.load_active_annotations(&ctx);
                }
            }
            if let Some(tool) = requested_tool {
                self.set_annotation_tool(tool, &ctx);
            }
            if copy {
                self.copy_pdf_text(&ctx);
            }
            return;
        };
        ui.horizontal_wrapped(|ui| {
            if ui
                .add_enabled(state.can_undo && !busy, egui::Button::new("撤销"))
                .clicked()
            {
                command = Some(AnnotationCommand::Undo);
            }
            if ui
                .add_enabled(state.can_redo && !busy, egui::Button::new("重做"))
                .clicked()
            {
                command = Some(AnnotationCommand::Redo);
            }
            save = ui
                .add_enabled(!busy, egui::Button::new("另存 PDF…"))
                .clicked();
            import = ui
                .add_enabled(!busy, egui::Button::new("导入 Skim 批注…"))
                .clicked();
        });
        if state.dirty {
            ui.weak("有未保存的修改");
        }
        ui.separator();
        let mut selected = self.annotations.selection;
        if state.items.is_empty() {
            ui.weak("暂无批注");
        } else {
            ui.vertical(|ui| {
                let selected_item = state.items.iter().find(|item| Some(item.id) == selected);
                ui.add_enabled_ui(!busy && selected_item.is_some(), |ui| {
                    ui.horizontal(|ui| {
                        if ui.button("编辑…").clicked() {
                            edit = selected;
                        }
                        if ui.button("删除").clicked() {
                            command = selected.map(|id| AnnotationCommand::Delete { id });
                        }
                    });
                });
                let row_height = ui.spacing().interact_size.y;
                ScrollArea::vertical()
                    .auto_shrink([false, false])
                    .show_rows(ui, row_height, state.items.len(), |ui, rows| {
                        for row in rows {
                            let item = &state.items[row];
                            let label =
                                format!("第 {} 页 · {}", item.page + 1, kind_label(&item.kind));
                            let text = item.text.trim();
                            let label = if text.is_empty() {
                                label
                            } else {
                                format!("{label}　{}", text.lines().next().unwrap_or_default())
                            };
                            let choice = ui.add(
                                egui::Button::selectable(
                                    selected == Some(item.id),
                                    egui::RichText::new(label),
                                )
                                .truncate(),
                            );
                            if choice.clicked() {
                                selected = Some(item.id);
                                jump = Some(item.page);
                            }
                            if !busy && choice.double_clicked() {
                                edit = Some(item.id);
                            }
                        }
                    });
            });
        }
        self.annotations.selection = selected;
        if let Some(tool) = requested_tool {
            self.set_annotation_tool(tool, &ctx);
        }
        if copy {
            self.copy_pdf_text(&ctx);
        }
        if let Some(page) = jump {
            self.goto(page);
        }
        if let Some(id) = edit {
            self.edit_annotation_draft(index, id);
        }
        if let Some(command) = command {
            self.send_annotation_command(command, &ctx);
        }
        if save {
            self.save_annotations(&ctx);
        }
        if import {
            self.import_skim_notes(&ctx);
        }
    }

    pub(super) fn send_annotation_command(&mut self, command: AnnotationCommand, ctx: &Context) {
        if self.annotations.dialog_open() || self.presenting {
            return;
        }
        let Some(index) = self.active_idx() else {
            return;
        };
        self.send_annotation_command_to(index, command, ctx);
    }

    fn send_annotation_command_to(
        &mut self,
        index: usize,
        command: AnnotationCommand,
        ctx: &Context,
    ) -> bool {
        let tab = &mut self.tabs[index];
        if tab.annotation_state().is_none()
            || (tab.annotation_busy()
                && !(tab.writing_ink() && matches!(command, AnnotationCommand::AddInk { .. })))
        {
            self.set_status("请等待当前 PDF 操作完成".to_owned());
            return false;
        }
        match tab.edit_annotation(command, ctx) {
            Ok(()) => true,
            Err(error) => {
                self.set_status(error);
                false
            }
        }
    }

    pub(super) fn save_annotations(&mut self, ctx: &Context) {
        if self.annotations.dialog_open() || self.presenting {
            return;
        }
        let Some(index) = self.active_idx() else {
            self.set_status("没有可另存的 PDF 文档".to_owned());
            return;
        };
        let tab = &mut self.tabs[index];
        if !tab.supports_annotations() {
            self.set_status("当前文档不能另存为 PDF 副本".to_owned());
            return;
        }
        if tab.annotation_busy() {
            self.set_status("请等待当前 PDF 操作完成后再另存".to_owned());
            return;
        }
        let Some(path) = choose_pdf_copy(&tab.path, "另存为 PDF 副本", "副本") else {
            return;
        };
        match tab.save_annotated_pdf(path, ctx) {
            Ok(()) => self.set_status("正在另存 PDF 副本…".to_owned()),
            Err(error) => self.set_status(error),
        }
    }

    pub(super) fn import_skim_notes(&mut self, ctx: &Context) {
        if self.annotations.dialog_open() || self.presenting {
            return;
        }
        let Some(index) = self
            .active_idx()
            .filter(|&i| self.tabs[i].supports_annotations())
        else {
            self.set_status("请先打开与 Skim 批注对应的 PDF".to_owned());
            return;
        };
        let tab = &mut self.tabs[index];
        if tab.annotation_busy() {
            self.set_status("请等待当前 PDF 操作完成后再导入".to_owned());
            return;
        }
        let mut dialog = rfd::FileDialog::new()
            .set_title("选择与当前 PDF 页序和尺寸匹配的 Skim 批注文件")
            .add_filter("Skim 批注", &["skim"]);
        if let Some(parent) = tab.path.parent() {
            dialog = dialog.set_directory(parent);
        }
        let Some(path) = dialog.pick_file() else {
            return;
        };
        match tab.request_skim_import(path, ctx) {
            Ok(()) => {
                self.page_editor.close();
                self.annotations.panel_open = true;
                self.annotations.select_tool(AnnotationTool::Select);
                self.set_status("正在导入 Skim 批注…".to_owned());
            }
            Err(error) => self.set_status(error),
        }
    }

    fn edit_annotation_draft(&mut self, index: usize, id: u64) {
        let tab = &self.tabs[index];
        if tab.annotation_busy() {
            return;
        }
        let Some(item) = tab
            .annotation_state()
            .and_then(|state| state.items.iter().find(|item| item.id == id))
        else {
            return;
        };
        self.annotations.draft = Some(AnnotationDraft {
            path: tab.path.clone(),
            id: Some(item.id),
            page: item.page,
            kind: item.kind,
            bounds: item.edit_bounds(),
            text: item.text.clone(),
            focus_text: true,
            submitted: false,
            submission_error: None,
        });
    }

    pub(super) fn annotated_page(
        &mut self,
        ui: &mut Ui,
        index: usize,
        page: usize,
        zoom: f32,
        size: Vec2,
    ) {
        let Some(texture) = self.tabs[index].display_texture_for(page) else {
            page_placeholder(ui, size, self.tabs[index].page_render_failed(page, zoom));
            return;
        };
        let enabled = self.annotations.panel_open
            && self.tabs[index].supports_annotations()
            && !self.annotations.dialog_open()
            && (self.annotations.tool == AnnotationTool::TextSelect
                || (self.tabs[index].annotation_state().is_some()
                    && (!self.tabs[index].annotation_busy()
                        || (self.annotations.tool == AnnotationTool::Ink
                            && self.tabs[index].writing_ink()))));
        let cropping = self.page_editor.cropping_page(page);
        let crop_enabled = cropping && !self.tabs[index].annotation_busy();
        let sense = if crop_enabled {
            Sense::drag()
        } else if !enabled {
            Sense::hover()
        } else if self.annotations.tool.needs_drag() {
            Sense::drag()
        } else {
            Sense::click()
        };
        let response = ui.add(egui::Image::new(SizedTexture::new(texture, size)).sense(sense));
        if cropping
            && let Some(coords) =
                PageCoordinates::new(response.rect, self.tabs[index].doc.page_size_pt(page))
        {
            self.handle_crop_pointer(ui, &coords, &response);
        } else if self.annotations.panel_open {
            let dimensions = self.tabs[index].doc.page_size_pt(page);
            if let Some(coords) = PageCoordinates::new(response.rect, dimensions) {
                if enabled {
                    self.handle_annotation_pointer(ui, index, page, &coords, &response);
                }
                if let Some(selection) = self
                    .annotations
                    .text_selection
                    .as_ref()
                    .filter(|selection| selection.page == page)
                {
                    let painter = ui.painter().with_clip_rect(response.rect);
                    for quad in &selection.quads {
                        painter.add(Shape::convex_polygon(
                            coords.quad_to_screen(*quad),
                            Color32::from_rgba_unmultiplied(58, 145, 255, 92),
                            Stroke::NONE,
                        ));
                    }
                }
                if let Some(bounds) = self.tabs[index].annotation_state().and_then(|state| {
                    state
                        .items
                        .iter()
                        .find(|item| {
                            item.page == page && Some(item.id) == self.annotations.selection
                        })
                        .map(|item| item.display_rect)
                }) {
                    let bounds = coords.to_screen(bounds);
                    let color = ui.visuals().selection.stroke.color;
                    ui.painter().rect_stroke(
                        bounds.expand(2.0),
                        1.0,
                        Stroke::new(2.0, color),
                        StrokeKind::Outside,
                    );
                }
            }
        }
    }

    fn handle_annotation_pointer(
        &mut self,
        ui: &mut Ui,
        index: usize,
        page: usize,
        coords: &PageCoordinates,
        response: &Response,
    ) {
        let primary = PointerButton::Primary;
        let pointer = response.interact_pointer_pos();
        match self.annotations.tool {
            AnnotationTool::Select => {
                if response.clicked_by(primary) {
                    let hit = pointer
                        .and_then(|point| {
                            let position = coords.to_page(point);
                            let tolerance = 2.0 * coords.size.x / coords.image.width();
                            self.tabs[index]
                                .annotation_state()?
                                .items
                                .iter()
                                .rev()
                                .find(|item| {
                                    item.page == page
                                        && annotation_contains(item, position, tolerance)
                                })
                        })
                        .map(|item| item.id);
                    self.annotations.selection = hit;
                    if response.double_clicked()
                        && let Some(id) = hit
                    {
                        self.edit_annotation_draft(index, id);
                    }
                }
            }
            AnnotationTool::Note => {
                if response.hovered() {
                    ui.ctx().set_cursor_icon(CursorIcon::Crosshair);
                }
                if response.clicked_by(primary)
                    && let Some(point) = pointer
                {
                    self.annotations.draft = Some(AnnotationDraft {
                        path: self.tabs[index].path.clone(),
                        id: None,
                        page,
                        kind: AnnotationKind::Note,
                        bounds: coords.note_bounds(coords.to_page(point)),
                        text: String::new(),
                        focus_text: true,
                        submitted: false,
                        submission_error: None,
                    });
                }
            }
            _ => self.handle_annotation_drag(ui, index, page, coords, response),
        }
    }

    fn handle_annotation_drag(
        &mut self,
        ui: &mut Ui,
        index: usize,
        page: usize,
        coords: &PageCoordinates,
        response: &Response,
    ) {
        let primary = PointerButton::Primary;
        let tool = self.annotations.tool;
        if response.hovered() || response.dragged_by(primary) {
            ui.ctx().set_cursor_icon(if tool.selects_text() {
                CursorIcon::Text
            } else {
                CursorIcon::Crosshair
            });
        }
        let pointer = response.interact_pointer_pos();
        let started = response.drag_started_by(primary);
        if started {
            let origin = ui.input(|input| input.pointer.press_origin());
            if let Some(point) = origin.or(pointer) {
                let start = coords.to_page(point);
                self.annotations.drag = Some(AnnotationDrag {
                    page,
                    start,
                    ink_points: vec![start],
                });
                self.annotations.text_selection = None;
                self.annotations.pending_text = None;
                self.annotations.selection = None;
            }
        }
        // 孤儿清理：drag 只在按住指针期间存在；指针完全空闲（未按住且不在
        // 释放事件帧）时仍残留的 drag 一定是孤儿（如拖拽中切换页面、释放未被
        // 起始页消费），直接清除。注意不能按 drag.page != page 清理——连续视图
        // 下相邻页每帧也进入本处理器，那会误杀进行中的拖拽（P1-1）；释放帧由
        // 起始页的 drag_stopped_by 消费，空闲判定必须排除它。
        let pointer_idle =
            !ui.input(|input| input.pointer.primary_down() || input.pointer.any_released());
        if pointer_idle && self.annotations.drag.is_some() {
            self.annotations.drag = None;
        }
        let Some(drag) = self
            .annotations
            .drag
            .as_mut()
            .filter(|drag| drag.page == page)
        else {
            return;
        };
        let pointer = pointer.or_else(|| ui.input(|input| input.pointer.interact_pos()));
        if tool == AnnotationTool::Ink {
            let released = ui.input(|input| {
                collect_ink_events(&mut drag.ink_points, coords, &input.events, started)
            });
            if !released && let Some(point) = pointer {
                append_ink_point(&mut drag.ink_points, coords.to_page(point));
            }
        }
        if response.drag_stopped_by(primary) {
            let drag = self.annotations.drag.take().unwrap();
            if tool == AnnotationTool::Ink {
                if drag.ink_points.len() >= 2 {
                    let stroke = drag.ink_points.into_iter().map(|p| [p.x, p.y]).collect();
                    self.send_annotation_command_to(
                        index,
                        AnnotationCommand::AddInk {
                            page,
                            strokes: vec![stroke],
                        },
                        ui.ctx(),
                    );
                }
            } else if let Some(point) = pointer {
                let end = coords.to_page(point);
                self.finish_annotation_drag(ui.ctx(), index, page, coords, drag.start, end);
            }
        } else if tool == AnnotationTool::Ink {
            if drag.ink_points.len() >= 2 {
                let points = drag
                    .ink_points
                    .iter()
                    .map(|&point| coords.point_to_screen(point))
                    .collect();
                ui.painter().with_clip_rect(response.rect).add(Shape::line(
                    points,
                    Stroke::new(2.0, Color32::from_rgb(208, 53, 48)),
                ));
            }
        } else if let Some(point) = pointer {
            let start = coords.point_to_screen(drag.start);
            let end = coords.point_to_screen(coords.to_page(point));
            let bounds = Rect::from_two_pos(start, end);
            let painter = ui.painter().with_clip_rect(response.rect);
            if tool.selects_text() {
                painter.line_segment(
                    [start, end],
                    Stroke::new(1.0, Color32::from_rgb(58, 145, 255)),
                );
            } else {
                painter.rect_stroke(
                    bounds,
                    0.0,
                    Stroke::new(2.0, Color32::from_rgb(245, 165, 35)),
                    StrokeKind::Inside,
                );
            }
        }
    }

    fn finish_annotation_drag(
        &mut self,
        ctx: &Context,
        index: usize,
        page: usize,
        coords: &PageCoordinates,
        start: Pos2,
        end: Pos2,
    ) {
        let tool = self.annotations.tool;
        if tool.selects_text() {
            if coords
                .point_to_screen(start)
                .distance(coords.point_to_screen(end))
                < 2.0
            {
                return;
            }
            if let Some(kind) = tool.markup() {
                if let Err(error) =
                    self.tabs[index].mark_text(page, [start.x, start.y], [end.x, end.y], kind, ctx)
                {
                    self.set_status(error);
                }
                return;
            }
            match self.tabs[index].request_text_selection(
                page,
                [start.x, start.y],
                [end.x, end.y],
                ctx,
            ) {
                Ok(response) => {
                    self.annotations.pending_text = Some(PendingTextSelection {
                        path: self.tabs[index].path.clone(),
                        page,
                        response,
                    })
                }
                Err(error) => self.set_status(error),
            }
            return;
        }

        let bounds = rectangle_between(start, end);
        let rect = coords.to_screen(bounds);
        if rect.width() < 4.0 || rect.height() < 4.0 {
            return;
        }
        if tool == AnnotationTool::FreeText {
            self.annotations.draft = Some(AnnotationDraft {
                path: self.tabs[index].path.clone(),
                id: None,
                page,
                kind: AnnotationKind::FreeText,
                bounds,
                text: String::new(),
                focus_text: true,
                submitted: false,
                submission_error: None,
            });
        } else {
            self.send_annotation_command_to(
                index,
                AnnotationCommand::Add {
                    page,
                    kind: AnnotationKind::Rectangle,
                    rect: bounds,
                    text: String::new(),
                },
                ctx,
            );
        }
    }

    pub(super) fn annotation_dialogs(&mut self, ctx: &Context) {
        if let Some(target) = self.annotations.close_target.clone() {
            self.close_annotation_dialog(ctx, target);
            return;
        }
        let Some(mut draft) = self.annotations.draft.take() else {
            return;
        };
        let Some(index) = self.tabs.iter().position(|tab| tab.path == draft.path) else {
            // 对应 tab 已关闭/路径变化：把草稿放回去，别静默丢弃用户输入。
            self.annotations.restore_draft(draft);
            return;
        };
        let (page_width, page_height) = self.tabs[index].doc.page_size_pt(draft.page);
        let busy = self.tabs[index].annotation_busy();
        let title = if draft.id.is_some() {
            "编辑批注"
        } else if draft.kind == AnnotationKind::FreeText {
            "添加文本框"
        } else {
            "添加便笺"
        };
        let result = Modal::new(Id::new("annotation-editor")).show(ctx, |ui| {
            ui.set_width(300.0);
            ui.heading(title);
            if draft.submitted {
                ui.spinner();
                ui.label("正在应用批注…");
                return (false, false);
            }
            if let Some(error) = &draft.submission_error {
                ui.colored_label(ui.visuals().error_fg_color, error);
            }
            ui.label(format!(
                "第 {} 页 · {}",
                draft.page + 1,
                kind_label(&draft.kind)
            ));
            let text = ui.add(
                egui::TextEdit::multiline(&mut draft.text)
                    .hint_text("批注文字")
                    .desired_width(f32::INFINITY)
                    .desired_rows(4),
            );
            if draft.focus_text {
                text.request_focus();
                draft.focus_text = false;
            }
            if draft.id.is_some()
                && matches!(
                    draft.kind,
                    AnnotationKind::Note | AnnotationKind::Rectangle | AnnotationKind::FreeText
                )
            {
                let [mut x, mut y, right, bottom] = draft.bounds;
                let mut width = (right - x).max(1.0);
                let mut height = (bottom - y).max(1.0);
                ui.label("位置和尺寸（pt）");
                let position_changed = ui
                    .horizontal(|ui| {
                        let x_changed = ui
                            .add(
                                DragValue::new(&mut x)
                                    .prefix("X ")
                                    .range(0.0..=(page_width - 1.0).max(0.0))
                                    .clamp_existing_to_range(false),
                            )
                            .changed();
                        let y_changed = ui
                            .add(
                                DragValue::new(&mut y)
                                    .prefix("Y ")
                                    .range(0.0..=(page_height - 1.0).max(0.0))
                                    .clamp_existing_to_range(false),
                            )
                            .changed();
                        x_changed || y_changed
                    })
                    .inner;
                let size_changed = ui
                    .horizontal(|ui| {
                        let width_changed = ui
                            .add(
                                DragValue::new(&mut width)
                                    .prefix("宽 ")
                                    .range(1.0..=(page_width - x).max(1.0))
                                    .clamp_existing_to_range(false),
                            )
                            .changed();
                        let height_changed = ui
                            .add(
                                DragValue::new(&mut height)
                                    .prefix("高 ")
                                    .range(1.0..=(page_height - y).max(1.0))
                                    .clamp_existing_to_range(false),
                            )
                            .changed();
                        width_changed || height_changed
                    })
                    .inner;
                // 只修改文字时保留 PDF 中原有的边界，包括超出裁剪框的部分。
                if position_changed || size_changed {
                    draft.bounds = fit_bounds(x, y, width, height, page_width, page_height);
                }
            }
            ui.horizontal(|ui| {
                let cancel = ui.button("取消").clicked();
                let valid = draft.bounds[2] > draft.bounds[0]
                    && draft.bounds[3] > draft.bounds[1]
                    && (draft.id.is_some() || !draft.text.trim().is_empty());
                let apply = ui
                    .add_enabled(valid && !busy, egui::Button::new("应用"))
                    .clicked();
                (cancel, apply)
            })
            .inner
        });
        let (cancel, apply) = result.inner;
        if !draft.submitted
            && (cancel
                || (result.is_top_modal
                    && ctx.input_mut(|input| {
                        input.consume_key(egui::Modifiers::NONE, egui::Key::Escape)
                    })))
        {
            return;
        }
        if apply {
            let command = match draft.id {
                Some(id) => AnnotationCommand::Update {
                    id,
                    rect: draft.bounds,
                    text: draft.text.clone(),
                },
                None => AnnotationCommand::Add {
                    page: draft.page,
                    kind: draft.kind,
                    rect: draft.bounds,
                    text: draft.text.clone(),
                },
            };
            if self.send_annotation_command_to(index, command, ctx) {
                draft.submitted = true;
                draft.submission_error = None;
            }
        }
        self.annotations.draft = Some(draft);
    }

    pub(super) fn request_quit(&mut self, ctx: &Context) {
        if self.annotations.window_close_allowed {
            return;
        }
        if self.tabs.iter().any(|tab| tab.annotation_busy()) {
            self.set_status("请等待当前 PDF 操作完成后再退出".to_owned());
        } else if self
            .tabs
            .iter()
            .any(|tab| tab.annotation_state().is_some_and(|state| state.dirty))
            || self.annotations.draft.is_some()
        {
            self.annotations.close_target = Some(CloseTarget::Window);
        } else {
            ctx.send_viewport_cmd(egui::ViewportCommand::Close);
        }
    }

    pub(super) fn check_viewport_close(&mut self, ctx: &Context) {
        if !self.annotations.window_close_allowed
            && ctx.input(|input| input.viewport().close_requested())
            && (self.annotations.draft.is_some()
                || self.tabs.iter().any(|tab| {
                    tab.annotation_busy() || tab.annotation_state().is_some_and(|state| state.dirty)
                }))
        {
            ctx.send_viewport_cmd(egui::ViewportCommand::CancelClose);
            self.request_quit(ctx);
        }
    }

    fn close_annotation_dialog(&mut self, ctx: &Context, target: CloseTarget) {
        let result = Modal::new(Id::new("unsaved-annotations")).show(ctx, |ui| {
            ui.set_width(320.0);
            ui.heading("PDF 修改尚未保存");
            match &target {
                CloseTarget::Tab(_) => ui.label("关闭会丢失该标签页未保存的修改。"),
                CloseTarget::Window => ui.label("退出会丢失所有未保存的修改。"),
            };
            ui.horizontal(|ui| {
                let cancel = ui.button("返回").clicked();
                let discard = ui.button("放弃并关闭").clicked();
                (cancel, discard)
            })
            .inner
        });
        let (cancel, discard) = result.inner;
        if cancel || result.should_close() {
            self.annotations.close_target = None;
        } else if discard {
            self.annotations.close_target = None;
            match target {
                CloseTarget::Tab(path) => {
                    if self.annotations.has_draft_for(&path) {
                        self.annotations.draft = None;
                    }
                    if let Some(index) = self.tabs.iter().position(|tab| tab.path == path) {
                        self.close_tab_now(index);
                    }
                }
                CloseTarget::Window => {
                    self.annotations.window_close_allowed = true;
                    ctx.send_viewport_cmd(egui::ViewportCommand::Close);
                }
            }
        }
    }
}

fn fit_bounds(x: f32, y: f32, width: f32, height: f32, w: f32, h: f32) -> [f32; 4] {
    let width = width.min(w);
    let height = height.min(h);
    let x = x.clamp(0.0, w - width);
    let y = y.clamp(0.0, h - height);
    [x, y, x + width, y + height]
}

fn collect_ink_events(
    points: &mut Vec<Pos2>,
    coords: &PageCoordinates,
    events: &[Event],
    started: bool,
) -> bool {
    // 只记录按下到释放之间的移动；一帧内的多个点也保留，以免笔迹拐角变直。
    let mut recording = !started
        || !events.iter().any(|event| {
            matches!(
                event,
                Event::PointerButton {
                    button: PointerButton::Primary,
                    pressed: true,
                    ..
                }
            )
        });
    for event in events {
        match event {
            Event::PointerButton {
                button: PointerButton::Primary,
                pressed: true,
                ..
            } => {
                recording = true;
            }
            Event::PointerMoved(point) if recording => {
                append_ink_point(points, coords.to_page(*point));
            }
            Event::PointerButton {
                button: PointerButton::Primary,
                pressed: false,
                pos,
                ..
            } if recording => {
                append_ink_point(points, coords.to_page(*pos));
                return true;
            }
            _ => {}
        }
    }
    false
}

fn append_ink_point(points: &mut Vec<Pos2>, point: Pos2) {
    if points
        .last()
        .is_none_or(|last| last.distance_sq(point) >= 0.04)
    {
        points.push(point);
    }
}

fn annotation_contains(annotation: &Annotation, point: Pos2, tolerance: f32) -> bool {
    match &annotation.hit_geometry {
        AnnotationHitGeometry::Bounds => {
            let [x0, y0, x1, y1] = annotation.display_rect;
            Rect::from_two_pos(egui::pos2(x0, y0), egui::pos2(x1, y1)).contains(point)
        }
        AnnotationHitGeometry::Quads(quads) => quads.iter().any(|&quad| quad_contains(quad, point)),
        AnnotationHitGeometry::Ink { strokes, radius } => {
            let radius_sq = (radius + tolerance).powi(2);
            strokes.iter().any(|stroke| {
                if let [[x, y]] = stroke.as_slice() {
                    return point.distance_sq(egui::pos2(*x, *y)) <= radius_sq;
                }
                stroke.windows(2).any(|pair| {
                    let start = egui::pos2(pair[0][0], pair[0][1]);
                    let edge = egui::pos2(pair[1][0], pair[1][1]) - start;
                    let length_sq = edge.length_sq();
                    let fraction = if length_sq == 0.0 {
                        0.0
                    } else {
                        ((point - start).dot(edge) / length_sq).clamp(0.0, 1.0)
                    };
                    point.distance_sq(start + fraction * edge) <= radius_sq
                })
            })
        }
    }
}

fn quad_contains(quad: [f32; 8], point: Pos2) -> bool {
    // The QuadPoints array lists left/right pairs. Walk the perimeter instead.
    let corners = [0, 2, 6, 4].map(|i| egui::pos2(quad[i], quad[i + 1]));
    let mut positive = false;
    let mut negative = false;
    for (start, end) in corners.into_iter().zip(corners.into_iter().cycle().skip(1)) {
        let edge = end - start;
        let delta = point - start;
        let cross = edge.x * delta.y - edge.y * delta.x;
        positive |= cross > 0.0;
        negative |= cross < 0.0;
    }
    positive != negative
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn moving_to_edge_preserves_size() {
        assert_eq!(
            fit_bounds(450., 290., 200., 50., 500., 300.),
            [300., 250., 500., 300.]
        );
    }

    #[test]
    fn markup_and_ink_hit_their_shapes_and_ignore_gaps() {
        let mut annotation = Annotation {
            id: 1,
            page: 0,
            kind: AnnotationKind::Highlight,
            rect: [0.0, 0.0, 80.0, 80.0],
            display_rect: [0.0, 0.0, 80.0, 80.0],
            hit_geometry: AnnotationHitGeometry::Quads(
                [
                    [30.0, 10.0, 80.0, 20.0, 30.0, 20.0, 80.0, 30.0],
                    [0.0, 60.0, 40.0, 60.0, 0.0, 70.0, 40.0, 70.0],
                ]
                .into(),
            ),
            text: String::new(),
        };
        let contains = |a: &Annotation, x, y| annotation_contains(a, egui::pos2(x, y), 2.0);
        assert!(contains(&annotation, 50.0, 20.0));
        assert!(!contains(&annotation, 70.0, 11.0));
        assert!(!contains(&annotation, 20.0, 38.0));
        assert!(contains(&annotation, 20.0, 65.0));

        annotation.kind = AnnotationKind::Ink;
        annotation.hit_geometry = AnnotationHitGeometry::Ink {
            strokes: [
                vec![[0.0, 0.0], [30.0, 30.0]],
                vec![[60.0, 60.0], [80.0, 80.0]],
            ]
            .into(),
            radius: 1.0,
        };
        assert!(contains(&annotation, 12.0, 14.0));
        assert!(!contains(&annotation, 45.0, 45.0));
        assert!(!contains(&annotation, 20.0, 25.0));
    }

    #[test]
    fn freehand_keeps_intermediate_points_between_press_and_release() {
        let image = Rect::from_min_size(Pos2::ZERO, egui::vec2(100.0, 200.0));
        let page = PageCoordinates::new(image, (200.0, 400.0)).unwrap();
        let start = egui::pos2(10.0, 10.0);
        let corner = egui::pos2(20.0, 20.0);
        let end = egui::pos2(30.0, 10.0);
        let button = |pos, pressed| Event::PointerButton {
            pos,
            button: PointerButton::Primary,
            pressed,
            modifiers: egui::Modifiers::NONE,
        };
        let mut points = vec![page.to_page(start)];
        let ended = collect_ink_events(
            &mut points,
            &page,
            &[
                Event::PointerMoved(egui::pos2(2.0, 5.0)),
                button(start, true),
                Event::PointerMoved(start),
                Event::PointerMoved(corner),
                button(end, false),
                Event::PointerMoved(egui::pos2(40.0, 70.0)),
            ],
            true,
        );
        assert!(ended);
        assert_eq!(
            points,
            [page.to_page(start), page.to_page(corner), page.to_page(end)]
        );
    }

    #[test]
    fn failed_submission_keeps_the_note_text_until_success() {
        let path = PathBuf::from("document.pdf");
        let mut ui = AnnotationUi {
            draft: Some(AnnotationDraft {
                path: path.clone(),
                id: None,
                page: 0,
                kind: AnnotationKind::Note,
                bounds: [10.0, 10.0, 34.0, 34.0],
                text: "需要保留的便笺".to_owned(),
                focus_text: false,
                submitted: true,
                submission_error: None,
            }),
            ..Default::default()
        };

        ui.finish_draft_submission(&path, Some("批注写入失败"));
        let draft = ui.draft.as_mut().unwrap();
        assert_eq!(draft.text, "需要保留的便笺");
        assert_eq!(draft.submission_error.as_deref(), Some("批注写入失败"));
        assert!(!draft.submitted);

        draft.submitted = true;
        ui.finish_draft_submission(&path, None);
        assert!(ui.draft.is_none());
    }

    #[test]
    fn pointer_mapping_uses_scaled_page_position_and_clamps_at_the_edges() {
        let image = Rect::from_min_size(egui::pos2(-40.0, 25.0), egui::vec2(300.0, 600.0));
        let page = PageCoordinates::new(image, (600.0, 1200.0)).unwrap();
        let point = page.to_page(egui::pos2(110.0, 325.0));
        assert_eq!(point, egui::pos2(300.0, 600.0));
        assert_eq!(
            page.to_page(egui::pos2(500.0, 1000.0)),
            egui::pos2(600.0, 1200.0)
        );
        assert_eq!(page.to_screen([0.0, 0.0, 600.0, 1200.0]), image);
    }

    #[test]
    fn new_note_stays_inside_the_cropped_page_and_reverse_drag_normalizes() {
        let image = Rect::from_min_size(Pos2::ZERO, egui::vec2(300.0, 600.0));
        let page = PageCoordinates::new(image, (600.0, 1200.0)).unwrap();
        assert_eq!(
            page.note_bounds(egui::pos2(599.0, 1199.0)),
            [576.0, 1176.0, 600.0, 1200.0]
        );
        assert_eq!(
            rectangle_between(egui::pos2(40.0, 60.0), egui::pos2(20.0, 30.0)),
            [20.0, 30.0, 40.0, 60.0]
        );
    }
}
