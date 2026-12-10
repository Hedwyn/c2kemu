// ImPlot entry points that zgui does not wrap: linked axes, drag lines, plot limits, Y axis gestures, infinite lines and the
// plot drop target. Compiled into zgui's `imgui` module (same headers and macros), see `build.zig`.
//
// @date: 01.12.2026
// @author: Baptiste Pestourie
// SPDX-License-Identifier: LGPL-3.0-only

#include "implot.h"

extern "C" {

/// Links the range of `axis` (0 = X1) to two variables that stay valid until the plot ends.
void c2kPlot_SetupAxisLinks(int axis, double* link_min, double* link_max) {
    ImPlot::SetupAxisLinks(axis, link_min, link_max);
}

/// Vertical line the user can drag; true while it moves.
bool c2kPlot_DragLineX(int id, double* x, const float color[4], float thickness) {
    return ImPlot::DragLineX(id, x, ImVec4(color[0], color[1], color[2], color[3]), thickness);
}

/// X and Y limits of the plot being drawn: min x, max x, min y, max y.
void c2kPlot_GetPlotLimits(double out[4]) {
    const ImPlotRect rect = ImPlot::GetPlotLimits();
    out[0] = rect.X.Min;
    out[1] = rect.X.Max;
    out[2] = rect.Y.Min;
    out[3] = rect.Y.Max;
}

/// True when the Y1 axis strip is hovered and the user wheels or presses the left button on it.
bool c2kPlot_YAxisGesture() {
    if (!ImPlot::IsAxisHovered(ImAxis_Y1)) return false;
    const ImGuiIO& io = ImGui::GetIO();
    return io.MouseWheel != 0.0f || ImGui::IsMouseClicked(ImGuiMouseButton_Left);
}

/// Vertical lines across the plot.
void c2kPlot_PlotInfLinesX(const char* label, const double* values, int count) {
    ImPlot::PlotInfLines(label, values, count);
}

/// Drop target covering the plot area; call between BeginPlot and EndPlot.
bool c2kPlot_BeginDragDropTargetPlot() {
    return ImPlot::BeginDragDropTargetPlot();
}

}

