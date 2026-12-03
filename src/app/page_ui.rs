use std::collections::BTreeSet;
use std::path::PathBuf;

use eframe::egui::{
    self, Color32, Context, CursorIcon, DragValue, Modifiers, PointerButton, Pos2, Rect, Response,
    ScrollArea, Stroke, StrokeKind, Ui,
};

use super::SmartPdfApp;
use super::annotation_ui::{PageCoordinates, choose_pdf_copy, rectangle_between};
use crate::annotations::AnnotationCommand;
use crate::page_edit::PageEdit;

pub(super) struct PageEditor {
    pub(super) open: bool,
    load_requested_for: Option<PathBuf>,
    selected: BTreeSet<usize>,
    anchor: usize,
    move_target: usize,
    crop: Option<CropSelection>,
}

struct CropSelection {
    page: usize,
    start: Option<Pos2>,
    bounds: Option<[f32; 4]>,
}

impl Default for PageEditor {
    fn default() -> Self {
        Self {
            open: false,
            load_requested_for: None,
            selected: BTreeSet::new(),
            anchor: 0,
            move_target: 1,
            crop: None,
        }
    }
}

impl PageEditor {
    pub(super) fn activate_tab(&mut self, page: usize) {
        self.load_requested_for = None;
        self.select_only(page);
    }

    pub(super) fn close(&mut self) {
        self.open = false;
        self.crop = None;
    }

    pub(super) fn select_only(&mut self, page: usize) {
        self.selected.clear();
        self.selected.insert(page);
        self.anchor = page;
        self.move_target = page + 1;
        self.crop = None;
    }

    pub(super) fn remap_selection(&mut self, mapping: &[Option<usize>], current: usize) {
        let new_page = |page: usize| mapping.get(page).copied().flatten();
        self.selected = self
            .selected
            .iter()
            .filter_map(|&page| new_page(page))
            .collect();
        if let Some(&first) = self.selected.first() {
            self.anchor = new_page(self.anchor).unwrap_or(current);
            self.move_target = first + 1;
            self.cancel_crop();
        } else {
            self.select_only(current);
        }
    }

    pub(super) fn is_selected(&self, page: usize) -> bool {
        self.open && self.selected.contains(&page)
    }

    pub(super) fn select_from_preview(&mut self, page: usize, modifiers: Modifiers) {
        if !self.open {
            return;
        }
        if self.crop.as_ref().is_some_and(|crop| crop.page == page) {
            return;
        }
        self.crop = None;
        if modifiers.shift {
            if !modifiers.command {
                self.selected.clear();
            }
            self.selected
                .extend(self.anchor.min(page)..=self.anchor.max(page));
        } else if modifiers.command {
            self.toggle_page(page);
        } else {
            self.select_only(page);
        }
    }

    fn toggle_page(&mut self, page: usize) {
        if !self.selected.remove(&page) {
            self.selected.insert(page);
        }
        self.anchor = page;
        self.crop = None;
    }

    pub(super) fn crop_active(&self) -> bool {
        self.crop.is_some()
    }

    pub(super) fn cancel_crop(&mut self) {
        self.crop = None;
    }

    pub(super) fn cropping_page(&self, page: usize) -> bool {
        self.crop.as_ref().is_some_and(|crop| crop.page == page)
    }
}

fn reordered_pages(count: usize, selected: &BTreeSet<usize>, target: usize) -> Vec<usize> {
    let mut order: Vec<_> = (0..count).filter(|page| !selected.contains(page)).collect();
    let index = target.saturating_sub(1).min(order.len());
    order.splice(index..index, selected.iter().copied());
    order
}

