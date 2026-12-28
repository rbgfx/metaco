# Changelog

## Unreleased

- Fixed: a program that used a window or a texture and then called `fork` crashed now and then, when the new process released the copies of its objects. There, windows and textures of the parent now raise an error.

## 0.8.0 - 2026-12-26

- Change the size of an open window with `window_set_size`.
- Raise an error for a `high_dpi: true` window that is too large for Metal, such as 9000 points on a display with two pixels for each point. The process was aborted.

## 0.7.0 - 2026-12-25

- Run compute shaders without showing a window or taking the focus, with `Metaco.init(activate: false)` and `window_create(..., visible: false)`.
- Keep the compiled shaders of a window, so that a program can switch between several with `compile_compute_shader` in every frame.

## 0.6.0 - 2026-12-25

- Accept files that the user drops on a window, and report their paths in a `:file_drop` event.

## 0.5.0 - 2026-12-24

- Add `window_set_mouse_captured` to lock the mouse for camera controls, and report the movement in `:mouse_move` events as `:dx` and `:dy`.
- Add `clipboard_text` and `clipboard_text=` to paste and copy text.

## 0.4.0 - 2026-12-24

- Add `timeout:` to `poll_events`. A program that draws only after input can wait for the next event without using the CPU, and `timeout: 0` returns at once, which saves the usual wait of 1 ms per frame.
- Return from `poll_events` as soon as an event arrives. It waited 1 ms even when events were pending.
- Add RBS signatures.
- Add `window_set_fullscreen` and `window_fullscreen?` to switch a window between its frame and the whole screen.
- Add `window_set_cursor_visible` to hide the mouse cursor over a window.
- Give the focus to the next window when the focused one is destroyed. The remaining windows received no key events until the user clicked one.
- Free destroyed windows. Every window that was rendered or measured stayed in memory until the program exited.
- Make `should_close?` return `true` for every open window after Command-Q.
- Name the expected and given sizes when `set_pixels` rejects dimensions. The README window example uses `framebuffer_size`; it raised `ArgumentError` on Retina displays.
- Add `window_set_title` to change the title of an open window.
- Report presses and releases of the Shift, Control, Option, Command, and Caps Lock keys, and add `:repeat` to `:key_press` events.
- Read `:set_pixels` pixels without a GPU command, which makes `read_pixels` faster for that source.
- Keep other Ruby threads running while `present` and `present_compute` wait for the compositor.
- Report `:key_release` for keys released while Command is held.
- Count texture memory toward garbage collection so that unreferenced textures are released before they exhaust memory.

## 0.3.0 - 2026-09-25

- Resize windows and report logical and framebuffer dimensions correctly on Retina displays, including resize events.
- Use images as Metal input textures and read pixels from native windows.
- Release graphics resources when windows close or are collected without interrupting pending Metal commands.

## 0.2.0 - 2026-09-09

- Replace integer window handles with `Metaco::Window` objects that release resources automatically; reject closed windows, invalid sizes, and calls from the wrong thread.
- Handle UTF-8/NUL keyboard input, right and middle mouse buttons, and drag events; report unsupported-platform errors consistently.
- Preserve RGBA output and keep Ruby threads responsive while waiting for Metal operations; report GPU and allocation errors.
- Keep the previous shader if recompilation fails, reject oversized uniforms, and run compute shaders over the requested image dimensions.
- Read pixels from native windows.

## 0.1.0 - 2026-01-02

- Initial release.
