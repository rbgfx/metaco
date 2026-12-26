# frozen_string_literal: true

require "metaco_test"
require "test/unit"

class TestNativeRegressions < Test::Unit::TestCase
  COLOR_SHADER = <<~MSL
    #include <metal_stdlib>
    using namespace metal;
    kernel void compute_shader(texture2d<float, access::write> output [[texture(0)]],
                               constant float4 &color [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
      output.write(color, gid);
    }
  MSL

  setup do
    if ENV["METACO_REQUIRE_METAL"] == "1"
      assert_not_equal "1", ENV["METACO_SKIP_GUI"], "Mandatory GPU tests require a GUI session"
    end
    omit "GUI explicitly disabled" if ENV["METACO_SKIP_GUI"] == "1"
    MetacoTest.failure = "none"
    Metaco.init
    @handles = []
  end

  teardown do
    MetacoTest.failure = "none"
    @handles&.each { |handle| Metaco.window_destroy(handle) }
  end

  def window(width = 17, height = 17, metal: true)
    handle = Metaco.window_create(width, height, "Native regression")
    @handles << handle
    if metal
      available = Metaco.metal_compute_available?(handle)
      assert_true available, "A working Metal device is required" if ENV["METACO_REQUIRE_METAL"] == "1"
      omit "Metal device unavailable" unless available
    end
    handle
  end

  def compile(handle)
    Metaco.compile_compute_shader(handle, COLOR_SHADER)
  end

  # AppKit may retain a closed NSWindow; native resources must still be gone.
  def assert_native_resources_released
    pump = window(1, 1, metal: false)
    100.times do
      Metaco.poll_events(pump)
      break if MetacoTest.watched_resources_released?
      sleep 0.01
    end
    assert_true MetacoTest.watched_resources_released?
  end

  test "normal and compute render passes preserve RGBA colors and orientation" do
    handle = window(2, 2)
    rgba = [255, 0, 0, 255, 0, 0, 255, 255, 0, 255, 0, 128, 64, 32, 16, 64].pack("C*")
    bgra = rgba.bytes.each_slice(4).flat_map { |r, g, b, a| [b, g, r, a] }.pack("C*")
    Metaco.set_pixels(handle, rgba, 2, 2)
    assert_equal rgba, MetacoTest.read_pixels(handle, false, false)
    assert_equal rgba, Metaco.read_pixels_native(handle, :set_pixels)
    assert_equal bgra, MetacoTest.read_pixels(handle, false, true)
    Metaco.present(handle)
    compile(handle)
    Metaco.dispatch_compute(handle, [1.0, 0.0, 0.0, 0.5].pack("f4"))
    assert_equal [0, 0, 255, 128].pack("C4") * 4, MetacoTest.read_pixels(handle, true, true)
    Metaco.present_compute(handle)
  end

  test "bitmap fallback validates both capacities and preserves RGBA including alpha" do
    MetacoTest.failure = "no_device"
    handle = window(2, 2, metal: false)
    assert_false Metaco.metal_compute_available?(handle)
    rgba = [255, 0, 0, 255, 0, 0, 255, 255, 0, 255, 0, 128, 64, 32, 16, 64].pack("C*")
    Metaco.set_pixels(handle, rgba, 2, 2)
    [[1, 1], [3, 3]].each do |w, h|
      assert_raise(ArgumentError) { Metaco.set_pixels(handle, "\0" * (w * h * 4), w, h) }
      assert_equal rgba, MetacoTest.read_pixels(handle, false, false)
    end
    assert_raise(ArgumentError) { Metaco.set_pixels(handle, "", 2, 2) }
    assert_equal rgba, MetacoTest.read_pixels(handle, false, false)
    Metaco.present(handle)
  end

  test "short and empty uniforms clear previous values and long uniforms are rejected" do
    handle = window
    compile(handle)
    Metaco.dispatch_compute(handle, [1.0, 1.0, 1.0, 1.0].pack("f4"))
    Metaco.dispatch_compute(handle, [1.0].pack("f"))
    assert_equal [255, 0, 0, 0].pack("C4") * 289, MetacoTest.read_pixels(handle, true, false)
    Metaco.dispatch_compute(handle, "")
    assert_equal "\0" * (289 * 4), MetacoTest.read_pixels(handle, true, false)
    Metaco.dispatch_compute(handle, [0.0, 1.0, 0.0, 1.0].pack("f4") + "\0" * 240)
    assert_raise(ArgumentError) { Metaco.dispatch_compute(handle, "\0" * 257) }
    assert_equal [0, 255, 0, 255].pack("C4") * 289, MetacoTest.read_pixels(handle, true, false)
  end

  test "all compute creation failures preserve the previous resources" do
    handle = window
    %w[compute_pipeline texture uniform].each do |failure|
      MetacoTest.inject_failure(handle, failure)
      assert_raise(RuntimeError) { compile(handle) }
      assert_false Metaco.has_compute_shader?(handle)
      MetacoTest.inject_failure(handle, "none")
    end
    compile(handle)
    MetacoTest.inject_failure(handle, "compute_pipeline")
    # The compiled shader is kept, so only another one can fail.
    compile(handle)
    assert_raise(RuntimeError) { Metaco.compile_compute_shader(handle, COLOR_SHADER.sub("color, gid", "color.bgra, gid")) }
    assert_true Metaco.has_compute_shader?(handle)
    MetacoTest.inject_failure(handle, "none")
    Metaco.dispatch_compute(handle, [1.0, 0.0, 0.0, 1.0].pack("f4"))
    assert_equal [255, 0, 0, 255].pack("C4") * 289, MetacoTest.read_pixels(handle, true, false)
  end

  test "initial Metal resource failures fall back to a usable bitmap" do
    window # First establish actual hardware availability.
    %w[queue texture render_pipeline].each do |failure|
      MetacoTest.failure = failure
      handle = window(2, 2, metal: false)
      assert_false Metaco.metal_compute_available?(handle)
      rgba = [255, 0, 0, 255].pack("C4") * 4
      Metaco.set_pixels(handle, rgba, 2, 2)
      assert_equal rgba, MetacoTest.read_pixels(handle, false, false)
    end
  end

  test "compute and presentation failures reach Ruby and leave the handle usable" do
    handle = window
    compile(handle)
    %w[command_buffer compute_encoder gpu].each do |failure|
      MetacoTest.inject_failure(handle, failure)
      error = assert_raise(RuntimeError) { Metaco.dispatch_compute(handle, "") }
      if failure == "gpu"
        assert_equal Encoding::UTF_8, error.message.encoding
        assert_equal 2048, error.message.length
        assert_match(/Injected GPU failure/, error.message)
      end
      MetacoTest.inject_failure(handle, "none")
      assert_nil Metaco.dispatch_compute(handle, "")
    end
    Metaco.set_pixels(handle, "\0" * (17 * 17 * 4), 17, 17)
    %w[command_buffer render_encoder gpu].each do |failure|
      MetacoTest.inject_failure(handle, failure)
      assert_raise(RuntimeError) { Metaco.present(handle) }
      assert_raise(RuntimeError) { Metaco.present_compute(handle) }
      MetacoTest.inject_failure(handle, "none")
      assert_nil Metaco.present(handle)
    end
  end

  test "dispatch invokes exactly one thread per pixel at awkward dimensions" do
    shader = COLOR_SHADER.sub("output.write(color, gid);", <<~MSL)
      uint2 last(output.get_width() - 1, output.get_height() - 1);
      if (gid.x == last.x && gid.y == last.y) {
        output.write(float4(grid.x == output.get_width() && grid.y == output.get_height(), 0, 0, 1), gid);
      }
    MSL
    shader = shader.sub("uint2 gid [[thread_position_in_grid]]", "uint2 gid [[thread_position_in_grid]], uint2 grid [[threads_per_grid]]")
    [[1, 1], [17, 17], [800, 600]].each do |w, h|
      handle = window(w, h)
      Metaco.compile_compute_shader(handle, shader)
      Metaco.dispatch_compute(handle, "")
      assert_equal [255, 0, 0, 255].pack("C4"), MetacoTest.read_pixels(handle, true, false).byteslice(-4, 4)
    end
  end

  test "GPU waits release the GVL and Ruby interrupts still release native ownership" do
    handle = window
    compile(handle)
    MetacoTest.watch_window(handle)
    MetacoTest.inject_failure(handle, "slow_gpu")
    progressed = false
    worker = Thread.new do
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
      until MetacoTest.gpu_waiting? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        Thread.pass
      end
      progressed = MetacoTest.gpu_waiting?
      Thread.main.raise Interrupt, "test interrupt" if progressed
    end
    assert_raise(Interrupt) { Metaco.dispatch_compute(handle, "") }
    worker.join
    assert_true progressed
    MetacoTest.inject_failure(handle, "none")
    assert_nil Metaco.dispatch_compute(handle, "")
    Metaco.window_destroy(handle)
    assert_native_resources_released
  ensure
    worker&.join
  end

  test "waiting for a drawable releases the GVL" do
    handle = window
    MetacoTest.inject_failure(handle, "slow_drawable")
    progressed = false
    worker = Thread.new do
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
      Thread.pass until (progressed = MetacoTest.gpu_waiting?) || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      Thread.main.raise Interrupt, "test interrupt" if progressed
    end
    assert_raise(Interrupt) do
      Metaco.present(handle)
      worker.join
    end
    assert_true progressed
    MetacoTest.inject_failure(handle, "none")
    assert_nil Metaco.present(handle)
  ensure
    worker&.join
  end

  KEY_DOWN = 10
  KEY_UP = 11
  FLAGS_CHANGED = 12
  SHIFT = 1 << 17
  COMMAND = 1 << 20

  def keys(handle)
    3.times.flat_map { Metaco.poll_events(handle) }.select { |event| event[:type].start_with?("key_") }
  end

  test "keys released while Command is held report their release" do
    handle = window(64, 64, metal: false)
    keys(handle)
    MetacoTest.post_key(handle, KEY_UP, 7, COMMAND, false)
    assert_equal [{type: :key_release, key: 7, modifiers: [:command]}], keys(handle)
  end

  def seconds
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  end

  test "poll_events waits for an event while other threads run" do
    handle = window(64, 64, metal: false)
    keys(handle)
    ticks = 0
    worker = Thread.new { loop { sleep 0.01; ticks += 1 } }
    # Events of macOS can end single waits early.
    assert_operator seconds { 20.times { Metaco.poll_events(handle, timeout: 0.05) } }, :>, 0.1
    assert_operator ticks, :>, 2

    MetacoTest.post_key(handle, KEY_UP, 7, 0, false)
    events = nil
    assert_operator seconds { events = 20.times.lazy.map { Metaco.poll_events(handle, timeout: 5) }.find(&:any?) }, :<, 4
    assert_equal [{type: :key_release, key: 7, modifiers: []}], events
  ensure
    worker&.kill
  end

  test "poll_events does not wait for a window with pending events or a close request" do
    handle = window(64, 64, metal: false)
    keys(handle)
    MetacoTest.post_events(handle)
    assert_operator seconds { assert_not_empty Metaco.poll_events(handle, timeout: nil) }, :<, 4
    MetacoTest.post_key(handle, KEY_DOWN, 12, COMMAND, false)
    keys(handle)
    assert_true Metaco.should_close?(handle)
    assert_operator seconds { Metaco.poll_events(handle, timeout: nil) }, :<, 4
  end

  test "an interrupt ends the wait for events and keeps the window usable" do
    handle = window(64, 64, metal: false)
    keys(handle)
    worker = Thread.new { sleep 0.1; Thread.main.raise Interrupt, "test interrupt" }
    assert_raise(Interrupt) { loop { Metaco.poll_events(handle, timeout: nil) } }
    assert_kind_of Array, Metaco.poll_events(handle, timeout: 0)
    [-1, Float::NAN].each { |timeout| assert_raise(ArgumentError) { Metaco.poll_events(handle, timeout: timeout) } }
    assert_raise(TypeError) { Metaco.poll_events(handle, timeout: "1") }
  ensure
    worker&.join
  end
  test "Command-Q asks every window to close and is still reported" do
    handles = [window(64, 64, metal: false), window(64, 64, metal: false)]
    keys(handles.first)
    MetacoTest.post_key(handles.first, KEY_DOWN, 12, 0, false)
    MetacoTest.post_key(handles.first, KEY_DOWN, 0, COMMAND, false)
    assert_equal [false, false], handles.map { |handle| Metaco.should_close?(handle) }
    MetacoTest.post_key(handles.first, KEY_DOWN, 12, COMMAND, false)
    assert_equal [true, true], handles.map { |handle| Metaco.should_close?(handle) }
    assert_equal [12, 0, 12], keys(handles.first).map { |event| event[:key] }
  end

  test "held keys are marked as repeats" do
    handle = window(64, 64, metal: false)
    keys(handle)
    [false, true].each { |repeat| MetacoTest.post_key(handle, KEY_DOWN, 0, 0, repeat) }
    assert_equal [false, true], keys(handle).map { |event| event.fetch(:repeat) }
  end

  test "left and right modifier keys report presses and releases" do
    handle = window(64, 64, metal: false)
    keys(handle)
    [[56, SHIFT | 0x2], [60, SHIFT | 0x6], [56, SHIFT | 0x4], [60, 0]].each do |key, flags|
      MetacoTest.post_key(handle, FLAGS_CHANGED, key, flags, false)
    end
    events = keys(handle)
    assert_equal [[:key_press, 56], [:key_press, 60], [:key_release, 56], [:key_release, 60]], events.map { |event| event.values_at(:type, :key) }
    assert_equal ["", "", nil, nil], events.map { |event| event[:char] }
    assert_equal [[:shift], [:shift], [:shift], []], events.map { |event| event[:modifiers] }
  end

  test "the window title can change after creation" do
    handle = window(64, 64, metal: false)
    assert_nil Metaco.window_set_title(handle, "60 fps 描画")
    assert_equal "60 fps 描画", MetacoTest.window_title(handle).force_encoding(Encoding::UTF_8)
    assert_raise(ArgumentError) { Metaco.window_set_title(handle, "\xff") }
    assert_raise(TypeError) { Metaco.window_set_title(handle, nil) }
  end

  test "the cursor hides over a window until it is shown or the window closes" do
    handle = window(320, 240, metal: false)
    other = window(320, 240, metal: false)
    2.times { assert_nil Metaco.window_set_cursor_visible(handle, false) }
    assert_equal [true, false], [handle, other].map { |value| MetacoTest.cursor_hidden?(value) }
    Metaco.window_set_cursor_visible(handle, true)
    assert_false MetacoTest.cursor_hidden?(handle)

    Metaco.window_set_cursor_visible(handle, false)
    assert_true MetacoTest.cursor_hidden?(handle)
    Metaco.window_destroy(handle)
    assert_true MetacoTest.arrow_cursor?
  end

  test "a captured mouse is locked and hidden while the window has focus" do
    handle = window(320, 240, metal: false)
    MetacoTest.set_focus(handle, false)
    MetacoTest.set_pointer(100, 100)
    2.times { assert_nil Metaco.window_set_mouse_captured(handle, true) }
    locked = [true, false, true].map do |focused|
      MetacoTest.set_focus(handle, focused)
      MetacoTest.pointer_locked?
    end
    assert_equal [true, false, true], locked
    assert_nil MetacoTest.pointer_jump(handle)
    assert_true MetacoTest.cursor_hidden?(handle)

    Metaco.window_set_mouse_captured(handle, false)
    assert_false MetacoTest.pointer_locked?
    assert_false MetacoTest.cursor_hidden?(handle)
    MetacoTest.set_focus(handle, true)
    assert_false MetacoTest.pointer_locked?
  end

  test "releasing the mouse keeps a cursor hidden that was hidden before" do
    handle = window(320, 240, metal: false)
    Metaco.window_set_cursor_visible(handle, false)
    Metaco.window_set_mouse_captured(handle, true)
    Metaco.window_set_mouse_captured(handle, false)
    assert_true MetacoTest.cursor_hidden?(handle)
    Metaco.window_set_mouse_captured(handle, true)
    Metaco.window_set_cursor_visible(handle, true)
    assert_true MetacoTest.cursor_hidden?(handle)
  end

  test "destroying a window releases its captured mouse" do
    handle = window(320, 240, metal: false)
    Metaco.window_set_mouse_captured(handle, true)
    MetacoTest.set_focus(handle, true)
    assert_true MetacoTest.pointer_locked?
    Metaco.window_destroy(handle)
    assert_false MetacoTest.pointer_locked?
  end

  test "mouse movement counts to the right and up, without the jump into the window" do
    handle = window(320, 240, metal: false)
    MetacoTest.set_focus(handle, false)
    moves = lambda do
      Metaco.poll_events(handle, timeout: 0).select { |event| event[:type] == :mouse_move }.map { |event| event.values_at(:dx, :dy) }
    end
    moves.call
    [[5, -3], [0, 0]].each { |dx, dy| MetacoTest.move_mouse(handle, dx, dy) }
    assert_equal [[5.0, 3.0], [0.0, 0.0]], moves.call

    MetacoTest.set_pointer(-50, 100)
    Metaco.window_set_mouse_captured(handle, true)
    MetacoTest.set_focus(handle, true)
    assert_equal [160.0, 120.0], MetacoTest.pointer_jump(handle)
    [[400, 90], [-2, 1]].each { |dx, dy| MetacoTest.move_mouse(handle, dx, dy) }
    assert_equal [[0.0, 0.0], [-2.0, -1.0]], moves.call
  end

  test "a locked pointer stays over a window that leaves full screen" do
    handle = window(320, 240, metal: false)
    MetacoTest.set_pointer(100, 100)
    Metaco.window_set_mouse_captured(handle, true)
    MetacoTest.set_focus(handle, true)
    Metaco.window_set_fullscreen(handle, true)
    MetacoTest.set_focus(handle, true)
    assert_nil MetacoTest.pointer_jump(handle)

    MetacoTest.set_pointer(900, 700)
    Metaco.window_set_fullscreen(handle, false)
    MetacoTest.set_focus(handle, true)
    assert_equal [160.0, 120.0], MetacoTest.pointer_jump(handle)
    assert_true MetacoTest.pointer_locked?
  end

  test "full screen covers the screen and leaving it restores the window" do
    handle = window(320, 240, metal: false)
    Metaco.window_set_title(handle, "Viewer")
    Metaco.poll_events(handle)
    frame = MetacoTest.window_frame(handle)
    screen = MetacoTest.screen_frame(handle)
    assert_false Metaco.window_fullscreen?(handle)

    2.times { assert_nil Metaco.window_set_fullscreen(handle, true) }
    assert_true Metaco.window_fullscreen?(handle)
    assert_equal screen, MetacoTest.window_frame(handle)
    assert_equal screen.last(2), Metaco.window_size(handle)
    width, height = Metaco.framebuffer_size(handle)
    Metaco.set_pixels(handle, "\0" * (width * height * 4), width, height)
    Metaco.present(handle)

    2.times { assert_nil Metaco.window_set_fullscreen(handle, false) }
    assert_false Metaco.window_fullscreen?(handle)
    assert_equal frame, MetacoTest.window_frame(handle)
    assert_equal "Viewer", MetacoTest.window_title(handle)
    sizes = Metaco.poll_events(handle).select { |event| event[:type] == :resize }.map { |event| event.values_at(:width, :height) }
    assert_equal [screen.last(2), [320, 240]], sizes
  end

  test "a window destroyed in full screen with a captured mouse is deallocated" do
    handle = window(320, 240, metal: false)
    GC.stress = true
    Metaco.window_set_cursor_visible(handle, false)
    Metaco.window_set_mouse_captured(handle, true)
    Metaco.window_set_fullscreen(handle, true)
    assert_true Metaco.window_fullscreen?(handle)
    GC.stress = false
    Metaco.poll_events(handle)
    MetacoTest.watch_window(handle)
    Metaco.window_destroy(handle)

    pump = window(1, 1, metal: false)
    200.times do
      break if MetacoTest.watched_window_released?
      Metaco.poll_events(pump)
      sleep 0.01
    end
    assert_true MetacoTest.watched_window_released?
  ensure
    GC.stress = false
  end

  test "closing the focused window focuses the next one" do
    handle = window(320, 240, metal: false)
    top = window(320, 240, metal: false)
    # Another application can take the focus back at once.
    focused = -> { Metaco.poll_events(top).map { |event| event[:type] }.grep(/focus|blur/).last == :focus }
    omit "The application cannot become active" unless 100.times.any? { sleep 0.01; focused.call }
    Metaco.poll_events(handle)

    Metaco.window_destroy(top)
    assert_include Metaco.poll_events(handle).map { |event| event[:type] }, :focus
  end

  test "unreferenced textures are collected before they exhaust memory" do
    handle = window
    pixels = "\0" * (1024 * 1024 * 4)
    100.times { Metaco.texture_create_native(handle, 1024, 1024, pixels) }
    assert_operator ObjectSpace.each_object(Metaco::Texture).count, :<, 90
  end

  test "UTF-8 and NUL key text, all mouse buttons, and drags reach the event queue" do
    handle = window(64, 64, metal: false)
    Metaco.poll_events(handle)
    MetacoTest.post_events(handle)
    events = Metaco.poll_events(handle)
    key = events.find { |event| event[:type] == :key_press }
    assert_equal "あ🎮a\0b", key.fetch(:char)
    assert_equal Encoding::UTF_8, key.fetch(:char).encoding
    assert_equal %i[shift command], key.fetch(:modifiers)
    scroll = events.find { |event| event[:type] == :scroll }
    assert_kind_of Numeric, scroll.fetch(:dx)
    assert_kind_of Numeric, scroll.fetch(:dy)
    assert_include scroll.fetch(:modifiers), :shift
    assert_include events.map { |event| event[:type] }, :focus
    assert_include events.map { |event| event[:type] }, :blur
    %i[mouse_press mouse_release].each do |type|
      assert_equal [0, 1, 2], events.select { |event| event[:type] == type }.map { |event| event[:button] }
    end
    assert_operator events.count { |event| event[:type] == :mouse_move }, :>=, 4
  end

  test "dropped files report their paths and other drops are refused" do
    handle = window(64, 64, metal: false)
    drops = -> { Metaco.poll_events(handle, timeout: 0).select { |event| event[:type] == :file_drop } }
    drops.call

    assert_true MetacoTest.drop_urls(handle, ["file:///tmp/a%20b.png", "file:///tmp/%E3%81%82"], 10.5, 20)
    assert_equal [{type: :file_drop, paths: ["/tmp/a b.png", "/tmp/あ"], x: 10.5, y: 20.0}], drops.call
    assert_false MetacoTest.drop_urls(handle, ["https://example.com/a.png"], 0, 0)
    assert_empty drops.call

    MetacoTest.failure = "no_device"
    assert_true MetacoTest.drop_urls(window(64, 64, metal: false), ["file:///tmp/a.png"], 0, 0)
  end

  test "resizing updates logical and framebuffer dimensions and pixel storage" do
    MetacoTest.failure = "no_device"
    handle = Metaco.window_create(20, 10, "Resizable", resizable: true, high_dpi: true)
    @handles << handle
    Metaco.poll_events(handle)
    assert_equal [20, 10], Metaco.window_size(handle)
    initial_framebuffer = Metaco.framebuffer_size(handle)
    assert_operator initial_framebuffer[0], :>=, 20
    assert_operator initial_framebuffer[1], :>=, 10

    MetacoTest.resize_window(handle, 24, 12)
    resize = Metaco.poll_events(handle).find { |event| event[:type] == :resize }
    assert_not_nil resize
    omit "WindowServer did not apply the requested content height" unless resize[:height] == 12
    assert_equal [24, 12], [resize[:width], resize[:height]]
    assert_equal Metaco.framebuffer_size(handle), [resize[:framebuffer_width], resize[:framebuffer_height]]

    width, height = Metaco.framebuffer_size(handle)
    pixels = "\0" * (width * height * 4)
    assert_nil Metaco.set_pixels(handle, pixels, width, height)
    assert_equal pixels, MetacoTest.read_pixels(handle, false, false)
  end

  test "a program changes the size of its window" do
    handle = window(320, 240, metal: false)
    Metaco.poll_events(handle)
    x, y, width, height = MetacoTest.window_frame(handle)
    assert_nil Metaco.window_set_size(handle, 200, 100)
    assert_equal [200, 100], Metaco.window_size(handle)
    assert_equal [x, y + 140, width - 120, height - 140], MetacoTest.window_frame(handle)
    assert_equal [[200, 100]], Metaco.poll_events(handle).select { |event| event[:type] == :resize }.map { |event| event.values_at(:width, :height) }
    width, height = Metaco.framebuffer_size(handle)
    assert_nil Metaco.set_pixels(handle, "\0" * (width * height * 4), width, height)

    Metaco.window_set_fullscreen(handle, true)
    Metaco.window_set_size(handle, 160, 120)
    assert_equal MetacoTest.screen_frame(handle).last(2), Metaco.window_size(handle)
    Metaco.window_set_fullscreen(handle, false)
    assert_equal [160, 120], Metaco.window_size(handle)

    [[0, 1], [1, -1], [16_385, 1]].each { |size| assert_raise(ArgumentError) { Metaco.window_set_size(handle, *size) } }
    assert_raise(TypeError) { Metaco.window_set_size(handle, nil, 1) }
    assert_equal [160, 120], Metaco.window_size(handle)
  end

  test "a window with too many pixels for Metal raises an error" do
    handle = Metaco.window_create(64, 64, "High DPI", high_dpi: true)
    @handles << handle
    omit "Needs a display with two pixels for each point" unless Metaco.framebuffer_size(handle) == [128, 128]
    assert_raise(ArgumentError) { Metaco.window_set_size(handle, 9000, 64) }
    assert_equal [64, 64], Metaco.window_size(handle)
    error = assert_raise(RuntimeError) { Metaco.window_create(9000, 64, "Too wide", high_dpi: true) }
    assert_include error.message, "16384"
  end

  test "event conversion exceptions preserve events and unwind ARC ownership" do
    handle = window(64, 64, metal: false)
    MetacoTest.watch_window(handle)
    MetacoTest.post_events(handle)
    MetacoTest.failure = "event"
    10.times { assert_raise(RuntimeError) { Metaco.poll_events(handle) } }
    MetacoTest.failure = "none"
    assert_equal "あ🎮a\0b", Metaco.poll_events(handle).find { |event| event[:type] == :key_press }.fetch(:char)
    Metaco.window_destroy(handle)
    assert_native_resources_released
  end

  test "destroyed windows are deallocated after rendering" do
    handle = window(16, 16, metal: false)
    Metaco.window_size(handle)
    Metaco.set_pixels(handle, "\0" * 1024, 16, 16)
    Metaco.present(handle)
    Metaco.poll_events(handle)
    MetacoTest.watch_window(handle)
    Metaco.window_destroy(handle)

    pump = window(1, 1, metal: false)
    200.times do
      break if MetacoTest.watched_window_released?
      Metaco.poll_events(pump)
      sleep 0.01
    end
    assert_true MetacoTest.watched_window_released?
  end

  def abandon_window
    handle = Metaco.window_create(1, 1, "GC")
    MetacoTest.watch_window(handle)
    nil
  end

  test "GC releases abandoned windows even when collection runs on a worker" do
    abandon_window
    Thread.new { 3.times { GC.start } }.join
    # The main queue performs AppKit cleanup for collections on other threads.
    assert_native_resources_released
  end
end

class TestNativeClipboard < Test::Unit::TestCase
  teardown { MetacoTest.failure = "none" }

  # The private pasteboard of the test extension needs no window, so this also runs without a GUI session.
  test "clipboard keeps text, reports other contents as nil, and survives rejected texts" do
    assert_nil Metaco.clipboard_text
    ["あ🎮a\0b\n", ""].each do |text|
      Metaco.clipboard_text = text
      assert_equal text, Metaco.clipboard_text
      assert_equal Encoding::UTF_8, Metaco.clipboard_text.encoding
    end
    Metaco.clipboard_text = "kept"
    assert_raise(ArgumentError) { Metaco.clipboard_text = "\xFF" }
    [nil, 1, :text].each { |value| assert_raise(TypeError) { Metaco.clipboard_text = value } }
    assert_equal "kept", Metaco.clipboard_text
    MetacoTest.failure = "event"
    assert_raise(RuntimeError) { Metaco.clipboard_text }
    MetacoTest.failure = "none"
    MetacoTest.copy_color
    assert_nil Metaco.clipboard_text
  ensure
    MetacoTest.release_clipboard
  end
end