impl SmartPdfApp {
    pub(super) fn toggle_page_editor(&mut self, ctx: &Context) {
        if self.presenting || self.annotations.dialog_open() {
            return;
        }
        if self.page_editor.open {
            self.page_editor.close();
            return;
        }
        let Some(index) = self.active_idx() else {
            self.set_status("请先打开 PDF 文档".to_owned());
            return;
        };
        if !self.tabs[index].supports_annotations() {
            self.set_status("当前文档不支持编辑页面".to_owned());
            return;
        }
        self.annotations.close_panel();
        self.page_editor.open = true;
        self.page_editor.activate_tab(self.tabs[index].page);
        self.load_active_page_editor(ctx);
    }

    pub(super) fn page_editor_visible(&self) -> bool {
        self.page_editor.open
            && self
                .active_idx()
                .is_some_and(|index| self.tabs[index].supports_annotations())
    }

    pub(super) fn load_active_page_editor(&mut self, ctx: &Context) {
        if !self.page_editor_visible() || self.presenting {
            return;
        }
        let Some(index) = self.active_idx() else {
            return;
        };
        let tab = &mut self.tabs[index];
        if tab.annotation_state().is_some()
            || tab.annotation_busy()
            || self.page_editor.load_requested_for.as_ref() == Some(&tab.path)
        {
            return;
        }
        self.page_editor.load_requested_for = Some(tab.path.clone());
        if let Err(error) = tab.load_annotations(ctx) {
            self.set_status(error);
        }
    }

