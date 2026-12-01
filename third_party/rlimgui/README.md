# rlImGui (vendored)

Dear ImGui backend on raylib, from <https://github.com/raylib-extras/rlImGui>
at commit `5c17e70e98ad` (zlib license, see `LICENSE`). It is compiled into
zgui's `imgui` module (see `build.zig`), so it sees the same ImGui headers and
macros as zgui: ImGui 1.92.1.

Local changes to `rlImGui.cpp`:

* `rlImGuiBeginInitImGui` adopts the ImGui context current at the time of the
  call (created by `zgui.init`) instead of creating its own;
  `rlImGuiShutdown` does not destroy an adopted context.
* The line setting `ImFontConfig::ExtraSizeScale` is removed: the member does
  not exist in ImGui 1.92.1.

* `ImGuiRenderTriangles` copies the triangles of a draw command into one
  vertex buffer and draws it with the default raylib shader in a single call
  (the immediate-mode path, kept as fallback, costs three rlgl calls per
  vertex and dominated frames with large plots).

* Window focus events are not forwarded to ImGui, and the pointer is followed
  without focus (`RLIMGUI_ALWAYS_TRACK_MOUSE`): the focus flag flips while the
  pointer rests on the window under some Wayland compositors, and every click
  made in a frame without focus was lost.

Built with `NO_FONT_AWESOME` (the icon font data is not vendored).
