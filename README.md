<h1 align="center">metaco</h1>

<p align="center">Native macOS window management and Metal GPU acceleration for Ruby.</p>

<p align="center">
  <a href="https://rubygems.org/gems/metaco"><img src="https://badge.fury.io/rb/metaco.svg" alt="Gem Version"></a>
  <a href="https://rubygems.org/gems/metaco"><img src="https://img.shields.io/gem/dt/metaco?label=downloads" alt="Downloads"></a>
  <a href="https://www.ruby-lang.org/"><img src="https://img.shields.io/badge/ruby-%3E%3D3.0-CC342D?logo=ruby&amp;logoColor=white" alt="Ruby Version"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-750014.svg" alt="License"></a>
</p>

[Features](#features) · [Installation](#installation) · [Usage](#usage) · [API Reference](#api-reference)

***

Metaco is a Ruby C extension for Cocoa window management, pixel presentation, input events, and Metal GPU compute.

## Features

- Native Cocoa window lifecycle and RGBA pixel presentation.
- Keyboard, mouse, scroll, focus, and resize event polling.
- Metal compute shaders, texture upload, and pixel readback.

## Installation

Add this line to your application's Gemfile:

```ruby
gem "metaco"
```

And then execute:

```bash
bundle install
```

Or install it yourself as:

```bash
gem install metaco
```

### Requirements

- macOS
- Ruby 3.0 or newer
- Xcode Command Line Tools

## Usage

### Basic Window

```ruby
require "metaco"

# Initialize Cocoa
Metaco.init

# Create a window
handle = Metaco.window_create(800, 600, "My Window", resizable: true, high_dpi: true)

# Main loop
until Metaco.should_close?(handle)
  # Create pixel buffer (RGBA format). The size changes with the window and the display scale.
  width, height = Metaco.framebuffer_size(handle)
  buffer = "\xFF\x00\x00\xFF" * (width * height)  # Red

  # Update pixels and present
  Metaco.set_pixels(handle, buffer, width, height)
  Metaco.present(handle)

  # Handle events
  events = Metaco.poll_events(handle)
  events.each do |event|
    case event[:type]
    when :key_press
      puts "Key pressed: #{event[:key]}"
    when :mouse_press
      puts "Mouse clicked at: #{event[:x]}, #{event[:y]}"
    end
  end
end

# Cleanup
Metaco.window_destroy(handle)
```

### Metal Compute Shaders

```ruby
require "metaco"

Metaco.init
handle = Metaco.window_create(800, 600, "Compute Shader")

# Check Metal availability
if Metaco.metal_compute_available?(handle)
  # Compile shader (MSL)
  shader = <<~MSL
    #include <metal_stdlib>
    using namespace metal;

    kernel void compute_shader(
        texture2d<float, access::write> output [[texture(0)]],
        constant float4 &uniforms [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= output.get_width() || gid.y >= output.get_height()) return;
        float2 uv = float2(gid) / float2(output.get_width(), output.get_height());
        output.write(float4(uv.x, uv.y, uniforms.x, 1.0), gid);
    }
  MSL

  Metaco.compile_compute_shader(handle, shader)

  until Metaco.should_close?(handle)
    # Dispatch with uniforms
    time = Time.now.to_f
    uniforms = [Math.sin(time) * 0.5 + 0.5, 0.0, 0.0, 1.0].pack("f4")
    Metaco.dispatch_compute(handle, uniforms)
    Metaco.present_compute(handle)
    Metaco.poll_events(handle)
  end
end

Metaco.window_destroy(handle)
```

### Compute Without a Window on the Screen

To calculate an image for a file, keep the window hidden. The program then stays in the
background, without an icon in the Dock, and the user can go on typing elsewhere:

```ruby
require "metaco"

Metaco.init(activate: false)
handle = Metaco.window_create(256, 1, "Render", visible: false)
if Metaco.metal_compute_available?(handle)
  Metaco.compile_compute_shader(handle, <<~MSL)
    #include <metal_stdlib>
    using namespace metal;

    kernel void compute_shader(texture2d<float, access::write> output [[texture(0)]],
                               uint2 gid [[thread_position_in_grid]])
    {
        output.write(float4(gid.x / 255.0, 0.0, 0.0, 1.0), gid);
    }
  MSL
  Metaco.dispatch_compute(handle, "")
  p Metaco.read_pixels(handle).bytes.last(4) # => [255, 0, 0, 255]
end
Metaco.window_destroy(handle)
```

### Waiting for Events

A viewer or an editor draws only after something happens. Pass `timeout:` to sleep until the next event instead of drawing the same frame again:

```ruby
require "metaco"

Metaco.init
handle = Metaco.window_create(400, 300, "Click to change the color")
color = "\x10\x18\x27\xFF".b

until Metaco.should_close?(handle)
  width, height = Metaco.framebuffer_size(handle)
  Metaco.set_pixels(handle, color * (width * height), width, height)
  Metaco.present(handle)

  events = Metaco.poll_events(handle, timeout: 1)
  color = Random.bytes(3) + "\xFF".b if events.any? { |event| event[:type] == :mouse_press }
end

Metaco.window_destroy(handle)
```

### Full Screen and Cursor

Press F to switch between the window and the whole screen, and close the window or press Command-Q to quit:

```ruby
require "metaco"

Metaco.init
handle = Metaco.window_create(800, 600, "Viewer")
Metaco.window_set_cursor_visible(handle, false)

until Metaco.should_close?(handle)
  width, height = Metaco.framebuffer_size(handle)
  Metaco.set_pixels(handle, "\x10\x18\x27\xFF" * (width * height), width, height)
  Metaco.present(handle)

  Metaco.poll_events(handle).each do |event|
    next unless event[:type] == :key_press && event[:char] == "f"

    Metaco.window_set_fullscreen(handle, !Metaco.window_fullscreen?(handle))
  end
end

Metaco.window_destroy(handle)
```

The framebuffer size changes with the switch, so read `framebuffer_size` for every frame, or handle the `:resize` event.

The close button and Command-Q make `should_close?` return `true`; Command-Q does so for every open window.

### Mouse Capture

A camera that follows the mouse needs movement that does not end at the edge of the screen. `window_set_mouse_captured` hides the pointer and locks it in place, and `:mouse_move` events report the movement as `:dx` and `:dy`. This example shows the direction in the title. Press Escape to release the mouse, and click to capture it again:

```ruby
require "metaco"

Metaco.init
handle = Metaco.window_create(800, 600, "Look around")
Metaco.window_set_mouse_captured(handle, true)
yaw = pitch = 0.0

until Metaco.should_close?(handle)
  width, height = Metaco.framebuffer_size(handle)
  Metaco.set_pixels(handle, "\x10\x18\x27\xFF" * (width * height), width, height)
  Metaco.present(handle)

  Metaco.poll_events(handle).each do |event|
    case event[:type]
    when :mouse_move
      yaw += event[:dx] * 0.1
      pitch = (pitch + event[:dy] * 0.1).clamp(-90.0, 90.0)
    when :mouse_press
      Metaco.window_set_mouse_captured(handle, true)
    when :key_press
      Metaco.window_set_mouse_captured(handle, false) if event[:key] == 53
    end
  end
  Metaco.window_set_title(handle, format("Yaw %.1f, pitch %.1f", yaw, pitch))
end

Metaco.window_destroy(handle)
```

### Clipboard

`clipboard_text` returns the text that the user copied in any application, and `clipboard_text=` copies text. Neither needs a window. This copies the time with Command-C and prints the clipboard with Command-V:

```ruby
Metaco.poll_events(handle).each do |event|
  next unless event[:type] == :key_press && event[:modifiers].include?(:command)

  Metaco.clipboard_text = Time.now.to_s if event[:char] == "c"
  puts Metaco.clipboard_text if event[:char] == "v"
end
```

### File Drop

Every window accepts files and folders that the user drags onto it, for example from Finder. All of them arrive in one `:file_drop` event:

```ruby
Metaco.poll_events(handle).each do |event|
  event[:paths].each { |path| puts path } if event[:type] == :file_drop
end
```

## API Reference

### Window Management

| Method | Description |
|--------|-------------|
| `init(activate: true)` | Initialize Cocoa application and bring it to the front. `activate: false` leaves it in the background |
| `window_create(width, height, title, resizable: false, high_dpi: false, visible: true)` | Create a new window, returns a `Metaco::Window` handle. `visible: false` keeps it off the screen |
| `window_destroy(handle)` | Close and release the window; repeated calls are safe |
| `window_set_title(handle, title)` | Change the title of an open window |
| `window_set_size(handle, width, height)` | Change the logical size of the content. The top left corner stays in place |
| `window_set_fullscreen(handle, fullscreen)` | Cover the whole screen with the window, or restore its previous frame |
| `window_fullscreen?(handle)` | Check if the window is in full screen, including with the green title bar button |
| `window_set_cursor_visible(handle, visible)` | Show or hide the mouse cursor while it is over the content of the window and the window has focus |
| `window_set_mouse_captured(handle, captured)` | Hide the pointer and lock it in place while the window has focus, or release it |
| `should_close?(handle)` | Check if window should close |
| `poll_events(handle, timeout: 0.001)` | Return pending events, or wait up to `timeout` seconds for one |
| `clipboard_text` | Return the text on the clipboard, or `nil` if it holds no text |
| `clipboard_text = text` | Replace the clipboard with a text |
| `window_size(handle)` | Return the current logical `[width, height]` |
| `framebuffer_size(handle)` | Return the current drawable pixel `[width, height]` |

### Rendering

| Method | Description |
|--------|-------------|
| `set_pixels(handle, buffer, width, height)` | Set pixel data (RGBA format) |
| `read_pixels(handle, source: :compute)` | Read top-down RGBA8 pixels from `:compute` or `:set_pixels` |
| `present(handle)` | Present the frame and wait for GPU completion |

### Compute Shaders

| Method | Description |
|--------|-------------|
| `metal_compute_available?(handle)` | Check if Metal compute is available |
| `compile_compute_shader(handle, msl_source)` | Compile MSL compute shader |
| `dispatch_compute(handle, uniforms)` | Execute compute shader and wait for GPU completion |
| `present_compute(handle)` | Present compute shader output and wait for GPU completion |
| `has_compute_shader?(handle)` | Check if shader is compiled |
| `texture_create(handle, width, height, bytes, filter: :linear, wrap: :clamp)` | Upload RGBA8 pixels as a Metal texture |
| `texture_update(texture, bytes)` / `texture_destroy(texture)` | Replace pixels or release a texture |
| `bind_compute_texture(handle, index, texture)` | Bind input texture at `texture(index + 1)` |

### Event Types

- `:key_press` - Key pressed (`:key`, `:char`, and `:repeat`, which is `true` for events generated by holding the key)
- `:key_release` - Key released (`:key`)
- `:mouse_press` - Mouse button pressed (`:x`, `:y`, `:button`)
- `:mouse_release` - Mouse button released (`:x`, `:y`, `:button`)
- `:mouse_move` - Mouse moved (`:x`, `:y`, and the movement to the right and up as `:dx` and `:dy`)

  Mouse coordinates are logical points from the bottom-left corner of the window. For a top-left origin use `window_size(handle)[1] - 1 - y`.
- `:scroll` - Scroll distance in pixels (`:dx`, `:dy`, `:modifiers`). Wheel ticks are scaled by 10; positive `:dy` follows Cocoa's upward convention.
- `:file_drop` - Files dropped on the window (`:paths`, an array of absolute paths, and the position `:x`, `:y`)
- `:focus` / `:blur` - Window key focus changed
- `:resize` - Window size changed (`:width`, `:height`, `:framebuffer_width`, `:framebuffer_height`)

Shift, Control, Option, Command, and Caps Lock report key events of their own with an empty `:char`. Caps Lock reports a press when it turns on and a release when it turns off.

Key and mouse events include `:modifiers`, an array of `:shift`, `:control`, `:option`, and `:command`.

### API contracts

- Call `init` before creating windows. All native APIs must run on the process's main thread; worker-thread calls raise `ThreadError`. Waits for GPU completion and for the compositor release Ruby's GVL.
- `poll_events` waits only when nothing is pending. `timeout: 0` never waits, and `timeout: nil` waits without a limit. The wait releases the GVL and ends on Control-C. It also ends for events of other windows and of macOS itself, so the array can be empty before the time is up.
- Handles are opaque `Metaco::Window` objects, replacing the integer pointers returned by 0.1.0. Pass them unchanged to Metaco methods. A closed handle raises `ArgumentError` on operations other than `window_destroy`; unrelated objects raise `TypeError`.
- macOS may ask the user for permission when `clipboard_text` reads text that another application copied.
- Release windows in an `ensure` block. GC also schedules AppKit cleanup on the main thread when necessary and releases abandoned window resources; `poll_events` services this queue.
- Width and height must be between 1 and 16,384. `resizable:` is false by default. `window_size` reports logical points; `framebuffer_size` reports drawable pixels, including the backing scale when `high_dpi: true`. `set_pixels` requires the current framebuffer dimensions and at least `width * height * 4` bytes of row-major RGBA data, with unpremultiplied alpha. Extra trailing bytes are ignored. Invalid dimensions or short buffers raise `ArgumentError`.
- `window_set_size` also works for windows that are not resizable, and adds a `:resize` event. macOS may keep a window inside of the screen, so read `window_size` afterwards. After `window_set_fullscreen`, the size counts from the moment when the window leaves full screen. A window in full screen by the green title bar button ignores it.
- `window_set_fullscreen` switches at once and works for windows that are not resizable. The window covers the menu bar and the Dock while it has focus. A window that entered full screen with the green title bar button leaves it with the animation of macOS, so call `poll_events` until `window_fullscreen?` returns `false`.
- A captured mouse is free while the window has no focus, and locked again when the focus returns. If the pointer is outside the window at that moment, it moves to the center of the window. `:x` and `:y` stay the same while the pointer is locked. Destroying the window releases the mouse.
- Titles, clipboard texts, and shader sources must contain valid UTF-8. Key event `:char` strings use UTF-8 and preserve embedded NUL characters. Mouse buttons are numbered 0 (left), 1 (right), and 2 (middle); dragging produces `:mouse_move` events.
- Compute shaders use the entry point `compute_shader`, output texture 0, and a uniform buffer at index 0. Uniforms may contain 0–256 bytes; remaining bytes are zeroed on every dispatch. Larger inputs raise `ArgumentError`. Shader uniform structures must fit within 256 bytes.
- Failed compilation preserves the previous shader and its resources. Dispatch and compute presentation require a compiled shader. GPU command failures raise `RuntimeError` after native resources have been cleaned up.
- Dispatch covers exactly the window's pixels. Threadgroup dimensions may vary by pipeline and image width; shaders must not assume a fixed group size. The example's bounds check also makes it safe with other dispatch implementations.
- `read_pixels` copies the selected texture into CPU-visible memory before returning. It requires an open window and a completed render. GPU readback has not been verified on a Metal device in headless CI.
- Textures belong to the window that created them. Uploads require exactly `width * height * 4` RGBA8 bytes. The shader chooses how to sample them, as in `constexpr sampler s(filter::nearest, address::repeat)`; `filter:` and `wrap:` accept only their default values. Destroyed textures cannot be updated or bound.
- Presentation is synchronous so pixel uploads cannot overwrite an in-flight frame. An occluded window may have no drawable, in which case presentation is skipped. Rendering resource allocation failures select the bitmap fallback; compute availability then returns `false`.
- On unsupported platforms both compute availability queries return `false`, and other APIs raise `LoadError`. On macOS, native extension loading errors retain their original diagnostics.

## Development

```bash
# Install dependencies
bundle install

# Compile native extension
bundle exec rake compile

# Run tests
bundle exec rake test

# Require actual GPU execution and validate Metal commands/shaders
METACO_REQUIRE_METAL=1 MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 bundle exec rake test
```

The test task includes a separate native test extension for GPU pixel readback, allocation and command failure injection, Unicode input, and GC/exception cleanup. These helpers are excluded from the gem. CI runs window and bitmap tests on macOS even when Metal is unavailable; only GPU-specific tests are omitted in that case. Set `METACO_SKIP_GUI=1` explicitly for a session without WindowServer. Argument and fallback tests still run.

## Contributing

Bug reports and pull requests are welcome at [rbgfx/metaco](https://github.com/rbgfx/metaco).

## License

The gem is available as open source under the terms of the [MIT License](LICENSE).