    pub(super) fn page_editor_panel(&mut self, ui: &mut Ui) {
        let Some(index) = self.active_idx() else {
            return;
        };
        let ctx = ui.ctx().clone();
        let mut close = false;
        ui.horizontal(|ui| {
            ui.heading("整理页面");
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                close = ui.small_button("×").on_hover_text("关闭页面面板").clicked();
            });
        });
        if close {
            self.page_editor.close();
            return;
        }
        let tab = &self.tabs[index];
        let busy = tab.annotation_busy();
        let Some(state) = tab.annotation_state() else {
            if busy {
                ui.horizontal(|ui| {
                    ui.spinner();
                    ui.weak("正在读取 PDF…");
                });
            } else {
                ui.label("当前 PDF 的页面编辑不可用");
                if ui.button("重试").clicked() {
                    self.page_editor.load_requested_for = None;
                    self.load_active_page_editor(&ctx);
                }
            }
            return;
        };
        let current = tab.page;
        let count = tab.doc.page_count;
        let mut history = None;
        let mut save = false;
        ui.horizontal_wrapped(|ui| {
            if ui
                .add_enabled(!busy && state.can_undo, egui::Button::new("撤销"))
                .clicked()
            {
                history = Some(AnnotationCommand::Undo);
            }
            if ui
                .add_enabled(!busy && state.can_redo, egui::Button::new("重做"))
                .clicked()
            {
                history = Some(AnnotationCommand::Redo);
            }
            save = ui
                .add_enabled(!busy, egui::Button::new("另存 PDF…"))
                .clicked();
        });
        if let Some(command) = history {
            self.page_editor.cancel_crop();
            self.send_annotation_command(command, &ctx);
            return;
        }
        if save {
            self.save_annotations(&ctx);
            return;
        }
        if busy {
            ui.horizontal(|ui| {
                ui.spinner();
                ui.weak("正在处理 PDF…");
            });
        } else if state.dirty {
            ui.weak("有未保存的修改");
        }
        ui.separator();
        if self.page_editor.crop_active() {
            self.crop_controls(ui, index, busy);
        } else {
            self.page_controls(ui, index, current, count, busy);
        }
        ui.separator();
        let row_height = ui.spacing().interact_size.y;
        let mut jump = None;
        ScrollArea::vertical()
            .id_salt(("page-editor-list", self.tabs[index].path.clone()))
            .auto_shrink([false, false])
            .show_rows(ui, row_height, count, |ui, rows| {
                for page in rows {
                    ui.horizontal(|ui| {
                        let mut selected = self.page_editor.is_selected(page);
                        if ui
                            .add_enabled(!busy, egui::Checkbox::without_text(&mut selected))
                            .on_hover_text("选择页面以编辑")
                            .changed()
                        {
                            self.page_editor.toggle_page(page);
                            if selected {
                                jump = Some(page);
                            }
                        }
                        if ui
                            .add_enabled(
                                !busy,
                                egui::Button::selectable(
                                    page == current,
                                    format!("第 {} 页", page + 1),
                                ),
                            )
                            .clicked()
                        {
                            self.page_editor
                                .select_from_preview(page, ui.input(|i| i.modifiers));
                            jump = Some(page);
                        }
                    });
                }
            });
        if let Some(page) = jump {
            self.goto(page);
        }
    }

    fn page_controls(
        &mut self,
        ui: &mut Ui,
        index: usize,
        current: usize,
        count: usize,
        busy: bool,
    ) {
        let ctx = ui.ctx().clone();
        let mut edit = None;
        let mut crop = false;
        let mut extract = false;
        let mut merge = false;
        ui.add_enabled_ui(!busy, |ui| {
            ui.horizontal_wrapped(|ui| {
                if ui.small_button("当前页").clicked() {
                    self.page_editor.select_only(current);
                }
                if ui.small_button("全选").clicked() {
                    self.page_editor.selected = (0..count).collect();
                }
                ui.label(format!("已选 {} 页", self.page_editor.selected.len()));
            });
            let selected = self.page_editor.selected.len();
            ui.horizontal_wrapped(|ui| {
                for (clockwise, label) in [(false, "左转 90°"), (true, "右转 90°")] {
                    if ui
                        .add_enabled(selected != 0, egui::Button::new(label))
                        .clicked()
                    {
                        edit = Some(PageEdit::Rotate {
                            pages: self.page_editor.selected.iter().copied().collect(),
                            clockwise,
                        });
                    }
                }
                crop = ui
                    .add_enabled(selected == 1, egui::Button::new("裁剪…"))
                    .on_hover_text("调整页面可见范围，裁剪框外的内容仍保留在 PDF 中")
                    .clicked();
            });
            ui.add_enabled_ui(selected > 0 && selected < count, |ui| {
                ui.horizontal(|ui| {
                    let last = (count + 1).saturating_sub(selected).max(1);
                    self.page_editor.move_target = self.page_editor.move_target.clamp(1, last);
                    if ui
                        .button("移至")
                        .on_hover_text("按原顺序将所选页面移到指定页码")
                        .clicked()
                    {
                        let order = reordered_pages(
                            count,
                            &self.page_editor.selected,
                            self.page_editor.move_target,
                        );
                        if order.iter().copied().ne(0..count) {
                            edit = Some(PageEdit::Reorder { order });
                        }
                    }
                    ui.add(
                        DragValue::new(&mut self.page_editor.move_target)
                            .range(1..=last)
                            .prefix("第 ")
                            .suffix(" 页"),
                    );
                });
            });
            ui.horizontal_wrapped(|ui| {
                if ui
                    .add_enabled(
                        selected > 0 && selected < count,
                        egui::Button::new("删除所选"),
                    )
                    .clicked()
                {
                    edit = Some(PageEdit::Delete {
                        pages: self.page_editor.selected.iter().copied().collect(),
                    });
                }
                extract = ui
                    .add_enabled(selected > 0, egui::Button::new("提取所选…"))
                    .clicked();
                merge = ui
                    .button("合并 PDF…")
                    .on_hover_text("将另一份 PDF 添加到末尾")
                    .clicked();
            });
        });
        if let Some(edit) = edit {
            self.submit_page_edit(index, edit, &ctx);
        } else if crop {
            if let Some(&page) = self.page_editor.selected.first() {
                self.page_editor.crop = Some(CropSelection {
                    page,
                    start: None,
                    bounds: None,
                });
                self.goto(page);
            }
        } else if extract {
            self.extract_selected_pages(index, &ctx);
        } else if merge {
            self.merge_pdf_at_end(index, &ctx);
        }
    }

    fn crop_controls(&mut self, ui: &mut Ui, index: usize, busy: bool) {
        let Some(crop) = &self.page_editor.crop else {
            return;
        };
        let page = crop.page;
        let bounds = crop.bounds;
        ui.label(format!("在第 {} 页拖出要保留的区域", page + 1));
        let mut apply = false;
        let mut cancel = false;
        ui.horizontal_wrapped(|ui| {
            apply = ui
                .add_enabled(!busy && bounds.is_some(), egui::Button::new("应用裁剪"))
                .clicked();
            cancel = ui.button("取消").clicked();
        });
        if cancel {
            self.page_editor.cancel_crop();
        } else if apply {
            if let Some(rect) = bounds {
                self.submit_page_edit(index, PageEdit::Crop { page, rect }, ui.ctx());
            }
        }
    }

    pub(super) fn handle_crop_pointer(
        &mut self,
        ui: &mut Ui,
        coords: &PageCoordinates,
        response: &Response,
    ) {
        let Some(crop) = self.page_editor.crop.as_mut() else {
            return;
        };
        let primary = PointerButton::Primary;
        if response.hovered() || response.dragged_by(primary) {
            ui.ctx().set_cursor_icon(CursorIcon::Crosshair);
        }
        let pointer = response
            .interact_pointer_pos()
            .or_else(|| ui.input(|i| i.pointer.interact_pos()));
        if response.drag_started_by(primary) {
            crop.start = ui
                .input(|i| i.pointer.press_origin())
                .or(pointer)
                .map(|origin| coords.to_page(origin));
            crop.bounds = None;
        }
        let live_bounds = crop
            .start
            .zip(pointer)
            .map(|(start, end)| rectangle_between(start, coords.to_page(end)));
        if response.drag_stopped_by(primary) {
            crop.start = None;
            crop.bounds = live_bounds
                .filter(|bounds| bounds[2] - bounds[0] >= 1.0 && bounds[3] - bounds[1] >= 1.0);
        }
        let Some(bounds) = live_bounds.or(crop.bounds) else {
            return;
        };
        let bounds = coords.to_screen(bounds);
        let image = response.rect;
        let painter = ui.painter().with_clip_rect(image);
        let shade = Color32::from_black_alpha(112);
        for mask in [
            Rect::from_min_max(image.min, egui::pos2(image.right(), bounds.top())),
            Rect::from_min_max(egui::pos2(image.left(), bounds.bottom()), image.max),
            Rect::from_min_max(egui::pos2(image.left(), bounds.top()), bounds.left_bottom()),
            Rect::from_min_max(
                bounds.right_top(),
                egui::pos2(image.right(), bounds.bottom()),
            ),
        ] {
            painter.rect_filled(mask, 0.0, shade);
        }
        painter.rect_stroke(
            bounds,
            0.0,
            Stroke::new(2.0, Color32::from_rgb(60, 157, 255)),
            StrokeKind::Inside,
        );
    }

    fn submit_page_edit(&mut self, index: usize, edit: PageEdit, ctx: &Context) {
        match self.tabs[index].request_page_edit(edit, ctx) {
            Ok(()) => self.set_status("正在编辑页面…".to_owned()),
            Err(error) => self.set_status(error),
        }
    }

    fn extract_selected_pages(&mut self, index: usize, ctx: &Context) {
        let Some(path) = choose_pdf_copy(&self.tabs[index].path, "提取页面到 PDF", "提取")
        else {
            return;
        };
        let pages = self.page_editor.selected.iter().copied().collect();
        match self.tabs[index].request_extract_pages(pages, path, ctx) {
            Ok(()) => self.set_status("正在提取页面…".to_owned()),
            Err(error) => self.set_status(error),
        }
    }

    fn merge_pdf_at_end(&mut self, index: usize, ctx: &Context) {
        let mut picker = rfd::FileDialog::new()
            .set_title("选择要合并到末尾的 PDF")
            .add_filter("PDF", &["pdf"]);
        if let Some(folder) = self.tabs[index].path.parent() {
            picker = picker.set_directory(folder);
        }
        let Some(path) = picker.pick_file() else {
            return;
        };
        let end = self.tabs[index].doc.page_count;
        match self.tabs[index].request_merge_pdf(path, end, ctx) {
            Ok(()) => self.set_status("正在合并 PDF…".to_owned()),
            Err(error) => self.set_status(error),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn moves_selected_pages_as_an_ordered_group() {
        let selected = BTreeSet::from([0, 2]);
        assert_eq!(reordered_pages(5, &selected, 3), [1, 3, 0, 2, 4]);
        assert_eq!(reordered_pages(5, &selected, 4), [1, 3, 4, 0, 2]);
        assert_eq!(reordered_pages(5, &selected, 1), [0, 2, 1, 3, 4]);
    }

    #[test]
    fn thumbnail_selection_supports_ranges_and_selecting_nonadjacent_pages() {
        let mut editor = PageEditor {
            open: true,
            ..PageEditor::default()
        };
        editor.activate_tab(2);
        editor.select_from_preview(4, Modifiers::SHIFT);
        assert_eq!(editor.selected, BTreeSet::from([2, 3, 4]));
        editor.select_from_preview(0, Modifiers::COMMAND);
        editor.select_from_preview(3, Modifiers::COMMAND);
        assert_eq!(editor.selected, BTreeSet::from([0, 2, 4]));
        editor.select_from_preview(1, Modifiers::NONE);
        assert_eq!(editor.selected, BTreeSet::from([1]));
    }

    #[test]
    fn selection_follows_reordered_pages_and_falls_back_after_deletion() {
        let mut editor = PageEditor {
            selected: BTreeSet::from([1, 3]),
            anchor: 1,
            ..PageEditor::default()
        };
        editor.remap_selection(&[Some(1), Some(3), Some(0), Some(2)], 3);
        assert_eq!(editor.selected, BTreeSet::from([2, 3]));
        assert_eq!(editor.anchor, 3);
        editor.remap_selection(&[Some(0), Some(1), None, None], 1);
        assert_eq!(editor.selected, BTreeSet::from([1]));
        assert_eq!(editor.anchor, 1);
    }

    #[test]
    fn crop_drag_keeps_the_rect_inside_the_page_and_can_be_cancelled() {
        let mut app = SmartPdfApp::empty(None);
        app.page_editor.crop = Some(CropSelection {
            page: 0,
            start: None,
            bounds: None,
        });
        let ctx = Context::default();
        let image = Rect::from_min_max(egui::pos2(50.0, 50.0), egui::pos2(150.0, 250.0));
        let coords = PageCoordinates::new(image, (200.0, 400.0)).unwrap();
        let start = egui::pos2(125.0, 125.0);
        let end = egui::pos2(25.0, 75.0);
        let press = |pos, pressed| egui::Event::PointerButton {
            pos,
            button: PointerButton::Primary,
            pressed,
            modifiers: Modifiers::NONE,
        };
        for events in [
            vec![egui::Event::PointerMoved(start)],
            vec![press(start, true)],
            vec![egui::Event::PointerMoved(end)],
            vec![press(end, false)],
        ] {
            let input = egui::RawInput {
                screen_rect: Some(Rect::from_min_max(Pos2::ZERO, egui::pos2(300.0, 300.0))),
                events,
                ..Default::default()
            };
            let mut output = ctx.run_ui(input, |ui| {
                let response = ui.interact(image, ui.id().with("crop-test"), egui::Sense::drag());
                app.handle_crop_pointer(ui, &coords, &response);
            });
            output.textures_delta.clear();
        }
        assert_eq!(
            app.page_editor.crop.as_ref().unwrap().bounds,
            Some([0.0, 50.0, 150.0, 150.0]),
        );
        app.page_editor.cancel_crop();
        assert!(!app.page_editor.crop_active());
    }
}
